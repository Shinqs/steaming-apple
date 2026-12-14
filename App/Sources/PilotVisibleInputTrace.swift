import AppKit
import QuartzCore

final class PilotVisibleInputTrace: @unchecked Sendable {
    private struct Sample {
        let tag: UInt32
        let color: UInt32
        let started: Double
        var received: Double?
        var shown: Double?
    }

    private let lock = NSLock()
    private var ready = false
    private var sample: Sample?

    func beginSample(tag: UInt32, color: UInt32, at start: Double) {
        lock.withLock { sample = Sample(tag: tag, color: color, started: start) }
    }

    var presentationTime: Double? { lock.withLock { sample?.shown } }

    func tag(for frame: DesktopFrame) -> UInt32? {
        let offset = (24 * BootAssets.displayWidth + 24) * 4
        // The compact damage protocol warms up with one full frame and sends
        // only heartbeats while the input target is idle.
        guard (frame.usesDamageRectangles || frame.sequence >= 120),
              frame.pixels.count >= offset + 3 else { return nil }
        let bytes = frame.pixels
        let color = UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset])
        return lock.withLock {
            if color == 0x202020 { ready = true }
            guard let active = sample, active.shown == nil, active.color == color,
                  frame.receivedAt >= active.started else { return nil }
            if active.received == nil { sample?.received = frame.receivedAt }
            return active.tag
        }
    }

    func presented(_ tag: UInt32, _ time: Double) {
        lock.withLock {
            guard let active = sample, active.tag == tag, active.shown == nil,
                  let received = active.received, time.isFinite, time > 0, time >= received else { return }
            sample?.shown = time
        }
    }

    @MainActor
    func run(view: GuestPointerView, frames: FrameMailbox) async {
        do {
            try await wait(seconds: 15) {
                self.lock.withLock { self.ready } && frames.didPresentFrame && view.window?.isKeyWindow == true
            }
            let points = [(120, 120, UInt32(0xe93f57)), (160, 150, UInt32(0x3ed6a2)),
                          (200, 180, UInt32(0x579aff)), (240, 210, UInt32(0xefa939))]
            var timings = [Double]()
            for index in 0..<32 {
                let tag = UInt32(index + 1)
                let (x, y, color) = points[index % points.count]
                let click = index % points.count == points.count - 1
                let event = try self.event(click ? .leftMouseDown : .mouseMoved, in: view, x: x, y: y)
                let start = CACurrentMediaTime()
                beginSample(tag: tag, color: color, at: start)
                if click { view.mouseDown(with: event) } else { view.mouseMoved(with: event) }
                try await wait(seconds: 2) { self.presentationTime != nil }
                guard let shown = presentationTime else { throw PresenterFailure("Sichtbare Eingaberückmeldung fehlt.") }
                timings.append((shown - start) * 1_000)
                if click { view.mouseUp(with: try self.event(.leftMouseUp, in: view, x: x, y: y)) }
            }
            PilotInputLatency.report(timings, marker: "STEAMINGAPPLE_PILOT_VISIBLE_INPUT")
        } catch is CancellationError {
            return
        } catch {
            fputs("STEAMINGAPPLE_PILOT_VISIBLE_INPUT=failed\n", stderr)
        }
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    @MainActor
    private func wait(seconds: Double, _ complete: () -> Bool) async throws {
        let end = CACurrentMediaTime() + seconds
        while !complete() {
            guard CACurrentMediaTime() < end else { throw PresenterFailure("Sichtbare Eingaberückmeldung fehlt.") }
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
    }

    @MainActor
    private func event(_ type: NSEvent.EventType, in view: GuestPointerView, x: Int, y: Int) throws -> NSEvent {
        let width = CGFloat(BootAssets.displayWidth), height = CGFloat(BootAssets.displayHeight)
        let scale = min(view.bounds.width / width, view.bounds.height / height)
        let dy = (CGFloat(y) + 0.5 - height / 2) * scale
        let point = NSPoint(x: view.bounds.midX + (CGFloat(x) + 0.5 - width / 2) * scale,
                            y: view.bounds.midY + (view.isFlipped ? dy : -dy))
        guard scale.isFinite, scale > 0, let window = view.window, window.isKeyWindow,
              window.occlusionState.contains(.visible),
              let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: type == .mouseMoved ? 0 : 1, pressure: 0) else {
            throw PresenterFailure("Das Messfenster ist nicht aktiv.")
        }
        return event
    }
}
