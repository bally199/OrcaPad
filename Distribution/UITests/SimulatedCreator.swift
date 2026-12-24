// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation
import Network

/// The local HTTP API of a Creator 5 Pro that is printing, on 127.0.0.1:8898
/// (the simulator shares the Mac's network). Enough for a monitor to read.
final class SimulatedCreator: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "simulated creator")
    private let lock = NSLock()
    private var requests = 0

    var wasAsked: Bool { lock.withLock { requests > 0 } }

    init() throws {
        listener = try NWListener(using: .tcp, on: 8898)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, Data())
        }
        listener.start(queue: queue)
    }

    func stop() { listener.cancel() }

    private func read(_ connection: NWConnection, _ received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, ended, error in
            guard let self, error == nil else { return }
            let all = received + (data ?? Data())
            if let answer = self.answer(all) {
                connection.send(content: answer, completion: .contentProcessed { _ in connection.cancel() })
            } else if !ended {
                self.read(connection, all)
            }
        }
    }

    private func answer(_ request: Data) -> Data? {
        guard let end = request.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: request[..<end.lowerBound], encoding: .utf8) else { return nil }
        let length = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
        guard request.count >= end.upperBound + length else { return nil }
        lock.withLock { requests += 1 }
        let body = head.contains(" /detail ") ? Self.detail : #"{"code":0,"message":"Success","gcodeList":[]}"#
        return Data(("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n" + body).utf8)
    }

    private static let detail = """
    {"code":0,"message":"Success","detail":{"status":"printing","pid":41,"name":"Workshop","model":"Creator 5 Pro",\
    "firmwareVersion":"1.0.4","printFileName":"Benchy.gcode","printProgress":0.42,"printLayer":84,\
    "targetPrintLayer":200,"printDuration":1200,"estimatedTime":1700,"rightTemp":219.6,"rightTargetTemp":220,\
    "platTemp":59.8,"platTargetTemp":60,"lightStatus":"open","ipAddr":"127.0.0.1","macAddr":"00:11:22:33:44:55"}}
    """
}
