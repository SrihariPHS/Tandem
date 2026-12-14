import Foundation
import Security

/// A Mac you can view. Its pairing token lives in the Keychain, never in the list.
struct Host: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var address: String   // Tailscale IP, MagicDNS name, or LAN address
}

@MainActor
final class HostStore: ObservableObject {
    @Published private(set) var hosts: [Host] = []
    private let defaultsKey = "hosts.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([Host].self, from: data) {
            hosts = decoded
        }
    }

    func token(for host: Host) -> String {
        Keychain.load(account: host.id.uuidString) ?? ""
    }

    func save(_ host: Host, token: String) {
        if let i = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[i] = host
        } else {
            hosts.append(host)
        }
        Keychain.save(token, account: host.id.uuidString)
        persist()
    }

    func delete(at offsets: IndexSet) {
        for i in offsets { Keychain.delete(account: hosts[i].id.uuidString) }
        hosts.remove(atOffsets: offsets)
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(hosts), forKey: defaultsKey)
    }
}

enum Keychain {
    private static let service = "com.srihari.tandem.viewer"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func save(_ value: String, account: String) {
        var q = query(account)
        SecItemDelete(q as CFDictionary)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }

    static func load(account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func delete(account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}
