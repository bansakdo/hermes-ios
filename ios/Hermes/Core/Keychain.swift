// 구현 목적: 토큰을 키체인(generic password)에 읽고 쓴다. 저장 실패는 OSStatus를 담아 던진다.
import Foundation
import Security

struct KeychainError: Error, Equatable {
    var status: OSStatus
}

/// 토큰 저장소. 테스트에서 저장 실패를 주입할 수 있게 둔다.
protocol TokenStoring {
    func get(_ account: String) -> String?
    func set(_ value: String, for account: String) throws
}

struct Keychain: TokenStoring {
    var service = "com.bansakdo.hermes"

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func get(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 빈 값은 항목을 지운다. 기존 항목은 갱신하고, 없으면 새로 만든다(실패해도 이전 값은 남는다).
    func set(_ value: String, for account: String) throws {
        if value.isEmpty {
            let status = SecItemDelete(query(account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
            return
        }
        let data = Data(value.utf8)
        var status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(account)
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}

/// 비밀키·서버 지문처럼 기기 밖으로 나가면 안 되는 바이트 저장소(`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`).
struct KeychainBlob {
    var service = "com.bansakdo.hermes.terminal"

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    /// 항목이 없을 때만 nil이다. 그 밖의 오류(잠김 등)는 던진다(없는 것으로 오해하지 않게).
    func get(_ account: String) throws -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw KeychainError(status: status) }
        return data
    }

    func set(_ data: Data, for account: String) throws {
        var status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(account)
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
