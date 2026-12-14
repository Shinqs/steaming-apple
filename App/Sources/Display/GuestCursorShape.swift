import AppKit
import Darwin

struct GuestCursorShape: Sendable {
    let width: Int
    let height: Int
    let hotX: Int
    let hotY: Int
    let serial: UInt32
    let pixels: Data

    @MainActor
    func cursor() -> NSCursor? {
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return NSCursor(image: NSImage(cgImage: image, size: NSSize(width: width, height: height)),
                        hotSpot: NSPoint(x: hotX, y: hotY))
    }

    private static let imageWord: UInt32 = 0x3153_4353 // SCS1
    private static let limit = 128

    static func verifyHello(from descriptor: Int32) throws {
        var deadline: UInt64?
        let hello = try readBytes(16, from: descriptor, deadline: &deadline)
        guard hello == Data([0x53, 0x43, 0x48, 0x31] + Array(repeating: 0, count: 12)) else {
            throw PresenterFailure("Der SteamOS-Cursorkanal wurde nicht angekündigt.")
        }
    }

    static func read(from descriptor: Int32) throws -> GuestCursorShape? {
        var deadline: UInt64?
        let header = try readBytes(16, from: descriptor, deadline: &deadline)
        let (magic, width, height, hotX, hotY, serial) = header.withUnsafeBytes { bytes in
            (UInt32(littleEndian: bytes.loadUnaligned(as: UInt32.self)),
             Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt16.self))),
             Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 6, as: UInt16.self))),
             Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt16.self))),
             Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 10, as: UInt16.self))),
             UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 12, as: UInt32.self)))
        }
        guard magic == imageWord else { throw PresenterFailure("Ungültiger SteamOS-Cursor.") }
        if width == 0, height == 0, hotX == 0, hotY == 0, serial == 0 { return nil }
        guard (1...limit).contains(width), (1...limit).contains(height), hotX < width, hotY < height else {
            throw PresenterFailure("Ungültige SteamOS-Cursorgröße.")
        }
        let pixels = try readBytes(width * height * 4, from: descriptor, deadline: &deadline)
        return GuestCursorShape(width: width, height: height, hotX: hotX, hotY: hotY, serial: serial, pixels: pixels)
    }

    private static func readBytes(_ count: Int, from descriptor: Int32, deadline: inout UInt64?) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            guard let start = bytes.baseAddress else { throw PresenterFailure("Daten für SteamOS-Cursor fehlen.") }
            var offset = 0
            while offset < count {
                var wait: Int32 = -1
                if let deadline {
                    let now = DispatchTime.now().uptimeNanoseconds
                    guard now < deadline else { throw PresenterFailure("SteamOS-Cursor ist unvollständig.") }
                    wait = Int32((deadline - now + 999_999) / 1_000_000)
                }
                var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&poller, 1, wait)
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0 else { throw PresenterFailure("SteamOS-Cursor ist unvollständig.") }
                let received = Darwin.recv(descriptor, start + offset, count - offset, MSG_DONTWAIT)
                if received < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard received > 0 else { throw PresenterFailure("SteamOS-Cursorverbindung wurde geschlossen.") }
                if deadline == nil { deadline = DispatchTime.now().uptimeNanoseconds + 500_000_000 }
                offset += received
            }
        }
        return data
    }
}

final class GuestCursorFeed: @unchecked Sendable {
    private typealias Delivery = @MainActor @Sendable (GuestCursorShape?) -> Void
    private let input: FileHandle
    private let lock = NSLock()
    private var latest: GuestCursorShape?
    private var scheduled = false
    private var stopped = false

    init(input: FileHandle) { self.input = input }

    func start(onReady: @escaping @Sendable () -> Void,
               onShape: @escaping @MainActor @Sendable (GuestCursorShape?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                try GuestCursorShape.verifyHello(from: input.fileDescriptor)
                guard !lock.withLock({ stopped }) else { return }
                onReady()
                while !lock.withLock({ stopped }) {
                    offer(try GuestCursorShape.read(from: input.fileDescriptor), onShape: onShape)
                }
            } catch {
                offer(nil, onShape: onShape)
            }
        }
    }

    // The owner subsequently shuts down the shared input socket to wake an idle reader.
    func stop() { lock.withLock { stopped = true; latest = nil } }

    private func offer(_ shape: GuestCursorShape?, onShape: @escaping Delivery) {
        let needsDelivery = lock.withLock {
            guard !stopped else { return false }
            latest = shape
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        guard needsDelivery else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let (stopped, image) = self.lock.withLock {
                let result = (self.stopped, self.latest)
                self.latest = nil
                self.scheduled = false
                return result
            }
            if !stopped { onShape(image) }
        }
    }
}
