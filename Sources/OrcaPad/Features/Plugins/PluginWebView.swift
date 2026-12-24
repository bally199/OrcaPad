// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import SwiftUI
import UIKit
import WebKit

/// A web view with OrcaSlicer's `window.orca` for a plugin's own HTML: its
/// pages, windows and settings. The page may navigate to the plugin's local
/// server (that is how most build their interface); other links open in the
/// browser.
@MainActor
final class PluginWebView: WKWebView, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    enum Purpose {
        case page
        case window
        case settings(config: String)
    }

    /// kind ("message", "submit", "close", "save", "restore") and JSON.
    private let onCall: (String, String) -> Void

    init(purpose: Purpose, onCall: @escaping (String, String) -> Void) {
        self.onCall = onCall
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.websiteDataStore = .default()
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(
            source: Self.bridge(purpose), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController = controller
        super.init(frame: .zero, configuration: configuration)
        controller.add(WeakHandler(self), name: "orca")
        navigationDelegate = self
        uiDelegate = self
        isOpaque = false
        backgroundColor = .systemBackground
        scrollView.contentInsetAdjustmentBehavior = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ html: String) {
        loadHTMLString(html, baseURL: nil)
    }

    /// Delivers a value to window.orca.onMessage (or a new config).
    func post(_ json: String, function: String = "__orcaDispatch") {
        // U+2028/9 end a line in old JavaScript string rules; JSON allows them.
        let safe = json.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        evaluateJavaScript("window.\(function) && window.\(function)(\(safe));", completionHandler: nil)
    }

    private static func bridge(_ purpose: Purpose) -> String {
        var config = "{}"
        var isSettings = false
        if case .settings(let stored) = purpose {
            config = stored.isEmpty ? "{}" : stored
            isSettings = true
        }
        return """
        (function () {
          if (window.orca) return;
          var handlers = [], configHandlers = [], current = \(config);
          function send(kind, data) {
            window.webkit.messageHandlers.orca.postMessage(
              { kind: kind, data: JSON.stringify(data === undefined ? null : data) });
          }
          function call(list, value) {
            list.forEach(function (handler) { try { handler(value); } catch (e) { console.error(e); } });
          }
          window.orca = {
            postMessage: function (data) { send('message', data); },
            submit: function (data) { send('submit', data); },
            close: function () { send('close', null); },
            onMessage: function (cb) { if (typeof cb === 'function') handlers.push(cb); },
            onTheme: function (cb) {
              if (typeof cb !== 'function') return;
              var query = matchMedia('(prefers-color-scheme: dark)');
              query.addEventListener('change', function () { cb(query.matches ? 'dark' : 'light'); });
              cb(query.matches ? 'dark' : 'light');
            }
          };
          if (\(isSettings)) {
            window.orca.getConfig = function () { return current; };
            window.orca.saveConfig = function (config) { send('save', config); };
            window.orca.restoreDefaults = function () { send('restore', null); };
            window.orca.getContext = function () {
              return { scope: 'plugin', readOnly: false, hasPresetOverride: false };
            };
            window.orca.onConfig = function (cb) {
              if (typeof cb !== 'function') return;
              configHandlers.push(cb);
              try { cb(current); } catch (e) { console.error(e); }
            };
          }
          window.__orcaDispatch = function (value) { call(handlers, value); };
          window.__orcaConfig = function (value) { current = value; call(configHandlers, value); };
          var style = document.createElement('style');
          style.id = 'orca-host-theme-vars';
          style.textContent = ':root{color-scheme:light dark;--orca-bg:#ffffff;--orca-fg:#262e30;' +
            '--orca-muted:#6b6b6b;--orca-border:#d9d9d9;--orca-accent:#009688;--orca-accent-fg:#ffffff;' +
            '--orca-font:system-ui,-apple-system,sans-serif}' +
            '@media (prefers-color-scheme: dark){:root{--orca-bg:#2b2b2f;--orca-fg:#efeff0;' +
            '--orca-muted:#a5a5a9;--orca-border:#4a4a51}}';
          function insert() { (document.head || document.documentElement).prepend(style); }
          if (document.documentElement) insert(); else document.addEventListener('DOMContentLoaded', insert);
        })();
        """
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        onCall(kind, body["data"] as? String ?? "null")
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }
        if url.scheme == "about" || PluginStore.isLoopback(url) { return .allow }
        if navigationAction.targetFrame?.isMainFrame == false { return .allow }
        if ["http", "https"].contains(url.scheme) { await UIApplication.shared.open(url) }
        return .cancel
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            if PluginStore.isLoopback(url) { load(navigationAction.request) } else { UIApplication.shared.open(url) }
        }
        return nil
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo
    ) async {
        _ = await PluginDialogs.message(title: "", text: message, buttons: "ok")
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await PluginDialogs.message(title: "", text: message, buttons: "ok_cancel") == "ok"
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        reload()
    }

    /// WKUserContentController keeps its handlers; this breaks the cycle.
    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: PluginWebView?
        init(_ target: PluginWebView) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(controller, didReceive: message)
        }
    }
}

/// A window a plugin opened with orca.host.ui.create_window.
@MainActor
final class PluginWindowController: UINavigationController, UIAdaptivePresentationControllerDelegate {
    private let id: Int
    private weak var store: PluginStore?
    private var webView: PluginWebView?
    private var isClosed = false

    init(id: Int, title: String, html: String, store: PluginStore, size: CGSize) {
        self.id = id
        self.store = store
        let content = UIViewController()
        super.init(rootViewController: content)
        let webView = PluginWebView(purpose: .window) { [weak self] kind, json in
            guard let self else { return }
            if kind == "close" {
                self.close()
            } else {
                self.store?.windowMessage(self.id, event: kind, json: json)
            }
        }
        self.webView = webView
        content.view = webView
        content.title = title
        content.navigationItem.rightBarButtonItem = UIBarButtonItem(
            systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.close() })
        modalPresentationStyle = .formSheet
        preferredContentSize = size
        presentationController?.delegate = self
        webView.show(html)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func post(_ json: String) { webView?.post(json) }

    private func close() {
        finish()
        dismiss(animated: true)
    }

    private func finish() {
        guard !isClosed else { return }
        isClosed = true
        store?.windowMessage(id, event: "close")
    }

    /// window.close(), or the plugin stopped: desktop calls on_close for the
    /// first only; the host has already forgotten a stopped plugin's window.
    func closeFromPlugin() { close() }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish()
    }
}

/// A page a plugin adds to the top bar.
struct PluginPageView: View {
    let page: PluginPage
    @Environment(AppEnvironment.self) private var environment
    @State private var failure: String?
    @State private var web: PluginWebView?

    var body: some View {
        ZStack {
            DesktopTheme.canvasBackground
            if let web { WebHost(view: web) }
            if let failure {
                ContentUnavailableView {
                    Label("\(page.capability) did not open", systemImage: "puzzlepiece.extension")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { Task { await load() } }.buttonStyle(.borderedProminent)
                }
            }
        }
        .task(id: environment.plugins.generation) { await load() }
        .onDisappear { environment.plugins.pageSenders[page.id] = nil }
    }

    private func load() async {
        let store = environment.plugins
        failure = nil
        let view = web ?? PluginWebView(purpose: .page) { kind, json in
            if kind == "message" { store.send(json, to: page) }
        }
        web = view
        store.pageSenders[page.id] = { [weak view] json in view?.post(json) }
        do {
            view.show(try await store.page(page))
        } catch {
            failure = error.localizedDescription
        }
    }
}

struct WebHost: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
