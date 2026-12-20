import Foundation
import CuaDriverABI
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// The upstream MIT runtime is loaded in-process, from the signed app bundle.
// No daemon, new login item, model API, installer or permission prompt here.
@MainActor final class CuaDriverRuntime {
    typealias FreeBuffer = @convention(c) (UnsafeMutablePointer<CuaDriverBuffer>?) -> Void
    typealias Create = @convention(c) (UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<CuaDriverBuffer>?) -> Int32
    typealias Destroy = @convention(c) (UnsafeMutablePointer<OpaquePointer?>?) -> Void
    typealias Compatible = @convention(c) (UInt16, UInt16) -> Bool
    typealias SessionCreate = @convention(c) (OpaquePointer?, UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<CuaDriverBuffer>?) -> Int32
    typealias Invoke = @convention(c) (OpaquePointer?, UnsafePointer<UInt8>?, Int, UnsafePointer<UInt8>?, Int, CuaDriverCompletionV1?, UnsafeMutableRawPointer?, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<CuaDriverBuffer>?) -> Int32
    typealias Cancel = @convention(c) (OpaquePointer?) -> Void
    typealias Release = @convention(c) (UnsafeMutablePointer<OpaquePointer?>?) -> Void

    private static var residentLibraries: [String: UnsafeMutableRawPointer] = [:]
    private var freeBuffer: FreeBuffer!, destroy: Destroy!, destroySession: Destroy!
    private var invoke: Invoke!, cancel: Cancel!, release: Release!
    private var runtime: OpaquePointer?, session: OpaquePointer?, operation: OpaquePointer?
    private var closing = false
    let publicSession: String
    // Trusted-host test diagnostics only; never a model/tool argument.
    var diagnostic: (([String: Any]) -> Void)?

    private final class Completion {
        let continuation: CheckedContinuation<[String: Any], Error>
        let free: FreeBuffer
        init(_ continuation: CheckedContinuation<[String: Any], Error>, _ free: @escaping FreeBuffer) {
            self.continuation = continuation; self.free = free
        }
        static let callback: CuaDriverCompletionV1 = { context, status, result, error in
            guard let context else { return }
            let box = Unmanaged<Completion>.fromOpaque(context).takeRetainedValue()
            var result = result, error = error
            defer { box.free(&result); box.free(&error) }
            do {
                guard status == 0 else {
                    let message = error.data.map { String(decoding: UnsafeBufferPointer(start: $0, count: error.len), as: UTF8.self) } ?? "Cua operation failed"
                    throw AutomationError.invalid(message)
                }
                guard result.len <= 8 * 1024 * 1024, let bytes = result.data,
                      let object = try JSONSerialization.jsonObject(with: Data(bytes: bytes, count: result.len)) as? [String: Any] else {
                    throw AutomationError.invalid("Некорректный ответ Cua")
                }
                box.continuation.resume(returning: object)
            } catch { box.continuation.resume(throwing: error) }
        }
    }

    init(path: String, sessionLabel: String) throws {
        guard FileManager.default.fileExists(atPath: path) else {
            throw AutomationError.invalid("В этой сборке нет готового Cua Driver")
        }
        guard let library = Self.residentLibraries[path] ?? dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let detail = dlerror().map { String(cString: $0) } ?? "dlopen failed"
            throw AutomationError.invalid("Cua Driver не загружен: " + String(detail.prefix(1200)))
        }
        Self.residentLibraries[path] = library
        self.publicSession = sessionLabel
        func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
            guard let address = dlsym(library, name) else { throw AutomationError.invalid("Несовместимый Cua ABI: " + name) }
            return unsafeBitCast(address, to: type)
        }
        do {
            let compatible = try symbol("cua_driver_abi_is_compatible_v1", Compatible.self)
            guard compatible(1, 1) else { throw AutomationError.invalid("Нужен Cua ABI 1.1") }
            freeBuffer = try symbol("cua_driver_buffer_free_v1", FreeBuffer.self)
            destroy = try symbol("cua_driver_destroy_v1", Destroy.self)
            destroySession = try symbol("cua_driver_session_destroy_v1", Destroy.self)
            invoke = try symbol("cua_driver_session_invoke_v1", Invoke.self)
            cancel = try symbol("cua_driver_operation_cancel_v1", Cancel.self)
            release = try symbol("cua_driver_operation_release_v1", Release.self)
            let create = try symbol("cua_driver_create_v1", Create.self)
            let createSession = try symbol("cua_driver_session_create_v1", SessionCreate.self)
            var error = CuaDriverBuffer()
            defer { freeBuffer(&error) }
            // Explicit ceiling, never unrestricted. No inherited bypass flags.
            let options: [String: Any] = ["authorization": ["allowed_modes": ["standard"],
                "compatibility_mode": "standard", "unrestricted_acknowledged": false,
                "max_session_ttl_seconds": 1800, "max_idle_ttl_seconds": 600]]
            let data = try JSONSerialization.data(withJSONObject: options)
            let rc = data.withUnsafeBytes { create($0.bindMemory(to: UInt8.self).baseAddress, data.count, &runtime, &error) }
            guard rc == 0, runtime != nil else { throw AutomationError.invalid("Не удалось создать Cua runtime (\(rc))") }
            let binding: [String: Any] = ["public_session": sessionLabel, "mode": "standard", "ttl_seconds": 1800, "idle_ttl_seconds": 600]
            let bytes = try JSONSerialization.data(withJSONObject: binding)
            let bound = bytes.withUnsafeBytes { createSession(runtime, $0.bindMemory(to: UInt8.self).baseAddress, bytes.count, &session, &error) }
            guard bound == 0, session != nil else { throw AutomationError.invalid("Не удалось привязать Cua session (\(bound))") }
        } catch {
            destroySession?(&session); destroy?(&runtime)
            throw error
        }
    }

    func close() {
        closing = true
        if let operation { cancel(operation) }
        // Destroying the bound session revokes its grants. Outstanding calls own
        // their runtime Arc and settle once; do not unload code before callback.
        destroySession(&session)
    }

    deinit {
        // The caller holds self across invoke. Never dlclose while a callback can run.
        destroySession?(&session); destroy?(&runtime)
        // Upstream owns process-lifetime executor threads. Keep dylib resident;
        // destroying handles is safe, unloading code below those threads is not.
    }

    func call(_ name: String, arguments: [String: Any]) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard name == "get_window_state" else {
            throw AutomationError.invalid("Cua пока разрешён только для наблюдений; ввод требует живой приёмки")
        }
        let allowed: Set<String> = ["pid", "window_id", "include_screenshot", "include_accessibility_tree",
            "tree_format", "max_elements", "max_depth", "timeout_ms", "since"]
        guard Set(arguments.keys).isSubset(of: allowed),
              arguments["pid"] is NSNumber, arguments["window_id"] is NSNumber,
              (arguments["pid"] as? NSNumber)?.int64Value ?? 0 > 0,
              (arguments["window_id"] as? NSNumber)?.int64Value ?? 0 > 0,
              arguments["include_screenshot"] as? Bool != true else {
            throw AutomationError.invalid("Cua разрешено только текстовое чтение указанного окна")
        }
        guard !closing, session != nil, operation == nil else { throw AutomationError.invalid("Cua session закрыта или занята") }
        var args = arguments; args["session"] = publicSession
        args["include_screenshot"] = false; args["include_accessibility_tree"] = true
        let data = try JSONSerialization.data(withJSONObject: args), tool = Array(name.utf8)
        defer { release(&operation) }
        let envelope: [String: Any] = try await withCheckedThrowingContinuation { continuation in
            let box = Unmanaged.passRetained(Completion(continuation, freeBuffer))
            var error = CuaDriverBuffer()
            let rc = tool.withUnsafeBufferPointer { toolBytes in
                data.withUnsafeBytes { bytes in
                    invoke(session, toolBytes.baseAddress, tool.count, bytes.bindMemory(to: UInt8.self).baseAddress,
                           data.count, Completion.callback, box.toOpaque(), &operation, &error)
                }
            }
            defer { freeBuffer(&error) }
            if rc != 0 {
                box.release()
                continuation.resume(throwing: AutomationError.invalid("Cua отказал до запуска (\(rc))"))
            }
        }
        diagnostic?(envelope)
        guard !closing else { throw AutomationError.invalid("Cua session остановлена") }
        guard envelope["isError"] as? Bool != true, envelope["is_error"] as? Bool != true else {
            throw AutomationError.invalid("Cua отказал; автоматического переключения или повтора не было")
        }
        if let value = envelope["structuredContent"] as? [String: Any] { return value }
        for item in envelope["content"] as? [[String: Any]] ?? [] {
            if item["type"] as? String == "text", let text = item["text"] as? String,
               let bytes = text.data(using: .utf8),
               let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] { return value }
        }
        throw AutomationError.invalid("Cua не вернул структурированное наблюдение")
    }
}
