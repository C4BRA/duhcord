import CDuhcordCrypto
import DuhcordCryptoKit
import Foundation
import OSLog

private let cryptoServiceLog = Logger(subsystem: CryptoKitInfo.serviceName, category: "vault")

/// Runs inside the network-free sandboxed `DuhcordCrypto.xpc` process.
/// Owns the Rust `DuhcordCryptoHandle` and encrypted vault file (`vault-v4-<userID>.enc`).
final class CryptoService: NSObject, DuhcordCryptoServiceProtocol, @unchecked Sendable {
    private let stateQueue = DispatchQueue(label: "com.duhcord.crypto.state")
    private let reelQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()

    private var handle: OpaquePointer?
    private var activeUserID: UInt64?

    deinit {
        closeActiveHandleLocked()
    }

    func invalidate() {
        stateQueue.sync {
            closeActiveHandleLocked()
        }
    }

    func openVault(
        userID: UInt64,
        masterKey: Data,
        features: UInt16,
        reply: @escaping @Sendable (Bool, String?) -> Void
    ) {
        stateQueue.async { [weak self] in
            guard let self else {
                reply(false, "crypto service deallocated")
                return
            }
            guard userID != 0, masterKey.count == 32 else {
                reply(false, "invalid userID or master key length")
                return
            }
            if self.activeUserID == userID, self.handle != nil {
                reply(true, nil)
                return
            }
            self.closeActiveHandleLocked()

            guard let vaultPath = Self.vaultFilePath(for: userID) else {
                reply(false, "cannot resolve Application Support vault directory")
                return
            }

            var errPtr: UnsafeMutablePointer<CChar>?
            let opened: OpaquePointer? = vaultPath.withCString { pathCStr in
                masterKey.withUnsafeBytes { keyBuf in
                    guard let base = keyBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
                    return duhcord_crypto_open(
                        pathCStr,
                        base,
                        userID,
                        CryptoKitInfo.clientKindDuhcord,
                        CryptoKitInfo.hostOSMacOS,
                        features,
                        &errPtr
                    )
                }
            }

            if let opened {
                self.handle = opened
                self.activeUserID = userID
                cryptoServiceLog.info("opened encrypted v4 vault for user \(userID, privacy: .private)")
                reply(true, nil)
            } else {
                let errMsg: String
                if let errPtr {
                    errMsg = String(cString: errPtr)
                    duhcord_crypto_free_string(errPtr)
                } else {
                    errMsg = "failed to open encrypted vault"
                }
                cryptoServiceLog.error("failed to open v4 vault: \(errMsg, privacy: .public)")
                reply(false, errMsg)
            }
        }
    }

    func lockVault(reply: @escaping @Sendable () -> Void) {
        stateQueue.async { [weak self] in
            self?.closeActiveHandleLocked()
            reply()
        }
    }

    func callEngine(
        _ requestJSON: Data,
        reply: @escaping @Sendable (Data?, String?) -> Void
    ) {
        stateQueue.async { [weak self] in
            guard let self, let handle = self.handle else {
                reply(nil, "crypto vault is locked")
                return
            }
            guard let reqStr = String(data: requestJSON, encoding: .utf8) else {
                reply(nil, "non-UTF8 request JSON")
                return
            }
            let rawResp: UnsafeMutablePointer<CChar>? = reqStr.withCString { cStr in
                duhcord_crypto_call(handle, cStr)
            }
            guard let rawResp else {
                reply(nil, "null response from duhcord_crypto_call")
                return
            }
            defer { duhcord_crypto_free_string(rawResp) }
            reply(Data(String(cString: rawResp).utf8), nil)
        }
    }

    func callReel(
        _ requestJSON: Data,
        reply: @escaping @Sendable (Data?, String?) -> Void
    ) {
        reelQueue.addOperation {
            guard let reqStr = String(data: requestJSON, encoding: .utf8) else {
                reply(nil, "non-UTF8 reel request JSON")
                return
            }
            let rawResp: UnsafeMutablePointer<CChar>? = reqStr.withCString { cStr in
                duhcord_crypto_reel_call(cStr)
            }
            guard let rawResp else {
                reply(nil, "null response from duhcord_crypto_reel_call")
                return
            }
            defer { duhcord_crypto_free_string(rawResp) }
            reply(Data(String(cString: rawResp).utf8), nil)
        }
    }

    private func closeActiveHandleLocked() {
        if let handle {
            duhcord_crypto_close(handle)
            self.handle = nil
        }
        activeUserID = nil
    }

    private static func vaultFilePath(for userID: UInt64) -> String? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent("Duhcord", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            cryptoServiceLog.error("failed to create vault directory: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return dir.appendingPathComponent("vault-v4-\(userID).enc").path
    }
}
