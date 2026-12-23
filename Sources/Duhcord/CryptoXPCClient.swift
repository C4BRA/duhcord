import DuhcordCryptoKit
import Foundation
import Security

enum CryptoClientError: Error, LocalizedError {
    case unavailable
    case locked(String)
    case remoteError(String)
    case decodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "DuhcordCrypto helper is unavailable"
        case .locked(let reason): return "Encrypted vault locked: \(reason)"
        case .remoteError(let reason): return reason
        case .decodingFailed(let reason): return "Invalid crypto response: \(reason)"
        }
    }
}

/// Thread-safe client communicating with the zero-network sandboxed `com.duhcord.app.Crypto` XPC helper.
/// The main UI process never holds MLS group state, Ed25519 private keys, or PQ decapsulation keys.
final class CryptoXPCClient: @unchecked Sendable {
    static let shared = CryptoXPCClient()

    private let lock = NSLock()
    private var storedConnection: NSXPCConnection?

    private init() {}

    var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil
    }

    func openVault(userID: UInt64, masterKey: Data, features: UInt16 = CryptoKitInfo.macFeatures) async throws {
        guard let conn = connection() else { throw CryptoClientError.unavailable }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let gate = CryptoReplyGate()
            let proxy = conn.remoteObjectProxyWithErrorHandler { [weak self, weak conn] err in
                if let conn { self?.discard(conn, invalidate: true) }
                gate.run { cont.resume(throwing: CryptoClientError.locked(err.localizedDescription)) }
            } as? DuhcordCryptoServiceProtocol
            guard let proxy else {
                gate.run { cont.resume(throwing: CryptoClientError.unavailable) }
                return
            }
            proxy.openVault(userID: userID, masterKey: masterKey, features: features) { ok, errMsg in
                gate.run {
                    if ok {
                        cont.resume()
                    } else {
                        cont.resume(throwing: CryptoClientError.locked(errMsg ?? "failed to open vault"))
                    }
                }
            }
        }
    }

    func lockVault() async {
        guard let conn = connection() else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let gate = CryptoReplyGate()
            let proxy = conn.remoteObjectProxyWithErrorHandler { [weak self, weak conn] _ in
                if let conn { self?.discard(conn, invalidate: true) }
                gate.run { cont.resume() }
            } as? DuhcordCryptoServiceProtocol
            guard let proxy else {
                gate.run { cont.resume() }
                return
            }
            proxy.lockVault {
                gate.run { cont.resume() }
            }
        }
    }

    func callEngine<T: Decodable>(_ payload: [String: Any], as type: T.Type) async throws -> T {
        let reqData = try JSONSerialization.data(withJSONObject: payload)
        return try await callEngineData(reqData, as: type)
    }

    func callEngineData<T: Decodable>(_ reqData: Data, as type: T.Type) async throws -> T {
        let respData = try await rawCallEngine(reqData)
        return try decodeEnvelope(respData, as: type)
    }

    func callEngineRaw(_ payload: [String: Any]) async throws -> [String: Any] {
        let reqData = try JSONSerialization.data(withJSONObject: payload)
        let respData = try await rawCallEngine(reqData)
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw CryptoClientError.decodingFailed("non-object JSON")
        }
        if (obj["ok"] as? Bool) != true {
            throw CryptoClientError.remoteError((obj["error"] as? String) ?? "unknown crypto error")
        }
        return (obj["result"] as? [String: Any]) ?? [:]
    }

    func callEngineRawData(_ reqData: Data) async throws -> Data {
        try await rawCallEngine(reqData)
    }

    func callReel<T: Decodable>(_ payload: [String: Any], as type: T.Type) async throws -> T {
        let reqData = try JSONSerialization.data(withJSONObject: payload)
        return try await callReelData(reqData, as: type)
    }

    func callReelData<T: Decodable>(_ reqData: Data, as type: T.Type) async throws -> T {
        let respData = try await rawCallReel(reqData)
        return try decodeEnvelope(respData, as: type)
    }

    /// Generate a fresh cryptographically random 32-byte master key (stored inside Keychain).
    static func generateMasterKey() -> Data? {
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes { buf -> OSStatus in
            guard let base = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, 32, base)
        }
        return status == errSecSuccess ? bytes : nil
    }

    // MARK: - XPC Plumbing

    private func rawCallEngine(_ reqData: Data) async throws -> Data {
        guard let conn = connection() else { throw CryptoClientError.unavailable }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            let gate = CryptoReplyGate()
            let proxy = conn.remoteObjectProxyWithErrorHandler { [weak self, weak conn] err in
                if let conn { self?.discard(conn, invalidate: true) }
                gate.run { cont.resume(throwing: CryptoClientError.remoteError(err.localizedDescription)) }
            } as? DuhcordCryptoServiceProtocol
            guard let proxy else {
                gate.run { cont.resume(throwing: CryptoClientError.unavailable) }
                return
            }
            proxy.callEngine(reqData) { data, errMsg in
                gate.run {
                    if let data {
                        cont.resume(returning: data)
                    } else {
                        cont.resume(throwing: CryptoClientError.remoteError(errMsg ?? "empty crypto reply"))
                    }
                }
            }
        }
    }

    private func rawCallReel(_ reqData: Data) async throws -> Data {
        guard let conn = connection() else { throw CryptoClientError.unavailable }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            let gate = CryptoReplyGate()
            let proxy = conn.remoteObjectProxyWithErrorHandler { [weak self, weak conn] err in
                if let conn { self?.discard(conn, invalidate: true) }
                gate.run { cont.resume(throwing: CryptoClientError.remoteError(err.localizedDescription)) }
            } as? DuhcordCryptoServiceProtocol
            guard let proxy else {
                gate.run { cont.resume(throwing: CryptoClientError.unavailable) }
                return
            }
            proxy.callReel(reqData) { data, errMsg in
                gate.run {
                    if let data {
                        cont.resume(returning: data)
                    } else {
                        cont.resume(throwing: CryptoClientError.remoteError(errMsg ?? "empty reel reply"))
                    }
                }
            }
        }
    }

    private func decodeEnvelope<T: Decodable>(_ data: Data, as type: T.Type) throws -> T {
        let env: CryptoRPCEnvelope<T>
        do {
            env = try JSONDecoder().decode(CryptoRPCEnvelope<T>.self, from: data)
        } catch {
            throw CryptoClientError.decodingFailed(error.localizedDescription)
        }
        guard env.ok else {
            throw CryptoClientError.remoteError(env.error ?? "unknown crypto error")
        }
        guard let result = env.result else {
            throw CryptoClientError.decodingFailed("missing result payload")
        }
        return result
    }

    private func connection() -> NSXPCConnection? {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let storedConnection { return storedConnection }
        let conn = NSXPCConnection(serviceName: CryptoKitInfo.serviceName)
        conn.remoteObjectInterface = NSXPCInterface(with: DuhcordCryptoServiceProtocol.self)
        conn.invalidationHandler = { [weak self, weak conn] in
            if let conn { self?.discard(conn, invalidate: false) }
        }
        conn.interruptionHandler = { [weak self, weak conn] in
            if let conn { self?.discard(conn, invalidate: true) }
        }
        storedConnection = conn
        conn.resume()
        return conn
    }

    private func discard(_ conn: NSXPCConnection, invalidate: Bool) {
        lock.lock()
        if storedConnection === conn { storedConnection = nil }
        lock.unlock()
        if invalidate { conn.invalidate() }
    }
}

private final class CryptoReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ action: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { action() }
    }
}
