import Foundation

struct SteamQuitHandshake: Sendable {
    enum GuestState: String, Equatable, Sendable {
        case confirmed
        case notRunning = "not_running"
        case requestFailed = "request_failed"
        case timeout
        case unavailable
    }

    enum Outcome: Equatable, Sendable {
        case guest(GuestState, elapsedMilliseconds: UInt32)
        case unavailable, sendFailed, timedOut, cancelled

        var logLine: String {
            switch self {
            case let .guest(state, elapsed): "guest_\(state.rawValue) elapsed_ms=\(elapsed)"
            case .unavailable: "unavailable"
            case .sendFailed: "send_failed"
            case .timedOut: "host_timeout"
            case .cancelled: "cancelled"
            }
        }
    }

    let token: UInt32
    let deadline: ContinuousClock.Instant
    static let maximumWait: Duration = .seconds(6)
    static let pollingInterval: Duration = .milliseconds(100)
    static let capability = "SQS1\n"
    private static let readyLine = "STEAMINGAPPLE_PILOT_STEAM_QUIT_READY=SQS1"
    private static let resultPrefix = "STEAMINGAPPLE_PILOT_STEAM_QUIT_RESULT "
    private static let markerPrefix = "STEAMINGAPPLE_PILOT_STEAM_QUIT_"
    private static let journalPrefix = #"^\[ *[0-9]+\.[0-9]{6}\] sh\[[1-9][0-9]*\]: "#
    private static let resultReadLimit: UInt64 = 65_536
    private static let readinessReadLimit: UInt64 = 262_144

    static func packetWords(token: UInt32) -> [UInt32] { [0x3153_5153, token, 0, 0].map(\.littleEndian) }

    static func canRequest(running: Bool, firstFrame: Bool, steamLoading: Bool,
                           healthy: Bool, negotiatedFixture: Bool, stopping: Bool) -> Bool {
        running && firstFrame && !steamLoading && healthy && negotiatedFixture && !stopping
    }

    func outcome(now: ContinuousClock.Instant, cancelled: Bool, response: Outcome? = nil) -> Outcome? {
        if cancelled { return .cancelled }
        if now >= deadline { return .timedOut }
        return response
    }

    static func isReady(in data: Data, beginsOnNewline: Bool) -> Bool {
        markerLines(data, beginsOnNewline: beginsOnNewline).contains { $0 == readyLine }
    }

    func result(in data: Data, beginsOnNewline: Bool) -> Outcome? {
        for line in Self.markerLines(data, beginsOnNewline: beginsOnNewline) where line.hasPrefix(Self.resultPrefix) {
            let fields = line.dropFirst(Self.resultPrefix.count).split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 3, fields[0] == "token=\(token)", fields[1].hasPrefix("state="),
                  let state = GuestState(rawValue: String(fields[1].dropFirst(6))),
                  fields[2].hasPrefix("elapsed_ms="),
                  let elapsed = UInt32(fields[2].dropFirst(11)), fields[2] == "elapsed_ms=\(elapsed)" else { continue }
            return .guest(state, elapsedMilliseconds: elapsed)
        }
        return nil
    }

    func run(console: URL, ownerStopped: @Sendable () -> Bool, send: @Sendable (UInt32) -> Bool) async -> Outcome {
        let clock = ContinuousClock()
        func cancelled() -> Bool { Task.isCancelled || ownerStopped() }
        if let result = outcome(now: clock.now, cancelled: cancelled()) { return result }
        do {
            let file = try FileHandle(forReadingFrom: console)
            defer { try? file.close() }
            let end = try file.seekToEnd()
            let beginning = try Self.read(file, offset: 0, end: min(end, Self.readinessReadLimit))
            if !Self.isReady(in: beginning.data, beginsOnNewline: beginning.beginsOnNewline) {
                guard end > Self.readinessReadLimit else { return .unavailable }
                let tail = try Self.read(file, offset: end - Self.resultReadLimit, end: end)
                guard Self.isReady(in: tail.data, beginsOnNewline: tail.beginsOnNewline) else { return .unavailable }
            }
            let requestOffset = try file.seekToEnd()
            if let result = outcome(now: clock.now, cancelled: cancelled()) { return result }
            guard send(token) else { return .sendFailed }
            while true {
                if let result = outcome(now: clock.now, cancelled: cancelled()) { return result }
                let end = try file.seekToEnd()
                if end > requestOffset {
                    let offset = max(requestOffset, end - min(end, Self.resultReadLimit))
                    let tail = try Self.read(file, offset: offset, end: end)
                    let response = result(in: tail.data, beginsOnNewline: tail.beginsOnNewline)
                    if let result = outcome(now: clock.now, cancelled: cancelled(), response: response) { return result }
                }
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: Self.pollingInterval)))
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            return outcome(now: clock.now, cancelled: cancelled()) ?? .unavailable
        }
    }

    private static func read(_ file: FileHandle, offset: UInt64, end: UInt64) throws -> (data: Data, beginsOnNewline: Bool) {
        guard end > offset else { return (Data(), false) }
        let preceding = offset == 0 ? 0 : 1
        try file.seek(toOffset: offset - UInt64(preceding))
        let chunk = try file.read(upToCount: Int(end - offset) + preceding) ?? Data()
        if preceding == 0 { return (chunk, true) }
        return (Data(chunk.dropFirst()), chunk.first == 10)
    }

    private static func markerLines(_ data: Data, beginsOnNewline: Bool) -> [Substring] {
        let lines = data.split(separator: 10, omittingEmptySubsequences: false).dropLast()
        return lines.dropFirst(beginsOnNewline ? 0 : 1).compactMap { bytes in
            let line = bytes.last == 13 ? String(decoding: bytes.dropLast(), as: UTF8.self) : String(decoding: bytes, as: UTF8.self)
            if line.hasPrefix(markerPrefix) { return line[...] }
            // journald decorates the inherited guest service stdout on the kernel console.
            guard line.first == "[", line.contains(markerPrefix),
                  let decoration = line.range(of: journalPrefix, options: .regularExpression) else { return nil }
            let message = line[decoration.upperBound...]
            return message.hasPrefix(markerPrefix) ? message : nil
        }
    }
}
