import Combine
import Network
import QuartzCore
import SwiftUI

enum PerformanceHUDPosition: String, CaseIterable {
    case topLeading, topTrailing, bottomLeading, bottomTrailing, toolbar

    var title: String {
        switch self {
        case .topLeading: "Oben links"
        case .topTrailing: "Oben rechts"
        case .bottomLeading: "Unten links"
        case .bottomTrailing: "Unten rechts"
        case .toolbar: "In der Fensterleiste"
        }
    }

    var overlayAlignment: Alignment? {
        switch self {
        case .topLeading: .topLeading
        case .topTrailing: .topTrailing
        case .bottomLeading: .bottomLeading
        case .bottomTrailing: .bottomTrailing
        case .toolbar: nil
        }
    }
}

@MainActor
struct PerformanceHUD: View {
    let session: AcceleratedGuestSession
    private let inToolbar: Bool
    @AppStorage("performancePingHost") private var pingHost = ""
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @StateObject private var network = ConnectionTiming()
    @State private var previous: (desktop: ObjectIdentifier, frames: Int, time: Double)?
    @State private var frameRate: Double?
    @State private var presentationGap: Double?
    @State private var displayDelay: Double?
    @State private var nextProbe: Double = 0

    private let ticks = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(session: AcceleratedGuestSession, inToolbar: Bool = false) {
        self.session = session
        self.inToolbar = inToolbar
    }

    var body: some View {
        HStack(spacing: inToolbar ? 6 : 14) {
            metric("Anzeige-FPS", frameRate.map(Self.frameRateReading))
                .help("Dargestellte Gastbilder pro Sekunde im Mac-Fenster.")
            metric("Bildabstand p95", presentationGap.map(milliseconds))
                .help("95. Perzentil der gemessenen Bildabstände im Mac-Fenster in den letzten zwei Sekunden.")
            metric("Mac-Ausgabelatenz", displayDelay.map(milliseconds))
                .help("Zeit vom vollständig empfangenen und dekodierten Gastbild bis zur sichtbaren Ausgabe im Mac-Fenster.")
            if !pingHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                metric("Mac-TCP-Aufbau", network.connectMilliseconds.map(milliseconds))
                    .help("Zeit für den Verbindungsaufbau vom Mac zum gewählten Ziel auf TCP-Port 443, einschließlich einer nötigen Namensauflösung.")
            }
        }
        .padding(.horizontal, inToolbar ? 2 : 12)
        .padding(.vertical, inToolbar ? 0 : 9)
        .background {
            if !inToolbar {
                let shape = RoundedRectangle(cornerRadius: 13)
                if reduceTransparency {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    shape.fill(.regularMaterial)
                }
            }
        }
        .overlay {
            if !inToolbar {
                RoundedRectangle(cornerRadius: 13).strokeBorder(.primary.opacity(0.13), lineWidth: 1)
            }
        }
        .accessibilityElement(children: .combine)
        .allowsHitTesting(inToolbar)
        .onAppear { sample() }
        .onReceive(ticks) { _ in sample() }
        .onChange(of: pingHost) { _, _ in
            network.reset()
            nextProbe = 0
        }
        .onDisappear { network.reset() }
    }

    private func metric(_ title: String, _ reading: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            Text(reading ?? "—")
                .font(.system(size: inToolbar ? 12 : 14, weight: .semibold)).monospacedDigit()
                .contentTransition(.identity)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func milliseconds(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0))) + " ms"
    }

    static func frameRateReading(_ rate: Double) -> String {
        if rate == 0 { return "Standbild" }
        if rate < 1 { return rate.formatted(.number.precision(.significantDigits(1...2))) }
        return rate.formatted(.number.precision(.fractionLength(0)))
    }

    private func sample() {
        guard let desktop = session.desktop, session.phase == .running else {
            previous = nil
            frameRate = nil
            presentationGap = nil
            displayDelay = nil
            network.reset()
            nextProbe = 0
            return
        }
        let now = CACurrentMediaTime()
        let stats = desktop.performance()
        let identity = ObjectIdentifier(desktop)
        if let previous, previous.desktop == identity, now > previous.time, stats.presentedFrames >= previous.frames {
            frameRate = Double(stats.presentedFrames - previous.frames) / (now - previous.time)
        } else {
            frameRate = nil
        }
        previous = (identity, stats.presentedFrames, now)
        presentationGap = stats.presentationGapP95Milliseconds
        displayDelay = stats.lastPresentation.map { now - $0 < 2 } == true ? stats.displayDelayMilliseconds : nil
        if now >= nextProbe {
            nextProbe = now + 8
            network.measure(host: pingHost)
        }
    }
}

@MainActor
private final class ConnectionTiming: ObservableObject {
    @Published private(set) var connectMilliseconds: Double?
    private var connection: NWConnection?
    private var timeout: Task<Void, Never>?
    private var token = UUID()

    func measure(host: String) {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, host.utf8.count <= 253,
              host.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 58 }) else {
            reset()
            return
        }
        cancelPending()
        let attempt = token
        let start = CACurrentMediaTime()
        let connection = NWConnection(host: NWEndpoint.Host(host), port: .https, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let elapsed = (CACurrentMediaTime() - start) * 1_000
                Task { @MainActor in self?.finish(attempt, milliseconds: elapsed) }
            case .failed, .cancelled:
                Task { @MainActor in self?.finish(attempt, milliseconds: nil) }
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .utility))
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.finish(attempt, milliseconds: nil)
        }
    }

    func reset() {
        cancelPending()
        connectMilliseconds = nil
    }

    private func finish(_ attempt: UUID, milliseconds: Double?) {
        guard attempt == token else { return }
        cancelPending()
        connectMilliseconds = milliseconds
    }

    private func cancelPending() {
        token = UUID()
        timeout?.cancel()
        timeout = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }
}
