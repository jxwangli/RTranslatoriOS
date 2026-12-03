import Foundation
import Darwin

/// 主 App 与广播扩展之间的音频通道。
///
/// 常规做法是用 App Group 共享容器放一块 mmap 环形缓冲，但 **App Groups 能力不支持
/// 免费个人证书**，免费重签时扩展拿不到共享容器，整条链路就断了。
///
/// 这里退回最原始也最不挑签名的办法：`127.0.0.1` 上的 TCP。
/// - 扩展是服务端：广播只要在跑，它就一直在；
/// - App 是客户端：随时连接，断了自动重连。
/// 两个进程都在同一台设备上，走回环网卡不经过网络栈，延迟可以忽略。
enum AudioSocket {
    /// 固定端口。iOS 上同一时刻只会有一个广播扩展在跑，不用动态协商。
    static let port: UInt16 = 45_871

    static let queue = DispatchQueue(label: "com.rtranslator.audio-socket", qos: .userInitiated)

    /// 帧类型。前 5 个字节固定为 类型 + 载荷字节数（小端 UInt32）。
    enum Kind: UInt8 {
        case audio = 1
        case stop = 2
        case hello = 3
    }

    static let headerLength = 5
    /// 单帧上限 4MB，避免收到脏数据时一次性申请巨大内存。
    static let maxPayload = 4 << 20

    static func frame(_ kind: Kind, payload: [Float] = []) -> Data {
        let byteCount = payload.count * MemoryLayout<Float>.size
        var data = Data(capacity: headerLength + byteCount)
        data.append(kind.rawValue)
        var length = UInt32(byteCount).littleEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        if byteCount > 0 {
            payload.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        return data
    }

    static func setNoDelay(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func loopbackAddress() -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }
}

/// 扩展侧的 TCP 服务端。
final class AudioSocketServer {
    var onClientConnected: (() -> Void)?
    var onClientDisconnected: (() -> Void)?

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var running = false

    var hasClient: Bool {
        lock.lock()
        defer { lock.unlock() }
        return clientFD >= 0
    }

    func start() {
        stop()

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = AudioSocket.loopbackAddress()
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 1) == 0 else {
            close(fd)
            return
        }

        lock.lock()
        listenFD = fd
        running = true
        lock.unlock()

        AudioSocket.queue.async { [weak self] in
            guard let self else { return }
            while self.isRunning {
                var peer = sockaddr()
                var peerLength = socklen_t(MemoryLayout<sockaddr>.size)
                let client = accept(fd, &peer, &peerLength)
                if client < 0 {
                    if !self.isRunning { break }
                    // EINTR / ECONNABORTED 是正常抖动，其他错误稍等再试，避免空转。
                    if errno != EINTR && errno != EAGAIN && errno != ECONNABORTED {
                        usleep(100_000)
                    }
                    continue
                }
                self.attach(client)
            }
        }
    }

    func stop() {
        lock.lock()
        running = false
        let listen = listenFD
        listenFD = -1
        let client = clientFD
        clientFD = -1
        lock.unlock()

        if listen >= 0 { close(listen) }
        if client >= 0 { close(client) }
    }

    /// 从 ReplayKit 的音频回调里调用：客户端慢就丢帧，绝不阻塞音频线程。
    func send(kind: AudioSocket.Kind, payload: [Float] = []) {
        writeAll(AudioSocket.frame(kind, payload: payload))
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func attach(_ fd: Int32) {
        lock.lock()
        if clientFD >= 0 { close(clientFD) }
        clientFD = fd
        lock.unlock()

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        AudioSocket.setNoDelay(fd)
        writeAll(AudioSocket.frame(.hello))
        onClientConnected?()
    }

    private func detach() {
        lock.lock()
        let fd = clientFD
        clientFD = -1
        lock.unlock()
        guard fd >= 0 else { return }
        close(fd)
        onClientDisconnected?()
    }

    private func writeAll(_ data: Data) {
        lock.lock()
        let fd = clientFD
        lock.unlock()
        guard fd >= 0 else { return }

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                if written < 0 && errno == EINTR { continue }
                detach()
                return
            }
        }
    }
}

/// App 侧的客户端：连不上就一直重试，连上后按帧读取音频。
final class AudioSocketClient {
    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?
    var onAudio: (([Float]) -> Void)?
    var onStop: (() -> Void)?

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var running = false

    func start() {
        stop()
        lock.lock()
        running = true
        lock.unlock()
        AudioSocket.queue.async { [weak self] in
            self?.run()
        }
    }

    func stop() {
        lock.lock()
        running = false
        let socketFD = fd
        fd = -1
        lock.unlock()
        if socketFD >= 0 { close(socketFD) }
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func run() {
        while isRunning {
            let socketFD = openConnection()
            if socketFD < 0 {
                if !isRunning { break }
                usleep(400_000)
                continue
            }
            // 连接期间用户可能已经点了停止：这时直接收摊，别把 fd 留在外面。
            guard isRunning else {
                close(socketFD)
                break
            }

            lock.lock()
            fd = socketFD
            lock.unlock()
            onConnected?()

            readLoop(socketFD)

            // stop() 可能已经关过这个 fd 并把它置为 -1；只有还属于自己时才关闭，
            // 否则会二次 close 一个可能已被系统复用的句柄。
            lock.lock()
            let stillMine = fd == socketFD
            if stillMine { fd = -1 }
            lock.unlock()
            if stillMine { close(socketFD) }

            onDisconnected?()
            if !isRunning { break }
            usleep(400_000)
        }
    }

    private func openConnection() -> Int32 {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return -1 }
        var address = AudioSocket.loopbackAddress()
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            close(socketFD)
            return -1
        }
        AudioSocket.setNoDelay(socketFD)
        return socketFD
    }

    private func readLoop(_ socketFD: Int32) {
        while isRunning {
            guard let header = readExact(socketFD, count: AudioSocket.headerLength) else { return }
            let rawKind = header[0]
            let littleEndian = header.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self)
            }
            let payloadLength = Int(UInt32(littleEndian: littleEndian))
            guard payloadLength >= 0, payloadLength <= AudioSocket.maxPayload else { return }

            var payload: [Float] = []
            if payloadLength > 0 {
                guard let bytes = readExact(socketFD, count: payloadLength) else { return }
                payload = bytes.withUnsafeBytes { raw -> [Float] in
                    let count = raw.count / MemoryLayout<Float>.size
                    guard count > 0, let base = raw.baseAddress else { return [] }
                    let pointer = base.bindMemory(to: Float.self, capacity: count)
                    return Array(UnsafeBufferPointer(start: pointer, count: count))
                }
            }

            switch AudioSocket.Kind(rawValue: rawKind) {
            case .audio: onAudio?(payload)
            case .stop: onStop?()
            default: break
            }
        }
    }

    private func readExact(_ socketFD: Int32, count: Int) -> [UInt8]? {
        guard count > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: count)
        var received = 0
        while received < count {
            if !isRunning { return nil }
            let got = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recv(socketFD, base.advanced(by: received), count - received, 0)
            }
            if got > 0 {
                received += got
                continue
            }
            if got == 0 { return nil }          // 对端关闭
            if errno == EINTR { continue }
            return nil
        }
        return buffer
    }
}
