import AppKit
import Combine
import Darwin
import MetalKit

@MainActor
final class AcceleratedDesktop: ObservableObject {
    @Published private(set) var receivedFirstFrame = false
    @Published private(set) var presentedFirstFrame = false
    @Published private(set) var error: String?
    @Published private(set) var relativeMouseMode: RelativeMouseCapture.Mode = .off
    @Published private(set) var relativeMouseAvailable: Bool

    let view: GuestPointerView
    private let renderer: MetalSurface
    private let frames: FrameMailbox
    private let stream: FrameStream
    private let display: FileHandle
    private let pointer: GuestPointerRelay
    private let cursorFeed: GuestCursorFeed?
    private let gamepads: GuestGamepadForwarding?
    private let drawOnArrival: Bool
    private let packedFullFrames: Bool
    private let inputTrace: PilotVisibleInputTrace?
    private let sharedFrameSlot: SharedFrameSlot?
    private let transportExit = DisplayTransportExit()
    private var traceTask: Task<Void, Never>?
    private var viewHasAttached = false
    private var verifiedKeyWindowNumber: Int?
    private var started = false
    private var stopping = false

    init(display: FileHandle, input: FileHandle, width: Int, height: Int, inputTrace: PilotVisibleInputTrace? = nil,
         controllerSupport: Bool = false, packedFullFrames: Bool = false,
         cursorShapes: Bool = false, warmedProgram: MetalSurface.Program? = nil, relativeMouseSupport: Bool = false,
         sharedFrameSlot: SharedFrameSlot? = nil) throws {
        guard sharedFrameSlot == nil || ((width, height) == (SharedFrameSlot.width, SharedFrameSlot.height) && !packedFullFrames) else {
            throw PresenterFailure("Der gemeinsame Bildspeicher braucht den unkomprimierten Scharf-Modus.")
        }
        guard display.fileDescriptor != input.fileDescriptor else {
            throw PresenterFailure("Bild und Eingabe brauchen getrennte Verbindungen.")
        }
        for connection in [display, input] {
            var peer = sockaddr_un()
            var size = socklen_t(MemoryLayout<sockaddr_un>.size)
            let connected = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getpeername(connection.fileDescriptor, $0, &size) == 0
                }
            }
            var kind: Int32 = 0
            size = socklen_t(MemoryLayout<Int32>.size)
            guard connected, Int32(peer.sun_family) == AF_UNIX,
                  getsockopt(connection.fileDescriptor, SOL_SOCKET, SO_TYPE, &kind, &size) == 0,
                  kind == SOCK_STREAM else {
                throw PresenterFailure("Die SteamOS-Verbindung ist kein verbundener lokaler Datenstrom.")
            }
        }
        var suppressSignal: Int32 = 1
        guard setsockopt(display.fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &suppressSignal,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw PresenterFailure("Die SteamOS-Bildverbindung konnte nicht eingerichtet werden.")
        }
        let stream = FrameStream(width: width, height: height, count: nil, format: .xrgb)
        let frames = FrameMailbox()
        let renderer = try MetalSurface(width: stream.width, height: stream.height, frames: frames, format: stream.format,
                                        directFullFrames: (width, height) == (1920, 1200) || (width, height) == (3840, 2160),
                                        presentedInput: { tag, time in inputTrace?.presented(tag, time) },
                                        warmedProgram: warmedProgram)
        let pointer = try GuestPointerRelay(descriptor: input.fileDescriptor, retaining: input)
        self.stream = stream
        self.frames = frames
        self.renderer = renderer
        self.display = display
        self.pointer = pointer
        cursorFeed = cursorShapes ? GuestCursorFeed(input: input) : nil
        self.inputTrace = inputTrace
        self.sharedFrameSlot = sharedFrameSlot
        self.packedFullFrames = packedFullFrames
        relativeMouseAvailable = relativeMouseSupport
        let view = GuestPointerView(device: renderer.device, relay: pointer,
                                    coordinates: GuestPointerCoordinates(width: stream.width, height: stream.height),
                                    cursorShapes: cursorShapes, relativeMouseSupport: relativeMouseSupport)
        self.view = view
        gamepads = controllerSupport ? GuestGamepadForwarding(relay: pointer, view: view) : nil
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.preferredFramesPerSecond = 60
        if let layer = view.layer as? CAMetalLayer {
            layer.maximumDrawableCount = 2
            // Present arriving guest frames immediately instead of waiting for another host refresh.
            layer.displaySyncEnabled = false
            view.isPaused = true
            drawOnArrival = true
        } else {
            drawOnArrival = false
        }
        if drawOnArrival {
            renderer.onDrawableResize = { [weak self] in
                // MetalKit sends the notification before committing the new drawable size.
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.presentedFirstFrame {
                        self.redraw()
                    } else {
                        self.presentationVisibilityChanged()
                    }
                }
            }
        }
        renderer.onFirstPresentation = { [weak self] time in
            guard let self, !self.stopping else { return }
            self.presentedFirstFrame = true
            acceleratedStartupLog.info("First guest frame displayed at host time \(time, privacy: .public)")
        }
        view.delegate = renderer
        let refreshControllerFocus = view.windowChanged
        view.windowChanged = { [weak self] in
            refreshControllerFocus?()
            self?.presentationVisibilityChanged()
        }
        if relativeMouseSupport {
            view.setRelativeMouseChangeHandler { [weak self] mode in self?.relativeMouseMode = mode }
            pointer.setDisconnectHandler { [weak self] in
                Task { @MainActor in
                    self?.view.releaseMouseCapture()
                    self?.relativeMouseAvailable = false
                }
            }
        }
    }

    func start(ownerIsStopping: @escaping @Sendable () -> Bool = { false }) {
        guard !started, !stopping else { return }
        started = true
        if let cursorFeed {
            cursorFeed.start(onReady: { [pointer] in pointer.requestCursorShapes() }) { [weak view] shape in
                view?.setGuestCursor(shape?.cursor())
            }
        }
        let inputTrace = self.inputTrace
        let packedFullFrames = self.packedFullFrames
        let sharedFrameSlot = self.sharedFrameSlot
        if let inputTrace {
            traceTask = Task { [view, frames] in await inputTrace.run(view: view, frames: frames) }
        }
        let (stream, display, renderer, frames, drawOnArrival) = (stream, display, renderer, frames, drawOnArrival)
        let transportExit = self.transportExit
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            var previousPixels: Data?
            var previousSource: TextureLease?
            var previousSourceSequence: UInt32?
            var notifiedOfFirstUpload = false
            let failure: String
            do {
                // Let the guest capture the next image while Metal prepares this one.
                try stream.consume(input: display.fileDescriptor, output: display.fileDescriptor,
                                   acknowledgeBeforeDelivery: stream.width == 3840 && stream.height == 2160,
                                   requestPackedFullFrames: packedFullFrames,
                                   borrowFullFrame: renderer.borrowFullFrame,
                                   beforeAcknowledgement: frames.paceHiddenAcknowledgement,
                                   sharedSlot: sharedFrameSlot) { incoming in
                    if incoming.sequence == 1 {
                        acceleratedStartupLog.info("First guest frame received")
                    }
                    var frame = incoming
                    let preparation = frames.texturePreparation(for: frame, preserveHeartbeat: inputTrace != nil)
                    guard preparation != .skip else { return }
                    frame.inputTag = inputTrace?.tag(for: frame)
                    let refresh = preparation == .refresh
                    let cached: TextureLease?
                    if refresh {
                        // The decoder retained the entire image. Every leased texture missed the hidden changes.
                        frame.change = .full
                        cached = nil
                    } else if frame.usesDamageRectangles {
                        // The sender already detects changed pixels. Release the CPU copy so the
                        // decoder can apply the next rectangle to its backing buffer in place.
                        cached = frame.repeatedRawSequence.flatMap { $0 == previousSourceSequence ? previousSource : nil }
                    } else {
                        cached = previousPixels == frame.pixels ? previousSource : nil
                    }
                    let uploaded = renderer.prepare(frame, reusing: cached)
                    if let uploaded, cached == nil {
                        if frame.usesDamageRectangles {
                            previousSourceSequence = frame.repeatedRawSequence ?? frame.sequence
                        } else {
                            previousPixels = frame.pixels
                        }
                        previousSource = uploaded.source
                    }
                    if frames.submit(uploaded, captureMilliseconds: frame.captureMilliseconds,
                                     scheduleDrawing: drawOnArrival, refreshedTextures: refresh) {
                        DispatchQueue.main.async { [weak self] in self?.drawLatest() }
                    }
                    if uploaded != nil, !notifiedOfFirstUpload {
                        notifiedOfFirstUpload = true
                        DispatchQueue.main.async { [weak self] in self?.receivedFirstFrame = true }
                    }
                }
                failure = "Der SteamOS-Bildkanal wurde geschlossen."
            } catch {
                failure = error.localizedDescription
            }
            let unexpected = transportExit.record(failure, ownerIsStopping: ownerIsStopping)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.stopping else { return }
                if unexpected { self.error = failure }
                self.stop()
            }
        }
    }

    func presentationVisibilityChanged() {
        guard !stopping else { return }
        if view.window != nil { viewHasAttached = true }
        // SwiftUI can attach the real view after the stream has already received frame one.
        guard viewHasAttached else { return }
        let window = view.window
        verifiedKeyWindowNumber = nil
        if let window, !window.isOnActiveSpace, window.isVisible, !window.isMiniaturized,
           window.isKeyWindow, NSApp?.isActive == true, NSApp?.isHidden != true,
           window.windowNumber > 0,
           NSWindow.windowNumbers(options: [])?.contains(NSNumber(value: window.windowNumber)) == true {
            // These AppKit readings can disagree until a Space transition is committed.
            verifiedKeyWindowNumber = window.windowNumber
        }
        let visible = WindowPresentationVisibility.permits(window, verifiedKeyWindowNumber: verifiedKeyWindowNumber)
        frames.setTextureUploadsVisible(visible)
        if visible {
            view.refreshGuestCursor()
            redraw()
        } else {
            view.releaseMouseCapture()
            view.restoreArrow()
        }
    }

    private func redraw() {
        guard drawOnArrival else { return }
        renderer.invalidateDrawable()
        if frames.scheduleRedraw() { drawLatest() }
    }

    private func drawLatest() {
        guard !stopping,
              WindowPresentationVisibility.permits(view.window, verifiedKeyWindowNumber: verifiedKeyWindowNumber),
              let layer = view.layer as? CAMetalLayer else {
            frames.startScheduledDraw()
            return
        }
        renderer.scheduleDraw(in: layer, size: view.drawableSize, clearColor: view.clearColor)
    }

    var unexpectedTransportFailure: String? { transportExit.failure }

    func expectTransportClosure() { transportExit.expectClosure() }

    func stop() {
        guard !stopping else { return }
        expectTransportClosure()
        stopping = true
        frames.stopPacingAcknowledgements()
        traceTask?.cancel()
        gamepads?.configure(enabled: false, stickDeadzone: 0.08)
        renderer.stopDrawing()
        view.isPaused = true
        view.delegate = nil
        view.releaseMouseCapture()
        view.restoreArrow()
        cursorFeed?.stop()
        relativeMouseAvailable = false
        pointer.stop()
        Darwin.shutdown(display.fileDescriptor, SHUT_RDWR)
    }

    func stopAndReport() {
        stop()
        let summary = frames.report().line + " mode=live_app"
        acceleratedStartupLog.notice("\(summary, privacy: .public)")
        fputs(summary + "\n", stderr)
    }

    var steamQuitInput: (send: @Sendable (UInt32) -> Bool, isClosed: @Sendable () -> Bool) {
        ({ [pointer] token in pointer.requestSteamQuit(token) }, { [pointer] in pointer.isClosed })
    }

    func performance() -> DisplayPerformance { frames.performance() }

    var supportsGameControllers: Bool { gamepads != nil }

    func toggleRelativeMouse() {
        if RelativeMouseCapture.needsRestore {
            RelativeMouseCapture.restorePendingCursor()
        } else if relativeMouseAvailable, !stopping {
            view.toggleRelativeMouse()
        }
    }

    func configureGameControllers(enabled: Bool, stickDeadzone: Double) {
        guard !stopping else { return }
        gamepads?.configure(enabled: enabled, stickDeadzone: stickDeadzone)
    }

    func suspendGameControllers(_ suspended: Bool) { gamepads?.setSuspended(suspended) }
}

@MainActor
func verifyAcceleratedDesktopConfiguration() throws {
    let visible = WindowPresentationVisibility.permits(ordered:minimized:activeSpace:appHidden:occlusionVisible:key:appActive:listedOnActiveSpace:)
    guard visible(true, false, true, false, false, true, true, false),
          visible(true, false, true, false, true, false, false, false),
          !visible(true, false, true, false, false, true, false, false),
          !visible(true, false, true, false, false, false, true, false),
          !visible(true, true, true, false, true, true, true, false),
          !visible(false, false, true, false, true, true, true, false),
          !visible(true, false, false, false, true, true, true, false),
          !visible(true, false, true, true, true, true, true, false),
          visible(true, false, false, false, false, true, true, true),
          !visible(true, false, false, false, true, false, true, true),
          !visible(true, false, false, false, true, true, false, true),
          !visible(true, true, false, false, true, true, true, true),
          !visible(true, false, false, true, true, true, true, true) else {
        throw PresenterFailure("Die Fenstersichtbarkeit für die Metal-Ausgabe stimmt nicht.")
    }
    var descriptors = [Int32](repeating: -1, count: 2)
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
        throw PresenterFailure("Für den Metal-Ansichtstest fehlt ein lokaler Socket.")
    }
    let display = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
    let input = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
    let desktop = try AcceleratedDesktop(display: display, input: input, width: 4, height: 4)
    guard let layer = desktop.view.layer as? CAMetalLayer, layer.maximumDrawableCount == 2,
          desktop.view.isPaused, !desktop.view.enableSetNeedsDisplay else {
        throw PresenterFailure("Die Metal-Ansicht zeichnet nicht mit zwei Ausgabepuffern bei Bildeingang.")
    }
}
