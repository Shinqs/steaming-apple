import AVFAudio
import Darwin
import Foundation

enum PilotAudio {
    private static let rate = GuestAudioPCM.rate
    private static let channels = GuestAudioPCM.channels
    private static let captureFrames = rate * 3 / 2

    private final class ConcurrentCheck: @unchecked Sendable {
        private let lock = NSLock()
        private var signal = false
        private var finished = false
        private var input: Result<[Double], Error>?

        var active: Bool { lock.withLock { signal && !finished } }
        var done: Bool { lock.withLock { finished } }
        var result: Result<[Double], Error>? { lock.withLock { input } }
        func soundStarted() { lock.withLock { signal = true } }
        func soundFinished() { lock.withLock { finished = true } }
        func record(_ input: Result<[Double], Error>) { lock.withLock { self.input = input } }
    }

    static func verify(_ runtime: AcceleratedGuestRuntime) throws {
        let stop = AcceleratedGuestStop()
        let stream = FrameStream(width: BootAssets.displayWidth, height: BootAssets.displayHeight, count: nil, format: .xrgb)
        let displayReader = DispatchGroup()
        defer {
            stop.request()
            _ = displayReader.wait(timeout: .now() + .seconds(2))
        }
        var verifiedWindows = 0
        try runtime.run(stop: stop, verifyAudio: { audio in
            try GuestAudioPCM.open(audio)
            try GuestAudioPCM.setReadTimeout(audio, seconds: 5)
            guard let pcm = try GuestAudioPCM.read(captureFrames * channels * 2, from: audio) else {
                throw PresenterFailure("Der SteamOS-Tontest endete vor dem Testsignal.")
            }
            verifiedWindows = try verifyOffline(pcm)
        }) { display, _, _ in
            try GuestAudioPCM.setReadTimeout(display, seconds: 5)
            displayReader.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { displayReader.leave() }
                _ = try? stream.consume(input: display.fileDescriptor, output: display.fileDescriptor) { _ in }
            }
        }
        print("STEAMINGAPPLE_PILOT_AUDIO=pass rate=\(rate) channels=\(channels) verified_windows=\(verifiedWindows) queue_ms=60 offline=1")
    }

    static func verifyTogether(_ runtime: AcceleratedGuestRuntime) throws {
        let stop = AcceleratedGuestStop()
        let resources = DispatchGroup()
        let display = DispatchGroup()
        let check = ConcurrentCheck()
        var verifiedWindows = 0
        defer {
            stop.request()
            _ = resources.wait(timeout: .now() + .seconds(2))
            _ = display.wait(timeout: .now() + .seconds(2))
        }
        try runtime.run(stop: stop, requiresInputTarget: true, verifyAudio: { audio in
            try GuestAudioPCM.open(audio)
            try GuestAudioPCM.setReadTimeout(audio, seconds: 5)
            guard let pcm = try GuestAudioPCM.read(captureFrames * channels * 2, from: audio) else {
                throw PresenterFailure("Der SteamOS-Tontest endete vor dem Testsignal.")
            }
            resources.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { resources.leave() }
                while !stop.isRequested, (try? GuestAudioPCM.read(GuestAudioPCM.packetBytes, from: audio)) != nil {}
            }
            do {
                verifiedWindows = try verifyOffline(pcm, onSound: { check.soundStarted() })
            } catch {
                check.soundFinished()
                throw error
            }
            check.soundFinished()
            guard display.wait(timeout: .now() + .seconds(2)) == .success,
                  let input = check.result else {
                throw PresenterFailure("Die gemeinsame Maus- und Tonmessung war unvollständig.")
            }
            _ = try input.get()
        }) { frames, input, console in
            display.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { display.leave() }
                check.record(Result {
                    try PilotInputLatency.collect(display: frames, input: input, console: console, prepareTextures: true,
                                                  active: { check.active }, finish: { check.done })
                })
            }
        }
        guard let times = try check.result?.get(), verifiedWindows > 0 else {
            throw PresenterFailure("Die gemeinsame Maus- und Tonmessung war unvollständig.")
        }
        PilotInputLatency.report(times, marker: "STEAMINGAPPLE_PILOT_AV_INPUT")
        print("STEAMINGAPPLE_PILOT_AV=pass verified_windows=\(verifiedWindows) queue_ms=60 textures=1 offline=1")
    }

    private static func verifyOffline(_ pcm: Data, onSound: (() -> Void)? = nil) throws -> Int {
        let format = try GuestAudioPCM.format()
        let framesPerPacket = AVAudioFrameCount(GuestAudioPCM.framesPerPacket)
        guard let render = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerPacket) else {
            throw PresenterFailure("Der Mac konnte das Testsignal nicht vorbereiten.")
        }
        let queue = try GuestAudioBuffers(format: format)
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: framesPerPacket)
        try engine.start()
        defer { engine.stop() }
        let packetSize = GuestAudioPCM.packetBytes
        func packet(_ start: Int) -> Data { Data(pcm[start..<(start + packetSize)]) }
        var availableBytes = 0
        for _ in 0..<GuestAudioBuffers.capacity {
            guard queue.schedule(packet(availableBytes), to: player) else {
                throw PresenterFailure("Die Audiowarteschlange nahm das Testsignal nicht an.")
            }
            availableBytes += packetSize
        }
        guard !queue.schedule(packet(availableBytes), to: player) else {
            throw PresenterFailure("Die Audiowarteschlange überschritt ihre Puffergrenze.")
        }
        player.play()
        var left = [Float]()
        var right = [Float]()
        var nextWindow = rate / 10
        var verified = 0
        let start = DispatchTime.now().uptimeNanoseconds
        while engine.manualRenderingSampleTime < captureFrames {
            if onSound != nil {
                let hostTime = start + UInt64(engine.manualRenderingSampleTime * 1_000_000_000 / AVAudioFramePosition(rate))
                let now = DispatchTime.now().uptimeNanoseconds
                if now < hostTime { Thread.sleep(forTimeInterval: Double(hostTime - now) / 1_000_000_000) }
            }
            guard try engine.renderOffline(framesPerPacket, to: render) == .success,
                  render.frameLength > 0, let output = render.floatChannelData else {
                throw PresenterFailure("Der Mac konnte das Testsignal nicht offline rendern.")
            }
            left.append(contentsOf: UnsafeBufferPointer(start: output[0], count: Int(render.frameLength)))
            right.append(contentsOf: UnsafeBufferPointer(start: output[1], count: Int(render.frameLength)))
            if left.count >= nextWindow {
                let range = (nextWindow - rate / 10)..<nextWindow
                let low = strength(left[range], frequency: 440)
                let high = strength(right[range], frequency: 880)
                if low > 0.015 && high > 0.015 && low > 5 * strength(left[range], frequency: 880)
                    && high > 5 * strength(right[range], frequency: 440) {
                    verified += 1
                    if verified == 1 { onSound?() }
                }
                nextWindow += rate / 10
            }
            if availableBytes < pcm.count {
                let data = packet(availableBytes)
                let deadline = DispatchTime.now() + .milliseconds(250)
                while !queue.schedule(data, to: player) {
                    guard DispatchTime.now() < deadline else {
                        throw PresenterFailure("Ein gerenderter Audiopuffer wurde nicht freigegeben.")
                    }
                    Thread.sleep(forTimeInterval: 0.001)
                }
                availableBytes += packetSize
            }
        }
        guard verified >= 3 else { throw PresenterFailure("Die erwarteten Töne sind nicht auf beiden Kanälen angekommen.") }
        return verified
    }

    private static func strength(_ signal: ArraySlice<Float>, frequency: Double) -> Double {
        let step = 2 * Double.pi * frequency / Double(rate)
        var sine = 0.0
        var cosine = 0.0
        for (sample, value) in signal.enumerated() {
            let phase = Double(sample) * step
            sine += Double(value) * sin(phase)
            cosine += Double(value) * cos(phase)
        }
        return hypot(sine, cosine) / Double(signal.count)
    }
}
