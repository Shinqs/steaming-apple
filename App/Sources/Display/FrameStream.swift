import Accelerate
import Darwin
import Foundation
import QuartzCore

struct FrameRectangle: Equatable, Sendable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

enum FrameChange: Equatable, Sendable {
    case full
    case rectangle(FrameRectangle)
    case unchanged
}

struct DesktopFrame: Sendable {
    let sequence: UInt32
    let pixels: Data
    let receivedAt: CFTimeInterval
    let captureMilliseconds: Double
    var inputTag: UInt32? = nil
    var applicationSignature: UInt64? = nil
    var repeatedRawSequence: UInt32? = nil
    var usesDamageRectangles = false
    var change: FrameChange = .full
    var directSource: TextureLease? = nil
}

enum FrameFormat: UInt32 {
    case rgba = 0
    case xrgb = 1
}

struct FrameStream {
    let width: Int
    let height: Int
    let count: Int?
    let format: FrameFormat

    private static let frameMagic = Data("SAG1".utf8)
    private static let heartbeatMagic = Data("SAG2".utf8)
    private static let rectangleMagic = Data("SAG3".utf8)
    private static let packedMagic = Data("SAG4".utf8)
    private static let ackMagic = Data("SAA1".utf8)
    private static let packedRequest = Data("SAA4".utf8)
    private static let sharedReplayRequest = Data("SNA5".utf8)
    private static let packedBGR: UInt32 = 2
    private static let sharedXRGB: UInt32 = 3
    private static let packedRows = 64
    private static let rectangleHeaderSize = 16

    @discardableResult
    func consume(input: Int32 = STDIN_FILENO, output outputDescriptor: Int32 = STDOUT_FILENO, stopAfter: Int? = nil,
                 acknowledgeBeforeDelivery: Bool = false, requestPackedFullFrames: Bool = false,
                 borrowFullFrame: (() -> TextureLease?)? = nil,
                 beforeAcknowledgement: ((UInt32) -> Void)? = nil,
                 sharedSlot: SharedFrameSlot? = nil,
                 accept: (DesktopFrame) throws -> Void) throws -> Int {
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (size, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard width > 0, height > 0, !pixelOverflow, !byteOverflow, size <= Int(UInt32.max) else {
            throw PresenterFailure("Bildabmessungen liegen außerhalb des gültigen Bereichs.")
        }
        var received = 0
        var streamMagic: Data?
        var previousPixels: Data?
        var previousDirect: TextureLease?
        var previousSequence: UInt32 = 0
        var packingRequested = false
        var packedScratch = Data()
        var sharedDisabled = false
        let acceptsShared = format == .xrgb && width == SharedFrameSlot.width && height == SharedFrameSlot.height
        while count != received {
            let header = try read(count: 32, from: input, allowEOF: true)
            if header.isEmpty {
                guard count == nil else { throw PresenterFailure("Bildverbindung wurde vorzeitig beendet.") }
                return received
            }
            guard received < Int(UInt32.max) else { throw PresenterFailure("Bildnummer liegt außerhalb des gültigen Bereichs.") }
            let sequence = UInt32(received + 1)
            let magic = header.prefix(4)
            let packedSwitch = packingRequested && sequence == 2 && streamMagic == Self.rectangleMagic &&
                magic == Self.packedMagic
            let packedVersion = magic == Self.packedMagic && (packedSwitch || streamMagic == Self.packedMagic)
            let supportsRectangles = magic == Self.rectangleMagic || packedVersion
            let supportsHeartbeat = magic == Self.heartbeatMagic || supportsRectangles
            let payloadLength = Int(header.integer(at: 16) as UInt32)
            let wireFormat: UInt32 = header.integer(at: 20)
            let raw = wireFormat == format.rawValue
            let packedFull = packedVersion && wireFormat == Self.packedBGR && payloadLength == pixelCount * 3
            let sharedFull = acceptsShared && sharedSlot != nil && !sharedDisabled &&
                streamMagic == Self.rectangleMagic && magic == Self.rectangleMagic &&
                wireFormat == Self.sharedXRGB && payloadLength == 0
            let fullFrame = (raw && payloadLength == size) || packedFull || sharedFull
            let repeatsPixels = raw && supportsHeartbeat && payloadLength == 0
            let rectangle = raw && supportsRectangles && payloadLength > Self.rectangleHeaderSize && payloadLength < size
            let captureTime: UInt64 = header.integer(at: 24)
            guard magic == Self.frameMagic || supportsHeartbeat,
                  streamMagic == nil || streamMagic == magic || packedSwitch,
                  header.integer(at: 4) == sequence,
                  header.integer(at: 8) == UInt32(width),
                  header.integer(at: 12) == UInt32(height),
                  fullFrame || ((repeatsPixels || rectangle) && previousPixels != nil),
                  captureTime <= 5_500_000_000 else {
                throw PresenterFailure("Ungültiger Frame-Header bei Bild \(sequence).")
            }
            let pixels: Data
            let directSource: TextureLease?
            let change: FrameChange
            if fullFrame {
                func populate(_ output: UnsafeMutableRawBufferPointer) throws {
                    if sharedFull, let sharedSlot {
                        do {
                            try sharedSlot.copy(sequence: sequence, into: output)
                            return
                        } catch {
                            sharedDisabled = true
                            sharedSlot.select(enabled: false)
                        }
                        try writeAcknowledgement(Self.sharedReplayRequest, sequence: sequence, output: outputDescriptor)
                        let replay = try read(count: 32, from: input)
                        guard replay.prefix(4) == Self.rectangleMagic,
                              replay.integer(at: 4) == sequence,
                              replay.integer(at: 8) == UInt32(width),
                              replay.integer(at: 12) == UInt32(height),
                              replay.integer(at: 16) == UInt32(size),
                              replay.integer(at: 20) == format.rawValue,
                              replay.integer(at: 24) == captureTime else {
                            throw PresenterFailure("Ungültige Rohbild-Wiederholung bei Bild \(sequence).")
                        }
                        // Fully overwrite the borrowed slot before giving it to the renderer.
                    }
                    try readFull(into: output, packed: packedFull, scratch: &packedScratch, from: input)
                }
                if let lease = borrowFullFrame?(), let buffer = lease.writableBuffer, buffer.length >= size {
                    let start = buffer.contents()
                    try populate(UnsafeMutableRawBufferPointer(start: start, count: size))
                    // Snapshots may outlive rendering. Their final reference also keeps this slot leased.
                    pixels = Data(bytesNoCopy: start, count: size, deallocator: .custom { [lease] _, _ in
                        withExtendedLifetime(lease) {}
                    })
                    directSource = lease
                } else {
                    // A shared read can fail after modifying its destination. Keep the prior baseline intact.
                    let recycle = !sharedFull && supportsRectangles && previousDirect == nil
                    var image = (recycle ? previousPixels : nil) ?? Data(count: size)
                    if !sharedFull { previousPixels = nil }
                    try image.withUnsafeMutableBytes { try populate($0) }
                    pixels = image
                    directSource = nil
                }
                change = .full
            } else if var baseline = previousPixels {
                if rectangle {
                    // Data's uniqueness cannot account for GPU readers of the same Metal buffer.
                    if previousDirect != nil { baseline = baseline.withUnsafeBytes { Data($0) } }
                    previousPixels = nil
                    change = .rectangle(try applyRectangle(length: payloadLength, to: &baseline, sequence: sequence, input: input))
                    directSource = nil
                } else {
                    change = .unchanged
                    directSource = previousDirect
                }
                pixels = baseline
            } else {
                throw PresenterFailure("Grundbild fehlt bei Bild \(sequence).")
            }
            streamMagic = magic
            if supportsHeartbeat && !repeatsPixels {
                previousPixels = pixels
                previousDirect = directSource
                previousSequence = sequence
            }
            let frame = DesktopFrame(sequence: sequence, pixels: pixels, receivedAt: CACurrentMediaTime(),
                                     captureMilliseconds: Double(captureTime) / 1_000_000,
                                     repeatedRawSequence: repeatsPixels ? previousSequence : nil,
                                     usesDamageRectangles: supportsRectangles, change: change, directSource: directSource)
            let askForPacking = requestPackedFullFrames && sequence == 1 && format == .xrgb &&
                magic == Self.rectangleMagic && fullFrame
            let acknowledgeEarly = acknowledgeBeforeDelivery && supportsRectangles && fullFrame
            if !acknowledgeEarly { try accept(frame) }
            beforeAcknowledgement?(sequence)
            if acceptsShared && sequence == 1 && magic == Self.rectangleMagic && raw && fullFrame && !askForPacking {
                sharedSlot?.select(enabled: true)
            }
            try writeAcknowledgement(askForPacking ? Self.packedRequest : Self.ackMagic,
                                     sequence: sequence, output: outputDescriptor)
            if acknowledgeEarly { try accept(frame) }
            packingRequested = packingRequested || askForPacking
            received += 1
            if count == nil && received == stopAfter { return received }
        }
        guard try read(count: 1, from: input, allowEOF: true).isEmpty else {
            throw PresenterFailure("Unerwartete Daten nach dem letzten Bild.")
        }
        return received
    }

    private func writeAcknowledgement(_ magic: Data, sequence: UInt32, output: Int32) throws {
        var ack = magic
        var littleEndian = sequence.littleEndian
        withUnsafeBytes(of: &littleEndian) { ack.append(contentsOf: $0) }
        try write(ack, to: output)
    }

    private func readFull(into image: UnsafeMutableRawBufferPointer, packed: Bool,
                          scratch: inout Data, from descriptor: Int32) throws {
        guard packed else {
            _ = try read(into: image, from: descriptor, allowEOF: false)
            return
        }
        let sourceStride = width * 3
        let imageStride = width * 4
        let scratchSize = min(height, Self.packedRows) * sourceStride
        if scratch.count != scratchSize { scratch = Data(count: scratchSize) }
        try scratch.withUnsafeMutableBytes { scratchBytes in
            guard let imageStart = image.baseAddress, let scratchStart = scratchBytes.baseAddress else {
                throw PresenterFailure("Bildspeicher fehlt.")
            }
            for row in Swift.stride(from: 0, to: height, by: Self.packedRows) {
                let rows = min(Self.packedRows, height - row)
                let input = UnsafeMutableRawBufferPointer(start: scratchStart, count: rows * sourceStride)
                _ = try read(into: input, from: descriptor, allowEOF: false)
                var source = vImage_Buffer(data: scratchStart, height: vImagePixelCount(rows),
                                           width: vImagePixelCount(width), rowBytes: sourceStride)
                var destination = vImage_Buffer(data: imageStart + row * imageStride, height: vImagePixelCount(rows),
                                                width: vImagePixelCount(width), rowBytes: imageStride)
                // This conversion keeps the three bytes in order and appends the unused X byte.
                guard vImageConvert_RGB888toRGBA8888(&source, nil, 0, &destination, false,
                                                     vImage_Flags(kvImageDoNotTile)) == kvImageNoError else {
                    throw PresenterFailure("Gepacktes Bild konnte nicht dekodiert werden.")
                }
            }
        }
    }

    private func applyRectangle(length: Int, to baseline: inout Data, sequence: UInt32, input: Int32) throws -> FrameRectangle {
        let metadata = try read(count: Self.rectangleHeaderSize, from: input)
        let x = Int(metadata.integer(at: 0) as UInt32)
        let y = Int(metadata.integer(at: 4) as UInt32)
        let rectangleWidth = Int(metadata.integer(at: 8) as UInt32)
        let rectangleHeight = Int(metadata.integer(at: 12) as UInt32)
        guard x < width, y < height, rectangleWidth > 0, rectangleHeight > 0,
              rectangleWidth <= width - x, rectangleHeight <= height - y,
              length - Self.rectangleHeaderSize == rectangleWidth * rectangleHeight * 4 else {
            throw PresenterFailure("Ungültiges Änderungsrechteck bei Bild \(sequence).")
        }

        let rowBytes = rectangleWidth * 4
        let stride = width * 4
        try baseline.withUnsafeMutableBytes { destination in
            guard let start = destination.baseAddress else { throw PresenterFailure("Bildspeicher fehlt.") }
            let first = start + y * stride + x * 4
            if rowBytes == stride || rectangleHeight == 1 {
                let region = UnsafeMutableRawBufferPointer(start: first, count: rowBytes * rectangleHeight)
                _ = try read(into: region, from: input, allowEOF: false)
            } else {
                try readRows(into: first, rowBytes: rowBytes, rows: rectangleHeight, stride: stride, from: input)
            }
        }
        return FrameRectangle(x: x, y: y, width: rectangleWidth, height: rectangleHeight)
    }

    private func readRows(into start: UnsafeMutableRawPointer, rowBytes: Int, rows: Int, stride: Int,
                          from descriptor: Int32) throws {
        let batch = min(rows, 64)
        try withUnsafeTemporaryAllocation(of: iovec.self, capacity: batch) { vectors in
            vectors.initialize(repeating: iovec())
            for first in Swift.stride(from: 0, to: rows, by: batch) {
                let count = min(batch, rows - first)
                for row in 0..<count {
                    vectors[row] = iovec(iov_base: start + (first + row) * stride, iov_len: rowBytes)
                }
                var index = 0
                while index < count {
                    var received = Darwin.readv(descriptor, vectors.baseAddress! + index, Int32(count - index))
                    if received == 0 { throw PresenterFailure("Bildverbindung wurde vorzeitig beendet.") }
                    if received < 0 {
                        if errno == EINTR { continue }
                        throw PresenterFailure("Bilddaten konnten nicht gelesen werden.")
                    }
                    while received > 0 {
                        if received < vectors[index].iov_len {
                            vectors[index].iov_base = vectors[index].iov_base!.advanced(by: received)
                            vectors[index].iov_len -= received
                            break
                        }
                        received -= vectors[index].iov_len
                        index += 1
                    }
                }
            }
        }
    }

    private func read(count: Int, from descriptor: Int32, allowEOF: Bool = false) throws -> Data {
        var result = Data(count: count)
        let didRead = try read(into: &result, from: descriptor, allowEOF: allowEOF)
        return didRead ? result : Data()
    }

    private func read(into result: inout Data, from descriptor: Int32, allowEOF: Bool) throws -> Bool {
        try result.withUnsafeMutableBytes { try read(into: $0, from: descriptor, allowEOF: allowEOF) }
    }

    private func read(into bytes: UnsafeMutableRawBufferPointer, from descriptor: Int32, allowEOF: Bool) throws -> Bool {
        guard let start = bytes.baseAddress else { throw PresenterFailure("Bildspeicher fehlt.") }
        var offset = 0
        while offset < bytes.count {
            let read = Darwin.read(descriptor, start + offset, bytes.count - offset)
            if read > 0 {
                offset += read
            } else if read == 0 {
                if allowEOF && offset == 0 { return false }
                throw PresenterFailure("Bildverbindung wurde vorzeitig beendet.")
            } else if errno != EINTR {
                throw PresenterFailure("Bilddaten konnten nicht gelesen werden.")
            }
        }
        return true
    }

    private func write(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { throw PresenterFailure("Bestätigung fehlt.") }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, start + offset, bytes.count - offset)
                if written > 0 {
                    offset += written
                } else if written == 0 || errno != EINTR {
                    throw PresenterFailure("Bild konnte nicht bestätigt werden.")
                }
            }
        }
    }
}

func verifyFrameStream() throws {
    let firstPixels: [UInt8] = [13, 24, 35, 0]
    let changedPixels: [UInt8] = [41, 52, 63, 0]

    func packet(_ sequence: UInt8, magic: String = "SAG1", pixels: [UInt8] = [13, 24, 35, 0],
                captureNanoseconds: UInt64 = 0, width: UInt8 = 1, height: UInt8 = 1) -> Data {
        var frame = Data(magic.utf8)
        frame.append(contentsOf: [sequence, 0, 0, 0, width, 0, 0, 0, height, 0, 0, 0])
        frame.append(contentsOf: [UInt8(pixels.count), 0, 0, 0, 1, 0, 0, 0])
        var timestamp = captureNanoseconds.littleEndian
        withUnsafeBytes(of: &timestamp) { frame.append(contentsOf: $0) }
        frame.append(contentsOf: pixels)
        return frame
    }

    func readFixture(_ source: Data, count: Int?, width: Int = 1, height: Int = 1,
                     rejectedAfter: Int? = nil) throws -> [DesktopFrame] {
        var ends = [Int32](repeating: -1, count: 2)
        guard pipe(&ends) == 0 else { throw PresenterFailure("Test-Pipe fehlt.") }
        defer { Darwin.close(ends[0]) }
        let written = source.withUnsafeBytes { Darwin.write(ends[1], $0.baseAddress, $0.count) }
        Darwin.close(ends[1])
        guard written == source.count else { throw PresenterFailure("Testbild konnte nicht geschrieben werden.") }
        var acknowledgments = [Int32](repeating: -1, count: 2)
        guard pipe(&acknowledgments) == 0 else { throw PresenterFailure("Testausgabe fehlt.") }
        let sink = FileHandle(fileDescriptor: acknowledgments[0], closeOnDealloc: true)
        let stream = FrameStream(width: width, height: height, count: count, format: .xrgb)
        var decoded: [DesktopFrame] = []
        let result = Result {
            try stream.consume(input: ends[0], output: acknowledgments[1]) { decoded.append($0) }
        }
        Darwin.close(acknowledgments[1])
        var expectedACKs = Data()
        for frame in decoded {
            expectedACKs.append(contentsOf: "SAA1".utf8)
            var sequence = frame.sequence.littleEndian
            withUnsafeBytes(of: &sequence) { expectedACKs.append(contentsOf: $0) }
        }
        guard sink.readDataToEndOfFile() == expectedACKs else {
            throw PresenterFailure("Bildstrom hat unerwartete Testbestätigungen geschrieben.")
        }
        if let rejectedAfter {
            guard case .failure = result, decoded.count == rejectedAfter else {
                throw PresenterFailure("Bildstrom hat ein ungültiges Testbild angenommen.")
            }
        } else {
            _ = try result.get()
        }
        return decoded
    }

    let frames = packet(1) + packet(2)
    let expected = [Data(firstPixels), Data(firstPixels)]
    guard try readFixture(frames, count: nil).map(\.pixels) == expected,
          try readFixture(frames, count: 2).map(\.pixels) == expected else {
        throw PresenterFailure("Bildstrom hat eine falsche Anzahl Testbilder geliefert.")
    }

    let compactFirst = packet(1, magic: "SAG2", pixels: firstPixels)
    let compactNext = packet(2, magic: "SAG2", pixels: [], captureNanoseconds: 1_250_000)
    let compactChanged = packet(3, magic: "SAG2", pixels: changedPixels)
    let compactLast = packet(4, magic: "SAG2", pixels: [], captureNanoseconds: 3_500_000)
    let decoded = try readFixture(compactFirst + compactNext + compactChanged + compactLast, count: 4)
    guard decoded.map(\.sequence) == [1, 2, 3, 4],
          decoded.map(\.pixels) == expected + [Data(changedPixels), Data(changedPixels)],
          decoded.map(\.captureMilliseconds) == [0, 1.25, 0, 3.5] else {
        throw PresenterFailure("Kompakte Bildmeldungen wurden falsch dekodiert.")
    }

    let invalid: [(Data, Int?)] = [
        (Data(frames.dropLast()), nil), (frames, 1), (packet(1) + packet(3), nil),
        (packet(1, pixels: []), nil), (packet(1) + packet(2, pixels: []), nil),
        (packet(1, magic: "SAG2", pixels: []), nil), (compactFirst + compactFirst, nil),
        (compactFirst + packet(2, magic: "SAG2", pixels: [1, 2]), nil),
        (packet(1) + packet(2, magic: "SAG2"), nil), (compactFirst + packet(2), nil),
        (packet(1, magic: "SAG4"), nil),
    ]
    for (source, limit) in invalid {
        if (try? readFixture(source, count: limit)) != nil {
            throw PresenterFailure("Der Bildstrom hat ungültige Daten akzeptiert.")
        }
    }

    func rectangle(_ x: UInt32, _ y: UInt32, _ width: UInt32, _ height: UInt32, _ pixels: [UInt8]) -> [UInt8] {
        var payload: [UInt8] = []
        for field in [x, y, width, height] {
            var value = field.littleEndian
            withUnsafeBytes(of: &value) { payload.append(contentsOf: $0) }
        }
        return payload + pixels
    }

    func sag3(_ sequence: UInt8, _ pixels: [UInt8], magic: String = "SAG3") -> Data {
        packet(sequence, magic: magic, pixels: pixels, width: 4, height: 4)
    }

    let original = Array(UInt8(0)..<64)
    var updated = original
    updated.replaceSubrange(44..<48, with: firstPixels)
    updated.replaceSubrange(60..<64, with: changedPixels)
    var updatedAgain = updated
    updatedAgain.replaceSubrange(60..<64, with: firstPixels)
    let full = sag3(1, original)
    let delta = sag3(2, rectangle(3, 2, 1, 2, firstPixels + changedPixels))
    let secondDelta = sag3(4, rectangle(3, 3, 1, 1, firstPixels))
    let rectFrames = try readFixture(full + delta + sag3(3, []) + secondDelta + sag3(5, original) + sag3(6, []),
                                     count: 6, width: 4, height: 4)
    let changes: [FrameChange] = [.full, .rectangle(FrameRectangle(x: 3, y: 2, width: 1, height: 2)),
                                  .unchanged, .rectangle(FrameRectangle(x: 3, y: 3, width: 1, height: 1)), .full, .unchanged]
    guard rectFrames.map(\.sequence) == [1, 2, 3, 4, 5, 6],
          rectFrames.map(\.pixels) == [original, updated, updated, updatedAgain, original, original].map({ Data($0) }),
          rectFrames.map(\.repeatedRawSequence) == [nil, nil, 2, nil, nil, 5],
          rectFrames.map(\.change) == changes else {
        throw PresenterFailure("Änderungsrechtecke haben falsche Testbilder erzeugt.")
    }

    for packet in [sag3(1, []), sag3(1, rectangle(0, 0, 1, 1, firstPixels))] {
        _ = try readFixture(packet, count: nil, width: 4, height: 4, rejectedAfter: 0)
    }
    let invalidUpdates = [
        sag3(2, original, magic: "SAG2"), sag3(2, original, magic: "SAG4"), sag3(3, []),
        sag3(2, rectangle(3, 0, 2, 1, firstPixels + changedPixels)),
        sag3(2, rectangle(0, 3, 1, 2, firstPixels + changedPixels)),
        sag3(2, rectangle(.max, 0, 1, 1, firstPixels)), sag3(2, rectangle(0, 0, .max, .max, firstPixels)),
        sag3(2, rectangle(0, 0, 0, 1, firstPixels)), sag3(2, rectangle(0, 0, 1, 0, firstPixels)),
        sag3(2, rectangle(0, 0, 1, 1, firstPixels + [0])), sag3(2, rectangle(0, 0, 1, 1, [])),
        sag3(2, rectangle(0, 0, 4, 4, original)), Data(delta.dropLast()), Data(sag3(2, original).dropLast()),
    ]
    for invalidUpdate in invalidUpdates {
        _ = try readFixture(full + invalidUpdate, count: nil, width: 4, height: 4, rejectedAfter: 1)
    }
    for magic in ["SAG1", "SAG2"] {
        _ = try readFixture(sag3(1, original, magic: magic) + sag3(2, original), count: nil,
                            width: 4, height: 4, rejectedAfter: 1)
    }
}

struct PresenterFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private extension Data {
    func integer<T: FixedWidthInteger>(at offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
