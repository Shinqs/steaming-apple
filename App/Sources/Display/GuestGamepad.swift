import AppKit
import Darwin
import GameController

@MainActor
final class GuestGamepadForwarding {
    private struct InputState: Equatable {
        var buttons: UInt32 = 0
        var left: UInt32 = 0
        var right: UInt32 = 0
        var triggers: UInt32 = 0

        var isReleased: Bool {
            func nearCenter(_ axes: UInt32, threshold: Int) -> Bool {
                let first = Int(Int16(bitPattern: UInt16(truncatingIfNeeded: axes)))
                let second = Int(Int16(bitPattern: UInt16(truncatingIfNeeded: axes >> 16)))
                return abs(first) <= threshold && abs(second) <= threshold
            }
            return buttons == 0 && nearCenter(left, threshold: 1_638) &&
                nearCenter(right, threshold: 1_638) && nearCenter(triggers, threshold: 655)
        }
    }

    private struct Controller {
        let device: GCController
        let profile: GCExtendedGamepad
        let slot: UInt32
        let buttons: [GCControllerButtonInput?]
        let originalQueue: DispatchQueue
        let originalHandler: GCExtendedGamepadValueChangedHandler?
        var armed = false
        var last = InputState()

        func read(stickDeadzone: Float) -> InputState {
            let mask = buttons.enumerated().reduce(into: UInt32(0)) { mask, button in
                if button.element?.isPressed == true { mask |= UInt32(1) << button.offset }
            }
            func stick(_ axes: GCControllerDirectionPad) -> UInt32 {
                let x = axes.xAxis.value
                let y = -axes.yAxis.value
                guard x.isFinite, y.isFinite else { return 0 }
                if stickDeadzone == 0 { return GuestControllerPacket.pack(Self.quantize(x), Self.quantize(y)) }
                let magnitude = hypotf(x, y)
                guard magnitude > stickDeadzone else { return 0 }
                let adjusted = min(1, (magnitude - stickDeadzone) / (1 - stickDeadzone)) / magnitude
                return GuestControllerPacket.pack(Self.quantize(x * adjusted), Self.quantize(y * adjusted))
            }
            return InputState(buttons: mask, left: stick(profile.leftThumbstick), right: stick(profile.rightThumbstick),
                              triggers: GuestControllerPacket.pack(Self.quantize(profile.leftTrigger.value, lower: 0),
                                                                   Self.quantize(profile.rightTrigger.value, lower: 0)))
        }

        private static func quantize(_ value: Float, lower: Float = -1) -> Int16 {
            guard value.isFinite else { return 0 }
            return Int16((min(1, max(lower, value)) * 32_767).rounded())
        }
    }

    private let relay: GuestPointerRelay
    private weak var view: GuestPointerView?
    private var controllers: [ObjectIdentifier: Controller] = [:]
    private var observations: [NSObjectProtocol] = []
    private var focused = false
    private var suspended = false
    private var stickDeadzone: Float = 0.08

    init(relay: GuestPointerRelay, view: GuestPointerView) {
        self.relay = relay
        self.view = view
        view.windowChanged = { [weak self] in self?.refreshFocus() }
    }

    static func supportsFixture(_ fixture: URL) -> Bool {
        let marker = fixture.appending(path: "Guest/pilot-assets/controller-forwarding")
        let fd = open(marker.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let expected = Data("SAC1\n".utf8)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              info.st_nlink == 1, info.st_size == expected.count else { return false }
        return (try? file.read(upToCount: expected.count + 1)) == expected
    }

    func configure(enabled: Bool, stickDeadzone preference: Double) {
        let updated = preference.isFinite ? Float(min(0.25, max(0, preference))) : 0.08
        let changedDeadzone = updated != stickDeadzone
        stickDeadzone = updated
        if enabled == !observations.isEmpty {
            if changedDeadzone {
                for id in Array(controllers.keys) { publish(id) }
            }
            return
        }
        if enabled {
            let center = NotificationCenter.default
            for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
                observations.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshDevices() }
                })
            }
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                         NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                observations.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshFocus() }
                })
            }
            refreshFocus()
            refreshDevices()
        } else {
            observations.forEach(NotificationCenter.default.removeObserver)
            observations.removeAll()
            for id in Array(controllers.keys) { detach(id) }
            focused = false
        }
    }

    func setSuspended(_ suspended: Bool) {
        self.suspended = suspended
        refreshFocus()
    }

    private func refreshDevices() {
        guard !observations.isEmpty else { return }
        let devices = GCController.controllers().filter { !$0.isSnapshot && $0.extendedGamepad != nil }
        let connected = Set(devices.map(ObjectIdentifier.init))
        for id in controllers.keys.filter({ !connected.contains($0) }) { detach(id) }
        for device in devices {
            let id = ObjectIdentifier(device)
            guard controllers[id] == nil, let profile = device.extendedGamepad,
                  let slot = (0..<UInt32(4)).first(where: { slot in !controllers.values.contains(where: { $0.slot == slot }) })
            else { continue }
            var controller = Controller(device: device, profile: profile, slot: slot,
                                        buttons: [profile.buttonA, profile.buttonB, profile.buttonX, profile.buttonY,
                                                  profile.leftShoulder, profile.rightShoulder, profile.buttonOptions,
                                                  profile.buttonMenu, profile.buttonHome, profile.leftThumbstickButton,
                                                  profile.rightThumbstickButton, profile.dpad.up, profile.dpad.down,
                                                  profile.dpad.left, profile.dpad.right],
                                        originalQueue: device.handlerQueue, originalHandler: profile.valueChangedHandler)
            controller.armed = focused && controller.read(stickDeadzone: stickDeadzone).isReleased
            controllers[id] = controller
            emit(.attach, slot)
            device.handlerQueue = .main
            profile.valueChangedHandler = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.publish(id) }
            }
        }
    }

    private func detach(_ id: ObjectIdentifier) {
        guard let controller = controllers.removeValue(forKey: id) else { return }
        controller.profile.valueChangedHandler = controller.originalHandler
        controller.device.handlerQueue = controller.originalQueue
        emit(.detach, controller.slot)
    }

    private func refreshFocus() {
        let focused = !suspended && !observations.isEmpty && NSApp?.isActive == true && view?.window?.isKeyWindow == true
        guard focused != self.focused else { return }
        self.focused = focused
        for id in Array(controllers.keys) {
            guard var controller = controllers[id] else { continue }
            controller.armed = focused && controller.read(stickDeadzone: stickDeadzone).isReleased
            controller.last = InputState()
            controllers[id] = controller
            if !focused { emit(.neutral, controller.slot) }
        }
    }

    private func publish(_ id: ObjectIdentifier) {
        guard focused, let controller = controllers[id] else { return }
        let state = controller.read(stickDeadzone: stickDeadzone)
        guard controller.armed else {
            if state.isReleased { controllers[id]?.armed = true }
            return
        }
        let previous = controller.last
        if state.buttons != previous.buttons { emit(.buttons, controller.slot, state.buttons) }
        if state.left != previous.left { emit(.leftStick, controller.slot, state.left) }
        if state.right != previous.right { emit(.rightStick, controller.slot, state.right) }
        if state.triggers != previous.triggers { emit(.triggers, controller.slot, state.triggers) }
        controllers[id]?.last = state
    }

    private func emit(_ action: GuestControllerPacket.Action, _ slot: UInt32, _ value: UInt32 = 0) {
        relay.send(GuestControllerPacket(action: action, slot: slot, value: value))
    }
}
