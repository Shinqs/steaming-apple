import AppKit
import SwiftUI
import Virtualization

struct AppView: View {
    private enum Panel: String, Identifiable {
        case settings, input, controllers, console, browser
        var id: String { rawValue }
    }

    private enum FocusAfterSheet { case mac, steamOS }

    @ObservedObject var session: GuestSession
    @ObservedObject var accelerated: AcceleratedGuestSession
    @AppStorage("autoStartSteamOS") private var autoStart = false
    @AppStorage("startZoomed") private var startZoomed = false
    @AppStorage("showPerformanceHUD") private var showPerformanceHUD = false
    @AppStorage("performanceHUDPosition") private var performanceHUDPosition = PerformanceHUDPosition.topTrailing
    @AppStorage("performancePingHost") private var performancePingHost = ""
    @State private var pingTargetDraft = ""
    @State private var panel: Panel?
    @State private var focusAfterSheet: FocusAfterSheet?
    @State private var showingForce = false
    @State private var log = ""
    @State private var displayZoomed = false
    @AppStorage("steamBrowserShiftTabHintSeen") private var shortcutHintSeen = false
    @State private var showShortcutHint = false
    @State private var steamFramePresented = false

    private var hasGuest: Bool { accelerated.desktop != nil || session.vm != nil }
    private var canPowerOff: Bool { accelerated.runtime != nil || session.vm != nil }

    var body: some View {
        Group {
            if accelerated.steamOnly { steamOnlyArea }
            else if hasGuest { guestArea } else { startScreen }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 430, minHeight: 470)
        .alert("Steaming Apple", isPresented: Binding(
            get: { accelerated.error != nil || session.error != nil },
            set: { if !$0 { clearError() } }
        )) {
            Button("OK", role: .cancel) { clearError() }
        } message: {
            Text(accelerated.error ?? session.error ?? "")
        }
        .confirmationDialog("VM sofort ausschalten?", isPresented: $showingForce, titleVisibility: .visible) {
            Button("Ausschalten", role: .destructive) { Task { await session.stopImmediately() } }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Ungespeicherte Daten im Gast können verloren gehen.")
        }
        .sheet(item: $panel, onDismiss: resolveGuestFocus) { selection in
            switch selection {
            case .settings: settingsSheet
            case .input: inputSheet
            case .controllers: controllerSheet
            case .console: consoleSheet
            case .browser: SteamBrowser(close: { panel = nil })
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleSteamBrowser)) { _ in
            if panel == .browser { panel = nil }
            else if panel == nil { show(.browser) }
        }
        .onChange(of: accelerated.phase) { _, phase in
            if phase != .running, panel == .browser { panel = nil }
        }
        .onAppear { displayZoomed = hasGuest && startZoomed }
        .onChange(of: hasGuest) { _, available in displayZoomed = available && startZoomed }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !accelerated.isEnabled && !hasGuest { session.refresh() }
        }
    }

    private var steamOnlyArea: some View {
        let visible = steamFramePresented && accelerated.desktop != nil &&
            accelerated.phase == .running && !accelerated.waitingForSteamClient
        return ZStack {
            Color.black
            if let desktop = accelerated.desktop {
                AcceleratedDesktopPane(desktop: desktop, zoomed: displayZoomed)
                    .allowsHitTesting(visible)
                    .accessibilityHidden(!visible)
                    .onReceive(desktop.$presentedFirstFrame) { steamFramePresented = $0 }
            }
            if !visible {
                Color.black
                VStack(spacing: 12) {
                    if accelerated.phase == .ready {
                        switch accelerated.profileStatus {
                        case .failed, .cancelled, .ready:
                            Text("Steam ist geschlossen.")
                            Button("Steam starten") {
                                if accelerated.canStart { accelerated.start() }
                                else { accelerated.prepareProfile(autoStart: true) }
                            }
                            .buttonStyle(.bordered)
                        default:
                            ProgressView("Steam wird geöffnet …")
                        }
                    } else if accelerated.phase == .stopping {
                        ProgressView("Steam wird beendet …")
                    } else {
                        steamLoadingStatus
                    }
                }
                .foregroundStyle(.white)
                .environment(\.colorScheme, .dark)
            }
        }
        .overlay(alignment: .topTrailing) {
            if visible && showShortcutHint && panel == nil {
                HStack(alignment: .top, spacing: 11) {
                    Image(systemName: "globe").font(.title3)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Zwischenbrowser · \(SteamBrowserShortcut.label)").font(.headline)
                        Text("Bei Valve heißt die Funktion Steam Community Overlay.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Schließen", systemImage: "xmark") { showShortcutHint = false }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                }
                .padding(14)
                .background(.regularMaterial, in: .rect(cornerRadius: 12))
                .environment(\.colorScheme, .dark)
                .padding(18)
            }
        }
        .task(id: visible) {
            guard visible, !shortcutHintSeen else { return }
            shortcutHintSeen = true
            showShortcutHint = true
            do { try await Task.sleep(for: .seconds(12)) } catch {}
            showShortcutHint = false
        }
    }

    private var guestArea: some View {
        VStack(spacing: 0) {
            sessionBar
            Divider()
            if let desktop = accelerated.desktop {
                AcceleratedDesktopPane(desktop: desktop, zoomed: displayZoomed)
                    .overlay(alignment: performanceHUDPosition.overlayAlignment ?? .topTrailing) {
                        if showPerformanceHUD && performanceHUDPosition != .toolbar {
                            PerformanceHUD(session: accelerated).padding(12).allowsHitTesting(false)
                        }
                    }
            } else if let vm = session.vm {
                if let hint = session.shutdownHint {
                    Text(hint).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 7)
                }
                GuestSurface(guest: vm, zoomed: displayZoomed)
            }
        }
    }

    private var sessionBar: some View {
        HStack(spacing: 10) {
            sessionIdentity
            Spacer(minLength: 0)
            if showPerformanceHUD && performanceHUDPosition == .toolbar && accelerated.desktop != nil &&
                accelerated.phase == .running && !accelerated.waitingForSteamClient && accelerated.steamUpdate == nil {
                PerformanceHUD(session: accelerated, inToolbar: true)
            }
            if #available(macOS 26, *) {
                GlassEffectContainer(spacing: 6) { sessionControls }
            } else {
                sessionControls
            }
        }
        .padding(.horizontal, 13)
        .frame(height: 44)
        .background(.bar)
    }

    private var sessionIdentity: some View {
        HStack(spacing: 8) {
            if accelerated.phase != .stopping && (accelerated.waitingForSteamClient || accelerated.steamUpdate != nil) {
                steamLoadingStatus
            } else {
                Image(systemName: "display").font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.accentColor).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("SteamOS").font(.subheadline.weight(.semibold))
                    Text(accelerated.isEnabled ? activeSessionDetail : session.phase.title)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var steamLoadingStatus: some View {
        if case let .downloading(current, total)? = accelerated.steamUpdate, total > 0 {
            VStack(alignment: .leading, spacing: 3) {
                Text("Steam-Update · \(100 * current / total) %")
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
                ProgressView(value: Double(current), total: Double(total))
                    .progressViewStyle(.linear).controlSize(.small).frame(maxWidth: 140)
                    .accessibilityLabel("Steam-Update")
                    .accessibilityValue(Text("\(current) von \(total) MiB geladen"))
            }
        } else {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Group {
                switch accelerated.steamUpdate {
                case .downloading: Text("Steam lädt ein Update …")
                case .installing: Text("Steam installiert das Update …")
                case .gamingClosed: Text("Steam wird beendet …")
                case nil: Text("Steam wird geöffnet …")
                }
            }
            .font(.subheadline.weight(.semibold))
        }
    }

    private var activeSessionDetail: String {
        if accelerated.phase == .stopping { return "Fährt herunter" }
        return accelerated.activeDisplayMode?.resolution ?? "Läuft"
    }

    private var sessionControls: some View {
        HStack(spacing: 8) {
            HostControlGroup {
                HostControlButton(title: displayZoomed ? "Ansicht einpassen" : "Ansicht vergrößern",
                                  symbol: displayZoomed ? "minus.magnifyingglass" : "plus.magnifyingglass",
                                  selected: displayZoomed) { displayZoomed.toggle() }
                HostControlButton(title: "Vollbild umschalten", symbol: "arrow.up.left.and.arrow.down.right") {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
                if accelerated.desktop != nil {
                    HostControlButton(title: showPerformanceHUD ? "Leistungsanzeige ausblenden" : "Leistungsanzeige einblenden",
                                      symbol: "speedometer", selected: showPerformanceHUD) {
                        showPerformanceHUD.toggle()
                    }
                    .accessibilityValue(showPerformanceHUD ? "Ein" : "Aus")
                }
            }
            HostControlGroup {
                HostControlButton(title: "Tastatur & Maus", symbol: "keyboard") { show(.input) }
                HostControlButton(title: "Controller", symbol: "gamecontroller") { show(.controllers) }
                HostControlButton(title: "Einstellungen", symbol: "gearshape") { show(.settings) }
            }
            if canPowerOff {
                HostControlGroup {
                    if accelerated.runtime != nil {
                        HostControlButton(title: "SteamOS herunterfahren", symbol: "power") {
                            accelerated.requestShutdown()
                        }
                        .disabled(accelerated.phase == .stopping)
                    } else {
                        legacyPower
                    }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var legacyPower: some View {
        Menu {
            if session.phase == .paused {
                Button("Fortsetzen", systemImage: "play.fill") { Task { await session.resumePaused() } }
            } else {
                Button("Herunterfahren", systemImage: "power") { session.requestShutdown() }
                    .disabled(session.phase != .running)
            }
            Button("Startprotokoll", systemImage: "text.alignleft") { show(.console) }
            Divider()
            Button("Sofort ausschalten", systemImage: "power", role: .destructive) { showingForce = true }
                .disabled(session.phase != .running && session.phase != .paused)
        } label: {
            Image(systemName: "power")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 29, height: 27)
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("SteamOS-Aktionen")
        .accessibilityLabel("SteamOS-Aktionen")
    }

    private var startScreen: some View {
        LaunchHome(status: startStatus, description: startDescription,
                   displaySummary: accelerated.canChooseDisplayMode ? accelerated.displayMode.resolution : nil,
                   memorySummary: accelerated.canChooseMemoryMode ? accelerated.memoryMode.title : nil,
                   settings: { show(.settings) }, inputHelp: { show(.input) },
                   controllerHub: { show(.controllers) }, modeControl: {
            if accelerated.canChooseStartupView {
                LaunchModePicker(selection: startupViewSelection)
                    .disabled(accelerated.phase != .ready)
            }
        }, sessionActions: {
            if accelerated.isEnabled {
                acceleratedLaunchAction
            } else {
                legacyLaunchAction
            }
        })
    }

    private var startStatus: LaunchStatus? {
        if accelerated.isEnabled { return accelerated.canStart ? .ready : nil }
        return session.phase == .ready && session.importing == nil
            ? (session.missing.isEmpty ? .ready : .setup) : nil
    }

    private var startDescription: String {
        if accelerated.canChooseStartupView {
            switch accelerated.startupView {
            case .gaming: return "Deine Steam-Bibliothek"
            case .desktop: return "Browser, Dateien und Apps"
            }
        }
        if !accelerated.isEnabled && !session.missing.isEmpty {
            return "Importiere die Startumgebung und das offizielle SteamOS-Abbild."
        }
        return "Spiele, Browser und Dateien in einem Mac-Fenster."
    }

    @ViewBuilder private var acceleratedLaunchAction: some View {
        switch accelerated.phase {
        case .ready:
            if accelerated.canStart {
                launchButton(accelerated.canChooseStartupView && accelerated.startupView == .gaming
                             ? "Spielmodus öffnen" : "Desktop öffnen") { accelerated.start() }
            } else {
                profilePreparationAction
            }
        case .starting, .running:
            HStack(spacing: 12) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("SteamOS wird gestartet …").font(.callout.weight(.semibold))
                Spacer(minLength: 0)
                Button("Abbrechen") { accelerated.requestShutdown() }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("SteamOS-Start abbrechen")
            }
        case .stopping:
            ProgressView("SteamOS fährt herunter …").controlSize(.small)
        }
    }

    @ViewBuilder private var profilePreparationAction: some View {
        switch accelerated.profileStatus {
        case .pending, .loading:
            HStack(spacing: 12) {
                ProgressView("SteamOS-Profil wird geprüft …").controlSize(.small)
                Spacer(minLength: 0)
                Button("Abbrechen") { accelerated.cancelProfilePreparation() }
                    .buttonStyle(.bordered)
                    .disabled(accelerated.profileStatus == .pending)
            }
        case .cancelling:
            ProgressView("Profilprüfung wird beendet …").controlSize(.small)
        case .cancelled:
            launchButton("Erneut versuchen") { accelerated.prepareProfile() }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 7) {
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                launchButton("Erneut versuchen") { accelerated.prepareProfile() }
            }
        case .ready:
            EmptyView()
        }
    }

    private var startupViewSelection: Binding<SteamStartupView> {
        Binding(
            get: { accelerated.startupView }, set: { accelerated.chooseStartupView($0) }
        )
    }

    private var startupViewPicker: some View {
        Picker("Startansicht", selection: startupViewSelection) {
            ForEach(SteamStartupView.allCases, id: \.self) { view in
                Text(view.title).tag(view)
            }
        }
    }

    private var displayModePicker: some View {
        Picker("Bildauflösung", selection: Binding(
            get: { accelerated.displayMode }, set: { accelerated.chooseDisplayMode($0) }
        )) {
            ForEach(accelerated.availableDisplayModes, id: \.self) { mode in
                Text("\(mode.title) · \(mode.resolution)").tag(mode)
            }
        }
    }

    private var memoryModePicker: some View {
        Picker("Beim Start zuweisen", selection: Binding(
            get: { accelerated.memoryMode }, set: { accelerated.chooseMemoryMode($0) }
        )) {
            ForEach(accelerated.availableMemoryModes, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }
    }

    @ViewBuilder private var legacyLaunchAction: some View {
        if let source = session.importing {
            switch source {
            case .valve: ProgressView("SteamOS-Abbild wird geprüft und entpackt …", value: session.importProgress)
            case .alpine: ProgressView("Startumgebung wird eingerichtet …").controlSize(.small)
            }
        } else if session.phase == .preparing {
            ProgressView("SteamOS-Systemkopie wird eingerichtet …").controlSize(.small)
        } else if session.phase == .starting || session.phase == .restoring {
            ProgressView(session.phase.title).controlSize(.small)
        } else if session.missing.isEmpty {
            launchButton(session.hasCheckpoint ? "Sitzung fortsetzen" : "Desktop öffnen") {
                Task { await session.start() }
            }
            .disabled(session.phase != .ready)
        } else {
            VStack(alignment: .leading, spacing: 7) {
                if session.assets.needsValve { setupRow(.valve, title: "SteamOS-Abbild") }
                if session.assets.needsAlpine { setupRow(.alpine, title: "Alpine-Startumgebung") }
                if !session.assets.needsValve && !session.assets.needsAlpine {
                    Text(session.missing.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                }
                Button("Erneut prüfen", systemImage: "arrow.clockwise") { session.refresh() }
                    .buttonStyle(.bordered)
            }
        }
    }

    private func launchButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: "play.fill", action: action)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .buttonStyle(LaunchButtonStyle())
    }

    private func setupRow(_ source: MediaSetup.Source, title: String) -> some View {
        HStack(spacing: 10) {
            Link("\(title) laden", destination: source.download)
            Button("Datei auswählen …") {
                let picker = NSOpenPanel()
                picker.title = title
                picker.canChooseDirectories = false
                picker.allowsMultipleSelection = false
                if picker.runModal() == .OK, let file = picker.url {
                    Task { await session.importMedia(file, from: source) }
                }
            }
            .buttonStyle(.bordered)
        }
        .controlSize(.small)
    }

    private var settingsSheet: some View {
        HostSheet(title: "Einstellungen", symbol: "gearshape", close: { panel = nil }) {
            Form {
                if accelerated.runtime != nil {
                    Section("Start") {
                        Toggle("SteamOS beim Öffnen starten", isOn: $autoStart)
                        if accelerated.canChooseStartupView {
                            startupViewPicker
                            if accelerated.startupViewChangePending {
                                Text("Die gewählte Ansicht gilt beim nächsten Start von SteamOS.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("Anzeige") {
                    if accelerated.canChooseDisplayMode {
                        displayModePicker
                        if accelerated.displayModeChangePending {
                            Text("\(accelerated.displayMode.resolution) gilt beim nächsten Start von SteamOS.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Gastansicht beim Start vergrößern", isOn: $startZoomed)
                }
                if accelerated.canChooseMemoryMode {
                    Section("Arbeitsspeicher") {
                        memoryModePicker
                        Text(accelerated.memoryModeChangePending
                             ? "\(accelerated.memoryMode.title) gilt beim nächsten Start von SteamOS."
                             : "SteamOS reserviert den gewählten RAM beim Start und gibt ihn beim Beenden wieder frei.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if accelerated.isEnabled {
                    Section("Leistungsanzeige") {
                        Toggle("Leistungsanzeige einblenden", isOn: $showPerformanceHUD)
                        Picker("Position", selection: $performanceHUDPosition) {
                            ForEach(PerformanceHUDPosition.allCases, id: \.self) { position in
                                Text(position.title).tag(position)
                            }
                        }
                        HStack {
                            TextField("Ziel für Mac-TCP-Aufbau", text: $pingTargetDraft,
                                      prompt: Text("store.steampowered.com"))
                                .onSubmit(savePingTarget)
                            Button("Übernehmen", action: savePingTarget)
                                .disabled(pingTargetDraft == performancePingHost)
                        }
                        .disabled(!showPerformanceHUD)
                        Text("Der optionale Netzwerkwert misst den TCP-Verbindungsaufbau vom Mac zum gewählten Ziel auf Port 443.")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("Anzeige-FPS und Bildzeiten messen die Ausgabe im Mac-Fenster. Spiel-FPS und Server-Ping findest du im jeweiligen Spiel, sofern es sie anzeigt.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Dateien") {
                    Button("Projektordner öffnen", systemImage: "folder") {
                        NSWorkspace.shared.open(session.assets.local.deletingLastPathComponent())
                    }
                    if !accelerated.isEnabled {
                        Button("Startprotokoll", systemImage: "text.alignleft") { show(.console) }
                    }
                }
            }
            .formStyle(.grouped)
            .frame(height: accelerated.isEnabled ? 425 : 222)
        }
        .onAppear { pingTargetDraft = performancePingHost }
    }

    private var inputSheet: some View {
        HostSheet(title: "Tastatur & Maus", symbol: "keyboard", close: { panel = nil }) {
            if let desktop = accelerated.desktop {
                InputHelp(accelerated: true, focusGuest: {
                    focusAfterSheet = .steamOS
                    panel = nil
                }, releaseGuest: {
                    desktop.view.releaseInput()
                    focusAfterSheet = .mac
                    panel = nil
                })
            } else {
                InputHelp(accelerated: accelerated.isEnabled)
            }
        }
    }

    private var controllerSheet: some View {
        let forwarding: ControllerHub.Forwarding
        if accelerated.canForwardGameControllers {
            forwarding = .available
        } else if accelerated.runtime != nil && accelerated.desktop == nil {
            forwarding = .afterStart
        } else {
            forwarding = .unavailable
        }
        return ControllerHub(forwarding: forwarding, forwardingChanged: accelerated.refreshControllerForwarding,
                             close: { panel = nil })
            .onAppear { accelerated.suspendControllerForwardingForHub(true) }
            .onDisappear { accelerated.suspendControllerForwardingForHub(false) }
    }

    private var consoleSheet: some View {
        HostSheet(title: "Startprotokoll", symbol: "text.alignleft", close: { panel = nil }) {
            VStack(alignment: .leading, spacing: 10) {
                Button("Aktualisieren", systemImage: "arrow.clockwise") { log = session.consoleTail() }
                ScrollView {
                    Text(log).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 8))
            }
            .padding(16)
            .frame(height: 350)
        }
    }

    private func show(_ selection: Panel) {
        if selection == .console { log = session.consoleTail() }
        if let view = accelerated.desktop?.view {
            if panel == nil {
                focusAfterSheet = view.window?.firstResponder === view ? .steamOS : nil
            }
            view.releaseInput()
        }
        panel = selection
    }

    private func resolveGuestFocus() {
        defer { focusAfterSheet = nil }
        if let focusAfterSheet, let view = accelerated.desktop?.view {
            view.window?.makeFirstResponder(focusAfterSheet == .steamOS ? view : nil)
        }
    }

    private func savePingTarget() {
        performancePingHost = pingTargetDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        pingTargetDraft = performancePingHost
    }

    private func clearError() {
        accelerated.error = nil
        session.error = nil
    }
}

private struct GuestSurface: NSViewRepresentable {
    let guest: VZVirtualMachine
    let zoomed: Bool

    func makeNSView(context: Context) -> DesktopScrollView {
        let display = VZVirtualMachineView()
        display.virtualMachine = guest
        display.automaticallyReconfiguresDisplay = false
        return DesktopScrollView(display: display)
    }

    func updateNSView(_ view: DesktopScrollView, context: Context) {
        if let display = view.documentView as? VZVirtualMachineView, display.virtualMachine !== guest {
            display.virtualMachine = guest
        }
        view.setZoomed(zoomed)
    }
}

private struct AcceleratedDesktopPane: View {
    @ObservedObject var desktop: AcceleratedDesktop
    let zoomed: Bool

    private var captureHint: String? {
        switch desktop.relativeMouseMode {
        case .off: nil
        case .armed: "Ins Spiel klicken · Esc zum Abbrechen"
        case .captured: "Maus erfasst · Esc zum Freigeben"
        case .releasing: "Maus wird freigegeben …"
        }
    }

    var body: some View {
        AcceleratedSurface(display: desktop.view, zoomed: zoomed)
            .overlay(alignment: .top) {
                if let captureHint {
                    Text(captureHint).font(.caption.weight(.medium))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.regularMaterial, in: .capsule)
                        .padding(.top, 10)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                if let error = desktop.error {
                    Text(error).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                } else if !desktop.presentedFirstFrame {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text(desktop.receivedFirstFrame ? "SteamOS-Anzeige wird geöffnet …" : "SteamOS wird geladen …")
                            .font(.headline)
                    }
                    .padding(.horizontal, 22).padding(.vertical, 16)
                    .background(.regularMaterial, in: .rect(cornerRadius: 12))
                    .allowsHitTesting(false)
                }
            }
    }
}

private struct AcceleratedSurface: NSViewRepresentable {
    let display: GuestPointerView
    let zoomed: Bool

    func makeNSView(context: Context) -> DesktopScrollView {
        let scroll = DesktopScrollView(display: display)
        DispatchQueue.main.async { [weak display] in
            if let display { display.window?.makeFirstResponder(display) }
        }
        return scroll
    }
    func updateNSView(_ view: DesktopScrollView, context: Context) { view.setZoomed(zoomed) }
}

private final class DesktopScrollView: NSScrollView {
    private let display: NSView
    private var zoomed = false

    init(display: NSView) {
        self.display = display
        super.init(frame: .zero)
        documentView = display
        backgroundColor = .black
        borderType = .noBorder
        scrollerStyle = .overlay
        autohidesScrollers = true
        minMagnification = 1
        maxMagnification = 1.55
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let viewport = contentView.frame.size
        guard viewport != display.frame.size, viewport.width > 0, viewport.height > 0 else { return }
        display.setFrameSize(viewport)
        applyZoom()
    }

    func setZoomed(_ newValue: Bool) {
        guard newValue != zoomed else { return }
        zoomed = newValue
        hasHorizontalScroller = zoomed
        hasVerticalScroller = zoomed
        applyZoom()
    }

    private func applyZoom() {
        let center = NSPoint(x: display.bounds.midX, y: display.bounds.midY)
        let target = zoomed ? maxMagnification : minMagnification
        setMagnification(target, centeredAt: contentView.convert(center, from: display))
        contentView.scroll(to: NSPoint(x: center.x - contentView.bounds.width / 2,
                                       y: center.y - contentView.bounds.height / 2))
        reflectScrolledClipView(contentView)
    }
}
