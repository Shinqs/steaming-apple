import AppKit
import Foundation
import MetalKit
import QuartzCore

enum WindowPresentationVisibility {
    static func permits(ordered: Bool, minimized: Bool, activeSpace: Bool, appHidden: Bool,
                        occlusionVisible: Bool, key: Bool, appActive: Bool,
                        listedOnActiveSpace: Bool = false) -> Bool {
        guard ordered, !minimized, !appHidden,
              activeSpace || (key && appActive && listedOnActiveSpace) else { return false }
        // AppKit can leave the occlusion bit false after a window becomes key and active.
        return occlusionVisible || (key && appActive)
    }

    @MainActor
    static func permits(_ window: NSWindow?, verifiedKeyWindowNumber: Int? = nil) -> Bool {
        guard let window else { return false }
        return permits(ordered: window.isVisible, minimized: window.isMiniaturized,
                       activeSpace: window.isOnActiveSpace, appHidden: NSApp?.isHidden == true,
                       occlusionVisible: window.occlusionState.contains(.visible),
                       key: window.isKeyWindow, appActive: NSApp?.isActive == true,
                       listedOnActiveSpace: verifiedKeyWindowNumber == window.windowNumber)
    }
}

private struct RecentSamples {
    private static let capacity = 1_200
    private var buffer: [Double] = []
    private var nextIndex = 0

    mutating func append(_ sample: Double) {
        if buffer.count < Self.capacity {
            buffer.append(sample)
        } else {
            buffer[nextIndex] = sample
            nextIndex = (nextIndex + 1) % Self.capacity
        }
    }

    var sorted: [Double] { buffer.sorted() }

    func sorted(in window: ClosedRange<Double>) -> [Double] {
        buffer.filter(window.contains).sorted()
    }

    var last: Double? {
        guard buffer.count == Self.capacity, nextIndex > 0 else { return buffer.last }
        return buffer[nextIndex - 1]
    }
}

struct UploadedFrame: Sendable {
    let sequence: UInt32
    let receivedAt: Double
    let inputTag: UInt32?
    let applicationSignature: UInt64?
    let source: TextureLease
}

struct DisplayPerformance {
    let presentedFrames: Int
    let lastPresentation: Double?
    let displayDelayMilliseconds: Double?
    let presentationGapP95Milliseconds: Double?
}

final class FrameMailbox: @unchecked Sendable {
    enum TexturePreparation {
        case normal
        case refresh
        case skip
    }
    private let lock = NSLock()
    private let serialPresentation: Bool
    private var latest: UploadedFrame?
    private var received = 0
    private var overwritten = 0
    private var busyDrops = 0
    private var displayedCount = 0
    private var displayedAt = RecentSamples()
    private var arrivalToDisplay = RecentSamples()
    private var captureTimes = RecentSamples()
    private var drawableWaits = RecentSamples()
    private var maxDrawableWait = 0.0
    private var drawableUnavailable = 0
    private var lastDisplayed = 0
    private var renderErrors = 0
    private var applicationImages: Set<UInt64> = []
    private var drawScheduled = false
    private var pendingPresentation: UInt32?
    private var textureUploadsVisible = true
    private var hiddenAcknowledgements: DispatchGroup?
    private var needsTextureRefresh = false
    private var occludedPreparesSkipped = 0

    init(serialPresentation: Bool = false) { self.serialPresentation = serialPresentation }

    deinit { hiddenAcknowledgements?.leave() }

    func setTextureUploadsVisible(_ visible: Bool) {
        lock.withLock {
            guard textureUploadsVisible != visible else { return }
            textureUploadsVisible = visible
            if visible {
                hiddenAcknowledgements?.leave()
                hiddenAcknowledgements = nil
            } else {
                let wait = DispatchGroup()
                wait.enter()
                hiddenAcknowledgements = wait
            }
        }
    }

    func paceHiddenAcknowledgement(_ sequence: UInt32) {
        // The first acknowledgement starts the guest audio bridge and negotiates packed frames.
        guard sequence > 1, let wait = lock.withLock({ hiddenAcknowledgements }) else { return }
        _ = wait.wait(timeout: .now() + .milliseconds(100))
    }

    func stopPacingAcknowledgements() {
        lock.withLock {
            hiddenAcknowledgements?.leave()
            hiddenAcknowledgements = nil
        }
    }

    func texturePreparation(for frame: DesktopFrame, preserveHeartbeat: Bool) -> TexturePreparation {
        lock.withLock {
            let redundantHeartbeat = !preserveHeartbeat &&
                (frame.repeatedRawSequence.map { lastDisplayed >= Int($0) } ?? false)
            if !textureUploadsVisible {
                if frame.change != .unchanged {
                    needsTextureRefresh = true
                    latest = nil
                }
                if !redundantHeartbeat {
                    received += 1
                    captureTimes.append(frame.captureMilliseconds)
                    occludedPreparesSkipped += 1
                }
                return .skip
            }
            if needsTextureRefresh { return .refresh }
            return redundantHeartbeat ? .skip : .normal
        }
    }

    func submit(_ frame: UploadedFrame?, captureMilliseconds: Double, scheduleDrawing: Bool,
                refreshedTextures: Bool = false) -> Bool {
        lock.withLock {
            received += 1
            captureTimes.append(captureMilliseconds)
            guard let frame else {
                busyDrops += 1
                return false
            }
            if refreshedTextures { needsTextureRefresh = false }
            if latest != nil { overwritten += 1 }
            latest = frame
            return scheduleDrawing && scheduleDraw()
        }
    }

    func startScheduledDraw() { lock.withLock { drawScheduled = false } }

    func scheduleRedraw() -> Bool {
        lock.withLock {
            guard textureUploadsVisible, !needsTextureRefresh, !drawScheduled else { return false }
            drawScheduled = true
            return true
        }
    }

    func take() -> (allowed: Bool, frame: UploadedFrame?) {
        lock.withLock {
            guard textureUploadsVisible, !needsTextureRefresh else { return (false, nil) }
            guard pendingPresentation == nil else { return (true, nil) }
            let frame = latest
            latest = nil
            if serialPresentation { pendingPresentation = frame?.sequence }
            return (true, frame)
        }
    }

    var drawingState: (allowed: Bool, pending: Bool) {
        lock.withLock {
            (textureUploadsVisible && !needsTextureRefresh, latest != nil && pendingPresentation == nil)
        }
    }

    var didPresentFrame: Bool { lock.withLock { lastDisplayed > 0 } }

    func performance(at now: Double = CACurrentMediaTime()) -> DisplayPerformance {
        lock.withLock {
            let recent = displayedAt.sorted(in: (now - 2)...now)
            let gaps = zip(recent, recent.dropFirst()).map { ($0.1 - $0.0) * 1_000 }.sorted()
            return DisplayPerformance(presentedFrames: displayedCount, lastPresentation: displayedAt.last,
                                      displayDelayMilliseconds: arrivalToDisplay.last,
                                      presentationGapP95Milliseconds: gaps.isEmpty ? nil : percentile95(gaps))
        }
    }

    func recordDrawableWait(milliseconds: Double, available: Bool) {
        lock.withLock {
            drawableWaits.append(milliseconds)
            maxDrawableWait = max(maxDrawableWait, milliseconds)
            if !available { drawableUnavailable += 1 }
        }
    }

    func presented(sequence: UInt32, receivedAt: Double, at displayed: Double,
                   applicationSignature: UInt64?) -> (schedule: Bool, first: Bool) {
        lock.withLock {
            var first = false
            if displayed.isFinite, displayed > 0, displayed >= receivedAt {
                first = displayedCount == 0
                displayedCount += 1
                displayedAt.append(displayed)
                arrivalToDisplay.append((displayed - receivedAt) * 1_000)
                lastDisplayed = max(lastDisplayed, Int(sequence))
                if let applicationSignature { applicationImages.insert(applicationSignature) }
            }
            return (completePresentation(sequence), first)
        }
    }

    func renderFailed(sequence: UInt32) -> Bool {
        lock.withLock {
            renderErrors += 1
            return completePresentation(sequence)
        }
    }

    private func completePresentation(_ sequence: UInt32) -> Bool {
        guard pendingPresentation == sequence else { return false }
        pendingPresentation = nil
        return scheduleDraw()
    }

    private func scheduleDraw() -> Bool {
        guard textureUploadsVisible, !needsTextureRefresh, latest != nil, pendingPresentation == nil,
              !drawScheduled else { return false }
        drawScheduled = true
        return true
    }

    func report() -> (line: String, presented: Int, last: Int, errors: Int, applicationImages: Int) {
        lock.withLock {
            let times = displayedAt.sorted
            let rates = zip(times.dropFirst(), times).map { ($0.0 - $0.1) * 1_000 }
            let span = (times.last ?? 0) - (times.first ?? 0)
            let rate = span > 0 ? Double(times.count - 1) / span : 0
            let line = String(format:
                "METAL_PRESENT received=%d shown=%d replaced=%d last=%d errors=%d fps=%.2f capture_p95_ms=%.2f arrival_to_display_p95_ms=%.2f gap_p95_ms=%.2f busy_drops=%d drawable_wait_p95_ms=%.2f drawable_wait_max_ms=%.2f drawable_unavailable=%d occluded_prepares_skipped=%d",
                received, displayedCount, overwritten, lastDisplayed, renderErrors, rate,
                percentile95(captureTimes.sorted), percentile95(arrivalToDisplay.sorted), percentile95(rates.sorted()), busyDrops,
                percentile95(drawableWaits.sorted), maxDrawableWait, drawableUnavailable, occludedPreparesSkipped)
            return (line, displayedCount, lastDisplayed, renderErrors, applicationImages.count)
        }
    }

    private func percentile95(_ sorted: [Double]) -> Double {
        return sorted.isEmpty ? 0 : sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
    }
}

private extension FrameChange {
    func combined(with next: FrameChange) -> FrameChange {
        switch (self, next) {
        case (.full, _), (_, .full):
            return .full
        case (.unchanged, _):
            return next
        case (_, .unchanged):
            return self
        case (.rectangle(let first), .rectangle(let second)):
            let x = min(first.x, second.x)
            let y = min(first.y, second.y)
            let right = max(first.x + first.width, second.x + second.width)
            let bottom = max(first.y + first.height, second.y + second.height)
            return .rectangle(FrameRectangle(x: x, y: y, width: right - x, height: bottom - y))
        }
    }
}

final class TexturePool: @unchecked Sendable {
    private struct Slot {
        let texture: any MTLTexture
        let buffer: (any MTLBuffer)?
    }

    private static let capacity = 6
    private let lock = NSLock()
    private let device: any MTLDevice
    private let descriptor: MTLTextureDescriptor
    let supportsDirectRead: Bool
    private var textures: [Slot]
    private var pendingChanges: [FrameChange] = [.full, .full]
    private var available = [0, 1]

    init(device: any MTLDevice, width: Int, height: Int, format: FrameFormat,
         preferLinear: Bool = false) throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format == .xrgb ? .bgra8Unorm : .rgba8Unorm,
                                                               width: width,
                                                               height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        self.device = device
        self.descriptor = descriptor
        let alignment = preferLinear ? device.minimumLinearTextureAlignment(for: descriptor.pixelFormat) : 0
        if device.hasUnifiedMemory, alignment > 0, (width * 4).isMultiple(of: alignment),
           let first = Self.allocate(device, descriptor: descriptor, linear: true),
           let second = Self.allocate(device, descriptor: descriptor, linear: true) {
            supportsDirectRead = true
            textures = [first, second]
        } else {
            guard let first = Self.allocate(device, descriptor: descriptor, linear: false),
                  let second = Self.allocate(device, descriptor: descriptor, linear: false) else {
                throw PresenterFailure("Metal-Bildspeicher konnte nicht angelegt werden.")
            }
            supportsDirectRead = false
            textures = [first, second]
        }
    }

    private static func allocate(_ device: any MTLDevice, descriptor: MTLTextureDescriptor, linear: Bool) -> Slot? {
        if linear {
            let stride = descriptor.width * 4
            guard let buffer = device.makeBuffer(length: stride * descriptor.height, options: .storageModeShared),
                  let texture = buffer.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: stride) else { return nil }
            return Slot(texture: texture, buffer: buffer)
        }
        return device.makeTexture(descriptor: descriptor).map { Slot(texture: $0, buffer: nil) }
    }

    func borrow(applying change: FrameChange) -> (lease: TextureLease, upload: FrameChange)? {
        lock.withLock {
            // Record changes even while every texture is leased by a queued or in-flight frame.
            for slot in pendingChanges.indices {
                pendingChanges[slot] = pendingChanges[slot].combined(with: change)
            }
            let slot: Int
            if let reusable = available.popLast() {
                slot = reusable
            } else {
                guard textures.count < Self.capacity,
                      let texture = Self.allocate(device, descriptor: descriptor, linear: supportsDirectRead) else { return nil }
                slot = textures.count
                textures.append(texture)
                pendingChanges.append(.full)
            }
            let upload = pendingChanges[slot]
            pendingChanges[slot] = .unchanged
            let source = textures[slot]
            return (TextureLease(texture: source.texture, writableBuffer: source.buffer, slot: slot, pool: self), upload)
        }
    }

    func release(_ slot: Int) { lock.withLock { available.append(slot) } }
}

final class TextureLease: @unchecked Sendable {
    let texture: any MTLTexture
    let writableBuffer: (any MTLBuffer)?
    private let slot: Int
    private let pool: TexturePool

    init(texture: any MTLTexture, writableBuffer: (any MTLBuffer)?, slot: Int, pool: TexturePool) {
        self.texture = texture
        self.writableBuffer = writableBuffer
        self.slot = slot
        self.pool = pool
    }

    deinit { pool.release(slot) }
}

final class MetalSurface: NSObject, MTKViewDelegate, @unchecked Sendable {
    struct Program: Sendable {
        let device: any MTLDevice
        let state: any MTLRenderPipelineState
    }

    private struct DrawableRequest: @unchecked Sendable {
        // AppKit still configures and resizes this layer on the main thread.
        // The render queue only acquires its next drawable.
        let layer: CAMetalLayer
        let size: CGSize
        let clearColor: MTLClearColor
    }

    let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let program: any MTLRenderPipelineState
    private let pool: TexturePool
    private let frames: FrameMailbox
    private let width: Int
    private let height: Int
    private let format: FrameFormat
    private let presentedInput: (@Sendable (UInt32, Double) -> Void)?
    @MainActor var onFirstPresentation: ((Double) -> Void)?
    private let drawAgain: (@Sendable () -> Void)?
    @MainActor var onDrawableResize: (() -> Void)?
    private let renderQueue = DispatchQueue(label: "SteamingApple.MetalPresentation", qos: .userInteractive)
    private let drawingLock = NSLock()
    private var lastDrawing: UploadedFrame?
    private var lastSize = CGSize.zero
    private var drawingStopped = false

    init(width: Int, height: Int, frames: FrameMailbox, format: FrameFormat = .rgba,
         directFullFrames: Bool = false,
         presentedInput: (@Sendable (UInt32, Double) -> Void)? = nil,
         drawAgain: (@Sendable () -> Void)? = nil,
         warmedProgram: Program? = nil) throws {
        let prepared = try warmedProgram ?? Self.compileProgram()
        guard let queue = prepared.device.makeCommandQueue() else { throw PresenterFailure("Metal-Gerät fehlt.") }
        device = prepared.device
        self.queue = queue
        program = prepared.state
        pool = try TexturePool(device: device, width: width, height: height, format: format,
                              preferLinear: directFullFrames)
        self.frames = frames
        self.width = width
        self.height = height
        self.format = format
        self.presentedInput = presentedInput
        self.drawAgain = drawAgain
    }

    static func compileProgram() throws -> Program {
        guard let device = MTLCreateSystemDefaultDevice() else { throw PresenterFailure("Metal-Gerät fehlt.") }
        let shader = try device.makeLibrary(source: Self.shader, options: nil)
        let pipeline = MTLRenderPipelineDescriptor()
        pipeline.vertexFunction = shader.makeFunction(name: "frameVertex")
        pipeline.fragmentFunction = shader.makeFunction(name: "frameFragment")
        pipeline.colorAttachments[0].pixelFormat = .bgra8Unorm
        return Program(device: device, state: try device.makeRenderPipelineState(descriptor: pipeline))
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if let onDrawableResize {
            onDrawableResize()
        } else if let drawAgain {
            drawAgain()
        } else {
            DispatchQueue.main.async { [weak view] in
                guard let view, view.isPaused, WindowPresentationVisibility.permits(view.window) else { return }
                view.draw()
            }
        }
    }

    func invalidateDrawable() { drawingLock.withLock { lastSize = .zero } }

    func stopDrawing() { drawingLock.withLock { drawingStopped = true } }

    @MainActor
    func scheduleDraw(in layer: CAMetalLayer, size: CGSize, clearColor: MTLClearColor) {
        let request = DrawableRequest(layer: layer, size: size, clearColor: clearColor)
        renderQueue.async { [self] in
            // Hold the scheduling flag until this job begins. There can be
            // one active draw and at most one more waiting for the queue.
            frames.startScheduledDraw()
            autoreleasepool {
                guard request.size.width > 0, request.size.height > 0, shouldDraw(size: request.size) else { return }
                let start = CACurrentMediaTime()
                let drawable = request.layer.nextDrawable()
                frames.recordDrawableWait(milliseconds: (CACurrentMediaTime() - start) * 1_000,
                                          available: drawable != nil)
                guard let drawable, !drawingLock.withLock({ drawingStopped }) else { return }
                let pass = MTLRenderPassDescriptor()
                guard let color = pass.colorAttachments[0] else { return }
                color.texture = drawable.texture
                color.loadAction = .clear
                color.clearColor = request.clearColor
                color.storeAction = .store
                render(drawable: drawable, pass: pass)
            }
        }
    }

    func borrowFullFrame() -> TextureLease? {
        guard pool.supportsDirectRead else { return nil }
        return pool.borrow(applying: .full)?.lease
    }

    func prepare(_ frame: DesktopFrame, reusing previous: TextureLease? = nil) -> UploadedFrame? {
        let source: TextureLease
        if let retained = previous ?? frame.directSource {
            source = retained
        } else {
            guard let (lease, change) = pool.borrow(applying: frame.change) else { return nil }
            source = lease
            upload(frame.pixels, change: change, to: source.texture)
        }
        return UploadedFrame(sequence: frame.sequence, receivedAt: frame.receivedAt,
                             inputTag: frame.inputTag, applicationSignature: frame.applicationSignature, source: source)
    }

    func draw(in view: MTKView) {
        if let window = view.window, !WindowPresentationVisibility.permits(window) { return }
        guard shouldDraw(size: view.drawableSize) else { return }
        autoreleasepool { drawFrame(in: view) }
    }

    private func shouldDraw(size: CGSize) -> Bool {
        let (allowed, pending) = frames.drawingState
        guard allowed else { return false }
        return drawingLock.withLock { !drawingStopped && (pending || (lastDrawing != nil && lastSize != size)) }
    }

    @MainActor
    private func drawFrame(in view: MTKView) {
        let start = CACurrentMediaTime()
        let pass = view.currentRenderPassDescriptor
        let drawable = pass == nil ? nil : view.currentDrawable
        frames.recordDrawableWait(milliseconds: (CACurrentMediaTime() - start) * 1_000, available: drawable != nil)
        guard let pass, let drawable else { return }
        render(drawable: drawable, pass: pass)
    }

    private func render(drawable: any CAMetalDrawable, pass: MTLRenderPassDescriptor) {
        guard let command = queue.makeCommandBuffer() else { return }
        let (allowed, next) = frames.take()
        guard allowed, let frame = next ?? drawingLock.withLock({ lastDrawing }) else { return }
        guard encode(command, pass: pass, source: frame.source.texture,
                     outputWidth: drawable.texture.width, outputHeight: drawable.texture.height) else {
            if let next, frames.renderFailed(sequence: next.sequence) { drawAgain?() }
            return
        }
        drawingLock.withLock {
            lastDrawing = frame
            lastSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        }
        if let next {
            let (sequence, receivedAt, inputTag, signature) =
                (next.sequence, next.receivedAt, next.inputTag, next.applicationSignature)
            drawable.addPresentedHandler { [weak self, frames, presentedInput, drawAgain] shown in
                let time = shown.presentedTime
                let result = frames.presented(sequence: sequence, receivedAt: receivedAt, at: time,
                                              applicationSignature: signature)
                if result.first {
                    Task { @MainActor [weak self] in self?.onFirstPresentation?(time) }
                }
                if let inputTag { presentedInput?(inputTag, time) }
                if result.schedule { drawAgain?() }
            }
        }
        command.addCompletedHandler { [frame, frames, drawAgain] completed in
            if completed.status != .completed, let sequence = next?.sequence, frames.renderFailed(sequence: sequence) {
                drawAgain?()
            }
            withExtendedLifetime(frame) {}
        }
        command.present(drawable)
        command.commit()
    }

    private func upload(_ bytes: Data, change: FrameChange, to texture: any MTLTexture) {
        let rectangle: FrameRectangle
        switch change {
        case .unchanged: return
        case .full: rectangle = FrameRectangle(x: 0, y: 0, width: width, height: height)
        case .rectangle(let region): rectangle = region
        }
        let rowStride = width * 4
        let offset = rectangle.y * rowStride + rectangle.x * 4
        let region = MTLRegionMake2D(rectangle.x, rectangle.y, rectangle.width, rectangle.height)
        bytes.withUnsafeBytes {
            if let start = $0.baseAddress {
                texture.replace(region: region, mipmapLevel: 0, withBytes: start + offset, bytesPerRow: rowStride)
            }
        }
    }

    private func encode(_ buffer: any MTLCommandBuffer, pass: MTLRenderPassDescriptor, source: any MTLTexture,
                        outputWidth: Int, outputHeight: Int) -> Bool {
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        let scale = min(Double(outputWidth) / Double(width), Double(outputHeight) / Double(height))
        let w = Double(width) * scale
        let h = Double(height) * scale
        encoder.setViewport(MTLViewport(originX: (Double(outputWidth) - w) / 2,
                                        originY: (Double(outputHeight) - h) / 2,
                                        width: w, height: h, znear: 0, zfar: 1))
        encoder.setRenderPipelineState(program)
        encoder.setFragmentTexture(source, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        return true
    }

    func verifyOrientationAndColor() throws {
        guard width == 4, height == 4, let commands = queue.makeCommandBuffer() else {
            throw PresenterFailure("Metal-Selbsttest ungültig.")
        }
        let colors: [[UInt8]] = [[255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255], [255, 255, 0, 255]]
        var input = Data()
        for y in 0..<height {
            for x in 0..<width {
                let reference = colors[(y / 2) * 2 + x / 2]
                input.append(contentsOf: format == .xrgb ? [reference[2], reference[1], reference[0], 0] : reference)
            }
        }
        let format = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                               height: height, mipmapped: false)
        format.storageMode = .shared
        format.usage = .renderTarget
        guard let output = device.makeTexture(descriptor: format) else { throw PresenterFailure("Testtextur fehlt.") }
        let frame = DesktopFrame(sequence: 1, pixels: input, receivedAt: 0, captureMilliseconds: 0)
        guard let prepared = prepare(frame) else { throw PresenterFailure("Metal-Testquelle fehlt.") }
        let repeatedFrame = DesktopFrame(sequence: 2, pixels: input, receivedAt: 0, captureMilliseconds: 0)
        guard let repeated = prepare(repeatedFrame, reusing: prepared.source),
              repeated.sequence == 2, repeated.source === prepared.source else {
            throw PresenterFailure("Unverändertes Testbild hat eine neue Textur belegt.")
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard encode(commands, pass: pass, source: prepared.source.texture, outputWidth: width, outputHeight: height) else {
            throw PresenterFailure("Metal-Selbsttest konnte kein Bild zeichnen.")
        }
        commands.commit()
        commands.waitUntilCompleted()
        withExtendedLifetime(prepared) {}
        guard commands.status == .completed else { throw PresenterFailure("Metal-Selbsttest ist fehlgeschlagen.") }
        var actual = [UInt8](repeating: 0, count: input.count)
        output.getBytes(&actual, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        for index in stride(from: 0, to: actual.count, by: 4) {
            let pixel = index / 4
            let reference = colors[(pixel / width / 2) * 2 + (pixel % width / 2)]
            guard actual[index...index + 3].elementsEqual([reference[2], reference[1], reference[0], 255]) else {
                throw PresenterFailure("Metal hat Farbe oder Ausrichtung des Testbilds verändert.")
            }
        }
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct FramePoint { float4 position [[position]]; float2 uv; };
    vertex FramePoint frameVertex(uint index [[vertex_id]]) {
        const float2 points[] = {{-1, 1}, {3, 1}, {-1, -3}};
        const float2 coords[] = {{0, 0}, {2, 0}, {0, 2}};
        return {float4(points[index], 0, 1), coords[index]};
    }
    fragment float4 frameFragment(FramePoint point [[stage_in]], texture2d<float> frame [[texture(0)]]) {
        constexpr sampler sampleFrame(filter::linear);
        return float4(frame.sample(sampleFrame, point.uv).rgb, 1.0);
    }
    """
}
