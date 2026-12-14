import Foundation

enum PilotSteamAudio {
    private final class Result: @unchecked Sendable {
        private let lock = NSLock()
        private var frames = 0
        private var multirowRectangles = 0
        private var steamReady = false
        private var audioReceivedAt: DispatchTime?
        private var completed = false
        private var failure: String?

        func recordFrame(_ frame: DesktopFrame, steamReady: Bool) {
            lock.withLock {
                frames += 1
                if case let .rectangle(region) = frame.change,
                   region.height > 1, region.width < BootAssets.displayWidth {
                    multirowRectangles += 1
                }
                self.steamReady = self.steamReady || steamReady
                if frames >= 120 && self.steamReady, let audioReceivedAt, DispatchTime.now() < audioReceivedAt + .seconds(1) {
                    completed = true
                }
            }
        }

        func recordAudio() { lock.withLock { audioReceivedAt = .now() } }
        func fail(_ error: Error) { lock.withLock { failure = failure ?? error.localizedDescription } }

        var status: (complete: Bool, frames: Int, multirowRectangles: Int, error: String?) {
            lock.withLock { (completed, frames, multirowRectangles, failure) }
        }
    }

    static func verify(_ runtime: AcceleratedGuestRuntime, startupView: SteamStartupView = .desktop,
                       memoryMode: AcceleratedMemoryMode = .automatic) throws {
        let stop = AcceleratedGuestStop()
        let result = Result()
        let displayReader = DispatchGroup()
        let milestone = startupView == .gaming ? "gaming" : "signin"
        defer {
            stop.request()
            _ = displayReader.wait(timeout: .now() + .seconds(2))
        }
        try runtime.run(stop: stop, startupView: startupView, memoryMode: memoryMode,
                        compactHeartbeat: true, damageRectangles: true,
                        receiveAudio: { stream, stop in
            do {
                try GuestAudioPCM.open(stream)
                try GuestAudioPCM.setReadTimeout(stream, seconds: 5)
                while !stop.isRequested {
                    guard try GuestAudioPCM.read(4 * GuestAudioPCM.packetBytes, from: stream) != nil else {
                        throw PresenterFailure("Der Tonkanal wurde vor dem Ende der Steam-Prüfung geschlossen.")
                    }
                    result.recordAudio()
                }
            } catch {
                if !stop.isRequested { result.fail(error) }
            }
        }) { display, _, console in
            try GuestAudioPCM.setReadTimeout(display, seconds: 5)
            let stream = FrameStream(width: BootAssets.displayWidth, height: BootAssets.displayHeight, count: nil, format: .xrgb)
            displayReader.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    displayReader.leave()
                    stop.request()
                }
                var checkAt = DispatchTime.now()
                let deadline = checkAt + .seconds(40)
                var steamReady = false
                do {
                    try stream.consume(input: display.fileDescriptor, output: display.fileDescriptor) { frame in
                        let now = DispatchTime.now()
                        if now >= checkAt && !steamReady {
                            steamReady = (try? readAcceleratedGuestConsole(console))?
                                .contains("STEAMINGAPPLE_PILOT_STEAM=\(milestone)") == true
                            checkAt = now + .seconds(1)
                        }
                        result.recordFrame(frame, steamReady: steamReady)
                        let status = result.status
                        if status.complete { stop.request(); return }
                        if let error = status.error { throw PresenterFailure(error) }
                        if now >= deadline { throw PresenterFailure("Steam-Fenster und Tonkanal waren nicht gleichzeitig verfügbar.") }
                    }
                } catch {
                    if !stop.isRequested { result.fail(error) }
                }
            }
        }
        let status = result.status
        guard status.complete && status.error == nil else {
            throw PresenterFailure(status.error ?? "Der gemeinsame Starttest für Steam und Ton war unvollständig.")
        }
        print("STEAMINGAPPLE_PILOT_STEAM_AUDIO=pass frames=\(status.frames) steam_\(milestone)=1 pcm_handshake=1 offline=1 multirow_rectangles=\(status.multirowRectangles)")
    }
}
