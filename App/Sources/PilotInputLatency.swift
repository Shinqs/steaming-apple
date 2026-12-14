import Darwin
import Foundation
import QuartzCore

enum PilotInputLatency {
    private struct Sample {
        let action: GuestPointerPacket.Action
        let x: UInt32
        let y: UInt32
        let rgb: UInt32

        var packet: GuestPointerPacket { GuestPointerPacket(action: action, x: x, y: y) }
    }

    private enum Complete: Error { case observed }

    static func verify(_ runtime: AcceleratedGuestRuntime,
                       displayMode: AcceleratedDisplayMode = .standard) throws {
        let stop = AcceleratedGuestStop()
        var times = [Double]()
        let useDamage = displayMode == .sharp || displayMode == .qhd
        try runtime.run(stop: stop, displayMode: displayMode,
                        compactHeartbeat: useDamage, damageRectangles: useDamage,
                        requiresInputTarget: true) { display, input, console in
            defer { stop.request() }
            times = try collect(display: display, input: input, console: console, displayMode: displayMode)
        }
        report(times, marker: "STEAMINGAPPLE_PILOT_INPUT")
    }

    static func verifyRelative(_ runtime: AcceleratedGuestRuntime,
                               displayMode: AcceleratedDisplayMode = .standard) throws {
        guard runtime.supportsRelativeMouse else {
            throw PresenterFailure("Der relative Eingabetest braucht die SAR1-Testumgebung.")
        }
        let stop = AcceleratedGuestStop()
        var times = [Double]()
        try runtime.run(stop: stop, displayMode: displayMode, compactHeartbeat: true, damageRectangles: true,
                        requiresInputTarget: true) { display, input, console in
            defer { stop.request() }
            times = try collect(display: display, input: input, console: console,
                                displayMode: displayMode, relativeMouse: true)
        }
        report(times, marker: "STEAMINGAPPLE_PILOT_RELATIVE_INPUT")
    }

    static func collect(display: FileHandle, input: FileHandle, console: URL,
                        displayMode: AcceleratedDisplayMode = .standard, prepareTextures: Bool = false,
                        relativeMouse: Bool = false, active: () -> Bool = { true },
                        finish: () -> Bool = { true }) throws -> [Double] {
        let steps = [
            Sample(action: .move, x: 120, y: 120, rgb: 0xe93f57),
            Sample(action: .move, x: 160, y: 150, rgb: 0x3ed6a2),
            Sample(action: .move, x: 200, y: 180, rgb: 0x579aff),
            Sample(action: .leftDown, x: 240, y: 210, rgb: 0xefa939),
        ]
        let expected = steps.count * 8
        let width = displayMode.width
        let offset = (24 * width + 24) * 4
        let stream = FrameStream(width: width, height: displayMode.height, count: nil, format: .xrgb)
        let renderer = prepareTextures ? try MetalSurface(width: width, height: stream.height, frames: FrameMailbox(), format: .xrgb) : nil
        var times = [Double]()
        let relay = try GuestPointerRelay(descriptor: input.fileDescriptor, retaining: input)
        try GuestAudioPCM.setReadTimeout(display, seconds: 3)
        let start = CACurrentMediaTime()
        var sentAt: CFTimeInterval?
        var position = (x: UInt32(119), y: UInt32(119))
        var primed = !relativeMouse

        func sendRelativeButton(_ action: GuestPointerPacket.Action) throws {
            guard let packet = GuestRelativePointerPacket(action: action) else {
                throw PresenterFailure("Die relative Mausaktion ist für den Eingabetest ungültig.")
            }
            relay.send(packet)
        }

        func sendNext() throws {
            let step = steps[times.count % steps.count]
            sentAt = CACurrentMediaTime()
            if relativeMouse {
                let dx = Int16(Int(step.x) - Int(position.x))
                let dy = Int16(Int(step.y) - Int(position.y))
                relay.send(GuestRelativePointerPacket(dx: dx, dy: dy))
                position = (step.x, step.y)
                if step.action == .leftDown { try sendRelativeButton(.leftDown) }
            } else {
                relay.send(step.packet)
            }
        }
        do {
            try stream.consume(input: display.fileDescriptor, output: display.fileDescriptor) { frame in
                if relativeMouse && !frame.usesDamageRectangles {
                    throw PresenterFailure("Der relative Eingabetest braucht den SAG3-Bildkanal.")
                }
                _ = renderer?.prepare(frame)
                if times.count == expected {
                    if finish() { throw Complete.observed }
                    return
                }
                let bytes = frame.pixels
                let pixel = (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 1]) << 8) | UInt32(bytes[offset])
                guard let sent = sentAt else {
                    if frame.receivedAt - start > 10 { throw PresenterFailure("Die Mausprüffläche war nicht rechtzeitig bereit.") }
                    if (frame.usesDamageRectangles || frame.sequence >= 120), pixel == 0x202020, active() {
                        if primed {
                            try sendNext()
                        } else {
                            // Set the starting position off the first trigger, then use deltas only.
                            relay.send(GuestPointerPacket(action: .move, x: position.x, y: position.y))
                            primed = true
                        }
                    }
                    return
                }
                guard active() else { throw PresenterFailure("Das Testsignal endete vor der letzten Mausreaktion.") }
                let step = steps[times.count % steps.count]
                let interval = frame.receivedAt - sent
                if interval > 2 { throw PresenterFailure("Der Gast hat auf eine Mauseingabe nicht reagiert.") }
                guard interval >= 0, pixel == step.rgb else { return }
                times.append(interval * 1_000)
                if step.action == .leftDown {
                    if relativeMouse {
                        try sendRelativeButton(.leftUp)
                    } else {
                        relay.send(GuestPointerPacket(action: .leftUp, x: step.x, y: step.y))
                    }
                }
                if times.count < expected { try sendNext() }
            }
        } catch Complete.observed {
            // The next frame gives the final button release time to cross the input socket.
        }
        let proof = try readAcceleratedGuestConsole(console)
        guard times.count == expected, proof.contains("STEAMINGAPPLE_PILOT_INPUT_SAMPLE=\(expected)") else {
            throw PresenterFailure("Die Mausprüffläche hat nicht alle Eingaben bestätigt.")
        }
        return times
    }

    static func report(_ times: [Double], marker: String) {
        let sorted = times.sorted()
        guard let maximum = sorted.last else { return }
        let p50 = sorted[Int(ceil(Double(sorted.count) * 0.50)) - 1]
        let p95 = sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
        let line = marker + String(format: "=pass samples=%d p50_ms=%.2f p95_ms=%.2f max_ms=%.2f\n", sorted.count, p50, p95, maximum)
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}
