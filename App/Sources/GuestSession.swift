import Combine
import Foundation
import Virtualization

@MainActor
final class GuestSession: NSObject, ObservableObject, VZVirtualMachineDelegate {
    enum Phase {
        case ready, preparing, starting, restoring, running, suspending, paused, stopping

        var title: String {
            switch self {
            case .ready: "Ausgeschaltet"
            case .preparing: "Richtet SteamOS ein"
            case .starting: "Startet"
            case .restoring: "Setzt Sitzung fort"
            case .running: "VM läuft"
            case .suspending: "Speichert Sitzung"
            case .paused: "Pausiert"
            case .stopping: "Fährt herunter"
            }
        }
    }

    let assets: BootAssets
    @Published private(set) var vm: VZVirtualMachine?
    @Published private(set) var phase: Phase = .ready
    @Published private(set) var missing: [String] = []
    @Published var error: String?
    @Published private(set) var shutdownHint: String?
    @Published private(set) var importing: MediaSetup.Source?
    @Published private(set) var importProgress = 0.0
    private var sessionLock: GuestLock?
    private var guestControl: GuestControl?
    private var shutdownTimer: Task<Void, Never>?
    private var shutdownCompletion: ((Bool) -> Void)?
    private var consoleMonitor: Task<Void, Never>?
    private var fatalGuestError: BootFailure?
    private lazy var checkpoint = GuestCheckpoint(assets: assets)
    private var supportsCheckpoint = false

    var hasCheckpoint: Bool { checkpoint.exists }

    override convenience init() {
        self.init(assets: BootAssets())
    }

    init(assets: BootAssets, inspectAssets: Bool = true) {
        self.assets = assets
        super.init()
        if inspectAssets { refresh() }
    }

    func refresh() { missing = assets.missing }

    func start() async {
        guard phase == .ready, importing == nil else { return }
        phase = .starting
        error = nil
        do {
            sessionLock = try GuestLock(at: assets.lockfile)
            let missing = assets.missing
            guard missing.isEmpty else {
                throw BootFailure("Beim Start fehlen Dateien. " + missing.joined(separator: ", "))
            }
            if assets.needsRootReplica {
                phase = .preparing
                try await RootPreparation.run(for: assets)
                phase = .starting
            }
            let assets = self.assets
            let preparedArchive = try await Task.detached(priority: .userInitiated) {
                try assets.prepareBootArchive()
            }.value
            let control = GuestControl()
            let configuration = try assets.makeConfiguration(control: control, preparedArchive: preparedArchive)
            supportsCheckpoint = (try? configuration.validateSaveRestoreSupport()) != nil &&
                (try? checkpoint.rememberConfiguration()) != nil
            let machine = VZVirtualMachine(configuration: configuration)
            guestControl = control
            control.observe(in: machine)
            machine.delegate = self
            vm = machine
            try await start(machine)
            if vm === machine {
                phase = .running
                monitorConsole(of: machine)
            }
        } catch {
            if vm?.state == .paused {
                phase = .paused
                self.error = error.localizedDescription
            } else {
                finish(error)
            }
            refresh()
        }
    }

    private func start(_ machine: VZVirtualMachine) async throws {
        guard let saved = try checkpoint.prepareRestore() else {
            try await machine.start()
            return
        }
        defer { try? checkpoint.discard(saved) }
        phase = .restoring
        do {
            try await machine.restoreMachineStateFrom(url: saved)
        } catch {
            guard machine.state == .stopped else { throw error }
            phase = .starting
            try await machine.start()
            return
        }
        try await machine.resume()
    }

    func resumePaused() async {
        guard let machine = vm, phase == .paused, machine.canResume else { return }
        do {
            try await machine.resume()
            if vm === machine {
                error = nil
                phase = .running
                monitorConsole(of: machine)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func importMedia(_ file: URL, from source: MediaSetup.Source) async {
        guard phase == .ready, importing == nil else { return }
        importing = source
        importProgress = 0
        error = nil
        defer {
            importing = nil
            refresh()
        }
        let disk = assets.disk
        let bootFolder = assets.kernel.deletingLastPathComponent()
        let lockfile = assets.lockfile
        do {
            let updateProgress: @MainActor @Sendable (Double) -> Void = { [weak self] value in
                self?.importProgress = value
            }
            try await Task.detached(priority: .userInitiated) {
                let lock = try GuestLock(at: lockfile)
                switch source {
                case .valve:
                    try await MediaSetup.importValve(file, into: disk, progress: updateProgress)
                case .alpine:
                    try MediaSetup.importAlpine(file, into: bootFolder)
                }
                withExtendedLifetime(lock) {}
            }.value
        } catch {
            self.error = error.localizedDescription
        }
    }

    func requestShutdown(completion: ((Bool) -> Void)? = nil) {
        if phase == .stopping {
            if let completion { shutdownCompletion = completion }
            return
        }
        guard let guestControl, phase == .running else {
            completion?(false)
            return
        }
        do {
            try guestControl.requestShutdown()
            phase = .stopping
            shutdownHint = nil
            shutdownCompletion = completion
            shutdownTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                guard let self, phase == .stopping else { return }
                guestControl.cancelPendingShutdown()
                phase = .running
                shutdownHint = "Die Abschaltung dauert länger. Du kannst SteamOS auch im Gast ausschalten."
                finishShutdownRequest(success: false)
            }
        } catch {
            self.error = error.localizedDescription
            completion?(false)
        }
    }

    func requestTermination(completion: @escaping (Bool) -> Void) async {
        guard let machine = vm, supportsCheckpoint, fatalGuestError == nil,
              !hasGuestMemoryFault(in: consoleTail()),
              phase == .running || phase == .paused else {
            requestShutdown(completion: completion)
            return
        }

        let lock = sessionLock
        phase = .suspending
        consoleMonitor?.cancel()
        consoleMonitor = nil
        var pending: URL?
        defer {
            if let pending { try? checkpoint.discard(pending) }
            withExtendedLifetime(lock) {}
        }

        do {
            let saved = try checkpoint.beginSave()
            pending = saved
            if machine.canPause { try await machine.pause() }
            try await machine.saveMachineStateTo(url: saved)
            try await machine.stop()
            try checkpoint.commitSave(from: saved)
            pending = nil
            finish()
            completion(true)
        } catch {
            if machine.canResume {
                do { try await machine.resume() }
                catch {
                    phase = .paused
                    self.error = error.localizedDescription
                    completion(false)
                    return
                }
            }
            if vm === machine, machine.state == .running {
                phase = .running
                monitorConsole(of: machine)
                requestShutdown(completion: completion)
            } else {
                finish(error)
                completion(false)
            }
        }
    }

    func stopImmediately() async {
        guard let vm, phase == .running || phase == .paused, vm.canStop else { return }
        do {
            try await vm.stop()
            if self.vm === vm { finish() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        MainActor.assumeIsolated {
            if vm === virtualMachine, phase != .suspending { finish(fatalGuestError) }
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        MainActor.assumeIsolated {
            if vm === virtualMachine, phase != .suspending { finish(fatalGuestError ?? error) }
        }
    }

    private func monitorConsole(of machine: VZVirtualMachine) {
        consoleMonitor = Task { [weak self, weak machine] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, let machine, vm === machine else { return }
                let log = consoleTail()
                if hasGuestMemoryFault(in: log) { supportsCheckpoint = false }
                guard log.contains("Kernel panic - not syncing:"), machine.canStop else { continue }
                let failure = BootFailure("Der SteamOS-Kernel ist abgestürzt. Starte SteamOS neu. Details stehen im Startprotokoll.")
                fatalGuestError = failure
                do {
                    try await machine.stop()
                    if vm === machine { finish(failure) }
                } catch {
                    if vm === machine { self.error = failure.localizedDescription }
                }
                return
            }
        }
    }

    private func hasGuestMemoryFault(in log: String) -> Bool {
        ["Internal error: Oops:", "BUG: Bad rss-counter state",
         "BUG: non-zero pgtables_bytes", "BUG: Bad page cache"].contains { log.contains($0) }
    }

    func consoleTail() -> String {
        let url = assets.needsRootReplica ? assets.preparationLog : assets.consoleLog
        guard let log = try? FileHandle(forReadingFrom: url) else {
            return "Bisher gibt es kein Startprotokoll."
        }
        defer { try? log.close() }
        do {
            let size = try log.seekToEnd()
            try log.seek(toOffset: size > 65_536 ? size - 65_536 : 0)
            let text = String(decoding: try log.readToEnd() ?? Data(), as: UTF8.self)
            return text.isEmpty ? "Der Gast hat bisher nichts auf der seriellen Konsole ausgegeben." : text
        } catch {
            return error.localizedDescription
        }
    }

    private func finish(_ failure: Error? = nil) {
        consoleMonitor?.cancel()
        consoleMonitor = nil
        fatalGuestError = nil
        shutdownTimer?.cancel()
        shutdownTimer = nil
        shutdownHint = nil
        vm = nil
        guestControl = nil
        sessionLock = nil
        phase = .ready
        error = failure?.localizedDescription
        finishShutdownRequest(success: failure == nil)
    }

    private func finishShutdownRequest(success: Bool) {
        let completion = shutdownCompletion
        shutdownCompletion = nil
        completion?(success)
    }
}
