// Packages/SharedKit/Sources/SharedKit/Keychain/KeychainHelper.swift
import Foundation
import Security

public enum KeychainError: Error, Equatable, LocalizedError, Sendable {
    case unexpectedStatus(OSStatus)
    case dataEncodingFailed
    case interactionNotAllowed
    case rollbackFailed(writeError: String, rollbackError: String)

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            return "Keychain error (OSStatus \(status))"
        case .dataEncodingFailed:
            return "Keychain data encoding failed"
        case .interactionNotAllowed:
            return "Keychain interaction is not allowed"
        case .rollbackFailed(let writeError, let rollbackError):
            return "Write failed (\(writeError)) and rollback failed (\(rollbackError))"
        }
    }
}

public struct KeychainHelper: Sendable {
    public let service: String

    public init(service: String) {
        self.service = service
    }

    public func set(_ value: String, account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.dataEncodingFailed
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            throw KeychainHelper.mapStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainHelper.mapStatus(addStatus)
        }
    }

    public func get(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw KeychainHelper.mapStatus(status)
        }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw KeychainError.dataEncodingFailed
        }
        return value
    }

    public func delete(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainHelper.mapStatus(status)
        }
    }

    /// Writes a primary/secondary credential pair atomically with safe rollback.
    ///
    /// Reads the existing `primaryAccount` with `throws` so real Keychain errors
    /// (such as `interactionNotAllowed`) abort immediately instead of masquerading
    /// as `errSecItemNotFound`. If writing `secondaryAccount` fails after
    /// `primaryAccount` was updated, restores the prior `primaryAccount` value —
    /// deleting it only when the prior lookup definitively returned `nil`
    /// (`errSecItemNotFound`). Throws `KeychainError.rollbackFailed` if restoration
    /// also fails.
    public func setPair(
        primaryValue: String,
        primaryAccount: String,
        secondaryValue: String,
        secondaryAccount: String
    ) throws {
        try Self.writePairAtomically(
            primaryValue: primaryValue,
            primaryAccount: primaryAccount,
            secondaryValue: secondaryValue,
            secondaryAccount: secondaryAccount,
            get: { try self.get(account: $0) },
            set: { try self.set($0, account: $1) },
            delete: { try self.delete(account: $0) }
        )
    }

    public static func writePairAtomically(
        primaryValue: String,
        primaryAccount: String,
        secondaryValue: String,
        secondaryAccount: String,
        get: (String) throws -> String?,
        set: (String, String) throws -> Void,
        delete: (String) throws -> Void
    ) throws {
        let priorPrimary = try get(primaryAccount)
        try set(primaryValue, primaryAccount)

        do {
            try set(secondaryValue, secondaryAccount)
        } catch let writeError {
            do {
                if let priorPrimary {
                    try set(priorPrimary, primaryAccount)
                } else {
                    try delete(primaryAccount)
                }
            } catch let rollbackError {
                throw KeychainError.rollbackFailed(
                    writeError: writeError.localizedDescription,
                    rollbackError: rollbackError.localizedDescription
                )
            }
            throw writeError
        }
    }

    private static func mapStatus(_ status: OSStatus) -> KeychainError {
        switch status {
        case errSecInteractionNotAllowed:
            return .interactionNotAllowed
        default:
            return .unexpectedStatus(status)
        }
    }
}
