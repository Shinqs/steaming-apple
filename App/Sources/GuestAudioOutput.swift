import AVFAudio
import Darwin
import Foundation

enum GuestAudioPCM {
    static let rate = 48_000
    static let channels = 2
    static let framesPerPacket = 480
    static let packetBytes = framesPerPacket * channels * 2
    private static let header = Data([83, 65, 85, 49, 0x80, 0xbb, 0, 0, 2, 0, 0, 0, 16, 0, 0, 0])

    static func open(_ file: FileHandle) throws {
        try setReadTimeout(file, seconds: 5)
        guard try read(header.count, from: file) == header else {
            throw PresenterFailure("SteamOS meldet ein ungültiges Audioformat.")
        }
        try setReadTimeout(file, seconds: 0)
    }

    static func setReadTimeout(_ file: FileHandle, seconds: Int) throws {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        guard setsockopt(file.fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                         socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw PresenterFailure("Der SteamOS-Empfang konnte nicht eingerichtet werden.")
        }
    }

    static func read(_ count: Int, from file: FileHandle) throws -> Data? {
        var result = Data(capacity: count)
        while result.count < count {
            guard let chunk = try file.read(upToCount: count - result.count), !chunk.isEmpty else {
                if result.isEmpty { return nil }
                throw PresenterFailure("Der SteamOS-Tonkanal endete mitten in einem Datenblock.")
            }
            result.append(chunk)
        }
        return result
    }

    static func format() throws -> AVAudioFormat {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(channels)) else {
            throw PresenterFailure("Der Mac unterstützt das SteamOS-Audioformat nicht.")
        }
        return format
    }
}

final class GuestAudioBuffers: @unchecked Sendable {
    // Six 10-ms buffers bound this queue to 60 ms, in addition to output-device latency.
    static let capacity = 6
    private let lock = NSLock()
    private let buffers: [AVAudioPCMBuffer]
    private var available = Array(0..<GuestAudioBuffers.capacity)

    init(format: AVAudioFormat) throws {
        buffers = try (0..<Self.capacity).map { _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(GuestAudioPCM.framesPerPacket)),
                  buffer.floatChannelData != nil else {
                throw PresenterFailure("Der Mac konnte die Audiopuffer nicht anlegen.")
            }
            buffer.frameLength = AVAudioFrameCount(GuestAudioPCM.framesPerPacket)
            return buffer
        }
    }

    @discardableResult
    func schedule(_ pcm: Data, to player: AVAudioPlayerNode) -> Bool {
        guard pcm.count == GuestAudioPCM.packetBytes, let slot = lock.withLock({ available.popLast() }) else { return false }
        let buffer = buffers[slot]
        guard let samples = buffer.floatChannelData else {
            release(slot)
            return false
        }
        pcm.withUnsafeBytes { raw in
            for frame in 0..<GuestAudioPCM.framesPerPacket {
                for channel in 0..<GuestAudioPCM.channels {
                    let offset = (frame * GuestAudioPCM.channels + channel) * 2
                    let value = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self))
                    samples[channel][frame] = Float(value) / 32_768
                }
            }
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in self?.release(slot) }
        return true
    }

    private func release(_ slot: Int) { lock.withLock { available.append(slot) } }
}

enum GuestAudioOutput {
    static func play(_ connection: FileHandle, stop: AcceleratedGuestStop) throws {
        guard !stop.isRequested else { return }
        try GuestAudioPCM.open(connection)
        guard !stop.isRequested else { return }
        let format = try GuestAudioPCM.format()
        let buffers = try GuestAudioBuffers(format: format)
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        defer { engine.stop() }
        player.play()
        while !stop.isRequested, let packet = try GuestAudioPCM.read(GuestAudioPCM.packetBytes, from: connection) {
            guard !stop.isRequested else { return }
            // Keep reading the guest socket even when the player queue is full.
            buffers.schedule(packet, to: player)
        }
    }
}
