// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import AuthenticationServices
import Observation
import os
import SwiftUI
import WebKit

/// One sign-in attempt on Orca Cloud's OWN login page (desktop
/// WebUserLoginDialog parity). Scoped web exception, like the printer page:
/// only the service's sign-in page is web content, so the account, terms
/// and provider choices are the service's, not a copy of them.
///
/// The page talks to its host through the `wx` script-message channel the
/// desktop web view provides. The commands answered here are desktop's:
/// - `get_login_cmd`: the page asks for the sign-in configuration
///   (auth address, client key, PKCE challenge, loopback redirect);
/// - `user_login`: the page signed in and hands the session over;
/// - `thirdparty_login`: the page asks for a browser (providers refuse
///   embedded web views); the answer returns to the loopback address;
/// - `get_localhost_url`, `new_webpage`: helpers of the same flow.
///
/// Main-actor confined; the web view's data store is not persistent, so
/// the page keeps nothing once the sheet closes.
@MainActor
@Observable
final class OrcaCloudLoginSession: NSObject {
    private static let logger = Logger(subsystem: "ie.duz.OrcaPad", category: "orca-cloud")
    private static let channel = "wx"

    let webView: WKWebView
    private(set) var isLoading = false
    private(set) var loadFailure: String?
    /// The page may only ever be the service's login site.
    private let pageHost: String
    private let authHost: String
    private let cloud: OrcaCloudStore
    private let pkce: OrcaCloudPKCE
    private var browserSession: ASWebAuthenticationSession?
    private var isClosed = false

    init(cloud: OrcaCloudStore, pkce: OrcaCloudPKCE) {
        self.cloud = cloud
        self.pkce = pkce
        pageHost = URL(string: OrcaCloudConfig.cloudBase)?.host?.lowercased() ?? ""
        authHost = URL(string: OrcaCloudConfig.authBase)?.host?.lowercased() ?? ""
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // Named honestly: the page and the service see OrcaPad, not desktop.
        configuration.applicationNameForUserAgent = "OrcaPad (unofficial OrcaSlicer client)"
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.configuration.userContentController.add(self, name: Self.channel)
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    func load() {
        var text = OrcaCloudConfig.cloudBase + OrcaCloudConfig.loginPath
        if let language = Locale.preferredLanguages.first,
           let encoded = language.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            text += "?lang=" + encoded
        }
        guard let url = URL(string: text) else {
            loadFailure = "invalid sign-in address: \(text)"
            return
        }
        loadFailure = nil
        webView.load(URLRequest(url: url))
    }

    /// Ends the attempt: closes the browser sheet if one is up and detaches
    /// the message channel (the content controller retains its handler).
    func close() {
        guard !isClosed else { return }
        isClosed = true
        cancelBrowser()
        webView.stopLoading()
        webView.configuration.userContentController
            .removeScriptMessageHandler(forName: Self.channel)
    }

    func cancelBrowser() {
        browserSession?.cancel()
        browserSession = nil
    }

    // MARK: Host commands

    private func handle(command: String, object: [String: Any]) {
        let data = object["data"] as? [String: Any] ?? [:]
        switch command {
        case "get_login_cmd":
            // Desktop build_login_cmd, minus the code verifier: the page
            // never needs it, so it stays in the app.
            post([
                "action": "login_config",
                "backend_url": OrcaCloudConfig.authBase,
                "apikey": OrcaCloudConfig.publishableKey,
                "pkce": [
                    "code_challenge": pkce.challenge,
                    "code_challenge_method": "S256",
                    "state": pkce.state,
                    "redirect_uri": pkce.redirectURI,
                ],
            ])
        case "user_login":
            cloud.completePageSignIn(data)
        case "thirdparty_login":
            guard let text = data["url"] as? String, let url = URL(string: text) else {
                Self.logger.error("thirdparty_login without a usable url")
                return
            }
            startBrowserSignIn(url)
        case "get_localhost_url":
            post([
                "command": "get_localhost_url",
                "response": [
                    "base_url": "http://localhost:\(pkce.port)",
                    "result": "success",
                ],
                "sequence_id": object["sequence_id"] as? String ?? "",
            ])
        case "new_webpage":
            guard let text = data["url"] as? String, let url = URL(string: text),
                  url.scheme?.lowercased() == "https" else { return }
            Task { await openExternally(url) }
        default:
            Self.logger.notice("unhandled page command \(command, privacy: .public)")
        }
    }

    /// Delivers `object` to the page as a `message` event, only while the
    /// page is the service's own (the target origin is checked by WebKit).
    private func post(_ object: [String: Any]) {
        let json: String
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            json = String(decoding: data, as: UTF8.self)
        } catch {
            Self.logger.error("could not encode a page message: \(String(reflecting: error), privacy: .public)")
            return
        }
        let script = "window.postMessage(\(json), '\(OrcaCloudConfig.cloudBase)')"
        webView.evaluateJavaScript(script) { _, error in
            if let error {
                OrcaCloudLoginSession.logger.error(
                    "page message failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// A third-party provider sign-in runs in the system browser sheet; the
    /// provider redirects it to the loopback address when it is done.
    private func startBrowserSignIn(_ url: URL) {
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == authHost else {
            loadFailure = "the sign-in page asked to open an address outside Orca Cloud; it was not opened"
            Self.logger.error("refused browser sign-in to \(url.host ?? "-", privacy: .public)")
            return
        }
        cancelBrowser()
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { _, _ in
            // Closed by the user or cancelled here once the loopback
            // address received the answer; either way nothing to read.
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        browserSession = session
        if !session.start() {
            browserSession = nil
            loadFailure = "the browser sign-in could not be opened"
        }
    }

    private func openExternally(_ url: URL) async {
        guard await UIApplication.shared.open(url) == false else { return }
        Self.logger.notice("system could not open \(url.absoluteString, privacy: .public)")
    }

    private func fail(_ error: any Error) {
        let nsError = error as NSError
        // A navigation superseded by a newer one was replaced, not failed.
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
        isLoading = false
        loadFailure = "\(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))"
    }
}

extension OrcaCloudLoginSession: WKScriptMessageHandler {
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        // Only the service's page itself (main frame, https, its host) may
        // ask for the sign-in configuration or hand a session over.
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame,
              origin.`protocol`.lowercased() == "https",
              origin.host.lowercased() == pageHost else {
            Self.logger.error("ignored a page message from \(origin.host, privacy: .public)")
            return
        }
        guard let text = message.body as? String else { return }
        let decoded: Any
        do {
            decoded = try JSONSerialization.jsonObject(with: Data(text.utf8))
        } catch {
            Self.logger.error("page message is not JSON")
            return
        }
        guard let object = decoded as? [String: Any],
              let command = object["command"] as? String else { return }
        handle(command: command, object: object)
    }
}

extension OrcaCloudLoginSession: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        fail(error)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        fail(error)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        // Frames inside the page (a captcha, say) load what the page asks.
        if navigationAction.targetFrame?.isMainFrame == false { return .allow }
        guard let url = navigationAction.request.url else { return .cancel }
        if url.scheme?.lowercased() == "https", url.host?.lowercased() == pageHost {
            return .allow
        }
        // The sheet shows the sign-in site only: a followed link (terms,
        // privacy) opens in Safari, anything else is refused.
        if navigationAction.navigationType == .linkActivated,
           url.scheme?.lowercased() == "https" {
            await openExternally(url)
        } else {
            Self.logger.error("blocked navigation to \(url.host ?? "-", privacy: .public)")
        }
        return .cancel
    }
}

extension OrcaCloudLoginSession: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // target="_blank" and window.open: never a nested in-app browser.
        if let url = navigationAction.request.url, url.scheme?.lowercased() == "https" {
            Task { await openExternally(url) }
        }
        return nil
    }
}

extension OrcaCloudLoginSession: @preconcurrency ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        webView.window ?? ASPresentationAnchor()
    }
}

/// SwiftUI host for the attempt's web view.
private struct OrcaCloudWebView: UIViewRepresentable {
    let session: OrcaCloudLoginSession

    func makeUIView(context: Context) -> WKWebView {
        session.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// The sign-in sheet: the service's login page, with OrcaPad's own notices
/// around it. It closes itself once the account is signed in.
struct OrcaCloudLoginSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @State private var login: OrcaCloudLoginSession?
    @State private var startFailure: String?

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Sign in to Orca Cloud")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        }
        .task { start() }
        .onDisappear {
            login?.close()
            environment.cloud.endSignIn()
        }
        .onChange(of: environment.cloud.isSignedIn) { _, signedIn in
            guard signedIn else { return }
            login?.cancelBrowser()
            dismiss()
        }
        .onChange(of: environment.cloud.notice) { _, notice in
            // A failed attempt must not leave the browser sheet covering it.
            if notice != nil { login?.cancelBrowser() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let login {
            ZStack {
                OrcaCloudWebView(session: login)
                if let failure = login.loadFailure {
                    ContentUnavailableView {
                        Label("Sign-in page unavailable", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Try again") { login.load() }
                            .buttonStyle(.borderedProminent)
                    }
                    .background(DesktopTheme.canvasBackground)
                } else if login.isLoading || environment.cloud.isWorking {
                    ProgressView()
                        .controlSize(.large)
                        .padding(18)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        } else if let startFailure {
            ContentUnavailableView {
                Label("Sign-in could not start", systemImage: "exclamationmark.triangle")
            } description: {
                Text(startFailure)
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let notice = environment.cloud.notice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
            }
            Text(
                "This is Orca Cloud's own sign-in page. OrcaPad is not the official " +
                "OrcaSlicer app; it keeps your session in this device's Keychain.")
                .foregroundStyle(.secondary)
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(DesktopTheme.barBackground)
    }

    private func start() {
        guard login == nil, startFailure == nil else { return }
        do {
            let pkce = try environment.cloud.beginSignIn()
            let session = OrcaCloudLoginSession(cloud: environment.cloud, pkce: pkce)
            session.load()
            login = session
        } catch {
            startFailure = error.localizedDescription
        }
    }
}
