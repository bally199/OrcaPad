// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import Security

/// What the Keychain keeps between launches: the refresh token and enough
/// of the account to show who is signed in while offline. The access token
/// is never stored (desktop set_user_session does the same).
struct OrcaCloudStoredSecret: Sendable, Equatable, Codable {
    let refreshToken: String
    let account: OrcaCloudAccount
}

/// The device Keychain item holding the stored secret. This-device-only:
/// it is not synced and not restored onto another device.
enum OrcaCloudKeychain {
    private static let service = "ie.duz.OrcaPad.orca-cloud"
    private static let account = "session"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func save(_ secret: OrcaCloudStoredSecret) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(secret)
        } catch {
            throw OrcaCloudError.malformedResponse("the session could not be encoded")
        }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = baseQuery.merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw OrcaCloudError.keychain(operation: "save", status: status)
        }
    }

    /// The stored secret, nil when nobody is signed in on this device.
    static func load() throws -> OrcaCloudStoredSecret? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw OrcaCloudError.keychain(operation: "read", status: status)
        }
        do {
            return try JSONDecoder().decode(OrcaCloudStoredSecret.self, from: data)
        } catch {
            throw OrcaCloudError.malformedResponse("the stored session is unreadable")
        }
    }

    static func delete() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw OrcaCloudError.keychain(operation: "delete", status: status)
        }
    }
}

/// The Orca Cloud auth endpoints (GoTrue behind auth.orcaslicer.com), the
/// calls desktop's OrcaCloudServiceAgent makes: exchange a browser sign-in
/// code, rotate the refresh token, sign out.
struct OrcaCloudAuthClient: Sendable {
    private let urlSession: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpAdditionalHeaders = ["User-Agent": OrcaCloudConfig.userAgent]
        urlSession = URLSession(configuration: configuration)
    }

    /// Desktop exchange_auth_code: `POST /auth/v1/token?grant_type=pkce`.
    func exchange(code: String, verifier: String) async throws -> OrcaCloudSession {
        try await token(grant: "pkce", body: ["auth_code": code, "code_verifier": verifier])
    }

    /// Desktop refresh_session_with_token. The refresh token rotates on
    /// every use: the answer carries its successor.
    func refresh(refreshToken: String) async throws -> OrcaCloudSession {
        try await token(grant: "refresh_token", body: ["refresh_token": refreshToken])
    }

    /// Desktop user_logout: revokes the session server-side.
    func logout(accessToken: String, refreshToken: String) async throws {
        var request = try makeRequest(path: OrcaCloudConfig.logoutPath, query: nil)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try encode(refreshToken.isEmpty ? [:] : ["refresh_token": refreshToken])
        _ = try await send(request)
    }

    private func token(grant: String, body: [String: String]) async throws -> OrcaCloudSession {
        var request = try makeRequest(path: OrcaCloudConfig.tokenPath, query: "grant_type=\(grant)")
        request.httpBody = try encode(body)
        return try OrcaCloudSession.parse(json: try await send(request))
    }

    private func makeRequest(path: String, query: String?) throws -> URLRequest {
        var text = OrcaCloudConfig.authBase + path
        if let query { text += "?" + query }
        guard let url = URL(string: text) else { throw OrcaCloudError.invalidURL(text) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(OrcaCloudConfig.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func encode(_ body: [String: String]) throws -> Data {
        do {
            return try JSONEncoder().encode(body)
        } catch {
            throw OrcaCloudError.malformedResponse("the request could not be encoded")
        }
    }

    private func send(_ request: URLRequest) async throws -> Data {
        try await OrcaCloudHTTP.send(request, with: urlSession)
    }
}

/// One Orca Cloud HTTP exchange: transport failures, non-2xx answers and
/// the service's error bodies become `OrcaCloudError`.
enum OrcaCloudHTTP {
    static func send(_ request: URLRequest, with urlSession: URLSession) async throws -> Data {
        let (status, data) = try await exchange(request, with: urlSession)
        guard (200..<300).contains(status) else { throw failure(status: status, data: data) }
        return data
    }

    static func failure(status: Int, data: Data) -> OrcaCloudError {
        let (code, message) = errorDetail(data)
        return .http(status: status, code: code, message: message)
    }

    /// The answer whatever its status, for calls where a refusal says more
    /// than that.
    static func exchange(
        _ request: URLRequest, with urlSession: URLSession
    ) async throws -> (status: Int, data: Data) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch {
            throw OrcaCloudError.transport(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw OrcaCloudError.malformedResponse("the answer is not HTTP")
        }
        return (http.statusCode, data)
    }

    /// GoTrue error bodies: `{error_code, msg}` or `{error, error_description}`.
    private static func errorDetail(_ data: Data) -> (code: String, message: String) {
        let decoded: Any
        do {
            decoded = try JSONSerialization.jsonObject(with: data)
        } catch {
            return ("", "")
        }
        guard let object = decoded as? [String: Any] else { return ("", "") }
        let code = object["error_code"] as? String ?? object["error"] as? String ?? ""
        let message = object["msg"] as? String
            ?? object["error_description"] as? String
            ?? object["message"] as? String ?? ""
        return (code, message)
    }
}
