// Run with:
//   swiftc -o /tmp/vault_tests flutter/apple/CredentialVault.swift \
//     flutter/apple/CredentialVaultTests.swift && /tmp/vault_tests
//
// Uses software keys in place of the Secure Enclave, so it never prompts.

import CryptoKit
import Foundation
import LocalAuthentication

private final class FakeKeys: VaultKeys {
    var answer: VaultError?
    var dead: VaultError?
    var prompts = 0

    func create() throws -> VaultKey {
        VaultKey(handle: P256.KeyAgreement.PrivateKey().rawRepresentation, protection: .biometry, biometryState: nil)
    }
    func publicKey(_ key: VaultKey) throws -> P256.KeyAgreement.PublicKey {
        try P256.KeyAgreement.PrivateKey(rawRepresentation: key.handle).publicKey
    }
    func agree(_ key: VaultKey, with peer: P256.KeyAgreement.PublicKey, reason: String) throws -> SharedSecret {
        prompts += 1
        if let answer { throw answer }
        return try P256.KeyAgreement.PrivateKey(rawRepresentation: key.handle).sharedSecretFromKeyAgreement(with: peer)
    }
    func problem(_ key: VaultKey?) -> VaultError? { dead }
}

private var failures = 0

private func check(_ ok: Bool, _ what: String, line: UInt = #line) {
    if !ok {
        failures += 1
        print("FAIL line \(line): \(what)")
    }
}

private func expect(_ code: VaultError, _ what: String, line: UInt = #line, _ body: () throws -> Void) {
    do {
        try body()
        check(false, "\(what): no error", line: line)
    } catch {
        check(error as? VaultError == code, "\(what): \(error)", line: line)
    }
}

@main
private enum Tests {
    static func main() throws {
        for test in [roundTrip, everyUnlockPrompts, errors, tampering, unreadableFile] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let keys = FakeKeys()
            try test(CredentialVault(directory: dir, keys: keys), keys, dir.appendingPathComponent("vault.json"))
        }
        print(failures == 0 ? "All vault tests passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    static let mac = VaultEntry(id: "a", name: "Mac", username: "me", peers: ["123"], allPeers: false, enter: false)

    static func roundTrip(_ vault: CredentialVault, _ keys: FakeKeys, _ url: URL) throws {
        check(try vault.list().isEmpty, "starts empty")
        let password = " fake \"'`$é密 "
        try vault.save(mac, password: password, reason: "")
        check(keys.prompts == 0, "adding does not prompt")
        check(try vault.list() == [mac], "lists what was saved")
        let opened = try vault.unlock(id: "a", reason: "")
        check(opened.password == password && opened.entry == mac, "returns the password untouched")

        let raw = try String(contentsOf: url, encoding: .utf8)
        check(!raw.contains(Data(password.utf8).base64EncodedString()), "password is not stored in the clear")

        var renamed = mac
        renamed.name = "Studio"
        renamed.enter = true
        try vault.save(renamed, password: nil, reason: "")
        check(try vault.unlock(id: "a", reason: "") == (renamed, password), "editing details keeps the password")

        try vault.delete(id: "a")
        check(!FileManager.default.fileExists(atPath: url.path), "deleting the last entry drops the key")
        expect(.notFound, "deleted entry") { _ = try vault.unlock(id: "a", reason: "") }
    }

    static func everyUnlockPrompts(_ vault: CredentialVault, _ keys: FakeKeys, _: URL) throws {
        try vault.save(mac, password: "fake", reason: "")
        _ = try vault.unlock(id: "a", reason: "")
        _ = try vault.unlock(id: "a", reason: "")
        check(keys.prompts == 2, "one prompt per unlock")
    }

    static func errors(_ vault: CredentialVault, _ keys: FakeKeys, _: URL) throws {
        for bad in ["", "two\nlines", "tab\t"] {
            expect(.invalid, "rejects control characters") { try vault.save(mac, password: bad, reason: "") }
        }
        try vault.save(mac, password: "fake", reason: "")
        for code in [VaultError.cancelled, .lockedOut, .authFailed] {
            keys.answer = code
            expect(code, "passes the refusal on") { _ = try vault.unlock(id: "a", reason: "") }
        }
        keys.answer = nil
        keys.dead = .invalidated
        expect(.invalidated, "dead key cannot open") { _ = try vault.unlock(id: "a", reason: "") }
        var other = mac
        other.id = "b"
        expect(.invalidated, "dead key takes no new entries") { try vault.save(other, password: "x", reason: "") }
        try vault.reset()
        keys.dead = nil
        check(try vault.list().isEmpty, "reset clears the vault")
        try vault.save(other, password: "x", reason: "")
        check(try vault.unlock(id: "b", reason: "").password == "x", "usable again after reset")

        let map = SecureEnclaveKeys.map
        check(map(LAError(.userCancel) as NSError) == .cancelled, "cancel")
        check(map(LAError(.biometryLockout) as NSError) == .lockedOut, "lockout")
        check(map(NSError(domain: NSOSStatusErrorDomain, code: -128)) == .cancelled, "OSStatus cancel")
        check(map(NSError(domain: "x", code: 1)) == .failed, "unknown")
    }

    /// Widening an entry's links in the file must not yield a usable password.
    static func tampering(_ vault: CredentialVault, _: FakeKeys, _ url: URL) throws {
        try vault.save(mac, password: "fake", reason: "")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var entries = json["entries"] as! [[String: Any]]
        var wide = mac
        wide.allPeers = true
        entries[0]["meta"] = try JSONEncoder().encode(wide).base64EncodedString()
        json["entries"] = entries
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        expect(.corrupt, "edited link") { _ = try vault.unlock(id: "a", reason: "") }
    }

    static func unreadableFile(_ vault: CredentialVault, _: FakeKeys, _ url: URL) throws {
        try vault.save(mac, password: "fake", reason: "")
        try Data("garbage".utf8).write(to: url)
        expect(.corrupt, "list") { _ = try vault.list() }
        expect(.corrupt, "save must not overwrite it") { try vault.save(mac, password: "fake", reason: "") }
        check(try Data(contentsOf: url) == Data("garbage".utf8), "file left alone")
    }
}
