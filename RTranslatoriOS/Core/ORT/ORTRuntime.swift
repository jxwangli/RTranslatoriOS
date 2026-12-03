import Foundation

/// ONNX Runtime C API 的 Swift 轻量封装。
///
/// 只封装 RTranslator NLLB 推理所需的部分：Env / SessionOptions / Session /
/// Tensor 创建 / Run / 读取输出张量。C API 函数来自 onnxruntime.xcframework，
/// 由 CI 在构建前下载；头文件随工程附带，保证编译期可解析。
///
/// 注意：ORT 头文件里的 OrtEnv/OrtStatus/OrtValue 等是「不完整结构体」
/// （forward declaration），Swift 会把它导入为 OpaquePointer，而不是具名类型，
/// 因此所有对象指针统一用 OpaquePointer? 表示。

enum ORTError: LocalizedError {
    case apiUnavailable
    case runtime(String)
    case invalidTensorShape
    case unexpectedTensorType

    var errorDescription: String? {
        switch self {
        case .apiUnavailable:
            return "无法加载 ONNX Runtime C API（ORT_API_VERSION 不匹配或库未链接）。"
        case .runtime(let message):
            return "ONNX Runtime 错误：\(message)"
        case .invalidTensorShape:
            return "张量形状不合法。"
        case .unexpectedTensorType:
            return "张量类型与预期不符。"
        }
    }
}

/// 由 ORTValue 持有的调用方内存。ORT 的 CreateTensorWithDataAsOrtValue
/// 不接管 p_data 的所有权，所以必须在 ORTValue 生命周期内保活。
fileprivate enum ORTBacking {
    case float(UnsafeMutablePointer<Float>, Int)
    case int64(UnsafeMutablePointer<Int64>, Int)
    case bool(UnsafeMutablePointer<UInt8>, Int)
}

/// 全局唯一的 ORT 环境与 API 表。
final class ORTEnvironment {
    let api: UnsafePointer<OrtApi>
    private let envHandle: OpaquePointer
    let memoryInfo: OpaquePointer

    init() throws {
        guard let base = OrtGetApiBase(),
              let apiPointer = base.pointee.GetApi(UInt32(ORT_API_VERSION)) else {
            throw ORTError.apiUnavailable
        }
        api = apiPointer

        var env: OpaquePointer?
        try Self.check(api.pointee.CreateEnv(ORT_LOGGING_LEVEL_WARNING, "RTranslatoriOS", &env), api: api)
        guard let resolvedEnv = env else { throw ORTError.apiUnavailable }
        envHandle = resolvedEnv

        var info: OpaquePointer?
        try Self.check(
            api.pointee.CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &info),
            api: api
        )
        guard let resolvedInfo = info else { throw ORTError.apiUnavailable }
        memoryInfo = resolvedInfo
    }

    deinit {
        api.pointee.ReleaseMemoryInfo(memoryInfo)
        api.pointee.ReleaseEnv(envHandle)
    }

    func makeSession(modelPath: String, threads: Int = 1) throws -> ORTSession {
        var options: OpaquePointer?
        try Self.check(api.pointee.CreateSessionOptions(&options), api: api)
        guard let options else { throw ORTError.apiUnavailable }
        defer { api.pointee.ReleaseSessionOptions(options) }

        api.pointee.SetSessionGraphOptimizationLevel(options, ORT_DISABLE_ALL)
        api.pointee.SetIntraOpNumThreads(options, Int32(threads))

        var session: OpaquePointer?
        try Self.check(modelPath.withCString { path in
            api.pointee.CreateSession(envHandle, path, options, &session)
        }, api: api)
        guard let session else { throw ORTError.apiUnavailable }
        return ORTSession(environment: self, handle: session)
    }

    func createInt64Tensor(_ values: [Int64], shape: [Int64]) throws -> ORTValue {
        let capacity = max(values.count, 1)
        let buffer = UnsafeMutablePointer<Int64>.allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
        for (index, value) in values.enumerated() { buffer[index] = value }
        return try createTensor(
            data: UnsafeMutableRawPointer(buffer),
            byteCount: values.count * MemoryLayout<Int64>.size,
            shape: shape,
            type: ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64,
            backing: .int64(buffer, capacity)
        )
    }

    func createFloatTensor(_ values: [Float], shape: [Int64]) throws -> ORTValue {
        let capacity = max(values.count, 1)
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
        for (index, value) in values.enumerated() { buffer[index] = value }
        return try createTensor(
            data: UnsafeMutableRawPointer(buffer),
            byteCount: values.count * MemoryLayout<Float>.size,
            shape: shape,
            type: ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            backing: .float(buffer, capacity)
        )
    }

    /// 创建 BOOL 张量（对应 Java 侧 OnnxJavaType.BOOL，单字节 0/1）。
    func createBoolTensor(_ value: Bool) throws -> ORTValue {
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        buffer.initialize(repeating: value ? 1 : 0, count: 1)
        return try createTensor(
            data: UnsafeMutableRawPointer(buffer),
            byteCount: MemoryLayout<UInt8>.size,
            shape: [1],
            type: ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL,
            backing: .bool(buffer, 1)
        )
    }

    /// 创建一个指定形状的零张量（用于 KV cache 占位与 pre_logits）。
    func createZeroFloatTensor(shape: [Int64]) throws -> ORTValue {
        let count = shape.reduce(1) { $0 * Int($1) }
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: max(count, 1))
        buffer.initialize(repeating: 0, count: max(count, 1))
        return try createTensor(
            data: UnsafeMutableRawPointer(buffer),
            byteCount: count * MemoryLayout<Float>.size,
            shape: shape,
            type: ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            backing: .float(buffer, max(count, 1))
        )
    }

    func createZeroInt64Tensor(shape: [Int64]) throws -> ORTValue {
        let count = shape.reduce(1) { $0 * Int($1) }
        let buffer = UnsafeMutablePointer<Int64>.allocate(capacity: max(count, 1))
        buffer.initialize(repeating: 0, count: max(count, 1))
        return try createTensor(
            data: UnsafeMutableRawPointer(buffer),
            byteCount: count * MemoryLayout<Int64>.size,
            shape: shape,
            type: ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64,
            backing: .int64(buffer, max(count, 1))
        )
    }

    private func createTensor(
        data: UnsafeMutableRawPointer,
        byteCount: Int,
        shape: [Int64],
        type: ONNXTensorElementDataType,
        backing: ORTBacking?
    ) throws -> ORTValue {
        var value: OpaquePointer?
        let status: OpaquePointer? = shape.withUnsafeBufferPointer { shapeBuffer in
            api.pointee.CreateTensorWithDataAsOrtValue(
                memoryInfo,
                data,
                byteCount,
                shapeBuffer.baseAddress,
                shape.count,
                type,
                &value
            )
        }
        try Self.check(status, api: api)
        guard let value else { throw ORTError.apiUnavailable }
        return ORTValue(environment: self, handle: value, backing: backing, ownsHandle: true)
    }

    /// OrtStatus* 在 Swift 中导入为 OpaquePointer?；nil 表示成功。
    static func check(_ status: OpaquePointer?, api: UnsafePointer<OrtApi>) throws {
        guard let status else { return }
        if let message = api.pointee.GetErrorMessage(status) {
            let text = String(cString: message)
            api.pointee.ReleaseStatus(status)
            throw ORTError.runtime(text)
        }
        api.pointee.ReleaseStatus(status)
        throw ORTError.runtime("未知错误")
    }
}

/// 包装一个 OrtValue（输入张量或 Run 输出张量）。
final class ORTValue {
    let environment: ORTEnvironment
    let handle: OpaquePointer
    private let backing: ORTBacking?
    private let ownsHandle: Bool

    fileprivate init(environment: ORTEnvironment, handle: OpaquePointer, backing: ORTBacking?, ownsHandle: Bool) {
        self.environment = environment
        self.handle = handle
        self.backing = backing
        self.ownsHandle = ownsHandle
    }

    deinit {
        if ownsHandle {
            environment.api.pointee.ReleaseValue(handle)
        }
        switch backing {
        case .float(let pointer, let count):
            pointer.deinitialize(count: count)
            pointer.deallocate()
        case .int64(let pointer, let count):
            pointer.deinitialize(count: count)
            pointer.deallocate()
        case .bool(let pointer, let count):
            pointer.deinitialize(count: count)
            pointer.deallocate()
        case nil:
            break
        }
    }

    func shape() throws -> [Int64] {
        var info: OpaquePointer?
        try ORTEnvironment.check(
            environment.api.pointee.GetTensorTypeAndShape(handle, &info),
            api: environment.api
        )
        guard let info else { throw ORTError.apiUnavailable }
        defer { environment.api.pointee.ReleaseTensorTypeAndShapeInfo(info) }

        var count = 0
        try ORTEnvironment.check(
            environment.api.pointee.GetDimensionsCount(info, &count),
            api: environment.api
        )
        guard count > 0 else { return [] }
        var dimensions = [Int64](repeating: 0, count: count)
        try dimensions.withUnsafeMutableBufferPointer { buffer in
            try ORTEnvironment.check(
                environment.api.pointee.GetDimensions(info, buffer.baseAddress, count),
                api: environment.api
            )
        }
        return dimensions
    }

    func floatValues() throws -> [Float] {
        guard elementType() == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT else {
            throw ORTError.unexpectedTensorType
        }
        var raw: UnsafeMutableRawPointer?
        try ORTEnvironment.check(
            environment.api.pointee.GetTensorMutableData(handle, &raw),
            api: environment.api
        )
        guard let raw else { throw ORTError.apiUnavailable }
        let count = try shape().reduce(1) { $0 * Int($1) }
        return Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Float.self), count: count))
    }

    func int64Values() throws -> [Int64] {
        guard elementType() == ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64 else {
            throw ORTError.unexpectedTensorType
        }
        var raw: UnsafeMutableRawPointer?
        try ORTEnvironment.check(
            environment.api.pointee.GetTensorMutableData(handle, &raw),
            api: environment.api
        )
        guard let raw else { throw ORTError.apiUnavailable }
        let count = try shape().reduce(1) { $0 * Int($1) }
        return Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Int64.self), count: count))
    }

    private func elementType() -> ONNXTensorElementDataType {
        var info: OpaquePointer?
        guard environment.api.pointee.GetTensorTypeAndShape(handle, &info) == nil,
              let info else { return ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED }
        defer { environment.api.pointee.ReleaseTensorTypeAndShapeInfo(info) }
        var type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED
        environment.api.pointee.GetTensorElementType(info, &type)
        return type
    }
}

/// 包装一个 OrtSession，提供按名字喂入 / 取出的 Run 接口。
final class ORTSession {
    let environment: ORTEnvironment
    private let handle: OpaquePointer

    init(environment: ORTEnvironment, handle: OpaquePointer) {
        self.environment = environment
        self.handle = handle
    }

    deinit {
        environment.api.pointee.ReleaseSession(handle)
    }

    func run(inputs: [(name: String, value: ORTValue)], outputNames: [String]) throws -> [String: ORTValue] {
        // 名字必须真正驻留在堆上：把 `[CChar]` 临时转成 UnsafePointer 存进数组，
        // 原数组在 Release 下可能已被提前释放，指针就成了悬垂指针，ORT 读到空串，
        // 报 "input name cannot be empty"。
        let inputCStrings: [UnsafeMutablePointer<CChar>] = inputs.map { strdup($0.name) }
        let outputCStrings: [UnsafeMutablePointer<CChar>] = outputNames.map { strdup($0) }
        defer {
            inputCStrings.forEach { free($0) }
            outputCStrings.forEach { free($0) }
        }
        let inputNamePointers: [UnsafePointer<CChar>?] = inputCStrings.map { UnsafePointer($0) }
        let outputNamePointers: [UnsafePointer<CChar>?] = outputCStrings.map { UnsafePointer($0) }
        var inputValuePointers: [OpaquePointer?] = inputs.map { $0.value.handle }
        var outputValues = [OpaquePointer?](repeating: nil, count: outputNames.count)

        let status: OpaquePointer? = inputNamePointers.withUnsafeBufferPointer { nameBuffer in
            inputValuePointers.withUnsafeBufferPointer { valueBuffer in
                outputNamePointers.withUnsafeBufferPointer { outputNameBuffer in
                    outputValues.withUnsafeMutableBufferPointer { outputBuffer in
                        environment.api.pointee.Run(
                            handle,
                            nil,
                            nameBuffer.baseAddress,
                            valueBuffer.baseAddress,
                            inputs.count,
                            outputNameBuffer.baseAddress,
                            outputNames.count,
                            outputBuffer.baseAddress
                        )
                    }
                }
            }
        }
        try ORTEnvironment.check(status, api: environment.api)

        var result: [String: ORTValue] = [:]
        for (index, name) in outputNames.enumerated() {
            guard let valueHandle = outputValues[index] else { continue }
            result[name] = ORTValue(
                environment: environment,
                handle: valueHandle,
                backing: nil,
                ownsHandle: true
            )
        }
        return result
    }
}
