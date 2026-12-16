import AppKit
import Network
import Security

@MainActor
final class ConnectionPicker: NSPopUpButton {
    private weak var form: NSGridView?

    func bindRows(in grid: NSGridView) {
        form = grid
        target = self
        action = #selector(updateRows)
        updateRows()
    }

    @objc private func updateRows() {
        form?.row(at: 1).isHidden = indexOfSelectedItem != 1
        form?.row(at: 2).isHidden = indexOfSelectedItem == 1
    }
}

/// Only the address is a preference. Never put the credential into a URL or process arguments.
struct Pairing {
    enum Failure: LocalizedError {
        case code, keychain
        var errorDescription: String? {
            switch self {
            case .code: return "配对码无效，请粘贴 GPU 端显示的完整 ad1 配对码。"
            case .keychain: return "无法存取配对码。请解锁钥匙串或重新配对。"
            }
        }
    }

    static let preference = "pairedAddress"
    static var address: String? { UserDefaults.standard.string(forKey: preference) }
    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.thuasta.basalt-realtime.pair",
         kSecAttrAccount as String: "realtime"]
    }
    let authority: String
    private let payload: Data

    init(_ code: String) throws {
        let parts = code.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 5, parts[0] == "ad1", let port = UInt16(parts[2]), port > 0,
              parts.suffix(2).allSatisfy({ $0.utf8.count == 64 && $0.allSatisfy(\.isHexDigit) }) else {
            throw Failure.code
        }
        let host = parts[1]
        guard Self.privateAddress(host) else { throw Failure.code }
        authority = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        payload = Data((parts.joined(separator: " ") + "\n").utf8)
    }

    // Match serve.realtime.pair.lan_address before replacing a working credential.
    private static func privateAddress(_ host: String) -> Bool {
        guard !host.contains("%") else { return false }
        if let address = IPv4Address(host) {
            let bytes = address.rawValue
            return bytes[0] == 10 || bytes[0] == 127
                || (bytes[0] == 172 && (16...31).contains(bytes[1]))
                || (bytes[0] == 192 && bytes[1] == 168)
                || (bytes[0] == 100 && (64...127).contains(bytes[1]))
        }
        guard let address = IPv6Address(host) else { return false }
        return address == .loopback || (address.rawValue[0] & 0xfe) == 0xfc
    }

    func save() throws {
        let attributes: [String: Any] = [kSecValueData as String: payload,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(Self.item as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let insert = Self.item.merging(attributes) { _, value in value }
            guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw Failure.keychain }
        } else if status != errSecSuccess { throw Failure.keychain }
        UserDefaults.standard.set(authority, forKey: Self.preference)
    }

    static func forget() throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain }
        UserDefaults.standard.removeObject(forKey: preference)
    }

    static func credential(for url: URL) throws -> Data {
        var query = item
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let bytes = value as? Data, let code = String(data: bytes, encoding: .utf8),
              let saved = try? Pairing(code), let target = URL(string: "wss://\(saved.authority)"),
              url.scheme == "wss", url.host == target.host, url.port == target.port else { throw Failure.keychain }
        return saved.payload
    }
}
