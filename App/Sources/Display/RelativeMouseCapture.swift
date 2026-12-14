import AppKit
import CoreGraphics

@MainActor
final class RelativeMouseCapture {
    enum Mode: Equatable { case off, armed, captured, releasing }

    private static var pendingRestore: RelativeMouseCapture?

    static var needsRestore: Bool { pendingRestore != nil }

    static func restorePendingCursor() {
        pendingRestore?.release()
    }

    struct Cursor {
        let associate: (Bool) -> Bool
        let hide: () -> Bool
        let show: () -> Bool
        var canRetry: @MainActor () -> Bool = { false }

        static var macOS: Cursor {
            Cursor(associate: { CGAssociateMouseAndMouseCursorPosition($0 ? 1 : 0) == .success },
                   hide: { CGDisplayHideCursor(kCGNullDirectDisplay) == .success },
                   show: { CGDisplayShowCursor(kCGNullDirectDisplay) == .success },
                   canRetry: { NSApp?.isActive == true })
        }
    }

    private(set) var mode: Mode = .off {
        didSet { if mode != oldValue { onChange?(mode) } }
    }
    var onChange: ((Mode) -> Void)?
    private let cursor: Cursor
    private var disassociated = false
    private var hidden = false
    private var remainder = CGPoint.zero
    private var consumedEscape = false
    private var restoreRetry: Task<Void, Never>?

    init(cursor: Cursor = .macOS) { self.cursor = cursor }

    func arm() {
        guard mode == .off else { return }
        Self.restorePendingCursor()
        guard !Self.needsRestore else { return }
        mode = .armed
    }

    func begin() -> Bool {
        guard mode == .armed else { return false }
        guard cursor.associate(false) else {
            mode = .off
            return false
        }
        disassociated = true
        guard cursor.hide() else {
            release()
            return false
        }
        hidden = true
        mode = .captured
        return true
    }

    func consumeEscapeDown(repeating: Bool) -> Bool {
        if mode != .off { consumedEscape = true }
        else if !repeating { consumedEscape = false }
        return consumedEscape
    }

    func consumeEscapeUp() -> Bool {
        defer { consumedEscape = false }
        return consumedEscape
    }

    func release() {
        restoreOnce()
        guard mode == .releasing, restoreRetry == nil, cursor.canRetry() else { return }
        restoreRetry = Task { @MainActor [weak self] in
            for delay in [25, 75, 150] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, self.cursor.canRetry() else { break }
                self.restoreOnce()
                if self.mode != .releasing { return }
            }
            self?.restoreRetry = nil
        }
    }

    private func restoreOnce() {
        restoreCursor()
        remainder = .zero
        if disassociated || hidden {
            // A stopped guest view can disappear before macOS allows cursor restoration.
            Self.pendingRestore = self
            mode = .releasing
        } else {
            restoreRetry?.cancel()
            restoreRetry = nil
            if Self.pendingRestore === self { Self.pendingRestore = nil }
            mode = .off
        }
    }

    private func restoreCursor() {
        if disassociated, cursor.associate(true) { disassociated = false }
        if hidden, cursor.show() { hidden = false }
    }

    func motion(x: CGFloat, y: CGFloat) -> [(Int16, Int16)] {
        guard mode == .captured, x.isFinite, y.isFinite else { return [] }
        let limit = CGFloat(Int16.max) * 4
        let totalX = remainder.x + min(limit, max(-limit, x))
        let totalY = remainder.y + min(limit, max(-limit, y))
        var wholeX = Int(totalX.rounded(.towardZero))
        var wholeY = Int(totalY.rounded(.towardZero))
        remainder = CGPoint(x: totalX - CGFloat(wholeX), y: totalY - CGFloat(wholeY))
        var motion: [(Int16, Int16)] = []
        while wholeX != 0 || wholeY != 0 {
            let x = Int16(clamping: wholeX)
            let y = Int16(clamping: wholeY)
            motion.append((x, y))
            wholeX -= Int(x)
            wholeY -= Int(y)
        }
        return motion
    }
}
