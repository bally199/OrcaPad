// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation

/// The Orca Cloud profile-sync endpoint OrcaPad reads (desktop
/// OrcaCloudServiceAgent::sync_pull). Download only: nothing here writes to
/// the account.
struct OrcaCloudSyncClient: Sendable {
    private let urlSession: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpAdditionalHeaders = ["User-Agent": OrcaCloudConfig.userAgent]
        urlSession = URLSession(configuration: configuration)
    }

    /// `GET /api/v1/sync/pull` with no cursor: the account's complete
    /// profile set, as desktop's get_user_presets asks for it. The body is
    /// handed to the engine as is; an answer that is not a pull response is
    /// rejected there before anything changes.
    func pull(accessToken: String) async throws -> String {
        let text = OrcaCloudConfig.apiBase + OrcaCloudConfig.syncPullPath
        guard let url = URL(string: text) else { throw OrcaCloudError.invalidURL(text) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(OrcaCloudConfig.publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let data = try await OrcaCloudHTTP.send(request, with: urlSession)
        guard let body = String(data: data, encoding: .utf8), !body.isEmpty else {
            throw OrcaCloudError.malformedResponse("the profile list is empty or not text")
        }
        return body
    }
}
