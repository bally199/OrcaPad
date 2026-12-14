// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import Network
import os

/// The loopback HTTP endpoint a browser sign-in returns to (desktop
/// HttpServer::auth_handle_request): the provider redirects the browser to
/// `http://localhost:<port>/callback?code=…&orca_state=…`, this reads the
/// code and state and answers with a small "you can return" page.
///
/// It accepts connections from this device only (loopback interface), lives
/// for one sign-in attempt and is stopped as soon as the attempt ends.
///
/// Main-actor confined: the listener and its connections run on the main
/// dispatch queue and hop into the actor with `MainActor.assumeIsolated`
/// (the handlers fire on the queue they were started on).
@MainActor
final class OrcaCloudLoopbackServer {
    struct Callback: Sendable, Equatable {
        let code: String
        let state: String
    }

    private static let logger = Logger(subsystem: "ie.duz.OrcaPad", category: "orca-cloud")

    private var listener: NWListener?
    private var connections: [NWConnection] = []
    /// Called once per `/callback` request that carries a code.
    var onCallback: ((Callback) -> Void)?
    /// Called when the listener stops working after it started.
    var onFailure: ((String) -> Void)?

    /// The first free port of desktop's three candidates (41172…41174), so
    /// the redirect address is one the service already expects.
    static func choosePort() -> UInt16 {
        let base = OrcaCloudConfig.loopbackPort
        for port in [base, base + 1, base + 2] where isPortAvailable(port) {
            return port
        }
        return base
    }

    private static func isPortAvailable(_ port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var reuse: Int32 = 1
        setsockopt(
            descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse,
            socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    func start(port: UInt16) throws {
        stop()
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw OrcaCloudError.listener("port \(port) is not usable")
        }
        let parameters = NWParameters.tcp
        // This device only: never reachable from the network.
        parameters.requiredInterfaceType = .loopback
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: endpointPort)
        } catch {
            throw OrcaCloudError.listener(error.localizedDescription)
        }
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                if case .failed(let error) = state {
                    OrcaCloudLoopbackServer.logger.error("loopback listener failed: \(error.localizedDescription, privacy: .public)")
                    self.stop()
                    self.onFailure?(error.localizedDescription)
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                self?.accept(connection)
            }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for connection in connections { connection.cancel() }
        connections.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) {
            [weak self] data, _, _, _ in
            MainActor.assumeIsolated {
                guard let self else {
                    connection.cancel()
                    return
                }
                self.respond(to: data, on: connection)
            }
        }
    }

    private func respond(to data: Data?, on connection: NWConnection) {
        let callback = data.flatMap { OrcaCloudLoopbackServer.parseCallback($0) }
        let response: Data
        if callback != nil {
            response = OrcaCloudLoopbackServer.httpResponse(
                status: "200 OK",
                title: "Sign-in received",
                message: "You can return to OrcaPad. This page can be closed.")
        } else {
            response = OrcaCloudLoopbackServer.httpResponse(
                status: "404 Not Found",
                title: "Nothing here",
                message: "This address only receives the Orca Cloud sign-in for OrcaPad.")
        }
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
        connections.removeAll { $0 === connection }
        if let callback { onCallback?(callback) }
    }

    /// `GET /callback?code=…&orca_state=…` (desktop reads `orca_state`
    /// first, then `state`). Anything else is not a sign-in answer.
    nonisolated static func parseCallback(_ data: Data) -> Callback? {
        guard let text = String(data: data, encoding: .utf8),
              let requestLine = text.split(whereSeparator: \.isNewline).first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET",
              let components = URLComponents(string: "http://localhost" + String(parts[1])),
              components.path == OrcaCloudConfig.loopbackPath else { return nil }
        func value(_ name: String) -> String {
            components.queryItems?.first { $0.name == name }?.value ?? ""
        }
        let code = value("code")
        guard !code.isEmpty else { return nil }
        let orcaState = value("orca_state")
        return Callback(code: code, state: orcaState.isEmpty ? value("state") : orcaState)
    }

    nonisolated private static func httpResponse(
        status: String, title: String, message: String
    ) -> Data {
        let body = """
        <!doctype html><html><head><meta charset="utf-8">\
        <meta name="viewport" content="width=device-width, initial-scale=1">\
        <title>\(title)</title>\
        <style>body{font-family:-apple-system,sans-serif;background:#26262a;color:#eee;\
        margin:48px 24px;text-align:center}h2{color:#4db6ac}</style></head>\
        <body><h2>\(title)</h2><p>\(message)</p></body></html>
        """
        let header = "HTTP/1.1 \(status)\r\n" +
            "Content-Type: text/html; charset=utf-8\r\n" +
            "Content-Length: \(body.utf8.count)\r\n" +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n\r\n"
        return Data((header + body).utf8)
    }
}
