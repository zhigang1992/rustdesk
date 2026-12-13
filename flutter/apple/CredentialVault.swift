import CryptoKit
import Foundation
import LocalAuthentication
import Security

#if canImport(FlutterMacOS)
import FlutterMacOS
#elseif canImport(Flutter)
import Flutter
#endif

// Shared by the iOS and macOS Runner targets.
//
// Each password is sealed to a P-256 key that lives in the Secure Enclave. The
// key's access control, not this code, demands Face ID / Touch ID (or the login
// password on a Mac without Touch ID) for every decryption. Sealing needs only
// the public half, so adding an entry does not prompt.

enum VaultError: String, Error {
    case cancelled, lockedOut, unavailable, invalidated, authFailed, notFound, corrupt, invalid, failed
}

enum VaultProtection: String, Codable {
    /// Tied to the fingerprints or face enrolled when the key was made.
    case biometry
    /// The macOS login password.
    case passcode
}

struct VaultEntry: Codable, Equatable {
    var id: String
    var name: String
    var username: String
    var peers: [String]
    var allPeers: Bool
    var enter: Bool
}

struct VaultKey: Codable {
    /// Enclave-wrapped key. Useless on any other device.
    var handle: Data
    var protection: VaultProtection
    /// Enrollment fingerprint at creation, only used to explain a dead key.
    var biometryState: Data?
}

protocol VaultKeys {
    func create() throws -> VaultKey
    func publicKey(_ key: VaultKey) throws -> P256.KeyAgreement.PublicKey
    /// Prompts. Blocks until the user answers, so never call it on the main thread.
    func agree(_ key: VaultKey, with peer: P256.KeyAgreement.PublicKey, reason: String) throws -> SharedSecret
    /// nil while the key can still be expected to work.
    func problem(_ key: VaultKey?) -> VaultError?
}

struct SecureEnclaveKeys: VaultKeys {
    private func biometry() -> (usable: Bool, code: LAError.Code?, state: Data?) {
        let context = LAContext()
        var error: NSError?
        let ok = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        let code = error.flatMap { LAError.Code(rawValue: $0.code) }
        return (ok || code == .biometryLockout, code, context.evaluatedPolicyDomainState)
    }

    private func availableProtection() -> VaultProtection? {
        guard SecureEnclave.isAvailable else { return nil }
        if biometry().usable { return .biometry }
        #if os(macOS)
        if LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) { return .passcode }
        #endif
        return nil
    }

    func create() throws -> VaultKey {
        guard let protection = availableProtection() else { throw VaultError.unavailable }
        let flag: SecAccessControlCreateFlags = protection == .biometry ? .biometryCurrentSet : .devicePasscode
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, flag], nil)
        else { throw VaultError.failed }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        return VaultKey(
            handle: key.dataRepresentation,
            protection: protection,
            biometryState: protection == .biometry ? biometry().state : nil)
    }

    func publicKey(_ key: VaultKey) throws -> P256.KeyAgreement.PublicKey {
        try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: key.handle).publicKey
    }

    func agree(_ key: VaultKey, with peer: P256.KeyAgreement.PublicKey, reason: String) throws -> SharedSecret {
        // A fresh context per call, so no earlier unlock is ever reused.
        let context = LAContext()
        if !reason.isEmpty { context.localizedReason = reason }
        context.localizedFallbackTitle = ""
        defer { context.invalidate() }
        do {
            return try SecureEnclave.P256.KeyAgreement.PrivateKey(
                dataRepresentation: key.handle, authenticationContext: context
            ).sharedSecretFromKeyAgreement(with: peer)
        } catch {
            throw Self.map(error as NSError)
        }
    }

    func problem(_ key: VaultKey?) -> VaultError? {
        guard let key else { return availableProtection() == nil ? .unavailable : nil }
        guard key.protection == .biometry else { return nil }
        let now = biometry()
        if now.code == .biometryNotEnrolled { return .invalidated }
        if let then = key.biometryState, let state = now.state, then != state { return .invalidated }
        return nil
    }

    static func map(_ error: NSError) -> VaultError {
        if error.domain == NSOSStatusErrorDomain, error.code == Int(errSecUserCanceled) { return .cancelled }
        guard error.domain == LAError.errorDomain, let code = LAError.Code(rawValue: error.code) else {
            return .failed
        }
        switch code {
        case .userCancel, .appCancel, .systemCancel, .userFallback: return .cancelled
        case .biometryLockout: return .lockedOut
        case .authenticationFailed: return .authFailed
        case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet: return .unavailable
        default:
            #if os(macOS)
            if code == .biometryNotPaired || code == .biometryDisconnected { return .unavailable }
            #endif
            return .failed
        }
    }
}

final class CredentialVault {
    private struct Sealed: Codable {
        /// The encoded `VaultEntry`. Kept as raw bytes because it is authenticated
        /// together with the password: changing a link or the Enter flag on disk
        /// makes the password undecryptable.
        var meta: Data
        var ephemeral: Data
        var box: Data
    }

    private struct File: Codable {
        var version = 1
        var key: VaultKey
        var entries: [Sealed]
    }

    private let directory: URL
    private let keys: VaultKeys
    private let lock = NSLock()
    private var url: URL { directory.appendingPathComponent("vault.json") }

    init(directory: URL, keys: VaultKeys) {
        self.directory = directory
        self.keys = keys
    }

    // MARK: Operations

    func status() throws -> (protection: VaultProtection?, problem: VaultError?) {
        let key = try locked { try read()?.key }
        return (key?.protection, keys.problem(key))
    }

    func list() throws -> [VaultEntry] {
        try locked { try read()?.entries.map { try Self.entry($0) } ?? [] }
    }

    /// Prompts, every time. Returns the authenticated entry, which the caller must
    /// trust over anything it read from `list()`.
    func unlock(id: String, reason: String) throws -> (entry: VaultEntry, password: String) {
        let (key, sealed) = try locked { () -> (VaultKey, Sealed) in
            guard let file = try read(),
                let sealed = try file.entries.first(where: { try Self.entry($0).id == id })
            else { throw VaultError.notFound }
            return (file.key, sealed)
        }
        if let problem = keys.problem(key) { throw problem }
        guard let ephemeral = try? P256.KeyAgreement.PublicKey(x963Representation: sealed.ephemeral),
            let box = try? AES.GCM.SealedBox(combined: sealed.box)
        else { throw VaultError.corrupt }
        let secret = try keys.agree(key, with: ephemeral, reason: reason)
        let symmetric = try Self.symmetricKey(secret, ephemeral: ephemeral, recipient: keys.publicKey(key))
        guard let plain = try? AES.GCM.open(box, using: symmetric, authenticating: sealed.meta),
            let password = String(data: plain, encoding: .utf8)
        else { throw VaultError.corrupt }
        return (try Self.entry(sealed), password)
    }

    /// A nil password keeps the stored one, which has to be unlocked to be sealed again.
    func save(_ entry: VaultEntry, password: String?, reason: String) throws {
        let password = try password ?? unlock(id: entry.id, reason: reason).password
        guard !entry.id.isEmpty, !entry.name.isEmpty, !password.isEmpty,
            !password.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f })
        else { throw VaultError.invalid }
        try locked {
            var file = try read() ?? File(key: keys.create(), entries: [])
            if let problem = keys.problem(file.key) { throw problem }
            let sealed = try seal(entry, password: password, to: keys.publicKey(file.key))
            if let index = try file.entries.firstIndex(where: { try Self.entry($0).id == entry.id }) {
                file.entries[index] = sealed
            } else {
                file.entries.append(sealed)
            }
            try write(file)
        }
    }

    func delete(id: String) throws {
        try locked {
            guard var file = try read() else { return }
            try file.entries.removeAll { try Self.entry($0).id == id }
            // An empty vault drops its key so the next entry picks the protection afresh.
            if file.entries.isEmpty { try erase() } else { try write(file) }
        }
    }

    func reset() throws {
        try locked { try erase() }
    }

    // MARK: Crypto

    private func seal(_ entry: VaultEntry, password: String, to recipient: P256.KeyAgreement.PublicKey) throws -> Sealed {
        let meta = try JSONEncoder().encode(entry)
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let symmetric = Self.symmetricKey(
            try ephemeral.sharedSecretFromKeyAgreement(with: recipient),
            ephemeral: ephemeral.publicKey, recipient: recipient)
        guard let box = try AES.GCM.seal(Data(password.utf8), using: symmetric, authenticating: meta).combined
        else { throw VaultError.failed }
        return Sealed(meta: meta, ephemeral: ephemeral.publicKey.x963Representation, box: box)
    }

    private static func symmetricKey(
        _ secret: SharedSecret,
        ephemeral: P256.KeyAgreement.PublicKey,
        recipient: P256.KeyAgreement.PublicKey
    ) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("rustdesk-credential-vault-v1".utf8),
            sharedInfo: ephemeral.x963Representation + recipient.x963Representation,
            outputByteCount: 32)
    }

    // MARK: File

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private static func entry(_ sealed: Sealed) throws -> VaultEntry {
        do { return try JSONDecoder().decode(VaultEntry.self, from: sealed.meta) } catch { throw VaultError.corrupt }
    }

    /// nil only when no vault exists. An unreadable one is an error, never an empty
    /// vault, so a later save cannot overwrite it.
    private func read() throws -> File? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data), file.version == 1
        else { throw VaultError.corrupt }
        return file
    }

    private func write(_ file: File) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtection]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        try JSONEncoder().encode(file).write(to: url, options: options)
    }

    private func erase() throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {}
    }
}

#if canImport(FlutterMacOS) || canImport(Flutter)
enum CredentialVaultChannel {
    /// One vault for every Flutter engine in the process: macOS gives each window its own.
    private static let vault: CredentialVault? = {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return CredentialVault(
            directory: support
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "RustDesk")
                .appendingPathComponent("CredentialVault"),
            keys: SecureEnclaveKeys())
    }()

    static func register(with messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(
            name: "org.rustdesk.rustdesk/credential_vault", binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            let args = call.arguments as? [String: Any] ?? [:]
            DispatchQueue.global(qos: .userInitiated).async {
                let reply: Any?
                do {
                    reply = try handle(call.method, args)
                } catch {
                    // Only the code crosses over; system errors can quote their input.
                    reply = FlutterError(
                        code: (error as? VaultError ?? .failed).rawValue, message: nil, details: nil)
                }
                DispatchQueue.main.async { result(reply) }
            }
        }
    }

    private static func handle(_ method: String, _ args: [String: Any]) throws -> Any? {
        guard let vault else { throw VaultError.failed }
        let id = args["id"] as? String ?? ""
        let reason = args["reason"] as? String ?? ""
        switch method {
        case "load":
            let status = try vault.status()
            return [
                "entries": try vault.list().map(encode),
                "protection": status.protection?.rawValue as Any? ?? NSNull(),
                "problem": status.problem?.rawValue as Any? ?? NSNull(),
            ] as [String: Any]
        case "unlock":
            let opened = try vault.unlock(id: id, reason: reason)
            return ["entry": encode(opened.entry), "password": opened.password] as [String: Any]
        case "save":
            let entry = VaultEntry(
                id: id.isEmpty ? UUID().uuidString : id,
                name: args["name"] as? String ?? "",
                username: args["username"] as? String ?? "",
                peers: args["peers"] as? [String] ?? [],
                allPeers: args["allPeers"] as? Bool ?? false,
                enter: args["enter"] as? Bool ?? false)
            try vault.save(entry, password: args["password"] as? String, reason: reason)
            return nil
        case "delete":
            try vault.delete(id: id)
            return nil
        case "reset":
            try vault.reset()
            return nil
        default:
            return FlutterMethodNotImplemented
        }
    }

    private static func encode(_ entry: VaultEntry) -> [String: Any] {
        [
            "id": entry.id, "name": entry.name, "username": entry.username,
            "peers": entry.peers, "allPeers": entry.allPeers, "enter": entry.enter,
        ]
    }
}
#endif
