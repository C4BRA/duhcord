// Verifies update.json against trusted Ed25519 public keys from UpdateKit.swift (or DUHCORD_UPDATE_KEY fallback).
//
//     swift scripts/verify-update.swift <update.json> <update.json.sig> [UpdateKit.swift]
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 3 || CommandLine.arguments.count == 4 else {
    fail("usage: verify-update.swift <update.json> <update.json.sig> [UpdateKit.swift]")
}

func publicKeys(from updateKitPath: String) -> [Curve25519.Signing.PublicKey] {
    guard let source = try? String(contentsOfFile: updateKitPath, encoding: .utf8),
          let range = source.range(of: "trustedPublicKeys"),
          let equals = source.range(of: "=", range: range.upperBound..<source.endIndex),
          let open = source[equals.upperBound...].firstIndex(of: "["),
          let close = source[open...].firstIndex(of: "]") else {
        fail("can't parse trustedPublicKeys from \(updateKitPath)")
    }
    let slice = String(source[open...close])
    let regex = try! NSRegularExpression(pattern: #""([A-Za-z0-9+/=]+)""#)
    let ns = slice as NSString
    return regex.matches(in: slice, range: NSRange(location: 0, length: ns.length)).compactMap { match in
        let b64 = ns.substring(with: match.range(at: 1))
        guard let raw = Data(base64Encoded: b64) else { return nil }
        return try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
    }
}

let keys: [Curve25519.Signing.PublicKey]
if CommandLine.arguments.count == 4 {
    keys = publicKeys(from: CommandLine.arguments[3])
} else if let encoded = ProcessInfo.processInfo.environment["DUHCORD_UPDATE_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
          let raw = Data(base64Encoded: encoded),
          let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) {
    keys = [privateKey.publicKey]
} else {
    keys = publicKeys(from: "Sources/DuhcordUpdateKit/UpdateKit.swift")
}
guard !keys.isEmpty else { fail("no valid trusted public keys found") }

guard let manifest = FileManager.default.contents(atPath: CommandLine.arguments[1]) else {
    fail("can't read \(CommandLine.arguments[1])")
}
guard let signatureData = FileManager.default.contents(atPath: CommandLine.arguments[2]) else {
    fail("can't read \(CommandLine.arguments[2])")
}
let signatureText = String(decoding: signatureData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
guard let signature = Data(base64Encoded: signatureText),
      keys.contains(where: { $0.isValidSignature(signature, for: manifest) }) else {
    fail("update manifest signature is invalid")
}
