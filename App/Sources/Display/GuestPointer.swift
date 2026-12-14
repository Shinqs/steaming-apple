import AppKit
import Darwin
import MetalKit

struct GuestPointerPacket: Equatable, Sendable {
    enum Action: UInt32 {
        case move, leftDown, leftUp, rightDown, rightUp, middleDown, middleUp, releaseAll
        case wheelUp, wheelDown, wheelLeft, wheelRight
        case keyDown, keyUp

        var canDrop: Bool {
            switch self {
            case .move, .wheelUp, .wheelDown, .wheelLeft, .wheelRight: true
            default: false
            }
        }
    }

    let action: Action
    let x: UInt32
    let y: UInt32

    var words: [UInt32] {
        [0x3249_4153, action.rawValue, x, y].map(\.littleEndian)
    }
}

struct GuestRelativePointerPacket: Equatable, Sendable {
    let action: GuestPointerPacket.Action
    let dx: Int16
    let dy: Int16

    init(dx: Int16, dy: Int16) {
        action = .move
        self.dx = dx
        self.dy = dy
    }

    init?(action: GuestPointerPacket.Action) {
        switch action {
        case .leftDown, .leftUp, .rightDown, .rightUp, .middleDown, .middleUp,
             .wheelUp, .wheelDown, .wheelLeft, .wheelRight:
            self.action = action
            dx = 0
            dy = 0
        case .move, .releaseAll, .keyDown, .keyUp:
            return nil
        }
    }

    var words: [UInt32] {
        [0x3152_4153, action.rawValue, UInt32(bitPattern: Int32(dx)),
         UInt32(bitPattern: Int32(dy))].map(\.littleEndian)
    }

    func coalesced(with next: Self) -> Self? {
        guard action == .move, next.action == .move,
              Self.sameDirection(dx, next.dx), Self.sameDirection(dy, next.dy),
              let x = Int16(exactly: Int32(dx) + Int32(next.dx)),
              let y = Int16(exactly: Int32(dy) + Int32(next.dy)) else { return nil }
        return Self(dx: x, dy: y)
    }

    private static func sameDirection(_ first: Int16, _ second: Int16) -> Bool {
        first == 0 || second == 0 || (first < 0) == (second < 0)
    }
}

struct GuestControllerPacket: Equatable, Sendable {
    enum Action: UInt32 {
        case detach, attach, buttons, leftStick, rightStick, triggers, neutral

        var isAnalog: Bool { self == .leftStick || self == .rightStick || self == .triggers }
    }

    let action: Action
    let slot: UInt32
    let value: UInt32

    var words: [UInt32] {
        [0x3143_4153, action.rawValue, slot, value].map(\.littleEndian)
    }

    static func pack(_ low: Int16, _ high: Int16) -> UInt32 {
        UInt32(UInt16(bitPattern: low)) | (UInt32(UInt16(bitPattern: high)) << 16)
    }
}

private enum GuestInputPacket {
    case pointer(GuestPointerPacket)
    case relative(GuestRelativePointerPacket)
    case controller(GuestControllerPacket)
    case cursorRequest
    case steamQuit(UInt32)

    var words: [UInt32] {
        switch self {
        case .pointer(let packet): packet.words
        case .relative(let packet): packet.words
        case .controller(let packet): packet.words
        case .cursorRequest: [UInt32(0x3150_4353).littleEndian, 0, 0, 0] // SCP1
        case .steamQuit(let token): SteamQuitHandshake.packetWords(token: token)
        }
    }

    var pointerAction: GuestPointerPacket.Action? {
        if case .pointer(let packet) = self { return packet.action }
        return nil
    }

    var isCursorRequest: Bool {
        if case .cursorRequest = self { return true }
        return false
    }

    var relativePacket: GuestRelativePointerPacket? {
        if case .relative(let packet) = self { return packet }
        return nil
    }

    var controllerPacket: GuestControllerPacket? {
        if case .controller(let packet) = self { return packet }
        return nil
    }
}

struct GuestPointerCoordinates {
    let width: Int
    let height: Int

    var capsDrawableUpscaling: Bool {
        (width == 1280 && height == 800) || (width == 1920 && height == 1200)
    }

    func drawableSize(for native: CGSize) -> CGSize {
        let source = CGSize(width: width, height: height)
        guard capsDrawableUpscaling, native.width > source.width, native.height > source.height else { return native }

        // Fit the unscaled guest picture inside a proportionally smaller drawable.
        // Even padding keeps the centered viewport on complete pixels for linear sampling.
        let capped: CGSize
        if native.width * source.height >= native.height * source.width {
            let width = (native.width / native.height * source.height / 2).rounded(.up) * 2
            capped = CGSize(width: max(source.width, width), height: source.height)
        } else {
            let height = (native.height / native.width * source.width / 2).rounded(.up) * 2
            capped = CGSize(width: source.width, height: max(source.height, height))
        }
        guard capped.width <= native.width, capped.height <= native.height else { return native }
        return capped
    }

    func project(_ point: NSPoint, in bounds: NSRect, flipped: Bool, clamp: Bool = false) -> (UInt32, UInt32)? {
        let scale = min(bounds.width / CGFloat(width), bounds.height / CGFloat(height))
        guard scale.isFinite, scale > 0, point.x.isFinite, point.y.isFinite else { return nil }
        let left = bounds.midX - CGFloat(width) * scale / 2
        let top = bounds.midY + CGFloat(height) * scale / 2
        let x = (point.x - left) / scale
        let y = (flipped ? point.y - (2 * bounds.midY - top) : top - point.y) / scale
        guard clamp || (x >= 0 && y >= 0 && x < CGFloat(width) && y < CGFloat(height)) else { return nil }
        return (UInt32(min(CGFloat(width - 1), max(0, x))), UInt32(min(CGFloat(height - 1), max(0, y))))
    }
}

final class GuestPointerRelay: @unchecked Sendable {
    typealias DisconnectHandler = @Sendable () -> Void

    private enum WriteResult {
        case sent, motionWouldBlock, cursorRequestWouldBlock, failed
    }

    private enum DeferredMotion {
        case awaitingWritable, discard, retryInOrder
    }

    private enum CursorRequest {
        case inactive, pending, finished
    }

    private let descriptor: Int32
    private let retainedHandle: FileHandle?
    private let queue = DispatchQueue(label: "SteamingApple.GuestPointer", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: [GuestInputPacket] = []
    private var cursorRequest: CursorRequest = .inactive
    private var writeReady: DispatchSourceWrite?
    private var running = false
    private var closed = false
    private var disconnectHandler: DisconnectHandler?

    init(descriptor: Int32, retaining handle: FileHandle? = nil) throws {
        self.descriptor = descriptor
        retainedHandle = handle
        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        var disabled = 1 as Int32
        guard setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &disabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw PresenterFailure("Der Gast-Eingabekanal konnte nicht eingerichtet werden.")
        }
    }

    deinit { writeReady?.cancel() }

    var isClosed: Bool { lock.withLock { closed } }

    func send(_ packet: GuestPointerPacket) { _ = enqueue(.pointer(packet)) }

    func send(_ packet: GuestControllerPacket) { _ = enqueue(.controller(packet)) }

    func send(_ packet: GuestRelativePointerPacket) { _ = enqueue(.relative(packet)) }

    func setDisconnectHandler(_ handler: DisconnectHandler?) {
        let notify = lock.withLock {
            if closed { return handler }
            disconnectHandler = handler
            return nil
        }
        notifyDisconnect(notify)
    }

    func requestCursorShapes() {
        lock.withLock {
            guard !closed, cursorRequest == .inactive else { return }
            cursorRequest = .pending
            if !running { scheduleDrainLocked() }
        }
    }

    func requestSteamQuit(_ token: UInt32) -> Bool {
        token != 0 && enqueue(.steamQuit(token))
    }

    private func enqueue(_ packet: GuestInputPacket) -> Bool {
        lock.withLock { enqueueLocked(packet) }
    }

    private func enqueueLocked(_ packet: GuestInputPacket) -> Bool {
        guard !closed else { return false }
        // Only adjacent moves can be replaced. Button and wheel ordering matters.
        if packet.pointerAction == .move, pending.last?.pointerAction == .move {
            pending[pending.count - 1] = packet
            return true
        }
        if let incoming = packet.relativePacket, let previous = pending.last?.relativePacket,
           let combined = previous.coalesced(with: incoming) {
            pending[pending.count - 1] = .relative(combined)
            return true
        }
        if let controller = packet.controllerPacket {
            if controller.action == .neutral || controller.action == .detach {
                // Pending snapshots have no effect after this slot is neutralized.
                pending.removeAll {
                    guard let update = $0.controllerPacket, update.slot == controller.slot else { return false }
                    return update.action == .buttons || update.action.isAnalog
                }
            } else if controller.action.isAnalog {
                coalesceAnalogUpdate(controller)
            }
        }
        if packet.pointerAction == .releaseAll, pending.count == 64 {
            pending.removeAll { $0.pointerAction != nil }
        }
        if pending.count == 64 {
            if let replaceable = pending.firstIndex(where: { $0.pointerAction?.canDrop == true }) {
                pending.remove(at: replaceable)
            } else if packet.pointerAction?.canDrop == true {
                return false
            } else if case .steamQuit = packet {
                return false
            } else {
                fputs("GUEST_INPUT_STREAM_FAILED=1\n", stderr)
                notifyDisconnect(disconnectLocked())
                return false
            }
        }
        pending.append(packet)
        scheduleDrainLocked()
        return true
    }

    private func scheduleDrainLocked() {
        if let writeReady {
            writeReady.cancel()
            self.writeReady = nil
        } else if running {
            return
        }
        running = true
        queue.async { [self] in drain() }
    }

    private func coalesceAnalogUpdate(_ controller: GuestControllerPacket) {
        // A newer snapshot supersedes the same axes within a run of analog updates.
        // Button and connection packets delimit that run.
        for index in pending.indices.reversed() {
            guard let update = pending[index].controllerPacket, update.action.isAnalog else { break }
            if update.action == controller.action, update.slot == controller.slot {
                pending.remove(at: index)
                return
            }
        }
    }

    func releaseAll() { send(GuestPointerPacket(action: .releaseAll, x: 0, y: 0)) }

    func releaseRelativeInput() {
        lock.withLock {
            pending.removeAll { $0.relativePacket != nil }
            _ = enqueueLocked(.pointer(GuestPointerPacket(action: .releaseAll, x: 0, y: 0)))
        }
    }

    func stop() {
        let notify = lock.withLock { disconnectLocked() }
        notifyDisconnect(notify)
    }

    private func notifyDisconnect(_ handler: DisconnectHandler?) {
        if let handler { DispatchQueue.global(qos: .userInteractive).async(execute: handler) }
    }

    private func disconnectLocked() -> DisconnectHandler? {
        guard !closed else { return nil }
        closed = true
        pending.removeAll()
        cursorRequest = .finished
        writeReady?.cancel()
        writeReady = nil
        Darwin.shutdown(descriptor, SHUT_RDWR)
        let notify = disconnectHandler
        disconnectHandler = nil
        return notify
    }

    private func drain() {
        while let packet = next() {
            switch write(packet) {
            case .sent:
                if packet.isCursorRequest { lock.withLock { cursorRequest = .finished } }
                continue
            case .cursorRequestWouldBlock:
                if deferCursorRequest() { return }
                continue
            case .motionWouldBlock:
                switch deferMotion(packet) {
                case .awaitingWritable: return
                case .discard: continue
                case .retryInOrder:
                    if case .sent = write(packet, allowDeferredMove: false) { continue }
                }
            case .failed:
                break
            }
            if lock.withLock({ !closed }) { fputs("GUEST_INPUT_STREAM_FAILED=1\n", stderr) }
            stop()
            return
        }
    }

    private func write(_ packet: GuestInputPacket, allowDeferredMove: Bool = true) -> WriteResult {
        packet.words.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return .failed }
            var offset = 0
            while offset < bytes.count {
                // Once any bytes have gone out, finish the record with the normal timeout.
                let canDefer = allowDeferredMove && offset == 0 && packet.pointerAction == .move
                let optionalRequest = offset == 0 && packet.isCursorRequest
                let flags = canDefer || optionalRequest ? MSG_DONTWAIT : 0
                let count = Darwin.send(descriptor, start + offset, bytes.count - offset, flags)
                if count > 0 {
                    offset += count
                    continue
                }
                guard count < 0 else { return .failed }
                let failure = errno
                if failure == EINTR { continue }
                if failure == EAGAIN || failure == EWOULDBLOCK {
                    if optionalRequest { return .cursorRequestWouldBlock }
                    if canDefer { return .motionWouldBlock }
                }
                return .failed
            }
            return .sent
        }
    }

    private func deferMotion(_ packet: GuestInputPacket) -> DeferredMotion {
        lock.withLock {
            guard !closed else { return .discard }
            if let earliest = pending.first {
                // Only an adjacent absolute move supersedes this untouched record.
                // Preserve motion before other input with the normal bounded write.
                return earliest.pointerAction == .move ? .discard : .retryInOrder
            }
            guard watchWritableLocked() else { return .discard }
            pending.append(packet)
            return .awaitingWritable
        }
    }

    private func deferCursorRequest() -> Bool {
        lock.withLock {
            // Mouse and keyboard packets always get the next chance to write.
            guard !closed, pending.isEmpty else { return false }
            if watchWritableLocked() { return true }
            cursorRequest = .finished
            return false
        }
    }

    private func watchWritableLocked() -> Bool {
        let watchDescriptor = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard watchDescriptor >= 0 else { return false }
        let source = DispatchSource.makeWriteSource(fileDescriptor: watchDescriptor, queue: queue)
        source.setCancelHandler { _ = Darwin.close(watchDescriptor) }
        source.setEventHandler { [weak self] in self?.resumeWriting() }
        writeReady = source
        source.activate()
        return true
    }

    private func resumeWriting() {
        let shouldResume = lock.withLock {
            guard let writeReady, !closed else { return false }
            writeReady.cancel()
            self.writeReady = nil
            return true
        }
        if shouldResume {
            drain()
        }
    }

    private func next() -> GuestInputPacket? {
        lock.withLock {
            if !closed {
                if !pending.isEmpty { return pending.removeFirst() }
                if cursorRequest == .pending { return .cursorRequest }
            }
            running = false
            return nil
        }
    }
}

struct GuestScrollAxis {
    private static let pointsPerStep: CGFloat = 14
    private var discreteRemainder: CGFloat = 0
    private var preciseRemainder: CGFloat = 0
    private var gestureStart: CGFloat?
    private var previousPreciseDelta: CGFloat = 0

    mutating func steps(_ delta: CGFloat, precise: Bool, phase: NSEvent.Phase, momentum: NSEvent.Phase) -> Int {
        guard delta.isFinite else { return 0 }
        guard precise else {
            discreteRemainder += min(12, max(-12, delta))
            let count = Int(discreteRemainder)
            discreteRemainder -= CGFloat(count)
            return count
        }

        if momentum.isEmpty && phase.contains(.began) {
            preciseRemainder = 0
            gestureStart = 0
        }
        if !phase.intersection([.ended, .cancelled]).isEmpty { gestureStart = nil }
        guard delta != 0 else { return 0 }

        if delta * previousPreciseDelta < 0 {
            preciseRemainder = 0
        }
        previousPreciseDelta = delta
        let step = Self.pointsPerStep
        let limit = step * 12
        preciseRemainder += min(limit, max(-limit, delta))
        var count = Int(preciseRemainder / step)
        if count == 0, let start = gestureStart, momentum.isEmpty, !phase.intersection([.began, .changed]).isEmpty {
            let travel = preciseRemainder - start
            // Advance only the first step of a direct gesture. Keep the signed
            // remainder so a small reversal cannot trigger an opposite notch.
            if travel > step / 2 && preciseRemainder > step / 2 { count = 1 }
            if travel < -step / 2 && preciseRemainder < -step / 2 { count = -1 }
        }
        if count != 0 { gestureStart = nil }
        preciseRemainder -= CGFloat(count) * step
        return count
    }
}

@MainActor
enum GuestCursorContact {
    static func permits(appActive: Bool, keyWindow: Bool, visible: Bool, minimized: Bool) -> Bool {
        appActive && keyWindow && visible && !minimized
    }

    static func contains(_ location: NSPoint, in view: NSView, content: NSView,
                         coordinates: GuestPointerCoordinates) -> Bool {
        let local = view.convert(location, from: nil)
        guard !view.isHiddenOrHasHiddenAncestor, view.visibleRect.contains(local),
              coordinates.project(local, in: view.bounds, flipped: view.isFlipped) != nil else { return false }
        let hitPoint = content.superview?.convert(location, from: nil) ?? location
        let hit = content.hitTest(hitPoint)
        return hit === view || hit?.isDescendant(of: view) == true
    }

    static func ownsCursor(_ applied: NSCursor, current: NSCursor) -> Bool { applied === current }
}

@MainActor
final class GuestPointerView: MTKView {
    private let relay: GuestPointerRelay
    private let coordinates: GuestPointerCoordinates
    private let relativeMouse: RelativeMouseCapture?
    private var ignoreActivationRelease = false
    private var tracking: NSTrackingArea?
    private var verticalScroll = GuestScrollAxis()
    private var horizontalScroll = GuestScrollAxis()
    private var scrollTimer: Timer?
    private var pendingVerticalScroll = 0
    private var pendingHorizontalScroll = 0
    private var scrollPosition: (UInt32, UInt32)?
    private var heldKeys = Set<UInt32>()
    private var heldMouseButtons = Set<GuestPointerPacket.Action>()
    private let cursorShapes: Bool
    private var guestCursor: NSCursor?
    private var appliedGuestCursor: NSCursor?
    var windowChanged: (() -> Void)?

    init(device: any MTLDevice, relay: GuestPointerRelay, coordinates: GuestPointerCoordinates,
         cursorShapes: Bool = false, relativeMouseSupport: Bool = false,
         relativeMouseCursor: RelativeMouseCapture.Cursor? = nil) {
        self.relay = relay
        self.coordinates = coordinates
        self.cursorShapes = cursorShapes
        relativeMouse = relativeMouseSupport ? RelativeMouseCapture(cursor: relativeMouseCursor ?? .macOS) : nil
        super.init(frame: .zero, device: device)
        if coordinates.capsDrawableUpscaling { autoResizeDrawable = false }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window != nil, window !== newWindow { releaseInput() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let relativeMouse, relativeMouse.mode != .off, window?.isKeyWindow != true { releaseInput() }
        updateDrawableSize()
        windowChanged?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        guard coordinates.capsDrawableUpscaling, window != nil else { return }
        applyDrawableDensity(backingPixels: convertToBacking(bounds).size)
    }

    fileprivate func applyDrawableDensity(backingPixels: CGSize) {
        guard coordinates.capsDrawableUpscaling, backingPixels.width.isFinite, backingPixels.height.isFinite else { return }
        let backing = CGSize(width: backingPixels.width.rounded(), height: backingPixels.height.rounded())
        guard backing.width > 0, backing.height > 0 else { return }
        let next = coordinates.drawableSize(for: backing)
        if next != drawableSize { drawableSize = next }
        // Our render queue obtains drawables from the layer without MTKView.draw().
        if let layer = layer as? CAMetalLayer, layer.drawableSize != next { layer.drawableSize = next }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return point(event) != nil
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        releaseInput()
        return true
    }

    func releaseInput() {
        let captured = relativeMouse?.mode == .captured
        relativeMouse?.release()
        restoreArrow()
        heldKeys.removeAll()
        heldMouseButtons.removeAll()
        verticalScroll = GuestScrollAxis()
        horizontalScroll = GuestScrollAxis()
        scrollTimer?.invalidate()
        scrollTimer = nil
        pendingVerticalScroll = 0
        pendingHorizontalScroll = 0
        scrollPosition = nil
        if captured { relay.releaseRelativeInput() }
        else { relay.releaseAll() }
    }

    func releaseMouseCapture() {
        guard let relativeMouse, relativeMouse.mode != .off else { return }
        releaseInput()
    }

    func setRelativeMouseChangeHandler(_ handler: @escaping (RelativeMouseCapture.Mode) -> Void) {
        relativeMouse?.onChange = handler
    }

    func toggleRelativeMouse() {
        guard let relativeMouse else { return }
        if relativeMouse.mode != .off {
            releaseInput()
        } else if !relay.isClosed, NSApp.isActive, let window, window.isKeyWindow, window.occlusionState.contains(.visible),
                  window.makeFirstResponder(self) {
            relativeMouse.arm()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, let relativeMouse, relativeMouse.consumeEscapeDown(repeating: event.isARepeat) {
            if !event.isARepeat || relativeMouse.mode == .armed || relativeMouse.mode == .captured { releaseMouseCapture() }
            return
        }
        guard relativeMouse?.mode != .releasing else { return }
        guard let key = GuestKeyboard.code(for: event.keyCode) else { return super.keyDown(with: event) }
        setKey(key, pressed: true)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 53, relativeMouse?.consumeEscapeUp() == true { return }
        guard relativeMouse?.mode != .releasing else { return }
        guard let key = GuestKeyboard.code(for: event.keyCode) else { return super.keyUp(with: event) }
        setKey(key, pressed: false)
    }

    override func flagsChanged(with event: NSEvent) {
        guard relativeMouse?.mode != .releasing else { return }
        guard let flag = GuestKeyboard.modifier(for: event.keyCode), let key = GuestKeyboard.code(for: event.keyCode) else {
            return super.flagsChanged(with: event)
        }
        if flag == .capsLock {
            setKey(key, pressed: true)
            setKey(key, pressed: false)
        } else {
            // The event identifies the changed physical modifier. Its family flag can
            // remain set when a second key in that family is still held.
            setKey(key, pressed: event.modifierFlags.contains(flag) && !heldKeys.contains(key))
        }
    }

    private func setKey(_ code: UInt32, pressed: Bool) {
        let changed = pressed ? heldKeys.insert(code).inserted : heldKeys.remove(code) != nil
        if changed { relay.send(GuestPointerPacket(action: pressed ? .keyDown : .keyUp, x: code, y: 0)) }
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        var options: NSTrackingArea.Options = [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .cursorUpdate]
        if cursorShapes { options.insert(.mouseEnteredAndExited) }
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    override func cursorUpdate(with event: NSEvent) {
        if cursorShapes {
            updateGuestCursor(at: event.locationInWindow, force: true)
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseEntered(with event: NSEvent) { refreshGuestCursor() }
    override func mouseExited(with event: NSEvent) { restoreArrow() }

    func setGuestCursor(_ cursor: NSCursor?) {
        guestCursor = cursor
        refreshGuestCursor()
    }

    func refreshGuestCursor() {
        guard cursorShapes, let window else { return }
        updateGuestCursor(at: window.mouseLocationOutsideOfEventStream)
    }

    func restoreArrow() {
        guard let appliedGuestCursor else { return }
        self.appliedGuestCursor = nil
        if GuestCursorContact.ownsCursor(appliedGuestCursor, current: NSCursor.current) { NSCursor.arrow.set() }
    }

    private func updateGuestCursor(at location: NSPoint, force: Bool = false) {
        guard relativeMouse?.mode != .captured, relativeMouse?.mode != .releasing else { return }
        guard let window, let content = window.contentView,
              GuestCursorContact.permits(appActive: NSApp.isActive, keyWindow: window.isKeyWindow,
                                         visible: window.occlusionState.contains(.visible), minimized: window.isMiniaturized),
              GuestCursorContact.contains(location, in: self, content: content, coordinates: coordinates) else {
            restoreArrow()
            return
        }
        guard let guestCursor else {
            if force {
                appliedGuestCursor = nil
                NSCursor.arrow.set()
            } else {
                restoreArrow()
            }
            return
        }
        if force || appliedGuestCursor !== guestCursor || NSCursor.current !== guestCursor { guestCursor.set() }
        appliedGuestCursor = guestCursor
    }

    override func mouseMoved(with event: NSEvent) { move(event) }
    override func mouseDragged(with event: NSEvent) {
        guard !ignoreActivationRelease else { return }
        drag(event, whileHolding: .leftDown)
    }
    override func rightMouseDragged(with event: NSEvent) { drag(event, whileHolding: .rightDown) }
    override func otherMouseDragged(with event: NSEvent) {
        if event.buttonNumber == 2 { drag(event, whileHolding: .middleDown) }
    }

    override func mouseDown(with event: NSEvent) {
        ignoreActivationRelease = false
        if let relativeMouse, relativeMouse.mode == .armed, point(event) != nil {
            ignoreActivationRelease = true
            guard NSApp.isActive, let window, let content = window.contentView, window.isKeyWindow,
                  window.occlusionState.contains(.visible),
                  GuestCursorContact.contains(event.locationInWindow, in: self, content: content, coordinates: coordinates),
                  window.makeFirstResponder(self) else {
                releaseInput()
                return
            }
            relay.releaseAll()
            guard !relay.isClosed else {
                releaseInput()
                return
            }
            heldKeys.removeAll()
            heldMouseButtons.removeAll()
            verticalScroll = GuestScrollAxis()
            horizontalScroll = GuestScrollAxis()
            restoreArrow()
            _ = relativeMouse.begin()
            return
        }
        press(.leftDown, event)
    }

    override func mouseUp(with event: NSEvent) {
        if ignoreActivationRelease {
            ignoreActivationRelease = false
            return
        }
        release(.leftUp, matching: .leftDown, event)
    }
    override func rightMouseDown(with event: NSEvent) { press(.rightDown, event) }
    override func rightMouseUp(with event: NSEvent) { release(.rightUp, matching: .rightDown, event) }
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { press(.middleDown, event) }
    }
    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { release(.middleUp, matching: .middleDown, event) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard relativeMouse?.mode != .releasing else { return }
        let captured = relativeMouse?.mode == .captured
        let position = captured ? nil : point(event)
        guard captured || position != nil else { return }
        let precise = event.hasPreciseScrollingDeltas
        let phase = event.phase
        let momentum = event.momentumPhase
        let vertical = verticalScroll.steps(event.scrollingDeltaY, precise: precise, phase: phase, momentum: momentum)
        let horizontal = horizontalScroll.steps(event.scrollingDeltaX, precise: precise, phase: phase, momentum: momentum)
        guard precise else {
            for _ in 0..<abs(vertical) {
                send(vertical > 0 ? .wheelUp : .wheelDown, position: position)
            }
            for _ in 0..<abs(horizontal) {
                send(horizontal > 0 ? .wheelLeft : .wheelRight, position: position)
            }
            return
        }
        if phase.contains(.cancelled) {
            pendingVerticalScroll = 0
            pendingHorizontalScroll = 0
            scrollTimer?.invalidate()
            scrollTimer = nil
            verticalScroll = GuestScrollAxis()
            horizontalScroll = GuestScrollAxis()
            return
        }
        if event.scrollingDeltaY * CGFloat(pendingVerticalScroll) < 0 { pendingVerticalScroll = 0 }
        if event.scrollingDeltaX * CGFloat(pendingHorizontalScroll) < 0 { pendingHorizontalScroll = 0 }
        // Keep at most two frames of trackpad movement so scrolling cannot trail the gesture.
        pendingVerticalScroll = min(2, max(-2, pendingVerticalScroll + vertical))
        pendingHorizontalScroll = min(2, max(-2, pendingHorizontalScroll + horizontal))
        scrollPosition = position
        guard scrollTimer == nil, pendingVerticalScroll != 0 || pendingHorizontalScroll != 0 else { return }
        drainScroll()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.drainScroll()
            }
        }
        scrollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func drainScroll() {
        if pendingVerticalScroll != 0 {
            send(pendingVerticalScroll > 0 ? .wheelUp : .wheelDown, position: scrollPosition)
            pendingVerticalScroll += pendingVerticalScroll > 0 ? -1 : 1
        }
        if pendingHorizontalScroll != 0 {
            send(pendingHorizontalScroll > 0 ? .wheelLeft : .wheelRight, position: scrollPosition)
            pendingHorizontalScroll += pendingHorizontalScroll > 0 ? -1 : 1
        }
        if pendingVerticalScroll == 0 && pendingHorizontalScroll == 0 {
            scrollTimer?.invalidate()
            scrollTimer = nil
        }
    }

    private func point(_ event: NSEvent, clamp: Bool = false) -> (UInt32, UInt32)? {
        coordinates.project(convert(event.locationInWindow, from: nil), in: bounds, flipped: isFlipped, clamp: clamp)
    }

    private func move(_ event: NSEvent, clamp: Bool = false) {
        guard relativeMouse?.mode != .releasing else { return }
        if let relativeMouse, relativeMouse.mode == .captured {
            for (x, y) in relativeMouse.motion(x: event.deltaX, y: event.deltaY) {
                relay.send(GuestRelativePointerPacket(dx: x, dy: y))
            }
            return
        }
        if let (x, y) = point(event, clamp: clamp) {
            relay.send(GuestPointerPacket(action: .move, x: x, y: y))
        }
        if cursorShapes, guestCursor != nil || appliedGuestCursor != nil {
            updateGuestCursor(at: event.locationInWindow)
        }
    }

    private func drag(_ event: NSEvent, whileHolding button: GuestPointerPacket.Action) {
        // AppKit still sends drag events for a press that landed in letterboxing.
        guard relativeMouse?.mode == .captured || heldMouseButtons.contains(button) else { return }
        move(event, clamp: true)
    }

    private func press(_ action: GuestPointerPacket.Action, _ event: NSEvent) {
        guard relativeMouse?.mode != .releasing else { return }
        if relativeMouse?.mode == .captured {
            send(action, position: nil)
            return
        }
        guard let (x, y) = point(event) else { return }
        if let window, window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        guard heldMouseButtons.insert(action).inserted else { return }
        relay.send(GuestPointerPacket(action: action, x: x, y: y))
    }

    private func release(_ action: GuestPointerPacket.Action, matching button: GuestPointerPacket.Action, _ event: NSEvent) {
        guard relativeMouse?.mode != .releasing else { return }
        if relativeMouse?.mode == .captured {
            send(action, position: nil)
            return
        }
        guard heldMouseButtons.remove(button) != nil else { return }
        guard let (x, y) = point(event, clamp: true) else {
            // Release even if a resize or detach left no valid guest coordinates.
            releaseInput()
            return
        }
        relay.send(GuestPointerPacket(action: action, x: x, y: y))
    }

    private func send(_ action: GuestPointerPacket.Action, position: (UInt32, UInt32)?) {
        if let (x, y) = position {
            relay.send(GuestPointerPacket(action: action, x: x, y: y))
        } else if let packet = GuestRelativePointerPacket(action: action) {
            relay.send(packet)
        }
    }

    fileprivate static func verifyActivationDrag(relay: GuestPointerRelay, coordinates: GuestPointerCoordinates) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw PresenterFailure("Metal-Gerät für den Maus-Selbsttest fehlt.")
        }
        let view = GuestPointerView(device: device, relay: relay, coordinates: coordinates, relativeMouseSupport: true,
                                    relativeMouseCursor: .init(associate: { _ in true }, hide: { true }, show: { true }))
        guard let capture = view.relativeMouse else { throw PresenterFailure("Relative Testmaus fehlt.") }
        capture.arm()
        guard capture.begin() else { throw PresenterFailure("Die relative Testmaus konnte nicht erfasst werden.") }
        defer { capture.release() }

        func event(_ type: CGEventType, dx: Int64 = 0, dy: Int64 = 0) throws -> NSEvent {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left) else {
                throw PresenterFailure("Das Maus-Testereignis konnte nicht erstellt werden.")
            }
            event.setIntegerValueField(.mouseEventDeltaX, value: dx)
            event.setIntegerValueField(.mouseEventDeltaY, value: dy)
            guard let mouse = NSEvent(cgEvent: event) else { throw PresenterFailure("AppKit-Testereignis fehlt.") }
            if type == .mouseMoved || type == .leftMouseDragged {
                guard mouse.deltaX == CGFloat(dx), mouse.deltaY == CGFloat(dy) else {
                    throw PresenterFailure("Die Test-Mausbewegung hat unerwartete Deltawerte.")
                }
            }
            return mouse
        }

        // The activation click was consumed while switching to the captured state.
        view.ignoreActivationRelease = true
        view.mouseDragged(with: try event(.leftMouseDragged, dy: 48))
        view.mouseUp(with: try event(.leftMouseUp))
        view.mouseMoved(with: try event(.mouseMoved, dx: 7))
        view.mouseDown(with: try event(.leftMouseDown))
        view.mouseDragged(with: try event(.leftMouseDragged, dx: 2, dy: 3))
        view.mouseUp(with: try event(.leftMouseUp))
        relay.releaseAll()
    }
}

@MainActor
func verifyGuestPointer() throws {
    let coords = GuestPointerCoordinates(width: 1280, height: 800)
    let bounds = NSRect(x: 0, y: 0, width: 1_000, height: 800)
    guard let topLeft = coords.project(NSPoint(x: 0, y: 712.25), in: bounds, flipped: false),
          let bottomRight = coords.project(NSPoint(x: 1_100, y: 0), in: bounds, flipped: false, clamp: true),
          let flipped = coords.project(NSPoint(x: 0, y: 87.75), in: bounds, flipped: true),
          coords.project(NSPoint(x: 0, y: 799), in: bounds, flipped: false) == nil,
          topLeft == (0, 0), flipped == (0, 0), bottomRight == (1279, 799) else {
        throw PresenterFailure("Die Testpositionen stimmen nach der Fensterumrechnung nicht.")
    }

    var descriptors = [Int32](repeating: -1, count: 2)
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
        throw PresenterFailure("Für den Eingabe-Selbsttest fehlt ein lokaler Socket.")
    }
    defer { descriptors.forEach { _ = Darwin.close($0) } }
    let relay = try GuestPointerRelay(descriptor: descriptors[0])
    defer { relay.stop() }
    try verifyGuestDrawableDensity(relay: relay)
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    guard setsockopt(descriptors[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
        throw PresenterFailure("Der Eingabe-Selbsttest konnte das Zeitlimit nicht setzen.")
    }

    relay.send(GuestPointerPacket(action: .leftDown, x: 200, y: 350))
    guard GuestKeyboard.code(for: 0) == 38, GuestKeyboard.code(for: 13) == 25,
          GuestKeyboard.code(for: 60) == 62, GuestKeyboard.code(for: 65_535) == nil else {
        throw PresenterFailure("Die Testtasten stimmen nach der X11-Umrechnung nicht.")
    }
    relay.send(GuestPointerPacket(action: .keyDown, x: 38, y: 0))
    relay.send(GuestPointerPacket(action: .leftUp, x: 300, y: 400))
    relay.send(GuestPointerPacket(action: .keyUp, x: 38, y: 0))
    relay.releaseAll()
    let magic: UInt32 = 0x3249_4153
    guard readGuestPointerTestWords(from: descriptors[1], count: 20) ==
            [magic, 1, 200, 350, magic, 12, 38, 0, magic, 2, 300, 400, magic, 13, 38, 0, magic, 7, 0, 0] else {
        throw PresenterFailure("Die Mausaktionen kamen im Selbsttest nicht vollständig oder in anderer Reihenfolge an.")
    }

    try GuestPointerView.verifyActivationDrag(relay: relay, coordinates: coords)
    let relative: UInt32 = 0x3152_4153
    guard readGuestPointerTestWords(from: descriptors[1], count: 20) ==
            [relative, 0, 7, 0, relative, 1, 0, 0, relative, 0, 2, 3, relative, 2, 0, 0, magic, 7, 0, 0] else {
        throw PresenterFailure("Der Aktivierungsdrag oder die erste Bewegung danach wurde falsch weitergeleitet.")
    }
    print("STEAMING_RELATIVE_ACTIVATION_DRAG=pass")
}

private func readGuestPointerTestWords(from descriptor: Int32, count: Int) -> [UInt32]? {
    var words = [UInt32](repeating: 0, count: count)
    let complete = words.withUnsafeMutableBytes { bytes in
        guard let start = bytes.baseAddress else { return false }
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.read(descriptor, start + offset, bytes.count - offset)
            if count > 0 {
                offset += count
            } else if count == 0 || errno != EINTR {
                return false
            }
        }
        return true
    }
    return complete ? words.map(UInt32.init(littleEndian:)) : nil
}

@MainActor
private func verifyGuestDrawableDensity(relay: GuestPointerRelay) throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw PresenterFailure("Metal-Gerät für den Bildgrößentest fehlt.") }
    let fullScreen = CGSize(width: 3840, height: 2160)
    let smallWindow = CGSize(width: 1000, height: 680)
    let sampleSizes = [
        (GuestPointerCoordinates(width: 1280, height: 800), CGSize(width: 1424, height: 800)),
        (GuestPointerCoordinates(width: 1920, height: 1200), CGSize(width: 2134, height: 1200))
    ]
    for (coordinates, target) in sampleSizes {
        let view = GuestPointerView(device: device, relay: relay, coordinates: coordinates)
        guard !view.autoResizeDrawable, let layer = view.layer as? CAMetalLayer else {
            throw PresenterFailure("Das Metal-Bildfenster konnte seine Auflösung nicht verwalten.")
        }
        view.applyDrawableDensity(backingPixels: fullScreen)
        guard view.drawableSize == target, layer.drawableSize == target else {
            throw PresenterFailure("Der Metal-Bildpuffer hat eine unerwartete Größe.")
        }
        view.applyDrawableDensity(backingPixels: .zero)
        view.applyDrawableDensity(backingPixels: CGSize(width: CGFloat.infinity, height: 2160))
        guard view.drawableSize == target, layer.drawableSize == target else {
            throw PresenterFailure("Ungültige Bildgrößen haben den Metal-Bildpuffer verändert.")
        }
        let oddSize = CGSize(width: coordinates.width + 1, height: coordinates.height + 1)
        view.applyDrawableDensity(backingPixels: oddSize)
        guard view.drawableSize == oddSize, layer.drawableSize == oddSize else {
            throw PresenterFailure("Der Bildpuffer muss an der Auflösungsgrenze in das Fenster passen.")
        }
        view.applyDrawableDensity(backingPixels: smallWindow)
        guard view.drawableSize == smallWindow, layer.drawableSize == smallWindow else {
            throw PresenterFailure("Der kleine Metal-Bildpuffer passt nicht zur Fenstergröße.")
        }
    }
    for (mode, backing) in [(AcceleratedDisplayMode.qhd, fullScreen), (.uhd, CGSize(width: 7680, height: 4320))] {
        let coordinates = GuestPointerCoordinates(width: mode.width, height: mode.height)
        let view = GuestPointerView(device: device, relay: relay, coordinates: coordinates)
        let current = view.drawableSize
        view.applyDrawableDensity(backingPixels: backing)
        let projected = coordinates.project(NSPoint(x: backing.width - 0.1, y: backing.height - 0.1),
                                            in: CGRect(origin: .zero, size: backing), flipped: true)
        guard view.autoResizeDrawable, view.drawableSize == current, coordinates.drawableSize(for: backing) == backing,
              projected?.0 == UInt32(mode.width - 1), projected?.1 == UInt32(mode.height - 1) else {
            throw PresenterFailure("Die \(mode.title)-Ansicht nutzt die native Ausgabefläche oder Mauskoordinaten nicht korrekt.")
        }
    }
    print("STEAMING_METAL_DRAWABLE_POLICY=pass")
}
