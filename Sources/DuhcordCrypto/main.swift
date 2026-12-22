import DuhcordCryptoKit
import DuhcordUpdateKit
import Foundation
import OSLog

private let cryptoMainLog = Logger(subsystem: CryptoKitInfo.serviceName, category: "xpc")

final class CryptoServiceDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard Self.callerIsDuhcord(connection) else {
            cryptoMainLog.error("rejected crypto XPC connection from pid \(connection.processIdentifier, privacy: .public): not Duhcord")
            return false
        }
        let service = CryptoService()
        connection.exportedInterface = NSXPCInterface(with: DuhcordCryptoServiceProtocol.self)
        connection.exportedObject = service
        connection.invalidationHandler = {
            service.invalidate()
        }
        connection.resume()
        return true
    }

    private static func callerIsDuhcord(_ connection: NSXPCConnection) -> Bool {
        if let requirement = CodeSignature.ownCertificateRequirement {
            return CodeSignature.caller(connection, satisfies: requirement)
        }
        return CodeSignature.callerPath(connection) == CodeSignature.containingAppPath
    }
}

let delegate = CryptoServiceDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
