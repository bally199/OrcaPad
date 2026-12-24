// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import Observation
import OrcaBridge

/// The Orca Cloud account: who is signed in, the sign-in attempt in
/// progress, and the session kept in the Keychain between launches.
///
/// The flow is desktop's (OrcaCloudServiceAgent + WebUserLoginDialog): the
/// service's own login page runs in a web view and either signs in itself
/// and hands the session over, or sends the user to a browser for a
/// third-party provider, whose answer comes back to a loopback address and
/// is exchanged for the session here.
@MainActor
@Observable
final class OrcaCloudStore {
    private(set) var account: OrcaCloudAccount?
    private(set) var isWorking = false
    /// Why the last sign-in, refresh or sign-out did not go as asked.
    private(set) var notice: String?

    /// Where the download of the account's presets stands.
    enum SyncPhase: Equatable {
        case idle
        case working
        case done(EnginePresets.CloudPullReport, at: Date)
        case failed(String)
    }
    private(set) var sync: SyncPhase = .idle

    /// Called after the signed-in account changed (sign-in, sign-out, a
    /// session the server ended): the app switches the preset folder.
    var onAccountChanged: (@MainActor (OrcaCloudAccount?) async -> Void)?

    private let status: StatusCenter
    private let client = OrcaCloudAuthClient()
    private let syncClient = OrcaCloudSyncClient()
    private let loopback = OrcaCloudLoopbackServer()
    /// The live session (access token in memory only); nil while signed out
    /// or while the stored session has not been refreshed yet (offline).
    private var session: OrcaCloudSession?
    private var attempt: OrcaCloudPKCE?

    var isSignedIn: Bool { account != nil }

    init(status: StatusCenter) {
        self.status = status
    }

    // MARK: Launch

    /// Who was signed in, read from the Keychain with no network: the app
    /// needs it before it loads presets, because the account decides which
    /// preset folder is shown. `restore()` then brings the session to life.
    func loadStoredAccount() {
        do {
            account = try OrcaCloudKeychain.load()?.account
        } catch {
            status.report(.cloud, "Orca Cloud: \(error.localizedDescription)")
        }
    }

    /// Restores the stored session: the account shows at once (so being
    /// offline does not sign anyone out, as on desktop), then the refresh
    /// token is exchanged for a live session.
    func restore() async {
        let stored: OrcaCloudStoredSecret?
        do {
            stored = try OrcaCloudKeychain.load()
        } catch {
            status.report(.cloud, "Orca Cloud: \(error.localizedDescription)")
            return
        }
        guard let stored else {
            status.report(.cloud, "Orca Cloud: signed out")
            return
        }
        account = stored.account
        guard !stored.refreshToken.isEmpty else {
            status.report(.cloud, "Orca Cloud: signed in (no refresh token stored)")
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            let refreshed = try await client.refresh(refreshToken: stored.refreshToken)
            establish(refreshed, previousRefreshToken: stored.refreshToken)
        } catch let error as OrcaCloudError where error.isRejection {
            // The server refused the stored session: it is over.
            clearLocalSession()
            notice = "Your Orca Cloud session has ended. Sign in again."
            status.report(.cloud, "Orca Cloud: session ended — \(error.localizedDescription)")
        } catch {
            // Not reached, or a server fault: the account stays; the next
            // launch tries again.
            status.report(.cloud, "Orca Cloud: offline — \(error.localizedDescription)")
        }
    }

    // MARK: Sign-in attempt

    /// Starts one sign-in attempt: fresh PKCE values and the loopback
    /// endpoint a browser sign-in returns to. `endSignIn()` ends it.
    func beginSignIn() throws -> OrcaCloudPKCE {
        endSignIn()
        let port = OrcaCloudLoopbackServer.choosePort()
        let pkce = try OrcaCloudPKCE.make(port: port)
        loopback.onCallback = { [weak self] callback in
            Task { await self?.completeBrowserSignIn(callback) }
        }
        loopback.onFailure = { [weak self] message in
            self?.fail(OrcaCloudError.listener(message))
        }
        try loopback.start(port: port)
        attempt = pkce
        notice = nil
        return pkce
    }

    func endSignIn() {
        loopback.stop()
        loopback.onCallback = nil
        loopback.onFailure = nil
        attempt = nil
    }

    /// The login page's `user_login` message (desktop change_user): either
    /// the session itself, after the page signed in with email and password,
    /// or an auth code to exchange.
    func completePageSignIn(_ data: [String: Any]) {
        guard let attempt else {
            fail(OrcaCloudError.stateMismatch)
            return
        }
        let state = data["state"] as? String ?? ""
        if let code = data["code"] as? String, !code.isEmpty {
            let callback = OrcaCloudLoopbackServer.Callback(code: code, state: state)
            Task { await completeBrowserSignIn(callback) }
            return
        }
        guard state == attempt.state else {
            fail(OrcaCloudError.stateMismatch)
            return
        }
        do {
            establish(try OrcaCloudSession.parse(data), previousRefreshToken: "")
        } catch {
            fail(error)
        }
    }

    /// The browser came back to the loopback address with an auth code
    /// (desktop exchange_auth_code): the state must be this attempt's.
    private func completeBrowserSignIn(_ callback: OrcaCloudLoopbackServer.Callback) async {
        guard let attempt, callback.state == attempt.state else {
            fail(OrcaCloudError.stateMismatch)
            return
        }
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let exchanged = try await client.exchange(
                code: callback.code, verifier: attempt.verifier)
            establish(exchanged, previousRefreshToken: "")
        } catch {
            fail(error)
        }
    }

    // MARK: Sign-out

    /// Ends the session on this device and, when a live session exists,
    /// revokes it on the server (desktop user_logout).
    func signOut() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        var revoked = false
        if let session {
            do {
                try await client.logout(
                    accessToken: session.accessToken, refreshToken: session.refreshToken)
                revoked = true
            } catch {
                status.report(
                    .cloud,
                    "Orca Cloud: the server did not confirm the sign-out — \(error.localizedDescription)")
            }
        }
        clearLocalSession()
        notice = revoked
            ? nil
            : "Signed out on this device. The server could not be told, so the old session " +
              "stays valid there until it expires."
        if revoked { status.report(.cloud, "Orca Cloud: signed out") }
    }

    // MARK: Session state

    private func establish(_ new: OrcaCloudSession, previousRefreshToken: String) {
        // A token answer without a refresh token keeps the one that earned it.
        let refreshToken = new.refreshToken.isEmpty ? previousRefreshToken : new.refreshToken
        let established = OrcaCloudSession(
            account: new.account,
            accessToken: new.accessToken,
            refreshToken: refreshToken,
            expiresAt: new.expiresAt
        )
        let previousAccount = account?.userID
        session = established
        account = established.account
        notice = nil
        accountDidChange(from: previousAccount)
        do {
            try OrcaCloudKeychain.save(OrcaCloudStoredSecret(
                refreshToken: refreshToken, account: established.account))
            status.report(.cloud, "Orca Cloud: signed in as \(established.account.title)")
        } catch {
            notice = "Signed in, but the session could not be saved on this device, " +
                "so you will be asked again next launch: \(error.localizedDescription)"
            status.report(.cloud, "Orca Cloud: signed in; \(error.localizedDescription)")
        }
    }

    private func clearLocalSession() {
        let previousAccount = account?.userID
        session = nil
        account = nil
        sync = .idle
        pending = []
        uploads = [:]
        accountDidChange(from: previousAccount)
        do {
            try OrcaCloudKeychain.delete()
        } catch {
            status.report(.cloud, "Orca Cloud: \(error.localizedDescription)")
        }
    }

    private func accountDidChange(from previous: String?) {
        guard previous != account?.userID else { return }
        let current = account
        Task { await self.onAccountChanged?(current) }
    }

    // MARK: Profile sync

    /// Presets changed here since the last sync, and what happened to the
    /// ones an upload was tried for.
    private(set) var pending: [EnginePresets.CloudUpload] = []
    enum UploadState: Equatable {
        case working
        case conflict
        case deletedInCloud
        case failed(String)
    }
    private(set) var uploads: [String: UploadState] = [:]

    func setPending(_ list: [EnginePresets.CloudUpload], conflicts: [EnginePresets.CloudPullReport.Profile] = []) {
        pending = list
        uploads = uploads.filter { id, _ in list.contains { $0.id == id } }
        for upload in list where conflicts.contains(where: { $0.name == upload.name && $0.type == upload.type }) {
            uploads[upload.id] = .conflict
        }
    }

    func setUpload(_ state: UploadState?, for id: String) { uploads[id] = state }

    /// One sync at a time; false when one is already running.
    func beginSync() -> Bool {
        if sync == .working { return false }
        sync = .working
        return true
    }

    func finishSync(_ report: EnginePresets.CloudPullReport) {
        sync = .done(report, at: Date())
        let changed = report.added.count + report.updated.count + report.removed.count
        status.report(
            .cloud,
            "Orca Cloud: presets synced — \(report.received) in the account, " +
                "\(changed) changed here, \(report.skipped.count) not loaded"
        )
    }

    func failSync(_ message: String) {
        sync = .failed(message)
        status.report(.cloud, "Orca Cloud: preset sync failed — \(message)")
    }

    /// The body of the account's `sync/pull` (its complete profile set).
    func pullProfiles() async throws -> String {
        let client = syncClient
        return try await authorized { try await client.pull(accessToken: $0) }
    }

    func push(_ upload: EnginePresets.CloudUpload, force: Bool) async throws -> OrcaCloudPushOutcome {
        let client = syncClient
        return try await authorized { try await client.push(upload, force: force, accessToken: $0) }
    }

    func deleteProfile(id: String) async throws {
        let client = syncClient
        try await authorized { try await client.delete(id: id, accessToken: $0) }
    }

    /// Runs a request with the live access token. One the server refuses is
    /// refreshed once and the request repeated (desktop resolve_unauthorized).
    private func authorized<Value: Sendable>(
        _ request: @Sendable (String) async throws -> Value
    ) async throws -> Value {
        let token = try await freshAccessToken()
        do {
            return try await request(token)
        } catch let error as OrcaCloudError where error.isUnauthorized {
            return try await request(try await refreshSession())
        }
    }

    /// The live access token, refreshed first when it is missing or due
    /// within the desktop's refresh window.
    private func freshAccessToken() async throws -> String {
        if let session {
            guard let expiresAt = session.expiresAt else { return session.accessToken }
            if expiresAt.timeIntervalSinceNow > OrcaCloudConfig.refreshSkew {
                return session.accessToken
            }
        }
        return try await refreshSession()
    }

    /// Exchanges the refresh token for a new session (it rotates on every
    /// use). A refusal ends the session, as at launch.
    private func refreshSession() async throws -> String {
        var refreshToken = session?.refreshToken ?? ""
        if refreshToken.isEmpty {
            refreshToken = try OrcaCloudKeychain.load()?.refreshToken ?? ""
        }
        guard !refreshToken.isEmpty else { throw OrcaCloudError.notSignedIn }
        do {
            let refreshed = try await client.refresh(refreshToken: refreshToken)
            establish(refreshed, previousRefreshToken: refreshToken)
            return refreshed.accessToken
        } catch let error as OrcaCloudError where error.isRejection {
            clearLocalSession()
            notice = "Your Orca Cloud session has ended. Sign in again."
            throw error
        }
    }

    private func fail(_ error: any Error) {
        notice = error.localizedDescription
        status.report(.cloud, "Orca Cloud: sign-in failed — \(error.localizedDescription)")
    }
}
