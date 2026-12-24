// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import OrcaBridge

/// What a push came to (desktop SyncPushResult).
enum OrcaCloudPushOutcome: Sendable, Equatable {
    case accepted(updatedTime: Int64)
    /// The cloud has a version this change did not start from.
    case conflict
    /// It was deleted there in the meantime.
    case deletedInCloud
}

/// The Orca Cloud profile-sync endpoints (desktop OrcaCloudServiceAgent).
/// Everything that writes is started by the user, one preset at a time.
struct OrcaCloudSyncClient: Sendable {
    private let urlSession: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpAdditionalHeaders = ["User-Agent": OrcaCloudConfig.userAgent]
        urlSession = URLSession(configuration: configuration)
    }

    private func request(
        _ method: String, _ path: String, query: [URLQueryItem] = [], accessToken: String
    ) throws -> URLRequest {
        let text = OrcaCloudConfig.apiBase + path
        guard var components = URLComponents(string: text) else {
            throw OrcaCloudError.invalidURL(text)
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw OrcaCloudError.invalidURL(text) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(OrcaCloudConfig.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    private struct PushBody: Encodable {
        let id: String
        let name: String
        let content: [String: String]
        /// Left out for a preset the cloud does not have.
        let original_updated_time: String?
    }

    /// `POST /api/v1/sync/push`: the server takes the preset only if its own
    /// copy is the one this change started from; `force` replaces whatever
    /// is there.
    func push(
        _ upload: EnginePresets.CloudUpload, force: Bool, accessToken: String
    ) async throws -> OrcaCloudPushOutcome {
        let body = try JSONEncoder().encode(PushBody(
            id: upload.id, name: upload.name, content: upload.content,
            original_updated_time: upload.isNew ? nil : upload.originalUpdatedTime))
        guard body.count <= OrcaCloudConfig.maxUploadBytes else {
            throw OrcaCloudError.tooLarge
        }
        var request = try request(
            "POST",
            force ? OrcaCloudConfig.syncForcePushPath : OrcaCloudConfig.syncPushPath,
            accessToken: accessToken)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (status, data) = try await OrcaCloudHTTP.exchange(request, with: urlSession)
        let answer: Any
        do {
            answer = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        } catch {
            answer = NSNull()
        }
        let object = answer as? [String: Any]
        if status == 409 {
            let server = object?["server_profile"] as? [String: Any]
            // -2 while creating: an earlier upload of this very preset did
            // arrive, only its answer was lost. Ids are derived from account
            // and name, so it is ours (desktop request_setting_id).
            if upload.isNew, (object?["code"] as? NSNumber)?.intValue == -2,
               let server, server["id"] as? String == upload.id,
               let time = (server["updated_time"] as? NSNumber)?.int64Value, time > 0,
               let content = server["content"] as? [String: Any], Self.same(content, upload.content) {
                return .accepted(updatedTime: time)
            }
            return server == nil ? .deletedInCloud : .conflict
        }
        guard (200..<300).contains(status) else {
            throw OrcaCloudHTTP.failure(status: status, data: data)
        }
        guard let time = (object?["updated_time"] as? NSNumber)?.int64Value, time > 0 else {
            throw OrcaCloudError.malformedResponse("the upload was not confirmed")
        }
        return .accepted(updatedTime: time)
    }

    private static func same(_ server: [String: Any], _ local: [String: String]) -> Bool {
        local.allSatisfy { key, value in server[key] as? String == value }
    }

    /// `DELETE /api/v1/sync/delete` for one profile. Gone already is fine.
    func delete(id: String, accessToken: String) async throws {
        let request = try request(
            "DELETE", OrcaCloudConfig.syncDeletePath,
            query: [URLQueryItem(name: "resource", value: "profiles"), URLQueryItem(name: "id", value: id)],
            accessToken: accessToken)
        let (status, data) = try await OrcaCloudHTTP.exchange(request, with: urlSession)
        guard (200..<300).contains(status) || status == 404 else {
            throw OrcaCloudHTTP.failure(status: status, data: data)
        }
    }

    /// `GET /api/v1/sync/pull` with no cursor: the account's complete
    /// profile set, as desktop's get_user_presets asks for it. The body is
    /// handed to the engine as is; an answer that is not a pull response is
    /// rejected there before anything changes.
    func pull(accessToken: String) async throws -> String {
        let request = try request("GET", OrcaCloudConfig.syncPullPath, accessToken: accessToken)
        let data = try await OrcaCloudHTTP.send(request, with: urlSession)
        guard let body = String(data: data, encoding: .utf8), !body.isEmpty else {
            throw OrcaCloudError.malformedResponse("the profile list is empty or not text")
        }
        return body
    }
}
