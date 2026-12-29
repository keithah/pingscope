import Foundation
import PingScopeCore

@main
struct PingScopeExportValidate {
    static func main() async {
        do {
            try await validate()
        } catch {
            FileHandle.standardError.write(Data("Export validation failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func validate() async throws {
        let arguments = try ArgumentParser(arguments: Array(CommandLine.arguments.dropFirst()))
        try arguments.validateOptionValues()
        let databasePath = try arguments.requiredValue(after: "--db")
        let outputDirectoryPath = try arguments.requiredValue(after: "--output-dir")
        let hostID = try UUID(uuidString: arguments.requiredValue(after: "--host-id")).unwrap("Invalid --host-id")
        let displayName = arguments.value(after: "--name") ?? "Export Validation Host"
        let address = arguments.value(after: "--address") ?? "unknown"
        guard let method = PingMethod(rawValue: arguments.value(after: "--method") ?? "tcp") else {
            throw ValidationError("Invalid --method")
        }
        let port: UInt16?
        if let raw = arguments.value(after: "--port") {
            guard let parsed = UInt16(raw), parsed > 0 else { throw ValidationError("Invalid --port") }
            port = parsed
        } else {
            port = nil
        }
        let rangeSecondsValue: TimeInterval
        if arguments.has("--range-seconds") {
            guard let rawRangeSeconds = arguments.value(after: "--range-seconds"),
                  let parsedRangeSeconds = TimeInterval(rawRangeSeconds) else {
                throw ValidationError("Invalid or missing --range-seconds value")
            }
            rangeSecondsValue = parsedRangeSeconds
        } else {
            rangeSecondsValue = 3_600
        }
        guard rangeSecondsValue.isFinite, rangeSecondsValue > 0, rangeSecondsValue <= 31_536_000 else {
            throw ValidationError("Invalid --range-seconds: \(rangeSecondsValue)")
        }
        let rangeSeconds = rangeSecondsValue

        let databaseURL = URL(fileURLWithPath: databasePath)
        let outputDirectory = URL(fileURLWithPath: outputDirectoryPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let store = SQLiteHistoryStore(url: databaseURL)
        let since = Date().addingTimeInterval(-rangeSeconds)
        let first = await store.samples(hostID: hostID, since: since, limit: 1)
        guard !first.isEmpty else {
            throw ValidationError("No samples found for \(hostID) in the selected range")
        }

        let host = HostConfig(id: hostID, displayName: displayName, address: address, method: method, port: port)
        for format in HistoryExportFormat.allCases {
            let url = outputDirectory.appendingPathComponent("pingscope-export-smoke.\(format.fileExtension)")
            // A live database can gain or lose rows between formats. Use
            // each SQLite stream's own count to validate that file.
            let count = try await store.exportSamples(host: host, since: since, format: format, to: url, limit: 10_000)
            guard (1...10_000).contains(count) else {
                throw ValidationError("\(format.displayName) export returned \(count) samples")
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = attributes[.size] as? UInt64 ?? 0
            guard size > 0 else {
                throw ValidationError("\(format.displayName) export was empty")
            }
            let data = try Data(contentsOf: url)
            switch format {
            case .csv:
                // Count records outside quotes. Doubling a quote in a CSV
                // field toggles the state twice and preserves that field.
                var quoted = false
                var lines = 0
                for byte in data {
                    if byte == 34 { quoted.toggle() }
                    if byte == 10 && !quoted { lines += 1 }
                }
                guard !quoted, lines == count + 1 else {
                    throw ValidationError("CSV record count does not match the export")
                }
            case .text:
                let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
                guard let divider = lines.firstIndex(of: ""), divider > 0,
                      lines[divider - 1].trimmingCharacters(in: .whitespaces) == "Samples: \(count)",
                      lines.last == "", lines.count - divider - 2 == count else {
                    throw ValidationError("Text sample count or header does not match the export")
                }
            case .json:
                let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let exported = object?["samples"] as? [Any]
                guard exported?.count == count else {
                    throw ValidationError("JSON export sample count mismatch: \(exported?.count ?? -1) != \(count)")
                }
            }
            print("\(format.displayName): \(count) samples -> \(url.path)")
        }
    }
}

private struct ArgumentParser {
    private static let knownFlags: Set<String> = [
        "--db", "--output-dir", "--host-id", "--name", "--address", "--method",
        "--port", "--range-seconds",
    ]

    private let presentFlags: Set<String>
    private let optionValues: [String: String]
    private let flagsMissingValues: [String]

    init(arguments: [String]) throws {
        var present = Set<String>()
        var values: [String: String] = [:]
        var missing: [String] = []
        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            if let equals = token.firstIndex(of: "="),
               token.hasPrefix("--") {
                let flag = String(token[..<equals])
                if Self.knownFlags.contains(flag) {
                    present.insert(flag)
                    values[flag] = String(token[token.index(after: equals)...])
                    index += 1
                    continue
                }
            }
            if Self.knownFlags.contains(token) {
                present.insert(token)
                if index + 1 < arguments.count,
                   !arguments[index + 1].hasPrefix("--") {
                    values[token] = arguments[index + 1]
                    index += 2
                } else {
                    missing.append(token)
                    index += 1
                }
            } else {
                throw ValidationError("Unexpected argument: \(token)")
            }
        }
        presentFlags = present
        optionValues = values
        flagsMissingValues = missing
    }

    func validateOptionValues() throws {
        if let flag = flagsMissingValues.first {
            throw ValidationError("Missing value for \(flag)")
        }
    }

    func has(_ flag: String) -> Bool {
        presentFlags.contains(flag)
    }

    func value(after flag: String) -> String? {
        optionValues[flag]
    }

    func requiredValue(after flag: String) throws -> String {
        guard let value = value(after: flag), !value.isEmpty else {
            throw ValidationError("Missing required argument \(flag)")
        }
        return value
    }
}

private struct ValidationError: Error, CustomStringConvertible {
    var description: String

    init(_ description: String) {
        self.description = description
    }
}

private extension Optional {
    func unwrap(_ message: String) throws -> Wrapped {
        guard let value = self else {
            throw ValidationError(message)
        }
        return value
    }
}
