import AppKit
import Combine
import GameController
import SwiftUI

@MainActor
struct ControllerHub: View {
    enum Forwarding {
        case afterStart, available, unavailable

        var detail: String {
            switch self {
            case .afterStart:
                "Beim nächsten Start steht dein verbundener Controller in SteamOS bereit."
            case .available:
                "Solange dieses Fenster offen ist, gehen die Tasten an den Test. Danach steuerst du SteamOS."
            case .unavailable:
                "Du kannst den Controller in diesem Fenster testen."
            }
        }
    }

    let forwarding: Forwarding
    let forwardingChanged: () -> Void
    let close: () -> Void
    @AppStorage("forwardGameControllers") private var forwardingEnabled = true
    @AppStorage("controllerStickDeadzone") private var stickDeadzone = 0.08
    @State private var controllers: [GCController] = []
    @State private var selectedID: ObjectIdentifier?
    @State private var discovery: UUID?

    private var selectedController: GCController? {
        controllers.first { ObjectIdentifier($0) == selectedID }
    }

    var body: some View {
        HostSheet(title: "Controller", symbol: "gamecontroller", close: close) {
            VStack(alignment: .leading, spacing: 0) {
                if let selectedController {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 13) {
                            devicePicker(selectedController)
                            LiveControllerInput(controller: selectedController)
                                .id(ObjectIdentifier(selectedController))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                    }
                    .frame(height: 262)
                    .scrollBounceBehavior(.basedOnSize)
                } else {
                    HStack(alignment: .center, spacing: 14) {
                        Image(systemName: "gamecontroller")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 42, height: 42)
                            .background(Color.accentColor.opacity(0.10), in: .rect(cornerRadius: 10))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Kein Controller verbunden").font(.headline)
                            Text("Verbinde deinen Controller per USB oder Bluetooth.")
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(20)
                }
                Divider()
                VStack(alignment: .leading, spacing: 9) {
                    Text("SteamOS-Steuerung")
                        .font(.callout.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Toggle("Controller in SteamOS verwenden", isOn: $forwardingEnabled)
                        .disabled(forwarding == .unavailable)
                    Text(forwarding == .available && !forwardingEnabled ? "Controller-Eingaben bleiben am Mac." : forwarding.detail)
                        .font(.caption).foregroundStyle(.secondary)
                    LabeledContent("Stick-Totzone", value: stickDeadzone.formatted(.percent.precision(.fractionLength(0))))
                        .font(.callout).monospacedDigit()
                        .accessibilityHidden(true)
                    Slider(value: $stickDeadzone, in: 0...0.25, step: 0.01) {
                        Text("Stick-Totzone")
                    }
                    .labelsHidden()
                    .accessibilityValue(stickDeadzone.formatted(.percent.precision(.fractionLength(0))))
                    .disabled(forwarding == .unavailable || !forwardingEnabled)
                    Text("Tastenbelegung pro Spiel · Steam Input")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(20)
                Divider()
                HStack(spacing: 10) {
                    Button(controllers.isEmpty ? "Bluetooth öffnen" : "macOS-Einstellungen",
                           systemImage: "gearshape", action: openSystemSettings)
                    Spacer(minLength: 8)
                    if discovery != nil {
                        ProgressView().controlSize(.small).accessibilityLabel("Controller-Suche läuft")
                    }
                    Button(discovery == nil ? "Controller suchen" : "Suche läuft …", systemImage: "magnifyingglass",
                           action: startDiscovery)
                        .buttonStyle(.borderedProminent)
                        .disabled(discovery != nil)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(.bar)
            }
        }
        .onAppear(perform: refreshControllers)
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect).receive(on: RunLoop.main)) { _ in
            refreshControllers()
        }
        .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect).receive(on: RunLoop.main)) { _ in
            refreshControllers()
        }
        .onChange(of: forwardingEnabled) { _, _ in forwardingChanged() }
        .onChange(of: stickDeadzone) { _, _ in forwardingChanged() }
        .onDisappear(perform: stopDiscovery)
    }

    private func devicePicker(_ controller: GCController) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if controllers.count > 1 {
                Picker("Verbundener Controller", selection: $selectedID) {
                    ForEach(controllers, id: \.self) { device in
                        Text(deviceName(device)).tag(Optional(ObjectIdentifier(device)))
                    }
                }
            } else {
                Label(deviceName(controller), systemImage: "gamecontroller.fill")
                    .font(.headline).accessibilityAddTraits(.isHeader)
            }
            Text(controller.extendedGamepad == nil ? "Dieses Profil kannst du am Mac testen." : "Bewege Sticks und drücke Tasten zum Testen.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func deviceName(_ controller: GCController) -> String {
        controller.vendorName ?? controller.productCategory
    }

    private func refreshControllers() {
        let current = GCController.controllers().filter { !$0.isSnapshot }
        if current != controllers { controllers = current }
        if !current.contains(where: { ObjectIdentifier($0) == selectedID }) {
            selectedID = current.first.map(ObjectIdentifier.init)
        }
    }

    private func startDiscovery() {
        guard discovery == nil else { return }
        let token = UUID()
        discovery = token
        GCController.startWirelessControllerDiscovery {
            Task { @MainActor in
                guard discovery == token else { return }
                discovery = nil
                refreshControllers()
            }
        }
    }

    private func stopDiscovery() {
        guard discovery != nil else { return }
        discovery = nil
        GCController.stopWirelessControllerDiscovery()
    }

    private func openSystemSettings() {
        let pane = controllers.isEmpty ? "com.apple.BluetoothSettings" : "com.apple.Game-Controller-Settings.extension"
        if let url = URL(string: "x-apple.systempreferences:\(pane)"), NSWorkspace.shared.open(url) { return }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct ControllerInputSample: Equatable {
    struct Stick: Equatable {
        let x: Float
        let y: Float

        init(_ direction: GCControllerDirectionPad) {
            x = ControllerInputSample.normalized(direction.xAxis.value, minimum: -1)
            y = ControllerInputSample.normalized(direction.yAxis.value, minimum: -1)
        }
    }

    struct ButtonState: Identifiable, Equatable {
        let id: String
        let label: String
        let accessibilityName: String
        let pressed: Bool

        init(_ id: String, _ label: String, _ button: GCControllerButtonInput) {
            self.id = id
            self.label = label
            accessibilityName = button.localizedName ?? label
            pressed = button.isPressed
        }
    }

    let leftStick: Stick?
    let rightStick: Stick?
    let leftTrigger: Float?
    let rightTrigger: Float?
    let buttons: [ButtonState]

    init(controller: GCController) {
        if let pad = controller.extendedGamepad {
            leftStick = Stick(pad.leftThumbstick)
            rightStick = Stick(pad.rightThumbstick)
            leftTrigger = Self.normalized(pad.leftTrigger.value, minimum: 0)
            rightTrigger = Self.normalized(pad.rightTrigger.value, minimum: 0)
            let elements: [(String, GCControllerButtonInput?)] = [
                ("A", pad.buttonA), ("B", pad.buttonB), ("X", pad.buttonX), ("Y", pad.buttonY),
                ("LB", pad.leftShoulder), ("RB", pad.rightShoulder), ("Menü", pad.buttonMenu),
                ("Optionen", pad.buttonOptions), ("Home", pad.buttonHome),
                ("L3", pad.leftThumbstickButton), ("R3", pad.rightThumbstickButton),
                ("↑", pad.dpad.up), ("↓", pad.dpad.down), ("←", pad.dpad.left), ("→", pad.dpad.right),
            ]
            buttons = elements.compactMap { label, button in
                button.map { ButtonState(label, label, $0) }
            }
        } else {
            leftStick = nil
            rightStick = nil
            leftTrigger = nil
            rightTrigger = nil
            var seen = Set<ObjectIdentifier>()
            buttons = controller.physicalInputProfile.buttons.sorted { $0.key < $1.key }.compactMap { key, button in
                guard seen.insert(ObjectIdentifier(button)).inserted else { return nil }
                return ButtonState(key, button.localizedName ?? key, button)
            }
        }
    }

    private static func normalized(_ value: Float, minimum: Float) -> Float {
        guard value.isFinite else { return 0 }
        return (min(1, max(minimum, value)) * 100).rounded() / 100
    }
}

@MainActor
private struct LiveControllerInput: View {
    let controller: GCController
    @State private var sample: ControllerInputSample?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let sample {
                if let left = sample.leftStick, let right = sample.rightStick {
                    HStack(spacing: 16) {
                        stick("Linker Stick", left)
                        stick("Rechter Stick", right)
                    }
                }
                if let left = sample.leftTrigger, let right = sample.rightTrigger {
                    HStack(spacing: 16) {
                        trigger("Linker Trigger", left)
                        trigger("Rechter Trigger", right)
                    }
                }
                if sample.buttons.isEmpty {
                    Text("Dieses Profil meldet keine Tastenwerte.").font(.callout).foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 54), spacing: 5)], spacing: 5) {
                        ForEach(sample.buttons) { button in
                            Text(button.label).font(.caption.weight(.medium)).lineLimit(1)
                                .foregroundStyle(button.pressed ? Color.white : Color.primary)
                                .frame(maxWidth: .infinity, minHeight: 23)
                                .background(button.pressed ? Color.accentColor : Color.primary.opacity(0.08), in: .capsule)
                                .help(button.accessibilityName)
                                .accessibilityLabel(button.accessibilityName)
                                .accessibilityValue(button.pressed ? "Gedrückt" : "Nicht gedrückt")
                        }
                    }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                let update = ControllerInputSample(controller: controller)
                if update != sample { sample = update }
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    private func stick(_ name: String, _ position: ControllerInputSample.Stick) -> some View {
        let radius = max(1, hypot(position.x, position.y))
        return VStack(spacing: 4) {
            Text(name).font(.caption.weight(.medium))
            ZStack {
                Circle().fill(Color.primary.opacity(0.06))
                Circle().strokeBorder(Color.primary.opacity(0.18))
                Rectangle().fill(Color.primary.opacity(0.14)).frame(width: 50, height: 1)
                Rectangle().fill(Color.primary.opacity(0.14)).frame(width: 1, height: 50)
                Circle().fill(Color.accentColor).frame(width: 9, height: 9)
                    .offset(x: CGFloat(position.x / radius) * 24, y: CGFloat(-position.y / radius) * 24)
            }
            .frame(width: 60, height: 60).accessibilityHidden(true)
            Text("X \(number(position.x))  Y \(number(position.y))")
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func trigger(_ name: String, _ value: Float) -> some View {
        ProgressView(value: Double(value), total: 1) {
            LabeledContent(name, value: number(value)).font(.caption2.monospacedDigit())
        }
        .accessibilityLabel(name)
        .accessibilityValue(number(value))
    }

    private func number(_ value: Float) -> String {
        value.formatted(.number.precision(.fractionLength(2)))
    }
}
