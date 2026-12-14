import AppKit
import Combine
import CoreGraphics
import SwiftUI

@main
@MainActor
enum Entry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--check-accelerated-display"] {
            do {
                try verifyFrameStream()
                try verifyGuestPointer()
                try verifyAcceleratedDesktopConfiguration()
                try MetalSurface(width: 4, height: 4, frames: FrameMailbox(), format: .xrgb).verifyOrientationAndColor()
                print("STEAMING_METAL_DISPLAY_CHECK=pass")
            } catch {
                fail(error)
            }
            return
        }
        #if LAUNCHER_PROFILE_CHECKS
        if args == ["--check-accelerated-launcher-resume"] {
            do { try verifyLauncherWindowResume() } catch { fail(error) }
            return
        }
        if args == ["--check-accelerated-launcher-profile"] {
            Task { @MainActor in
                do { try await verifyLauncherProfilePreparation() } catch { fail(error) }
                exit(EXIT_SUCCESS)
            }
            dispatchMain()
        }
        #endif
        if args == ["--check-accelerated-window"] {
            do { try checkAcceleratedWindow() } catch { fail(error) }
            return
        }
        do {
            if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-input-sharp=") {
                try PilotInputLatency.verify(runtime, displayMode: .sharp)
                return
            }
            if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-relative-input-sharp=") {
                try PilotInputLatency.verifyRelative(runtime, displayMode: .sharp)
                return
            }
            if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-input-qhd=") {
                try PilotInputLatency.verify(runtime, displayMode: .qhd)
                return
            }
            if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-relative-input-qhd=") {
                try PilotInputLatency.verifyRelative(runtime, displayMode: .qhd)
                return
            }
            if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-relative-input=") {
                try PilotInputLatency.verifyRelative(runtime)
                return
            }
            if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-input=") {
                try PilotInputLatency.verify(runtime)
                return
            }
            if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-controller=") {
                try PilotControllerInput.verify(runtime)
                return
            }
            if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-audio=") {
                try PilotAudio.verify(runtime)
                return
            }
            if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-av=") {
                try PilotAudio.verifyTogether(runtime)
                return
            }
            for memory in AcceleratedMemoryMode.allCases {
                let suffix = memory.guestGiB.map { "-\($0)gb" } ?? ""
                if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-gaming-audio\(suffix)=") {
                    try PilotSteamAudio.verify(runtime, startupView: .gaming, memoryMode: memory)
                    return
                }
            }
            if let runtime = try acceleratedRuntime(args, prefix: "--check-accelerated-steam-audio=") {
                try PilotSteamAudio.verify(runtime)
                return
            }
            for prefix in ["--check-accelerated-pilot=", "--check-accelerated-steam="] {
                if let runtime = try acceleratedRuntime(args, prefix: prefix) {
                    try validateAcceleratedRuntime(runtime, waitForSteam: prefix == "--check-accelerated-steam=")
                    return
                }
            }
        } catch {
            fail(error)
        }
        if CommandLine.arguments.contains("--check") {
            let assets = BootAssets()
            do {
                let lock = try GuestLock(at: assets.lockfile)
                _ = try assets.makeConfiguration(control: GuestControl())
                withExtendedLifetime(lock) {}
                print("SteamOS-Konfiguration geprüft.")
            } catch {
                fail(error)
            }
            return
        }
        let processID = ProcessInfo.processInfo.processIdentifier
        if let existing = NSWorkspace.shared.runningApplications.first(where: {
            $0.processIdentifier != processID && $0.executableURL?.lastPathComponent == "SteamingApple"
        }) {
            if args.first?.hasPrefix("--accelerated-") == true {
                fail(PresenterFailure("Steaming Apple hat bereits ein Fenster geöffnet."))
            }
            existing.activate(options: [.activateAllWindows])
            return
        }
        let instancePath = FileManager.default.temporaryDirectory.appending(path: "local.steamingapple.window.lock")
        guard let instance = try? GuestLock(at: instancePath) else { return }
        let app = NSApplication.shared
        let desktop: AcceleratedDesktop?
        let runtime: AcceleratedGuestRuntime?
        let inputWindow: AcceleratedGuestRuntime?
        let autoStart: Bool
        let steamOnly: Bool
        do {
            desktop = try acceleratedDesktop(args)
            let explicit = try acceleratedRuntime(args, prefix: "--accelerated-pilot=", resolve: false)
            inputWindow = try acceleratedRuntime(args, prefix: "--accelerated-input-window=", resolve: false)
            let defaultPath = args.isEmpty ? Bundle.main.object(forInfoDictionaryKey: "SteamingApplePilotPath") as? String : nil
            runtime = try inputWindow ?? explicit ?? defaultPath.map { try acceleratedRuntime(path: $0, resolve: false) }
            steamOnly = defaultPath != nil
            autoStart = steamOnly || desktop != nil || explicit != nil || inputWindow != nil ||
                UserDefaults.standard.bool(forKey: "autoStartSteamOS")
            if explicit != nil || inputWindow != nil { try checkAcceleratedWindow() }
        } catch {
            fail(error)
        }
        let delegate = AppDelegate(accelerated: AcceleratedGuestSession(runtime: runtime, desktop: desktop,
                                                                       verifyInputWindow: inputWindow != nil, steamOnly: steamOnly),
                                   autoStartAcceleratedSession: autoStart)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
        withExtendedLifetime((delegate, instance)) {}
    }

    private static func acceleratedRuntime(_ args: [String], prefix: String,
                                           resolve: Bool = true) throws -> AcceleratedGuestRuntime? {
        guard let arg = args.first, arg.hasPrefix(prefix) else { return nil }
        guard args.count == 1 else { throw PresenterFailure("Die SteamOS-Testumgebung wurde mehrfach angegeben.") }
        let path = String(arg.dropFirst(prefix.count))
        return try acceleratedRuntime(path: path, resolve: resolve)
    }

    private static func acceleratedRuntime(path: String, resolve: Bool = true) throws -> AcceleratedGuestRuntime {
        guard path.hasPrefix("/"), let executable = Bundle.main.executableURL else {
            throw PresenterFailure("Der Pfad zur SteamOS-Testumgebung muss vollständig angegeben werden.")
        }
        let fixture = URL(fileURLWithPath: path, isDirectory: true)
        return AcceleratedGuestRuntime(fixture: resolve ? fixture.resolvingSymlinksInPath() : fixture,
                                       executables: executable.deletingLastPathComponent())
    }

    private enum ValidationEnd: Error { case signIn }

    private static func validateAcceleratedRuntime(_ runtime: AcceleratedGuestRuntime, waitForSteam: Bool) throws {
        let stop = AcceleratedGuestStop()
        let stream = FrameStream(width: BootAssets.displayWidth, height: BootAssets.displayHeight, count: nil, format: .xrgb)
        var frames = 0
        var signIn = false
        let start = DispatchTime.now()
        try runtime.run(stop: stop) { display, _, console in
            defer { stop.request() }
            var timeout = timeval(tv_sec: 8, tv_usec: 0)
            guard setsockopt(display.fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                             socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw PresenterFailure("Der Bildempfang konnte nicht begrenzt werden.")
            }
            var nextCheck = DispatchTime.now()
            let deadline = nextCheck + .seconds(730)
            do {
                try stream.consume(input: display.fileDescriptor, output: display.fileDescriptor,
                                   stopAfter: waitForSteam ? nil : 120) { _ in
                    frames += 1
                    if signIn && frames >= 120 { throw ValidationEnd.signIn }
                    let now = DispatchTime.now()
                    guard now >= nextCheck else { return }
                    if now >= deadline { throw PresenterFailure("Steam hat das Anmeldefenster nicht rechtzeitig geöffnet.") }
                    nextCheck = now + .seconds(1)
                    if waitForSteam,
                       let log = try? readAcceleratedGuestConsole(console) {
                        if log.contains("STEAMINGAPPLE_PILOT_STEAM=signin") {
                            signIn = true
                            if frames >= 120 { throw ValidationEnd.signIn }
                        }
                        if log.contains("STEAMINGAPPLE_PILOT_STEAM=unconfirmed") ||
                           log.contains("STEAMINGAPPLE_PILOT_STEAM=startup_failed") {
                            throw PresenterFailure("Der Steam-Client hat seinen Start nicht bestätigt.")
                        }
                    }
                }
            } catch ValidationEnd.signIn {
                signIn = true
            }
        }
        guard frames >= 120, !waitForSteam || signIn else {
            throw PresenterFailure("Der SteamOS-Teststart war unvollständig.")
        }
        let elapsed = (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        print("STEAMINGAPPLE_APP_PILOT=pass frames=\(frames) steam_signin=\(signIn ? 1 : 0) elapsed_ms=\(elapsed)")
    }

    private static func acceleratedDesktop(_ args: [String]) throws -> AcceleratedDesktop? {
        let prefix = "--accelerated-display="
        guard let arg = args.first, arg.hasPrefix(prefix) else { return nil }
        let descriptorStrings = arg.dropFirst(prefix.count).split(separator: ",", omittingEmptySubsequences: false)
        guard args.count == 1, descriptorStrings.count == 2,
              let display = Int32(descriptorStrings[0]), let pointer = Int32(descriptorStrings[1]),
              display > STDERR_FILENO, pointer > STDERR_FILENO, display != pointer else {
            throw PresenterFailure("Ungültige SteamOS-Verbindungen.")
        }
        return try AcceleratedDesktop(display: FileHandle(fileDescriptor: display, closeOnDealloc: true),
                                      input: FileHandle(fileDescriptor: pointer, closeOnDealloc: true),
                                      width: BootAssets.displayWidth, height: BootAssets.displayHeight)
    }

    fileprivate static func hasInteractiveDisplay() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let display = CGMainDisplayID()
        return session?["CGSSessionScreenIsLocked"] as? Bool != true &&
            CGDisplayIsOnline(display) != 0 && CGDisplayIsAsleep(display) == 0
    }

    private static func checkAcceleratedWindow() throws {
        guard hasInteractiveDisplay() else {
            throw PresenterFailure("Für SteamOS ist gerade kein sichtbarer Mac-Bildschirm verfügbar.")
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        guard !NSWorkspace.shared.runningApplications.contains(where: {
            $0.processIdentifier != pid && $0.executableURL?.lastPathComponent == "SteamingApple"
        }) else {
            throw PresenterFailure("Steaming Apple hat bereits ein Fenster geöffnet.")
        }
    }

    private static func fail(_ error: Error) -> Never {
        fputs(error.localizedDescription + "\n", stderr)
        exit(EXIT_FAILURE)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let session: GuestSession
    private let accelerated: AcceleratedGuestSession
    private let autoStartAcceleratedSession: Bool
    private let displayIsInteractive: @MainActor () -> Bool
    private var window: NSWindow?
    private var launchResize: AnyCancellable?
    private var displaySpaceChange: AnyCancellable?
    private var cursorWorkspaceObservation: AnyCancellable?
    private var launcherPreparationScheduled = false
    private var browserMonitor: Any?
    private var browserKeyHeld: UInt16?

    init(accelerated: AcceleratedGuestSession, autoStartAcceleratedSession: Bool,
         displayIsInteractive: @escaping @MainActor () -> Bool = { Entry.hasInteractiveDisplay() }) {
        self.accelerated = accelerated
        self.autoStartAcceleratedSession = autoStartAcceleratedSession
        self.displayIsInteractive = displayIsInteractive
        session = GuestSession(assets: BootAssets(), inspectAssets: !accelerated.isEnabled)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if accelerated.isEnabled { acceleratedStartupLog.info("Accelerated app delegate entered") }
        let controller = NSHostingController(rootView: AppView(session: session, accelerated: accelerated))
        if accelerated.isEnabled { controller.sizingOptions = [] }
        let screen = NSScreen.main?.visibleFrame.size ?? .init(width: 1280, height: 900)
        let scale = min(1, (screen.width - 40) / CGFloat(BootAssets.displayWidth),
                        (screen.height - 116) / CGFloat(BootAssets.displayHeight))
        let desktopSize = NSSize(width: CGFloat(BootAssets.displayWidth) * scale,
                                 height: CGFloat(BootAssets.displayHeight) * scale + 52)
        let manualLaunch = accelerated.isEnabled && !autoStartAcceleratedSession
        let launchSize = NSSize(width: min(790, screen.width - 40), height: min(510, screen.height - 70))
        let initialSize = manualLaunch ? launchSize : desktopSize
        let window = NSWindow(
            contentRect: .init(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Steaming Apple"
        window.acceptsMouseMovedEvents = accelerated.isEnabled
        window.contentViewController = controller
        window.contentMinSize = manualLaunch ? .init(width: 430, height: 470) : .init(width: 700, height: 460)
        if accelerated.isEnabled { window.setContentSize(initialSize) }
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()
        self.window = window
        if manualLaunch {
            launchResize = accelerated.$desktop.compactMap { $0 }.prefix(1)
                .sink { [weak window] _ in
                    guard let window, !window.styleMask.contains(.fullScreen) else { return }
                    window.contentMinSize = .init(width: 700, height: 460)
                    guard window.frame.width < desktopSize.width else { return }
                    window.setContentSize(desktopSize)
                    window.center()
                }
        }
        configureMenu()
        if accelerated.steamOnly {
            browserMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self else { return event }
                return self.browserEvent(event)
            }
        }
        observeCursorWorkspace()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if accelerated.isEnabled {
            displaySpaceChange = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.accelerated.desktop?.presentationVisibilityChanged() }
            acceleratedStartupLog.info("Accelerated window ordered and activated")
            if accelerated.runtime != nil {
                if !displayIsInteractive() {
                    acceleratedStartupLog.info("SteamOS profile deferred until an interactive Mac display is available")
                }
                scheduleLauncherProfilePreparation()
            } else if autoStartAcceleratedSession {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.window?.isVisible == true else { return }
                    self.accelerated.start()
                }
            }
            return
        }
        if CommandLine.arguments.contains("--boot") || (session.hasCheckpoint && session.missing.isEmpty) {
            Task {
                await session.start()
                if let error = session.error { fputs("\(error)\n", stderr) }
            }
        }
    }

    private func scheduleLauncherProfilePreparation() {
        guard accelerated.runtime != nil, accelerated.profileStatus == .pending,
              !launcherPreparationScheduled, displayIsInteractive() else { return }
        launcherPreparationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.launcherPreparationScheduled = false
            guard self.accelerated.profileStatus == .pending, self.displayIsInteractive(),
                  let window = self.window, window.isVisible else { return }
            window.displayIfNeeded()
            self.accelerated.prepareProfile(autoStart: self.autoStartAcceleratedSession)
        }
    }

    #if LAUNCHER_PROFILE_CHECKS
    func attachUnorderedLauncherWindowForCheck(_ window: NSWindow) { self.window = window }
    #endif

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        window?.makeKeyAndOrderFront(nil)
        accelerated.desktop?.presentationVisibilityChanged()
        scheduleLauncherProfilePreparation()
        return true
    }

    func windowDidResignKey(_ notification: Notification) {
        accelerated.desktop?.view.releaseInput()
        refreshGuestVisibility(notification)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        RelativeMouseCapture.restorePendingCursor()
        refreshGuestVisibility(notification)
        scheduleLauncherProfilePreparation()
    }

    func applicationWillResignActive(_ notification: Notification) {
        releaseCursorForDeactivation()
        accelerated.desktop?.view.restoreArrow()
    }

    func applicationDidResignActive(_ notification: Notification) { accelerated.desktop?.presentationVisibilityChanged() }

    func applicationDidBecomeActive(_ notification: Notification) {
        RelativeMouseCapture.restorePendingCursor()
        accelerated.desktop?.presentationVisibilityChanged()
        scheduleLauncherProfilePreparation()
    }

    func applicationDidHide(_ notification: Notification) { accelerated.desktop?.presentationVisibilityChanged() }

    func applicationDidUnhide(_ notification: Notification) {
        accelerated.desktop?.presentationVisibilityChanged()
        scheduleLauncherProfilePreparation()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        refreshGuestVisibility(notification)
        if window?.occlusionState.contains(.visible) == true { scheduleLauncherProfilePreparation() }
    }

    func windowDidMiniaturize(_ notification: Notification) { refreshGuestVisibility(notification) }

    func windowDidDeminiaturize(_ notification: Notification) { refreshGuestVisibility(notification) }

    private func refreshGuestVisibility(_ notification: Notification) {
        guard let updatedWindow = notification.object as? NSWindow, updatedWindow === window,
              let desktop = accelerated.desktop else { return }
        desktop.presentationVisibilityChanged()
        if updatedWindow.isMiniaturized || !updatedWindow.occlusionState.contains(.visible) {
            desktop.view.releaseMouseCapture()
        }
    }

    private func releaseCursorForDeactivation() {
        accelerated.desktop?.view.releaseMouseCapture()
        RelativeMouseCapture.restorePendingCursor()
    }

    private func observeCursorWorkspace() {
        guard accelerated.isEnabled else { return }
        let notifications = NSWorkspace.shared.notificationCenter
        let disconnect = Publishers.MergeMany([
            NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ].map { notifications.publisher(for: $0) }).map { _ in false }
        let restore = Publishers.MergeMany([
            NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification
        ].map { notifications.publisher(for: $0) }).map { _ in true }
        cursorWorkspaceObservation = Publishers.Merge(disconnect, restore)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isReturning in
                if isReturning {
                    RelativeMouseCapture.restorePendingCursor()
                    self?.scheduleLauncherProfilePreparation()
                } else {
                    self?.releaseCursorForDeactivation()
                }
            }
    }

    func windowWillEnterFullScreen(_ notification: Notification) { accelerated.desktop?.view.releaseMouseCapture() }

    func windowWillExitFullScreen(_ notification: Notification) { accelerated.desktop?.view.releaseMouseCapture() }

    func windowWillClose(_ notification: Notification) {
        accelerated.desktop?.view.releaseMouseCapture()
        if let browserMonitor { NSEvent.removeMonitor(browserMonitor) }
        browserMonitor = nil
    }

    private func browserEvent(_ event: NSEvent) -> NSEvent? {
        // The chord must work with a guest view or the browser sheet focused.
        guard let window, event.window === window || event.window?.sheetParent === window else { return event }
        if event.keyCode == browserKeyHeld {
            if event.type == .keyUp {
                browserKeyHeld = nil
                return nil
            }
            if event.isARepeat { return nil }
            browserKeyHeld = nil
        }
        guard event.type == .keyDown, !event.isARepeat, SteamBrowserShortcut.matches(event),
              accelerated.phase == .running,
              !accelerated.waitingForSteamClient else { return event }
        browserKeyHeld = event.keyCode
        toggleSteamBrowser(nil)
        return nil
    }

    @objc private func toggleSteamBrowser(_ sender: Any?) {
        guard accelerated.steamOnly, accelerated.phase == .running,
              !accelerated.waitingForSteamClient else { return }
        accelerated.desktop?.view.releaseInput()
        NotificationCenter.default.post(name: .toggleSteamBrowser, object: nil)
    }

    @objc private func toggleRelativeMouse(_ sender: Any?) {
        if RelativeMouseCapture.needsRestore {
            RelativeMouseCapture.restorePendingCursor()
        } else {
            accelerated.desktop?.toggleRelativeMouse()
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleRelativeMouse(_:)) {
            return RelativeMouseCapture.needsRestore ||
                (accelerated.desktop?.relativeMouseAvailable == true && window?.isKeyWindow == true)
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { accelerated.isEnabled }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        releaseCursorForDeactivation()
        if accelerated.isEnabled {
            guard accelerated.phase != .ready else {
                accelerated.cancelProfilePreparation()
                return .terminateNow
            }
            if accelerated.runtime == nil {
                accelerated.requestShutdown()
                return .terminateNow
            }
            accelerated.requestShutdown { sender.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
        switch session.phase {
        case .preparing, .starting, .restoring, .suspending: return .terminateCancel
        case .ready, .running, .paused, .stopping: break
        }
        if session.importing != nil { return .terminateCancel }
        guard session.vm != nil else { return .terminateNow }
        Task {
            await session.requestTermination { sender.reply(toApplicationShouldTerminate: $0) }
        }
        return .terminateLater
    }

    private func configureMenu() {
        let bar = NSMenu()
        let product = NSMenuItem()
        let menu = NSMenu()
        menu.addItem(withTitle: "Über Steaming Apple", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                     keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Steaming Apple beenden", action: #selector(NSApplication.terminate(_:)),
                     keyEquivalent: "q")
        product.submenu = menu
        bar.addItem(product)
        let windows = NSMenuItem()
        let windowMenu = NSMenu(title: "Fenster")
        windowMenu.addItem(withTitle: "Minimieren", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Vollbild", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        windowMenu.items.last?.keyEquivalentModifierMask = [.control, .command]
        let capture = NSMenuItem(title: "Maus erfassen oder freigeben", action: #selector(toggleRelativeMouse(_:)), keyEquivalent: "m")
        capture.keyEquivalentModifierMask = [.command, .shift]
        capture.target = self
        windowMenu.addItem(capture)
        if accelerated.steamOnly {
            let browser = NSMenuItem(title: "Zwischenbrowser", action: #selector(toggleSteamBrowser(_:)), keyEquivalent: "b")
            browser.keyEquivalentModifierMask = [.command, .shift]
            browser.target = self
            windowMenu.addItem(browser)
        }
        windows.submenu = windowMenu
        bar.addItem(windows)
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windowMenu
    }
}
