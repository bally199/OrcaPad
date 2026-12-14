// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import Observation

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

    private let status: StatusCenter
    private let client = OrcaCloudAuthClient()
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
        session = established
        account = established.account
        notice = nil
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
        session = nil
        account = nil
        do {
            try OrcaCloudKeychain.delete()
        } catch {
            status.report(.cloud, "Orca Cloud: \(error.localizedDescription)")
        }
    }

    private func fail(_ error: any Error) {
        notice = error.localizedDescription
        status.report(.cloud, "Orca Cloud: sign-in failed — \(error.localizedDescription)")
    }
}
