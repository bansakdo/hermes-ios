import XCTest
import CryptoKit
@testable import Hermes

final class TerminalKeyTests: XCTestCase {
    func testPublicKeyLineFormat() {
        let id = SSHKeyStore.identity(software: P256.Signing.PrivateKey())
        let line = id.publicKeyLine
        XCTAssertTrue(line.hasPrefix("ecdsa-sha2-nistp256 AAAA"))
        XCTAssertTrue(line.hasSuffix(" hermes-iphone"))
        XCTAssertEqual(line.split(separator: " ").count, 3)
        XCTAssertFalse(id.isSecureEnclave)
    }

    func testFingerprintMatchesOpenSSH() throws {
        // 구하는 법: ssh-keygen -q -t ed25519 -N "" -f k 로 만든 k.pub의 두 번째 필드(base64)가 wire bytes이고,
        // `ssh-keygen -lf k.pub` 가 아래 기대값을 출력했다.
        let b64 = "AAAAC3NzaC1lZDI1NTE5AAAAIJLrpSbJbdFf0ysGeUKYpbk4YsMMDvuWtacfsdmykKFh"
        let wire = [UInt8](try XCTUnwrap(Data(base64Encoded: b64)))
        XCTAssertEqual(HostKeyFingerprint.sha256(wireBytes: wire),
                       "SHA256:sy0TFbE7vFzyzI7aGTc4fHQiUB2sjbuLK6mqTj7I+bk")
    }

    func testPolicyUnknownAndChanged() {
        let a = StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:aaa")
        XCTAssertEqual(HostKeyPolicy.decide(stored: nil, presented: a), .unknown)
        XCTAssertEqual(HostKeyPolicy.decide(stored: a, presented: a), .trusted)
        XCTAssertEqual(HostKeyPolicy.decide(stored: a, presented: StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:bbb")), .changed)
        XCTAssertEqual(HostKeyPolicy.decide(stored: a, presented: StoredHostKey(algorithm: "ecdsa-sha2-nistp256", fingerprint: "SHA256:aaa")), .changed)
    }

    func testSettingsDefaultsHostFromServerURL() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TerminalKeyTests.\(UUID().uuidString)"))
        let s = TerminalSettings(defaults: defaults, serverURL: URL(string: "https://my-mac.example.ts.net/app")!)
        XCTAssertEqual(s.host, "", "서버 연결 주소로 칸을 채우지 않는다")
        XCTAssertEqual(s.effectiveHost, "my-mac.example.ts.net")
        XCTAssertEqual(s.port, 22)
        XCTAssertEqual(s.user, "")
        XCTAssertTrue(s.useTmux)
        XCTAssertEqual(s.fontSize, 13)
    }

    func testDefaultQuickCommands() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TerminalKeyTests.\(UUID().uuidString)"))
        let s = TerminalSettings(defaults: defaults, serverURL: URL(string: "https://my-mac.example.ts.net/app")!)
        XCTAssertEqual(s.commands.map(\.name), ["게이트웨이 재시작", "게이트웨이 로그", "Hermes 상태", "프로세스", "디스크"])
        XCTAssertEqual(s.commands.map(\.command),
                       ["hermes gateway restart", "tail -f ~/.hermes/logs/gateway.log", "hermes gateway status", "htop", "df -h /"])
    }

    private func suite() throws -> UserDefaults {
        try XCTUnwrap(UserDefaults(suiteName: "TerminalKeyTests.\(UUID().uuidString)"))
    }

    func testFontSizeClampPersists() throws {
        let d = try suite()
        let url = URL(string: "https://my-mac.example.ts.net/app")!
        let s = TerminalSettings(defaults: d, serverURL: url)
        s.fontSize = 99
        XCTAssertEqual(s.fontSize, 17)
        XCTAssertEqual(TerminalSettings(defaults: d, serverURL: url).fontSize, 17)
        s.fontSize = 1
        XCTAssertEqual(s.fontSize, 11)
        XCTAssertEqual(TerminalSettings(defaults: d, serverURL: url).fontSize, 11)
    }

    func testCommandsRoundTripAndEmptyHostFallsBack() throws {
        let d = try suite()
        let url = URL(string: "https://example.test/app")!
        let s = TerminalSettings(defaults: d, serverURL: url)
        s.commands = [QuickCommand(name: "a", command: "ls")]
        s.host = ""
        let again = TerminalSettings(defaults: d, serverURL: url)
        XCTAssertEqual(again.commands, s.commands)
        XCTAssertEqual(again.host, "")
        XCTAssertEqual(again.effectiveHost, "example.test")
    }

    private func testBlob() -> KeychainBlob { KeychainBlob(service: "com.bansakdo.hermes.tests.\(UUID().uuidString)") }

    func testKeychainBlobRoundTrip() throws {
        let b = testBlob()
        defer { try? b.delete("a") }
        XCTAssertNil(try b.get("a"))
        try b.set(Data([1, 2]), for: "a")
        try b.set(Data([3]), for: "a")
        XCTAssertEqual(try b.get("a"), Data([3]))
        try b.delete("a")
        XCTAssertNil(try b.get("a"))
    }

    func testSSHKeyStoreCreateReloadResetAndUnreadable() throws {
        let b = testBlob()
        defer { try? SSHKeyStore.reset(in: b) }
        let first = try SSHKeyStore.loadOrCreate(in: b)
        XCTAssertEqual(try SSHKeyStore.loadOrCreate(in: b).publicKeyLine, first.publicKeyLine)
        try SSHKeyStore.reset(in: b)
        XCTAssertNotEqual(try SSHKeyStore.loadOrCreate(in: b).publicKeyLine, first.publicKeyLine)
        try b.set(Data([9, 9, 9]), for: "ssh-key")
        XCTAssertThrowsError(try SSHKeyStore.loadOrCreate(in: b)) {
            XCTAssertEqual($0 as? SSHKeyStoreError, .storedKeyUnreadable)
        }
        XCTAssertEqual(try b.get("ssh-key"), Data([9, 9, 9]))  // 덮어쓰지 않는다
    }

    func testHostKeyStoreRoundTripAndCorruptionFailsClosed() throws {
        let b = testBlob()
        defer { try? b.delete("host-keys") }
        let store = HostKeyStore(blob: b)
        let k = StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:aaa")
        XCTAssertNil(try store.stored(host: "H", port: 22))
        try store.trust(k, host: "H", port: 22)
        XCTAssertEqual(try store.stored(host: "h", port: 22), k)
        XCTAssertNil(try store.stored(host: "h", port: 2222))
        try b.set(Data("junk".utf8), for: "host-keys")
        XCTAssertThrowsError(try store.stored(host: "h", port: 22))
        XCTAssertThrowsError(try store.trust(k, host: "x", port: 22))
        XCTAssertEqual(try b.get("host-keys"), Data("junk".utf8))
    }
}
