import Foundation
import MacPulseCore

/// Each file update and read shares this queue, including final flushes on Quit.
final class HistoryStorage: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MacPulse.history", qos: .utility)
    private let events: HeatLog
    private let minutes: MinuteStore

    init(directory: URL, eventByteLimit: Int) {
        events = HeatLog(url: directory.appendingPathComponent("heatlog.jsonl"), limit: eventByteLimit)
        minutes = MinuteStore(directory: directory.appendingPathComponent("minutes", isDirectory: true))
    }

    func recent() throws -> [HeatEvent] { try queue.sync { try events.recent() } }

    func save(_ event: HeatEvent, completion: @escaping (Error?) -> Void) {
        queue.async {
            do { try self.events.save(event); completion(nil) }
            catch { completion(error) }
        }
    }

    func append(_ minute: MinuteSummary, completion: @escaping (Error?) -> Void) {
        queue.async {
            do {
                try self.minutes.append(minute)
                try self.minutes.boundSize()
                completion(nil)
            } catch { completion(error) }
        }
    }

    func prune(before cutoff: Date, completion: @escaping (Error?) -> Void) {
        queue.async {
            do {
                try self.events.prune(before: cutoff)
                try self.minutes.prune(before: cutoff)
                completion(nil)
            } catch { completion(error) }
        }
    }

    func loadEvents(_ completion: @escaping (Result<([HeatEvent], Int), Error>) -> Void) {
        queue.async {
            completion(Result { (try self.events.recent(.max), self.events.bytes) })
        }
    }

    func loadMinutes(in day: DateInterval, _ completion: @escaping (Result<[MinuteSummary], Error>) -> Void) {
        queue.async {
            completion(Result { try self.minutes.records(in: day) })
        }
    }

    func flush(_ minute: MinuteSummary?, event: HeatEvent?) {
        queue.sync {
            if let event { try? events.save(event) }
            if let minute {
                try? minutes.append(minute)
                try? minutes.boundSize()
            }
        }
    }
}
