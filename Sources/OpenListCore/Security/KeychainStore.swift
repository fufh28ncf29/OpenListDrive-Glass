import CryptoKit
import Foundation

/// Per-site credentials persisted securely without requiring Apple Developer Team signing.
public struct SiteCredentials: Codable, Sendable, Equatable {
    public var password: String
    public var token: String?
    public var tokenUpdatedAt: Date?

    public init(password: String, token: String? = nil, tokenUpdatedAt: Date? = nil) {
        self.password = password
        self.token = token
        self.tokenUpdatedAt = tokenUpdatedAt
    }
}

public protocol CredentialStoreProtocol: Sendable {
    func save(_ credentials: SiteCredentials, for siteID: UUID) throws
    func load(for siteID: UUID) throws -> SiteCredentials?
    func delete(for siteID: UUID) throws
}

/// AES-256-GCM encrypted local credential vault (`0600` user-only permissions).
/// Avoids macOS Login Keychain ACL popups (`SecItemCopyMatching`) that repeatedly block
/// ad-hoc signed apps whenever the binary is updated or rebuilt without a paid Developer ID.
public final class KeychainStore: CredentialStoreProtocol, @unchecked Sendable {
    public let service: String
    private let vaultURL: URL
    private let keyURL: URL
    private let lock = NSLock()

    public init(
        service: String = "io.openlistdrive.app.credentials",
        container: SharedContainer = SharedContainer()
    ) {
        self.service = service
        self.vaultURL = container.configDirectoryURL.appendingPathComponent(".credentials.vault")
        self.keyURL = container.configDirectoryURL.appendingPathComponent(".vault.key")
    }

    public func save(_ credentials: SiteCredentials, for siteID: UUID) throws {
        try lock.withLock {
            var all = loadVaultDictionaryUnlocked()
            all[siteID.uuidString] = credentials
            try saveVaultDictionaryUnlocked(all)
        }
    }

    public func load(for siteID: UUID) throws -> SiteCredentials? {
        lock.withLock {
            loadVaultDictionaryUnlocked()[siteID.uuidString]
        }
    }

    public func delete(for siteID: UUID) throws {
        try lock.withLock {
            var all = loadVaultDictionaryUnlocked()
            all.removeValue(forKey: siteID.uuidString)
            try saveVaultDictionaryUnlocked(all)
        }
    }

    // MARK: - AES-256-GCM 0600 Local Vault

    private func loadOrCreateSymmetricKeyUnlocked() throws -> SymmetricKey {
        let fm = FileManager.default
        if let raw = try? Data(contentsOf: keyURL), raw.count == 32 {
            return SymmetricKey(data: raw)
        }
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        try fm.createDirectory(at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try raw.write(to: keyURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        return key
    }

    private func loadVaultDictionaryUnlocked() -> [String: SiteCredentials] {
        guard let sealed = try? Data(contentsOf: vaultURL),
              let key = try? loadOrCreateSymmetricKeyUnlocked(),
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let plaintext = try? AES.GCM.open(box, using: key),
              let dict = try? JSONDecoder().decode([String: SiteCredentials].self, from: plaintext) else {
            return [:]
        }
        return dict
    }

    private func saveVaultDictionaryUnlocked(_ dict: [String: SiteCredentials]) throws {
        let fm = FileManager.default
        let key = try loadOrCreateSymmetricKeyUnlocked()
        let plaintext = try JSONEncoder().encode(dict)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else { return }
        try fm.createDirectory(at: vaultURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try combined.write(to: vaultURL, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: vaultURL.path)
    }
}

/// In-memory credential store for isolated unit & integration tests.
public final class InMemoryCredentialStore: CredentialStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UUID: SiteCredentials] = [:]

    public init() {}

    public func save(_ credentials: SiteCredentials, for siteID: UUID) throws {
        lock.withLock { storage[siteID] = credentials }
    }

    public func load(for siteID: UUID) throws -> SiteCredentials? {
        lock.withLock { storage[siteID] }
    }

    public func delete(for siteID: UUID) throws {
        lock.withLock { _ = storage.removeValue(forKey: siteID) }
    }
}
