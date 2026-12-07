import Foundation

public struct HeatLog {
    public let url: URL
    public var archive: URL { url.appendingPathExtension("1") }
    private let limit: Int
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(url: URL, limit: Int) {
        self.url = url
        self.limit = limit
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    public func recent(_ count: Int = 10) throws -> [HeatEvent] {
        let events = try lines(in: archive) + lines(in: url)
        var seen: Set<UUID> = []
        return events.reversed().filter { seen.insert($0.event.id).inserted }.prefix(count).map(\.event)
    }

    public func prune(before cutoff: Date) throws {
        for file in [url, archive] {
            let rows = try lines(in: file)
            let kept = rows.filter { $0.event.end >= cutoff }
            if kept.count != rows.count { try write(kept, to: file) }
        }
    }

    public var bytes: Int {
        [url, archive].reduce(0) { count, file in
            count + ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    public func save(_ event: HeatEvent) throws {
        var current = try lines(in: url)
        if let index = current.firstIndex(where: { $0.event.id == event.id }) {
            current[index] = (event, try encoder.encode(event))
        } else {
            var previous = try lines(in: archive)
            if let index = previous.firstIndex(where: { $0.event.id == event.id }) {
                previous[index] = (event, try encoder.encode(event))
                try write(capped(previous), to: archive)
                return
            }
            current.append((event, try encoder.encode(event)))
        }

        guard current.last?.data.count ?? 0 < limit else { throw CocoaError(.fileWriteOutOfSpace) }
        if size(of: current) > limit {
            let overflowing = current.dropLast()
            let previous = try lines(in: archive) + overflowing
            try write(capped(previous), to: archive)
            current = Array(current.suffix(1))
        }
        try write(current, to: url)
    }

    private typealias Line = (event: HeatEvent, data: Data)

    private func lines(in file: URL) throws -> [Line] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try Data(contentsOf: file).split(separator: 10).compactMap { line in
            let data = Data(line)
            return (try? decoder.decode(HeatEvent.self, from: data)).map { ($0, data) }
        }
    }

    private func size(of lines: [Line]) -> Int { lines.reduce(0) { $0 + $1.data.count + 1 } }

    private func capped(_ lines: [Line]) -> [Line] {
        var remaining = limit
        let newest = lines.reversed().prefix { line in
            remaining -= line.data.count + 1
            return remaining >= 0
        }
        return Array(newest.reversed())
    }

    private func write(_ lines: [Line], to file: URL) throws {
        var data = Data(capacity: size(of: lines))
        for line in lines {
            data.append(line.data)
            data.append(10)
        }
        try data.write(to: file, options: .atomic)
    }
}
