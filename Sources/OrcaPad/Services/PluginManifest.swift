// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors

import Foundation

/// The header of a single-file plugin: an inline script metadata block
/// (PEP 723) with a [tool.orcaslicer.plugin] table, as OrcaSlicer reads it.
struct PluginManifest: Equatable, Sendable {
    var name = ""
    var version = ""
    var author = ""
    var description = ""
    var dependencies: [String] = []

    enum ReadError: LocalizedError {
        case notAPlugin
        case dependencies([String])
        case notText

        var errorDescription: String? {
            switch self {
            case .notAPlugin:
                return "This file is not an OrcaSlicer plugin: it has no plugin header."
            case .dependencies(let names):
                return "This plugin needs extra Python packages (\(names.joined(separator: ", "))), "
                    + "which OrcaPad cannot install."
            case .notText:
                return "This file is not a Python plugin."
            }
        }
    }

    init(source: Data) throws {
        guard let text = String(data: source, encoding: .utf8) else { throw ReadError.notText }
        var inBlock = false
        var found = false
        var table = ""
        var pendingList: String?
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false).prefix(400) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !inBlock {
                if line == "# /// script" { inBlock = true }
                continue
            }
            if line == "# ///" { break }
            guard line.hasPrefix("#") else { break }
            let content = line.dropFirst().trimmingCharacters(in: .whitespaces)
            if let open = pendingList {
                pendingList = open + content
            } else if content.hasPrefix("[") {
                table = content.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                if table == "tool.orcaslicer.plugin" { found = true }
                continue
            } else if let equals = content.firstIndex(of: "=") {
                let key = content[..<equals].trimmingCharacters(in: .whitespaces)
                let value = content[content.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                if table.isEmpty, key == "dependencies" {
                    pendingList = value
                } else if table == "tool.orcaslicer.plugin" {
                    set(key, Self.string(value))
                }
            }
            if let list = pendingList, list.contains("]") {
                dependencies = Self.strings(in: list)
                pendingList = nil
            }
        }
        guard found, !name.isEmpty else { throw ReadError.notAPlugin }
        guard dependencies.isEmpty else { throw ReadError.dependencies(dependencies) }
    }

    private mutating func set(_ key: String, _ value: String) {
        switch key {
        case "name": name = value
        case "version": version = value
        case "author": author = value
        case "description": description = value
        default: break
        }
    }

    private static func string(_ value: String) -> String { strings(in: value).first ?? "" }

    /// The quoted strings of a TOML value.
    private static func strings(in value: String) -> [String] {
        var result: [String] = []
        var current: String?
        var quote: Character = "\""
        var escaped = false
        for character in value {
            guard let open = current else {
                if character == "\"" || character == "'" { quote = character; current = "" }
                if character == "#" { break }
                continue
            }
            if escaped {
                current = open + String(character == "n" ? "\n" : character)
                escaped = false
            } else if character == "\\", quote == "\"" {
                escaped = true
            } else if character == quote {
                result.append(open)
                current = nil
            } else {
                current = open + String(character)
            }
        }
        return result
    }
}
