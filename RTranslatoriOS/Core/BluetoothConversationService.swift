import Foundation
import CoreBluetooth

struct ChatMessage: Identifiable, Equatable {
    let id: UUID
    let text: String
    let isFromMe: Bool
    let date: Date

    init(text: String, isFromMe: Bool) {
        self.id = UUID()
        self.text = text
        self.isFromMe = isFromMe
        self.date = Date()
    }
}

/// 基于 CoreBluetooth 的双向文本对话通道。
/// - 主机端：CBPeripheralManager 广播服务，接收写入并向订阅者推送文本。
/// - 加入端：CBCentralManager 扫描、连接、订阅特征并写入文本。
/// 文本按 UTF-8 发送，单条截断到 400 字节以适配默认 MTU。
@MainActor
final class BluetoothConversationService: NSObject, ObservableObject {
    static let serviceUUID = CBUUID(string: "A1B2C3D4-0001-4A5B-8C9D-000000000001")
    static let characteristicUUID = CBUUID(string: "A1B2C3D4-0002-4A5B-8C9D-000000000001")

    @Published private(set) var isHosting = false
    @Published private(set) var isScanning = false
    @Published private(set) var discoveredPeers: [CBPeripheral] = []
    @Published private(set) var connectedPeerName: String?
    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var status: String = "未连接"

    private var centralManager: CBCentralManager!
    private var peripheralManager: CBPeripheralManager!
    private var hostCharacteristic: CBMutableCharacteristic?
    private var subscribedCentrals: [CBCentral] = []
    private var connectedPeripheral: CBPeripheral?
    private var writableCharacteristic: CBCharacteristic?

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: .main)
        peripheralManager = CBPeripheralManager(delegate: self, queue: .main)
    }

    // MARK: - Host

    func startHosting() {
        guard peripheralManager.state == .poweredOn else {
            status = "蓝牙不可用，请检查系统蓝牙与权限"
            return
        }
        guard !isHosting else { return }

        let characteristic = CBMutableCharacteristic(
            type: Self.characteristicUUID,
            properties: [.write, .notify],
            value: nil,
            permissions: [.writeable]
        )
        hostCharacteristic = characteristic
        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [characteristic]
        peripheralManager.removeAllServices()
        peripheralManager.add(service)
        peripheralManager.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
            CBAdvertisementDataLocalNameKey: "RTranslator-iOS"
        ])
        isHosting = true
        status = "正在广播，等待设备加入…"
    }

    func stopHosting() {
        peripheralManager.stopAdvertising()
        peripheralManager.removeAllServices()
        hostCharacteristic = nil
        subscribedCentrals.removeAll()
        isHosting = false
        if connectedPeerName == nil { status = "未连接" }
    }

    // MARK: - Guest

    func startScanning() {
        guard centralManager.state == .poweredOn else {
            status = "蓝牙不可用，请检查系统蓝牙与权限"
            return
        }
        discoveredPeers = []
        centralManager.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        isScanning = true
        status = "正在搜索附近设备…"
    }

    func stopScanning() {
        centralManager.stopScan()
        isScanning = false
    }

    func connect(to peer: CBPeripheral) {
        stopScanning()
        connectedPeripheral = peer
        centralManager.connect(peer, options: nil)
        status = "正在连接 \(peer.name ?? "设备")…"
    }

    func disconnect() {
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        connectedPeripheral = nil
        writableCharacteristic = nil
        connectedPeerName = nil
        status = "未连接"
    }

    // MARK: - Send

    func send(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let data = trimmed.data(using: .utf8) else { return }
        let payload = data.count > 400 ? data.prefix(400) : data

        messages.append(ChatMessage(text: trimmed, isFromMe: true))

        if let characteristic = writableCharacteristic, let peripheral = connectedPeripheral {
            peripheral.writeValue(Data(payload), for: characteristic, type: .withResponse)
        } else if let characteristic = hostCharacteristic {
            peripheralManager.updateValue(
                Data(payload),
                for: characteristic,
                onSubscribedCentrals: subscribedCentrals.isEmpty ? nil : subscribedCentrals
            )
        }
    }

    private func receive(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }
        messages.append(ChatMessage(text: text, isFromMe: false))
    }
}

// MARK: - CBCentralManagerDelegate

extension BluetoothConversationService: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state != .poweredOn {
                self.status = "蓝牙未开启或权限不足"
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        Task { @MainActor in
            if !self.discoveredPeers.contains(where: { $0.identifier == peripheral.identifier }) {
                self.discoveredPeers.append(peripheral)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.connectedPeerName = peripheral.name ?? "未命名设备"
            self.status = "已连接 \(self.connectedPeerName ?? "")"
            peripheral.delegate = self
            peripheral.discoverServices([Self.serviceUUID])
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            self.connectedPeerName = nil
            self.writableCharacteristic = nil
            self.status = error == nil ? "连接已断开" : "连接断开：\(error!.localizedDescription)"
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            self.status = "连接失败：\(error?.localizedDescription ?? "未知错误")"
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BluetoothConversationService: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil else { return }
        guard let services = peripheral.services else { return }
        for service in services where service.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics([Self.characteristicUUID], for: service)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard error == nil, let characteristics = service.characteristics else { return }
        for characteristic in characteristics where characteristic.uuid == Self.characteristicUUID {
            Task { @MainActor in
                self.writableCharacteristic = characteristic
            }
            if characteristic.properties.contains(.notify) {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, let data = characteristic.value else { return }
        Task { @MainActor in self.receive(data) }
    }
}

// MARK: - CBPeripheralManagerDelegate

extension BluetoothConversationService: CBPeripheralManagerDelegate {
    nonisolated func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        // 状态在 startHosting/startScanning 中按需检查。
    }

    nonisolated func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didAdd service: CBService,
        error: Error?
    ) {
        if error != nil {
            Task { @MainActor in self.status = "服务创建失败" }
        }
    }

    nonisolated func peripheralManagerDidStartAdvertising(
        _ peripheral: CBPeripheralManager,
        error: Error?
    ) {
        if error != nil {
            Task { @MainActor in self.status = "广播失败" }
        }
    }

    nonisolated func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        Task { @MainActor in
            if !self.subscribedCentrals.contains(where: { $0.identifier == central.identifier }) {
                self.subscribedCentrals.append(central)
            }
            self.connectedPeerName = "加入者"
            self.status = "已连接加入者"
        }
    }

    nonisolated func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        Task { @MainActor in
            self.subscribedCentrals.removeAll { $0.identifier == central.identifier }
            self.connectedPeerName = nil
            self.status = "对方已断开"
        }
    }

    nonisolated func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didReceiveWrite requests: [CBATTRequest]
    ) {
        for request in requests {
            if let data = request.value {
                Task { @MainActor in self.receive(data) }
            }
            peripheral.respond(to: request, withResult: .success)
        }
    }
}
