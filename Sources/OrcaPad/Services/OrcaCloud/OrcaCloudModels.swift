// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import CryptoKit
import Foundation
import Security

/// Orca Cloud endpoints and the client key, as the pinned desktop source
/// states them (src/slic3r/Utils/OrcaCloudServiceAgent.cpp). The key is the
/// service's publishable client key — "a public key with no secret" in
/// upstream's words — not a credential.
///
/// OrcaPad is not the official client: every request names it as OrcaPad in
/// the User-Agent, and it only ever acts for the account the user signed in
/// with, at the pace a person drives it.
enum OrcaCloudConfig {
    static let apiBase = "https://api.orcaslicer.com"
    static let authBase = "https://auth.orcaslicer.com"
    static let cloudBase = "https://cloud.orcaslicer.com"
    static let publishableKey = "sb_publishable_lvVe_whOi80SU9BPSxM1kA_tbt9AbR_"

    static let loginPath = "/orcaslicer-login"
    static let tokenPath = "/auth/v1/token"
    static let logoutPath = "/auth/v1/logout"
    /// Desktop ORCA_SYNC_PULL_PATH: the account's profiles.
    static let syncPullPath = "/api/v1/sync/pull"
    /// Desktop ORCA_SYNC_PUSH_PATH, _FORCE_PUSH_PATH and _DELETE_PATH.
    static let syncPushPath = "/api/v1/sync/push"
    static let syncForcePushPath = "/api/v1/sync/force-push"
    static let syncDeletePath = "/api/v1/sync/delete"
    /// Desktop ORCA_SYNC_MAX_PAYLOAD_SIZE.
    static let maxUploadBytes = 1_048_576
    /// Desktop auth_constants: the browser sign-in returns to
    /// `http://localhost:<port>/callback`; the first free port of three.
    static let loopbackPort: UInt16 = 41172
    static let loopbackPath = "/callback"
    /// Desktop TOKEN_REFRESH_SKEW: refresh a token due within 15 minutes.
    static let refreshSkew: TimeInterval = 900

    static var userAgent: String {
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return "OrcaPad/\(version) (iOS; unofficial OrcaSlicer client)"
    }
}

enum OrcaCloudError: Error, LocalizedError, Sendable, Equatable {
    case random(Int32)
    case keychain(operation: String, status: Int32)
    case invalidURL(String)
    case transport(String)
    case http(status: Int, code: String, message: String)
    case malformedResponse(String)
    case stateMismatch
    case listener(String)
    case notSignedIn
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .random(let status):
            return "could not generate sign-in keys (status \(status))"
        case .keychain(let operation, let status):
            return "Keychain \(operation) failed (status \(status))"
        case .invalidURL(let text):
            return "invalid Orca Cloud address: \(text)"
        case .transport(let message):
            return "Orca Cloud could not be reached: \(message)"
        case .http(let status, let code, let message):
            let detail = message.isEmpty ? code : message
            return detail.isEmpty
                ? "Orca Cloud answered with HTTP \(status)"
                : "Orca Cloud answered with HTTP \(status): \(detail)"
        case .malformedResponse(let detail):
            return "unexpected answer from Orca Cloud: \(detail)"
        case .stateMismatch:
            return "the sign-in answer did not match this sign-in attempt"
        case .listener(let message):
            return "could not listen for the browser sign-in: \(message)"
        case .notSignedIn:
            return "not signed in to Orca Cloud"
        case .tooLarge:
            return "the preset is larger than the 1 MB Orca Cloud takes"
        }
    }

    /// The access token was refused: refresh it and ask once more (desktop
    /// resolve_unauthorized).
    var isUnauthorized: Bool {
        if case .http(let status, _, _) = self { return status == 401 }
        return false
    }

    /// A refresh the server refused (as opposed to one that never reached
    /// it): the stored session is no longer valid.
    var isRejection: Bool {
        if case .http(let status, _, _) = self { return (400..<500).contains(status) }
        return false
    }
}

/// The signed-in account, as the desktop account menu shows it.
struct OrcaCloudAccount: Sendable, Equatable, Codable {
    let userID: String
    /// The unique handle.
    let username: String
    let displayName: String
    let avatarURL: String

    /// What to show as the account's name.
    var title: String {
        if !displayName.isEmpty { return displayName }
        if !username.isEmpty { return username }
        return "Orca Cloud account"
    }
}

/// One established session. The access token lives in memory only; the
/// refresh token is what the Keychain keeps (desktop persists the same way).
struct OrcaCloudSession: Sendable, Equatable {
    let account: OrcaCloudAccount
    let accessToken: String
    let refreshToken: String
    /// The access token's expiry, from its JWT `exp` claim.
    let expiresAt: Date?

    /// Desktop set_user_session(const json&): a GoTrue token response
    /// (`user` object with `user_metadata`) or the flat shape the login
    /// page posts (`user_login`).
    static func parse(_ object: [String: Any]) throws -> OrcaCloudSession {
        func string(_ source: [String: Any], _ key: String) -> String {
            source[key] as? String ?? ""
        }
        var accessToken = string(object, "access_token")
        if accessToken.isEmpty { accessToken = string(object, "token") }
        let refreshToken = string(object, "refresh_token")

        let userID: String
        let username: String
        let displayName: String
        let avatar: String
        if let user = object["user"] as? [String: Any] {
            userID = string(user, "id")
            let meta = user["user_metadata"] as? [String: Any] ?? [:]
            username = string(meta, "username")
            displayName = resolveDisplayName(
                string(meta, "display_name"), string(meta, "nickname"),
                string(meta, "full_name"), string(meta, "name"), username)
            avatar = string(meta, "avatar_url")
        } else {
            userID = string(object, "user_id")
            username = string(object, "username")
            displayName = resolveDisplayName(
                string(object, "display_name"), string(object, "nickname"),
                string(object, "full_name"), string(object, "name"), username)
            avatar = string(object, "avatar")
        }
        guard !accessToken.isEmpty, !userID.isEmpty else {
            throw OrcaCloudError.malformedResponse("the session has no access token or user id")
        }
        return OrcaCloudSession(
            account: OrcaCloudAccount(
                userID: userID, username: username,
                displayName: displayName, avatarURL: avatar),
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: jwtExpiry(accessToken)
        )
    }

    static func parse(json data: Data) throws -> OrcaCloudSession {
        let decoded: Any
        do {
            decoded = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw OrcaCloudError.malformedResponse("the session is not JSON")
        }
        guard let object = decoded as? [String: Any] else {
            throw OrcaCloudError.malformedResponse("the session is not a JSON object")
        }
        return try parse(object)
    }

    /// Desktop resolve_display_name: providers do not agree on the field.
    private static func resolveDisplayName(_ candidates: String...) -> String {
        candidates.first { !$0.isEmpty } ?? ""
    }

    /// The `exp` claim of a JWT, nil when the token is not one.
    static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload.append("=") }
        guard let data = Data(base64Encoded: payload) else { return nil }
        let decoded: Any
        do {
            decoded = try JSONSerialization.jsonObject(with: data)
        } catch {
            return nil
        }
        guard let claims = decoded as? [String: Any],
              let expiry = claims["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: expiry)
    }

    /// Due within the refresh skew (or of unknown expiry).
    func needsRefresh(now: Date = Date()) -> Bool {
        guard let expiresAt else { return true }
        return expiresAt.timeIntervalSince(now) < OrcaCloudConfig.refreshSkew
    }
}

/// One sign-in attempt's PKCE values (desktop PkceBundle).
struct OrcaCloudPKCE: Sendable, Equatable {
    let verifier: String
    let challenge: String
    let state: String
    let port: UInt16

    var redirectURI: String {
        "http://localhost:\(port)\(OrcaCloudConfig.loopbackPath)"
    }

    static func make(port: UInt16) throws -> OrcaCloudPKCE {
        // 32 random bytes, base64url; S256 challenge; 16-byte hex state.
        let verifier = base64URL(try randomBytes(32))
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = try randomBytes(16).map { String(format: "%02x", $0) }.joined()
        return OrcaCloudPKCE(verifier: verifier, challenge: challenge, state: state, port: port)
    }

    private static func randomBytes(_ count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { throw OrcaCloudError.random(status) }
        return Data(bytes)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
