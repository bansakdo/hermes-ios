// 구현 목적: 접속용 SSH 키(P-256)를 만들고 키체인에 보관한다. 실기기는 Secure Enclave, 없으면 소프트웨어 키.
// 비밀키는 기기 밖으로 나가지 않으며 공개키 한 줄만 밖으로 낸다.
import Foundation
import CryptoKit
import NIOSSH

struct SSHIdentity {
    var privateKey: NIOSSHPrivateKey
    /// `ecdsa-sha2-nistp256 AAAA… hermes-iphone`
    var publicKeyLine: String
    var isSecureEnclave: Bool
}

enum SSHKeyStoreError: Error, Equatable {
    /// 저장된 키가 있지만 읽을 수 없다. 덮어쓰지 않는다(`키 다시 만들기`로만 지운다).
    case storedKeyUnreadable
}

enum SSHKeyStore {
    static let comment = "hermes-iphone"
    private static let account = "ssh-key"
    private static let kindSecureEnclave: UInt8 = 1
    private static let kindSoftware: UInt8 = 2

    /// 저장된 키를 읽고, 항목이 없을 때만 새로 만들어 저장한다.
    /// 항목이 있는데 읽지 못하면 `storedKeyUnreadable`을 던지고 덮어쓰지 않는다. 키체인 오류는 `KeychainError`다.
    static func loadOrCreate() throws -> SSHIdentity { try loadOrCreate(in: KeychainBlob()) }

    static func loadOrCreate(in blob: KeychainBlob) throws -> SSHIdentity {
        if let stored = try blob.get(account) {
            let body = stored.dropFirst()
            if stored.first == kindSecureEnclave,
               let key = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: body) {
                return identity(secureEnclave: key)
            }
            if stored.first == kindSoftware, let key = try? P256.Signing.PrivateKey(rawRepresentation: body) {
                return identity(software: key)
            }
            throw SSHKeyStoreError.storedKeyUnreadable
        }
        if SecureEnclave.isAvailable {
            let key = try SecureEnclave.P256.Signing.PrivateKey()
            try blob.set(Data([kindSecureEnclave]) + key.dataRepresentation, for: account)
            return identity(secureEnclave: key)
        }
        let key = P256.Signing.PrivateKey()
        try blob.set(Data([kindSoftware]) + key.rawRepresentation, for: account)
        return identity(software: key)
    }

    /// 저장된 키를 지운다(다음 `loadOrCreate()`가 새 키를 만든다).
    static func reset() throws { try reset(in: KeychainBlob()) }

    static func reset(in blob: KeychainBlob) throws {
        try blob.delete(account)
    }

    static func identity(software key: P256.Signing.PrivateKey) -> SSHIdentity {
        let nio = NIOSSHPrivateKey(p256Key: key)
        return SSHIdentity(privateKey: nio, publicKeyLine: line(nio), isSecureEnclave: false)
    }

    static func identity(secureEnclave key: SecureEnclave.P256.Signing.PrivateKey) -> SSHIdentity {
        let nio = NIOSSHPrivateKey(secureEnclaveP256Key: key)
        return SSHIdentity(privateKey: nio, publicKeyLine: line(nio), isSecureEnclave: true)
    }

    private static func line(_ key: NIOSSHPrivateKey) -> String {
        "\(String(openSSHPublicKey: key.publicKey)) \(comment)"
    }
}
