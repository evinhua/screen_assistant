import Foundation
import Security

/// The API key lives in the login Keychain, never in preferences or files.
public enum KeyStore {
    public struct Failure: LocalizedError, Equatable {
        public let status: OSStatus
        public var reading = false
        /// The user refused the access prompt, or macOS could not show one.
        public var denied: Bool { [errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed].contains(status) }
        public var errorDescription: String? {
            if denied { return "Keychain access was denied (error \(status)). Paste the key again in Settings, or allow access at the next launch." }
            return "The Keychain could not \(reading ? "read" : "save") the key (error \(status))."
        }
    }

    /// What a launch found: the key for this session, whether the Keychain
    /// holds it, and the Keychain error that got in the way, if any.
    public struct Launch: Equatable, Sendable {
        public var key: String?
        public var stored = false
        public var failure: Failure?
    }

    static let service = "local.screenassistant.reader.azure-openai"
    static let account = "api-key"
    static let environmentKey = "AZURE_OPENAI_API_KEY"
    static let handoffKey = "SCREEN_ASSISTANT_KEY_FILE"

    /// Imports a launcher handoff, otherwise reads the saved key. These calls can
    /// block on a macOS access prompt after a rebuild, so keep them off the main thread.
    public static func launch() -> Launch {
        launch(environment: ProcessInfo.processInfo.environment, read: { try read(service: service) }, save: { try save($0) })
    }

    /// The key to fall back on when the Keychain has none.
    public static var inherited: String? { clean(ProcessInfo.processInfo.environment[environmentKey]) }

    public static func save(_ key: String) throws { try write(key, service: service) }

    public static func delete() { remove(service: service) }

    static func launch(environment: [String: String], owner: uid_t = getuid(),
                       read: () throws -> String?, save: (String) throws -> Void) -> Launch {
        var handed: String?, failure: Failure?
        importHandoff(environment: environment, owner: owner) { key in
            handed = key
            do { try save(key) } catch {
                failure = error as? Failure ?? Failure(status: errSecIO)
                throw error
            }
        }
        // A handed-over key is used as is. Reading it back could prompt a second time.
        if let handed { return Launch(key: handed, stored: failure == nil, failure: failure) }
        do {
            if let key = clean(try read()) { return Launch(key: key, stored: true) }
        } catch {
            failure = error as? Failure ?? Failure(status: errSecIO, reading: true)
        }
        return Launch(key: clean(environment[environmentKey]), failure: failure)
    }

    /// A launcher can pass the key once through a private file instead of the
    /// environment or arguments. The file is removed whether or not it was usable.
    @discardableResult
    static func importHandoff(environment: [String: String], owner: uid_t = getuid(),
                              save: (String) throws -> Void) -> Bool {
        guard let path = environment[handoffKey], !path.isEmpty else { return false }
        defer { unlink(path) }
        // Check the opened file, not the path, so it cannot be swapped in between.
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return false }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == owner,
              info.st_mode & 0o7777 == 0o600, (1...8192).contains(info.st_size) else { return false }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        let count = Darwin.read(file, &bytes, bytes.count)
        guard count > 0, let key = clean(String(bytes: bytes.prefix(count), encoding: .utf8)) else { return false }
        return (try? save(key)) != nil
    }

    private static func clean(_ value: String?) -> String? {
        let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    private static func item(_ service: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    /// Nil only when there is no item. A refused or failed read is thrown.
    static func read(service: String) throws -> String? {
        var query = item(service)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status, reading: true) }
        return clean(String(data: data, encoding: .utf8))
    }

    static func write(_ key: String, service: String) throws {
        guard let key = clean(key) else { return remove(service: service) }
        let value: [CFString: Any] = [kSecValueData: Data(key.utf8)]
        var status = SecItemUpdate(item(service) as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            var new = item(service).merging(value) { _, new in new }
            new[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            new[kSecAttrLabel] = "Screen Assistant Azure OpenAI key"
            status = SecItemAdd(new as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    static func remove(service: String) {
        SecItemDelete(item(service) as CFDictionary)
    }
}
