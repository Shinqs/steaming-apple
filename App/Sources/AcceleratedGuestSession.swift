import AppKit
import Combine
import Darwin
import Dispatch
import os

let acceleratedStartupLog = Logger(subsystem: "local.steamingapple", category: "guest-startup")

@MainActor
final class AcceleratedGuestSession: ObservableObject {
    enum Phase { case ready, starting, running, stopping }
    enum ProfileStatus: Equatable { case pending, loading, cancelling, cancelled, failed(String), ready }

    @Published private(set) var profileStatus: ProfileStatus = .pending
    @Published private(set) var desktop: AcceleratedDesktop?
    @Published private(set) var phase: Phase = .ready
    @Published private(set) var steamUpdate: AcceleratedSteamUpdate?
    @Published private(set) var waitingForSteamClient = false
    @Published private(set) var displayMode: AcceleratedDisplayMode
    @Published private(set) var activeDisplayMode: AcceleratedDisplayMode?
    @Published private(set) var startupView: SteamStartupView
    @Published private(set) var activeStartupView: SteamStartupView?
    @Published private(set) var memoryMode: AcceleratedMemoryMode
    @Published private(set) var activeMemoryMode: AcceleratedMemoryMode?
    @Published var error: String?

    private static let displayModeKey = "acceleratedDisplayMode"
    private static let startupViewKey = "steamStartupView"
    private static let memoryModeKey = "acceleratedMemoryMode"
    let runtime: AcceleratedGuestRuntime?
    let steamOnly: Bool
    private let verifyInputWindow: Bool
    private let preferences: UserDefaults
    private let readMemoryPressure: () -> UInt32?
    private let profileLoader: @Sendable (AcceleratedGuestRuntime, Bool) throws -> AcceleratedLaunchProfile
    private var profileTask: Task<Void, Never>?
    private var launchProfile: AcceleratedLaunchProfile?
    private var stop: AcceleratedGuestStop?
    private var metalWarmup: Task<MetalSurface.Program, Error>?
    private var completion: (() -> Void)?
    private var steamQuitConsole: URL?
    private var steamQuitTask: Task<Void, Never>?
    private var controllerHubOpen = false
    private var interactiveActivity: NSObjectProtocol?
    var availableDisplayModes: [AcceleratedDisplayMode] { launchProfile?.displayModes ?? [.standard] }
    var availableMemoryModes: [AcceleratedMemoryMode] { launchProfile?.memoryModes ?? [.automatic] }

    init(runtime: AcceleratedGuestRuntime?, desktop: AcceleratedDesktop?, verifyInputWindow: Bool = false,
         steamOnly: Bool = false, preferences: UserDefaults = .standard,
         memoryPressureReader: (() -> UInt32?)? = nil,
         profileLoader: @escaping @Sendable (AcceleratedGuestRuntime, Bool) throws -> AcceleratedLaunchProfile = {
             try $0.launchProfile(verifyInputWindow: $1)
         }) {
        self.runtime = runtime
        self.steamOnly = steamOnly
        self.desktop = desktop
        self.verifyInputWindow = verifyInputWindow
        self.preferences = preferences
        readMemoryPressure = memoryPressureReader ?? Self.currentMemoryPressure
        self.profileLoader = profileLoader
        displayMode = .standard
        startupView = .desktop
        memoryMode = .automatic
    }

    func prepareProfile(autoStart: Bool = false) {
        guard phase == .ready, profileTask == nil, launchProfile == nil, let runtime else { return }
        let load = profileLoader
        let verifyInputWindow = self.verifyInputWindow
        profileTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result {
                try Task.checkCancellation()
                return try load(runtime, verifyInputWindow)
            }
            await self?.finishProfilePreparation(result, autoStart: autoStart, cancelled: Task.isCancelled)
        }
        profileStatus = .loading
    }

    func cancelProfilePreparation() {
        guard profileStatus == .loading else { return }
        profileTask?.cancel()
        profileStatus = .cancelling
    }

    private func finishProfilePreparation(_ result: Result<AcceleratedLaunchProfile, Error>,
                                          autoStart: Bool, cancelled: Bool) {
        profileTask = nil
        if cancelled || profileStatus == .cancelling {
            profileStatus = .cancelled
            return
        }
        switch result {
        case .failure(let error):
            profileStatus = .failed(error.localizedDescription)
        case .success(let profile):
            guard !steamOnly || profile.supportsGaming else {
                profileStatus = .failed("Dieses Profil unterstützt Steam Gaming nicht.")
                return
            }
            let savedMode = preferences.string(forKey: Self.displayModeKey)
                .flatMap(AcceleratedDisplayMode.init(rawValue:)) ?? .standard
            let savedMemory = preferences.string(forKey: Self.memoryModeKey)
                .flatMap(AcceleratedMemoryMode.init(rawValue:)) ?? .automatic
            let savedView = preferences.string(forKey: Self.startupViewKey).flatMap(SteamStartupView.init(rawValue:))
            displayMode = profile.displayModes.contains(savedMode) ? savedMode : .standard
            memoryMode = profile.memoryModes.contains(savedMemory) ? savedMemory : .automatic
            startupView = steamOnly ? .gaming : (profile.supportsGaming ? (savedView ?? .gaming) : .desktop)
            launchProfile = profile
            profileStatus = .ready
            if autoStart { start() }
        }
    }

    var isEnabled: Bool { runtime != nil || desktop != nil }
    var canStart: Bool { phase == .ready && (desktop != nil || profileStatus == .ready) }
    var canChooseDisplayMode: Bool { availableDisplayModes.count > 1 }
    var displayModeChangePending: Bool { activeDisplayMode.map { $0 != displayMode } ?? false }
    var canChooseStartupView: Bool { launchProfile?.supportsGaming == true }
    var startupViewChangePending: Bool { activeStartupView.map { $0 != startupView } ?? false }
    var canChooseMemoryMode: Bool { availableMemoryModes.count > 1 }
    var memoryModeChangePending: Bool { activeMemoryMode.map { $0 != memoryMode } ?? false }
    var canForwardGameControllers: Bool { phase == .running && desktop?.supportsGameControllers == true }

    func refreshControllerForwarding() {
        let preferences = UserDefaults.standard
        let enabled = preferences.object(forKey: "forwardGameControllers") as? Bool ?? true
        let deadzone = preferences.object(forKey: "controllerStickDeadzone") as? Double ?? 0.08
        desktop?.suspendGameControllers(controllerHubOpen)
        desktop?.configureGameControllers(enabled: enabled, stickDeadzone: deadzone)
    }

    func suspendControllerForwardingForHub(_ suspended: Bool) {
        controllerHubOpen = suspended
        desktop?.suspendGameControllers(suspended)
    }

    func chooseDisplayMode(_ mode: AcceleratedDisplayMode) {
        guard availableDisplayModes.contains(mode), mode != displayMode else { return }
        preferences.set(mode.rawValue, forKey: Self.displayModeKey)
        displayMode = mode
    }

    func chooseStartupView(_ view: SteamStartupView) {
        guard !steamOnly, canChooseStartupView, view != startupView else { return }
        preferences.set(view.rawValue, forKey: Self.startupViewKey)
        startupView = view
    }

    func chooseMemoryMode(_ mode: AcceleratedMemoryMode) {
        guard mode != memoryMode, availableMemoryModes.contains(mode) else { return }
        preferences.set(mode.rawValue, forKey: Self.memoryModeKey)
        memoryMode = mode
    }

    private nonisolated static func currentMemoryPressure() -> UInt32? {
        var flags: UInt32 = 0
        var size = MemoryLayout<UInt32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &flags, &size, nil, 0) == 0,
              size == MemoryLayout<UInt32>.size else { return nil }
        return flags
    }

    func start() {
        guard canStart else { return }
        if let desktop {
            phase = .running
            refreshControllerForwarding()
            desktop.start()
            return
        }
        guard let runtime = launchProfile?.runtime else { return }
        let critical = UInt32(DispatchSource.MemoryPressureEvent.critical.rawValue)
        if let flags = readMemoryPressure(), flags & critical != 0 {
            error = "macOS meldet kritischen Speicherdruck. Warte kurz und starte SteamOS erneut."
            return
        }
        error = nil
        interactiveActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Interactive SteamOS input and display")
        let mode = displayMode
        let view = steamOnly ? .gaming : (canChooseStartupView ? startupView : .desktop)
        let memory = memoryMode
        activeDisplayMode = mode
        activeStartupView = view
        activeMemoryMode = memory
        waitingForSteamClient = steamOnly
        phase = .starting
        let stop = AcceleratedGuestStop()
        self.stop = stop
        let verifyInputWindow = self.verifyInputWindow
        let steamOnly = self.steamOnly
        let warmup = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let program = try MetalSurface.compileProgram()
            try Task.checkCancellation()
            return program
        }
        metalWarmup = warmup
        acceleratedStartupLog.info("Guest boot enqueued")
        Task.detached(priority: .userInitiated) { [weak self] in
            acceleratedStartupLog.info("Guest boot task entered")
            let failure: String?
            let packedFullFrames = mode == .uhd && runtime.supportsPackedFullFrames
            let supportsSteamQuit = !verifyInputWindow && runtime.supportsSteamQuitRequest
            let sharedFrameSlot = runtime.openSharedFrameSlot(for: mode, requiresInputTarget: verifyInputWindow)
            do {
                try runtime.run(stop: stop, displayMode: mode, startupView: view, memoryMode: memory,
                                compactHeartbeat: true, damageRectangles: true, steamUpdate: { update, waiting in
                    Task { @MainActor [weak self] in
                        guard let self, self.stop === stop, self.phase == .starting || self.phase == .running else { return }
                        if update == .gamingClosed {
                            self.waitingForSteamClient = true
                            self.requestShutdown()
                            return
                        }
                        self.steamUpdate = update
                        self.waitingForSteamClient = waiting
                    }
                }, steamOnly: steamOnly, requiresInputTarget: verifyInputWindow, receiveAudio: { connection, stop in
                    try GuestAudioOutput.play(connection, stop: stop)
                }, sharedFrameSlot: sharedFrameSlot) { display, input, console in
                    Task { @MainActor [weak self] in
                        guard self?.stop === stop, self?.phase == .starting else { return }
                        let warmedProgram = try? await warmup.value
                        self?.accept(display: display, input: input, stop: stop, runtime: runtime, displayMode: mode,
                                     packedFullFrames: packedFullFrames, warmedProgram: warmedProgram,
                                     steamQuitConsole: supportsSteamQuit ? console : nil, sharedFrameSlot: sharedFrameSlot)
                    }
                }
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            await self?.finish(stop: stop, failure: failure)
        }
    }

    func requestShutdown(completion: (() -> Void)? = nil) {
        guard phase != .ready else { completion?(); return }
        if let completion { self.completion = completion }
        if phase != .stopping {
            let prepareSteamQuit = SteamQuitHandshake.canRequest(
                running: phase == .running, firstFrame: desktop?.receivedFirstFrame == true,
                steamLoading: waitingForSteamClient || steamUpdate != nil, healthy: error == nil && desktop?.error == nil,
                negotiatedFixture: steamQuitConsole != nil, stopping: stop?.isRequested != false)
            phase = .stopping
            desktop?.expectTransportClosure()
            cancelMetalWarmup()
            steamUpdate = nil
            waitingForSteamClient = false
            if prepareSteamQuit, let desktop, let stop, let steamQuitConsole {
                let request = SteamQuitHandshake(token: UInt32.random(in: 1...UInt32.max),
                    deadline: ContinuousClock().now.advanced(by: SteamQuitHandshake.maximumWait))
                let input = desktop.steamQuitInput
                steamQuitTask = Task.detached(priority: .userInitiated) { [weak self] in
                    let outcome = await request.run(console: steamQuitConsole,
                                                      ownerStopped: { stop.isRequested || input.isClosed() },
                                                      send: input.send)
                    await self?.finishSteamQuit(stop: stop, outcome: outcome)
                }
            } else {
                desktop?.stopAndReport()
                stop?.request()
            }
        }
        if runtime == nil {
            phase = .ready
            let callback = self.completion
            self.completion = nil
            callback?()
        }
    }

    private func accept(display: FileHandle, input: FileHandle, stop: AcceleratedGuestStop,
                        runtime: AcceleratedGuestRuntime, displayMode: AcceleratedDisplayMode, packedFullFrames: Bool,
                        warmedProgram: MetalSurface.Program?, steamQuitConsole: URL?, sharedFrameSlot: SharedFrameSlot?) {
        guard self.stop === stop, phase == .starting, !stop.isRequested else { return }
        metalWarmup = nil
        do {
            let controllerSupport = !verifyInputWindow && GuestGamepadForwarding.supportsFixture(runtime.fixture)
            let desktop = try AcceleratedDesktop(display: display, input: input, width: displayMode.width,
                                                 height: displayMode.height,
                                                 inputTrace: verifyInputWindow ? PilotVisibleInputTrace() : nil,
                                                 controllerSupport: controllerSupport, packedFullFrames: packedFullFrames,
                                                 cursorShapes: !verifyInputWindow && runtime.supportsGuestCursorShapes,
                                                 warmedProgram: warmedProgram,
                                                 relativeMouseSupport: !verifyInputWindow && runtime.supportsRelativeMouse,
                                                 sharedFrameSlot: sharedFrameSlot)
            self.desktop = desktop
            self.steamQuitConsole = steamQuitConsole
            phase = .running
            refreshControllerForwarding()
            desktop.start(ownerIsStopping: { stop.isRequested })
        } catch {
            self.error = error.localizedDescription
            requestShutdown()
        }
    }

    private func finishSteamQuit(stop: AcceleratedGuestStop, outcome: SteamQuitHandshake.Outcome) {
        guard self.stop === stop, phase == .stopping, steamQuitTask != nil else { return }
        steamQuitTask = nil
        acceleratedStartupLog.info("Steam shutdown handshake: \(outcome.logLine, privacy: .public)")
        desktop?.stopAndReport()
        stop.request()
    }

    private func finish(stop: AcceleratedGuestStop, failure: String?) {
        guard self.stop === stop else { return }
        cancelMetalWarmup()
        let awaitingSteamQuit = steamQuitTask != nil
        steamQuitTask?.cancel()
        steamQuitTask = nil
        if phase != .stopping || awaitingSteamQuit { desktop?.stopAndReport() }
        if let interactiveActivity {
            ProcessInfo.processInfo.endActivity(interactiveActivity)
            self.interactiveActivity = nil
        }
        let sessionFailure = failure ?? desktop?.unexpectedTransportFailure
        steamQuitConsole = nil
        desktop = nil
        self.stop = nil
        steamUpdate = nil
        waitingForSteamClient = false
        activeDisplayMode = nil
        activeStartupView = nil
        activeMemoryMode = nil
        phase = .ready
        if let sessionFailure { error = error ?? sessionFailure }
        let callback = completion
        completion = nil
        callback?()
    }

    private func cancelMetalWarmup() {
        metalWarmup?.cancel()
        metalWarmup = nil
    }
}
