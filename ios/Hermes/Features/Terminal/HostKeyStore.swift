// 구현 목적: 서버 지문 최초 신뢰(TOFU). host:port별 지문을 키체인 항목 하나에 저장하고, 순수 함수로 판단한다.
import Foundation
import CryptoKit

struct StoredHostKey: Codable, Equatable {
    /// 키 종류. 예: `ssh-ed25519`
    var algorithm: String
    /// OpenSSH 형식 `SHA256:<base64, = 없음>`
    var fingerprint: String
}

enum HostKeyDecision: Equatable {
    case trusted, unknown, changed
}

enum HostKeyPolicy {
    /// 저장값이 없으면 처음 보는 서버, 지문이나 종류가 다르면 변경이다. 둘 다 같을 때만 신뢰한다.
    static func decide(stored: StoredHostKey?, presented: StoredHostKey) -> HostKeyDecision {
        guard let stored else { return .unknown }
        return stored == presented ? .trusted : .changed
    }
}

enum HostKeyFingerprint {
    /// 공개키 wire bytes의 SHA-256을 OpenSSH 형식으로 만든다(`ssh-keygen -lf`와 같은 값).
    static func sha256(wireBytes: [UInt8]) -> String {
        let digest = Data(SHA256.hash(data: wireBytes)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }
}

/// 서버 지문 저장소. 읽기 실패(잠김·손상)는 던지므로 호출자는 접속을 멈춰야 한다(없는 것으로 보고 `.unknown` 처리 금지).
struct HostKeyStore {
    enum StoreError: Error, Equatable { case corrupted }

    private static let account = "host-keys"
    private let blob: KeychainBlob

    init(blob: KeychainBlob = KeychainBlob()) { self.blob = blob }

    /// 항목이 없으면 빈 표다. 읽을 수 없거나 해석할 수 없으면 던진다.
    private func load() throws -> [String: StoredHostKey] {
        guard let data = try blob.get(Self.account) else { return [:] }
        guard let map = try? JSONDecoder().decode([String: StoredHostKey].self, from: data) else {
            throw StoreError.corrupted
        }
        return map
    }

    private func slot(_ host: String, _ port: Int) -> String { "\(host.lowercased()):\(port)" }

    /// 저장 없음은 nil, 읽기 실패는 던진다.
    func stored(host: String, port: Int) throws -> StoredHostKey? {
        try load()[slot(host, port)]
    }

    /// 사용자가 확인한 지문을 저장한다(같은 host:port의 이전 값은 바뀐다). 저장 실패는 던지므로 접속하지 말아야 한다.
    func trust(_ key: StoredHostKey, host: String, port: Int) throws {
        var map = try load()
        map[slot(host, port)] = key
        try blob.set(try JSONEncoder().encode(map), for: Self.account)
    }

    /// 저장소 전체를 지운다. 손상돼 읽을 수 없을 때의 복구용이며, 모든 서버를 다음 접속에서 처음 보는 서버로 다시 묻는다.
    func resetAll() throws {
        try blob.delete(Self.account)
    }

    /// 저장한 지문을 지운다(`지문 지우기`). 다음 접속은 처음 보는 서버로 다시 묻는다. 없던 항목이면 아무 일도 없다.
    func forget(host: String, port: Int) throws {
        var map = try load()
        guard map.removeValue(forKey: slot(host, port)) != nil else { return }
        try blob.set(try JSONEncoder().encode(map), for: Self.account)
    }
}
