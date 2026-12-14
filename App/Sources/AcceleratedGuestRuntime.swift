import CryptoKit
import Darwin
import Foundation

func readAcceleratedGuestConsole(_ console: URL) throws -> String {
    // Console writers can interleave the bytes of a UTF-8 character. The
    // readiness and shutdown markers are ASCII and remain usable.
    String(decoding: try Data(contentsOf: console), as: UTF8.self)
}

enum AcceleratedSteamUpdate: Equatable, Sendable {
    case downloading(current: Int, total: Int)
    case installing
    case gamingClosed

    static func read(from console: URL, steamOnly: Bool) -> (update: Self?, finished: Bool) {
        guard let file = try? FileHandle(forReadingFrom: console), let end = try? file.seekToEnd() else { return (nil, false) }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: end > 65_536 ? end - 65_536 : 0)) != nil,
              let data = try? file.read(upToCount: 65_536) else { return (nil, false) }
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).reversed() {
            if steamOnly {
                if line.contains("STEAMINGAPPLE_KIOSK=closed") { return (.gamingClosed, true) }
                if line.contains("STEAMINGAPPLE_PILOT_STEAM=gaming") { return (nil, true) }
                if line.contains("STEAMINGAPPLE_PILOT_STEAM=unconfirmed") ||
                    line.contains("STEAMINGAPPLE_PILOT_STEAM=startup_failed") { return (.gamingClosed, true) }
                if line.contains("STEAMINGAPPLE_PILOT_STEAM=signin") ||
                    line.contains("STEAMSESSION_WINDOW=") { continue }
            }
            if line.contains("STEAMINGAPPLE_PILOT_STEAM=signin") ||
                line.contains("STEAMINGAPPLE_PILOT_STEAM=gaming") ||
                line.contains("STEAMSESSION_WINDOW=STEAM_TITLE") { return (nil, true) }
            if line.contains("STEAMINGAPPLE_PILOT_STEAM=unconfirmed") ||
                line.contains("STEAMINGAPPLE_PILOT_STEAM=startup_failed") { return (nil, true) }
            if line.contains("STEAMINGAPPLE_PILOT_STEAM_PHASE=installing") { return (.installing, false) }
            if let range = line.range(of: "STEAMINGAPPLE_PILOT_STEAM_DOWNLOAD_MIB=") {
                let values = line[range.upperBound...].split(separator: "/")
                if values.count == 2, let current = Int(values[0]), let total = Int(values[1]),
                   (0...32_768).contains(current), (1...32_768).contains(total), current <= total {
                    return (.downloading(current: current, total: total), false)
                }
            }
        }
        return (nil, false)
    }
}

enum SteamStartupView: String, CaseIterable, Sendable {
    case gaming, desktop

    var title: String {
        switch self {
        case .gaming: "Gaming"
        case .desktop: "Desktop"
        }
    }

    var description: String {
        switch self {
        case .gaming: "Steam-Bibliothek mit Controller-Oberfläche."
        case .desktop: "Browser, Dateien und Steam auf dem Desktop."
        }
    }
}

final class AcceleratedGuestStop: @unchecked Sendable {
    private let lock = NSLock()
    private var writer: FileHandle?
    private var sockets: [FileHandle] = []
    private var requestedAt: DispatchTime?
    private var diskFailure: Error?

    var isRequested: Bool { lock.withLock { requestedAt != nil } }
    var connectionDeadline: DispatchTime? { lock.withLock { requestedAt.map { $0 + .seconds(12) } } }
    var storageError: Error? { lock.withLock { diskFailure } }

    func requestForStorage(_ error: Error) {
        lock.withLock { if requestedAt == nil { diskFailure = error } }
        request()
    }

    func attach(_ handle: FileHandle) {
        lock.withLock {
            if requestedAt != nil { try? handle.close() } else { writer = handle }
        }
    }

    func attachSockets(_ handles: [FileHandle]) {
        lock.withLock {
            if requestedAt != nil {
                handles.forEach { Darwin.shutdown($0.fileDescriptor, SHUT_RDWR) }
            } else {
                sockets.append(contentsOf: handles)
            }
        }
    }

    func request() {
        lock.withLock {
            if requestedAt == nil { requestedAt = .now() }
            try? writer?.close()
            writer = nil
            for socket in sockets { Darwin.shutdown(socket.fileDescriptor, SHUT_RDWR) }
            sockets.removeAll()
        }
    }
}

enum AcceleratedMemoryMode: String, CaseIterable, Sendable {
    case automatic
    case sixGB
    case eightGB

    var guestGiB: UInt64? {
        switch self {
        case .automatic: nil
        case .sixGB: 6
        case .eightGB: 8
        }
    }

    var minimumHostGiB: UInt64 { (guestGiB ?? 0) * 2 }
    var isSupportedByHost: Bool { ProcessInfo.processInfo.physicalMemory >= minimumHostGiB << 30 }
    var workerOption: String? { guestGiB.map { "--memory-\($0)gb" } }
    var title: String { guestGiB.map { "\($0) GB" } ?? "Automatisch (3–4 GB)" }
}

struct AcceleratedLaunchProfile: Sendable {
    let runtime: AcceleratedGuestRuntime
    let displayModes: [AcceleratedDisplayMode]
    let memoryModes: [AcceleratedMemoryMode]
    let supportsGaming: Bool
}

struct AcceleratedGuestRuntime: Sendable {
    let fixture: URL
    let executables: URL

    var supportedDisplayModes: [AcceleratedDisplayMode] {
        let settings = fixture.appending(path: "Guest/pilot-assets/display-profiles.sh")
        guard (try? settings.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            return [.standard]
        }
        let supportsQHD = hasCapability("display-1440p", signature: "2560x1440\n")
        return AcceleratedDisplayMode.allCases.filter { $0 != .qhd || supportsQHD }
    }

    var supportsSteamStartupView: Bool {
        hasCapability("steam-start-view", signature: "SAS2\n")
    }

    var supportsGuestCursorShapes: Bool { hasCapability("cursor-shape", signature: "SCP1\n") }

    var supportsSteamQuitRequest: Bool {
        hasCapability("steam-quit-request", signature: SteamQuitHandshake.capability)
    }

    var supportsRelativeMouse: Bool {
        hasCapability("relative-mouse", signature: "SAR1\n")
    }

    func launchProfile(verifyInputWindow: Bool) throws -> AcceleratedLaunchProfile {
        let runtime = AcceleratedGuestRuntime(fixture: fixture.resolvingSymlinksInPath(), executables: executables)
        let data = try Data(contentsOf: runtime.fixture.appending(path: "manifest.json"))
        try Task.checkCancellation()
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.version == 1 else { throw BootFailure("Die Testumgebung hat ein unbekanntes Format.") }
        let memoryModes: [AcceleratedMemoryMode] = verifyInputWindow || manifest.boundedHomeOverlay == true
            ? [.automatic] : AcceleratedMemoryMode.allCases.filter(\.isSupportedByHost)
        return AcceleratedLaunchProfile(runtime: runtime,
                                        displayModes: verifyInputWindow ? [.standard] : runtime.supportedDisplayModes,
                                        memoryModes: memoryModes,
                                        supportsGaming: !verifyInputWindow && runtime.supportsSteamStartupView)
    }

    var supportsPackedFullFrames: Bool {
        supportsDamageRectangles && hasCapability("display-packed-full-frames", signature: "SAP4\n")
    }

    private var supportsDamageRectangles: Bool {
        hasCapability("display-damage-rectangles", signature: "SAG3\n")
    }

    private var supportsCompactDisplayAtAnyResolution: Bool {
        hasCapability("compact-display-all-modes", signature: "SAT1\n")
    }

    private var supportsSharedFrames: Bool {
        hasCapability("display-sharp-shared", signature: "SAF5\n")
    }

    func openSharedFrameSlot(for mode: AcceleratedDisplayMode, requiresInputTarget: Bool) -> SharedFrameSlot? {
        guard mode == .sharp, !requiresInputTarget, supportsSharedFrames,
              supportsDamageRectangles, supportsCompactDisplayAtAnyResolution,
              let data = try? Data(contentsOf: fixture.appending(path: "manifest.json")),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.version == 1, manifest.boundedHomeOverlay != true, manifest.inputLatency != true else { return nil }
        return try? SharedFrameSlot()
    }

    private func hasCapability(_ name: String, signature: String) -> Bool {
        let marker = fixture.appending(path: "Guest/pilot-assets/\(name)")
        let descriptor = open(marker.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return false }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let expected = Data(signature.utf8)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
              info.st_nlink == 1, info.st_size == expected.count else { return false }
        return (try? file.read(upToCount: expected.count + 1)) == expected
    }

    private struct Manifest: Decodable {
        let version: Int
        let machineID: String
        let macAddress: String
        let startSteam: Bool?
        let inputLatency: Bool?
        let audioProof: Bool?
        let audioOutput: Bool?
        let sharedHomeClone: Bool?
        let boundedHomeOverlay: Bool?
    }

    func run(stop: AcceleratedGuestStop, displayMode: AcceleratedDisplayMode = .standard,
             startupView: SteamStartupView = .desktop, memoryMode: AcceleratedMemoryMode = .automatic,
             compactHeartbeat: Bool = false, damageRectangles: Bool = false,
             steamUpdate: ((AcceleratedSteamUpdate?, Bool) -> Void)? = nil,
             steamOnly: Bool = false, requiresInputTarget: Bool = false,
             receiveAudio: (@Sendable (FileHandle, AcceleratedGuestStop) throws -> Void)? = nil,
             verifyAudio: ((FileHandle) throws -> Void)? = nil,
             sharedFrameSlot: SharedFrameSlot? = nil,
             connected: (FileHandle, FileHandle, URL) throws -> Void) throws {
        do {
            try runFixture(stop: stop, displayMode: displayMode, startupView: startupView, memoryMode: memoryMode,
                           compactHeartbeat: compactHeartbeat,
                           damageRectangles: damageRectangles,
                           steamUpdate: steamUpdate, steamOnly: steamOnly, requiresInputTarget: requiresInputTarget,
                           receiveAudio: receiveAudio, verifyAudio: verifyAudio, sharedFrameSlot: sharedFrameSlot,
                           connected: connected)
        } catch {
            throw stop.storageError ?? error
        }
    }

    private func runFixture(stop: AcceleratedGuestStop, displayMode: AcceleratedDisplayMode, startupView: SteamStartupView,
                            memoryMode: AcceleratedMemoryMode,
                            compactHeartbeat: Bool, damageRectangles: Bool,
                            steamUpdate: ((AcceleratedSteamUpdate?, Bool) -> Void)?,
                            steamOnly: Bool, requiresInputTarget: Bool,
                            receiveAudio: (@Sendable (FileHandle, AcceleratedGuestStop) throws -> Void)?,
                            verifyAudio: ((FileHandle) throws -> Void)?,
                            sharedFrameSlot: SharedFrameSlot?,
                            connected: (FileHandle, FileHandle, URL) throws -> Void) throws {
        let files = FileManager.default
        try Task.checkCancellation()
        let lock = open(fixture.appending(path: "VM.lock").path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard lock >= 0 else { throw BootFailure("Die Sperrdatei des SteamOS-Testdatenträgers fehlt.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw BootFailure("Der SteamOS-Testdatenträger ist bereits geöffnet.") }

        let manifestData = try Data(contentsOf: fixture.appending(path: "manifest.json"))
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        guard manifest.version == 1 else { throw BootFailure("Die Testumgebung hat ein unbekanntes Format.") }
        if manifest.startSteam == true { steamUpdate?(nil, true) }
        if steamOnly, !hasCapability("steam-only", signature: "SAK2\n") {
            throw BootFailure("Dem SteamOS-Profil fehlt die Gaming-Oberfläche.")
        }
        if startupView == .gaming, manifest.startSteam != true || !supportsSteamStartupView {
            throw BootFailure("Dieses SteamOS-Profil unterstützt die Gaming-Startansicht noch nicht.")
        }
        guard supportedDisplayModes.contains(displayMode) else {
            throw BootFailure("Dieses SteamOS-Profil unterstützt die gewählte Auflösung noch nicht.")
        }
        if requiresInputTarget, manifest.inputLatency != true || manifest.startSteam == true {
            throw BootFailure("Der Eingabetest braucht eine separate Testumgebung mit Mausprüffläche.")
        }
        if verifyAudio != nil, manifest.audioProof != true || manifest.startSteam == true {
            throw BootFailure("Der Tontest braucht eine separate Testumgebung mit Testsignal.")
        }
        let boundedHome = manifest.boundedHomeOverlay == true
        if memoryMode != .automatic {
            guard !boundedHome else { throw BootFailure("\(memoryMode.title) sind für dieses SteamOS-Testprofil nicht verfügbar.") }
            guard memoryMode.isSupportedByHost else {
                throw BootFailure("\(memoryMode.title) für SteamOS benötigen einen Mac mit mindestens \(memoryMode.minimumHostGiB) GB Arbeitsspeicher.")
            }
        }
        if boundedHome, manifest.audioOutput != true || manifest.startSteam != true || manifest.sharedHomeClone != true {
            throw BootFailure("Die begrenzte SteamOS-Testumgebung wurde falsch vorbereitet.")
        }
        let upgradedAudio = try Self.guestAudioUpgrade(at: fixture.appending(path: "Guest/.steaming-pilot-audio"),
                                                      manifest: manifestData)
        if upgradedAudio, manifest.startSteam != true || boundedHome || manifest.audioProof == true || manifest.inputLatency == true {
            throw BootFailure("Das Audio-Update benötigt ein dauerhaftes SteamOS-Profil.")
        }
        if upgradedAudio { acceleratedStartupLog.info("Prepared guest boot assets selected") }
        let helper = executables.appending(path: "SteamingAppleGuest")
        let proxyBinary = executables.appending(path: "gvproxy")
        guard [helper, proxyBinary].allSatisfy({ files.isExecutableFile(atPath: $0.path) }) else {
            throw BootFailure("Der VM-Helfer oder sein Netzwerkdienst fehlt in dieser App.")
        }
        if !boundedHome {
            guard let block = try homeSuperblock(), block[0x3a] & 2 == 0 else {
                throw BootFailure("Das SteamOS-Profil muss vor dem nächsten Start auf Dateisystemfehler geprüft werden.")
            }
        }
        let persistentSteam = manifest.startSteam == true && !boundedHome
        let steamShutdownReserve: Int64 = 5_120
        let home = try Self.homeAllocation(at: fixture.appending(path: "Home.raw"), readOnly: boundedHome,
                                           markedClone: manifest.sharedHomeClone == true) { allocated in
            // Treat every allocated byte as shared when the volume can cover that upper bound.
            // Persistent Steam uses the same shutdown reserve and watch interval regardless of copying.
            guard persistentSteam else { return false }
            let upperBound = Self.startReserve(total: allocated, shared: allocated, startSteam: true,
                                               shutdownReserve: steamShutdownReserve)
            return (try? checkFreeSpace(minimumMiB: upperBound)) != nil
        }
        let sharesDiskBlocks = home.shared > 0
        // Steam can allocate new extents during its shutdown. Preserve time to flush them.
        let shutdownReserve: Int64 = persistentSteam ? steamShutdownReserve : (sharesDiskBlocks ? 2_048 : 1_024)
        if !home.conservativeReserveAccepted {
            let startReserve = Self.startReserve(total: home.total, shared: home.shared,
                                                 startSteam: manifest.startSteam == true,
                                                 shutdownReserve: shutdownReserve)
            try checkFreeSpace(minimumMiB: startReserve)
        }
        acceleratedStartupLog.info("Guest storage preflight passed")

        let directory = try Self.privateRuntimeDirectory()
        defer { try? files.removeItem(at: directory) }
        let records = fixture.appending(path: "run.app.\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: records, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let console = directory.appending(path: "console.log")
        defer { try? files.moveItem(at: console, to: records.appending(path: "console.log")) }

        let input = try AcceleratedGuestListener(path: directory.appending(path: "input.sock").path)
        let display = try AcceleratedGuestListener(path: directory.appending(path: "stream.sock").path)
        let output = (manifest.audioOutput == true || upgradedAudio) ? receiveAudio : nil
        let audio = output != nil || verifyAudio != nil
            ? try AcceleratedGuestListener(path: directory.appending(path: "audio.sock").path) : nil
        let proxy = try Self.startProxy(executable: proxyBinary, directory: directory)
        defer { Self.stopProxy(proxy) }
        try Self.waitForProxy(proxy, directory: directory)
        guard !stop.isRequested else { return }

        var channel = [Int32](repeating: -1, count: 2)
        guard pipe(&channel) == 0 else { throw Self.systemError("VM-Steuerkanal") }
        let readEnd = FileHandle(fileDescriptor: channel[0], closeOnDealloc: true)
        let writeEnd = FileHandle(fileDescriptor: channel[1], closeOnDealloc: true)
        guard fcntl(channel[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(channel[1], F_SETFD, FD_CLOEXEC) == 0 else {
            throw Self.systemError("VM-Steuerkanal absichern")
        }
        stop.attach(writeEnd)
        defer { stop.request() }

        var arguments = [boundedHome ? "--run-bounded-home" : "--run", fixture.path, directory.path,
                         String(lock), String(channel[0]), manifest.macAddress]
        let useCompactDisplay = compactHeartbeat && (displayMode == .uhd || supportsCompactDisplayAtAnyResolution)
        let useDamageDisplay = useCompactDisplay && damageRectangles && supportsDamageRectangles
        if displayMode != .standard || useCompactDisplay { arguments.append(displayMode.rawValue) }
        if useCompactDisplay {
            arguments.append("--compact-heartbeat")
            if useDamageDisplay { arguments.append("--damage-rectangles") }
        }
        if startupView == .gaming { arguments.append("--gaming-view") }
        if let memoryOption = memoryMode.workerOption { arguments.append(memoryOption) }
        let slot = !boundedHome && !requiresInputTarget && manifest.inputLatency != true &&
            displayMode == .sharp && useDamageDisplay && supportsSharedFrames ? sharedFrameSlot : nil
        var inherited = [lock, channel[0]]
        if let slot {
            inherited.append(slot.descriptor)
            arguments.append("--shared-frame-fd=\(slot.descriptor)")
        }
        let child = try AcceleratedGuestChild.start(executable: helper, arguments: arguments,
                                                    inherited: inherited, log: records.appending(path: "worker.log"))
        acceleratedStartupLog.info("Guest worker launched")
        try? readEnd.close()
        defer { child.stopAfterFailure(owner: stop) }
        let diskWatch = watchDiskSpace(minimumMiB: shutdownReserve, frequent: persistentSteam || sharesDiskBlocks, stop: stop)
        defer { diskWatch.cancel() }
        let started = DispatchTime.now()
        let deadline = started + .seconds(80)
        let pointer = try input.accept(until: deadline, child: child, stop: stop)
        let frames = try display.accept(until: deadline, child: child, stop: stop)
        stop.attachSockets([frames, pointer])
        if !stop.isRequested { try connected(frames, pointer, console) }
        let audioPlayback = DispatchGroup()
        defer {
            stop.request()
            _ = audioPlayback.wait(timeout: .now() + .seconds(2))
        }
        if let audio, !stop.isRequested {
            if let verifyAudio {
                let samples = try audio.accept(until: .now() + .seconds(30), child: child, stop: stop)
                stop.attachSockets([samples])
                try verifyAudio(samples)
                stop.request()
            } else if let output, let samples = try? audio.accept(until: .now() + .seconds(8), child: child, stop: stop) {
                stop.attachSockets([samples])
                if !stop.isRequested {
                    audioPlayback.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { audioPlayback.leave() }
                        do { try output(samples, stop) } catch {
                            if !stop.isRequested { fputs("STEAMINGAPPLE_AUDIO_OUTPUT=unavailable\n", stderr) }
                        }
                        Darwin.shutdown(samples.fileDescriptor, SHUT_RDWR)
                    }
                }
            } else if !stop.isRequested {
                fputs("STEAMINGAPPLE_AUDIO_OUTPUT=not_connected\n", stderr)
            }
        }
        // The visible session has no fixed duration. Once its socket owners close, the guest exits normally.
        var lastUpdate: AcceleratedSteamUpdate?
        var clientStarted = false
        try child.wait(owner: stop, monitorEvery: .seconds(1)) {
            if manifest.startSteam == true, let steamUpdate, !clientStarted || steamOnly {
                let (update, finished) = AcceleratedSteamUpdate.read(from: console, steamOnly: steamOnly)
                if update == .gamingClosed {
                    if lastUpdate != .gamingClosed { steamUpdate(update, true) }
                    lastUpdate = update
                } else if !clientStarted, finished || update != lastUpdate {
                    clientStarted = finished
                    lastUpdate = update
                    steamUpdate(update, !finished)
                }
            }
        }
        if let storageError = stop.storageError { throw storageError }
        let proof = try readAcceleratedGuestConsole(console)
        guard proof.contains("STEAMINGAPPLE_PILOT_MACHINE_ID=\(manifest.machineID)"),
              proof.contains("STEAMPLASMA_LIVE_CLEAN_STOP=1"),
              !boundedHome || proof.contains("STEAMINGAPPLE_PILOT_HOME_OVERLAY_MIB=512"),
              try isHomeClean() else {
            throw BootFailure("Der SteamOS-Testgast hat seine Abschaltung nicht bestätigt.")
        }
    }

    static func guestAudioUpgrade(at url: URL, manifest: Data) throws -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0, errno == ENOENT { return false }
        guard descriptor >= 0 else { throw Self.systemError("Audio-Update prüfen") }
        let record = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        let digest = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined() + "\n"
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600, info.st_nlink == 1,
              info.st_size == digest.utf8.count, try record.read(upToCount: 66) == Data(digest.utf8) else {
            throw BootFailure("Das Audio-Update passt nicht zum SteamOS-Profil.")
        }
        return true
    }

    static func startReserve(total: Int64, shared: Int64, startSteam: Bool, shutdownReserve: Int64) -> Int64 {
        let needsSteamSeed = startSteam && total < 512 * 1_048_576
        // A writable APFS clone can allocate its existing extents again.
        let sharedHomeMiB = shared / 1_048_576 + (shared % 1_048_576 == 0 ? 0 : 1)
        return max(needsSteamSeed ? 8_960 : 3_072, sharedHomeMiB + 2_048, shutdownReserve + 1_024)
    }

    static func homeAllocation(at url: URL, readOnly: Bool, markedClone: Bool,
                               reserveConservatively: ((Int64) -> Bool)? = nil) throws
        -> (total: Int64, shared: Int64, conservativeReserveAccepted: Bool) {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw BootFailure("Der SteamOS-Testdatenträger fehlt.") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_blocks >= 0,
              info.st_blocks <= Int64.max / 512 else {
            throw BootFailure("Die Größe des SteamOS-Testdatenträgers konnte nicht geprüft werden.")
        }
        let allocated = info.st_blocks * 512
        if readOnly || allocated == 0 { return (allocated, 0, false) }
        if reserveConservatively?(allocated) == true { return (allocated, allocated, true) }

        let privateSize = UInt32(ATTR_CMNEXT_PRIVATESIZE)
        var request = attrlist(bitmapcount: UInt16(ATTR_BIT_MAP_COUNT), reserved: 0,
                               commonattr: UInt32(ATTR_CMN_RETURNED_ATTRS), volattr: 0, dirattr: 0,
                               fileattr: 0, forkattr: privateSize)
        let headerLength = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
        var result = [UInt8](repeating: 0, count: headerLength + MemoryLayout<Int64>.size)
        let status = result.withUnsafeMutableBytes {
            fgetattrlist(descriptor, &request, $0.baseAddress, $0.count, UInt32(FSOPT_ATTR_CMN_EXTENDED))
        }
        if status == 0, let exclusive = result.withUnsafeBytes({ buffer -> Int64? in
            let length = buffer.loadUnaligned(as: UInt32.self)
            let attributes = buffer.loadUnaligned(fromByteOffset: MemoryLayout<UInt32>.size, as: attribute_set_t.self)
            guard length >= buffer.count, attributes.forkattr & privateSize != 0 else { return nil }
            let bytes = buffer.loadUnaligned(fromByteOffset: headerLength, as: Int64.self)
            return bytes >= 0 ? bytes : nil
        }) {
            return (allocated, max(0, allocated - exclusive), false)
        }
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0 else { return (allocated, allocated, false) }
        let filesystem = withUnsafeBytes(of: &volume.f_fstypename) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return (allocated, markedClone || filesystem == "apfs" ? allocated : 0, false)
    }

    private func watchDiskSpace(minimumMiB: Int64, frequent: Bool, stop: AcceleratedGuestStop) -> DispatchSourceTimer {
        let interval: DispatchTimeInterval = frequent ? .milliseconds(250) : .seconds(1)
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
        timer.setEventHandler {
            guard !stop.isRequested else { return }
            do { try checkFreeSpace(minimumMiB: minimumMiB) } catch { stop.requestForStorage(error) }
        }
        timer.resume()
        return timer
    }

    func checkFreeSpace(minimumMiB: Int64) throws {
        let info = try FileManager.default.attributesOfFileSystem(forPath: fixture.path)
        let available = (info[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        guard available >= minimumMiB * 1_048_576 else {
            throw BootFailure("SteamOS benötigt mindestens \(minimumMiB) MiB freien Speicher auf dem Mac.")
        }
    }

    private func isHomeClean() throws -> Bool {
        guard let block = try homeSuperblock() else { return false }
        // ext4's valid-filesystem flag must be set and its journal-recovery flag cleared.
        return block[0x3a] == 1 && block[0x3b] == 0 && block[0x60] & 4 == 0
    }

    private func homeSuperblock() throws -> Data? {
        let descriptor = open(fixture.appending(path: "Home.raw").path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw Self.systemError("SteamOS-Testdatenträger öffnen") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG else {
            return nil
        }
        try file.seek(toOffset: 1_024)
        guard let block = try file.read(upToCount: 1_024), block.count == 1_024,
              block[0x38] == 0x53, block[0x39] == 0xef else { return nil }
        return block
    }

    private static func privateRuntimeDirectory() throws -> URL {
        var pattern = Array("/private/tmp/steaming-guest.XXXXXXXX".utf8CString)
        let path = pattern.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
        }
        guard let path else { throw systemError("Privates VM-Verzeichnis") }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private static func startProxy(executable: URL, directory: URL) throws -> Process {
        let token = directory.appending(path: "token")
        let bytes = Data((UUID().uuidString + UUID().uuidString + "\n").utf8)
        guard FileManager.default.createFile(atPath: token.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
            throw BootFailure("Der lokale SteamOS-Netzwerkdienst konnte nicht eingerichtet werden.")
        }
        let server = directory.appending(path: "vfkit.sock")
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--listen-vfkit", "unixgram://\(server.path)", "--api-token-file", token.path, "--ssh-port=-1"]
        process.environment = ["PATH": "/usr/bin:/bin", "GODEBUG": "netdns=cgo"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private static func waitForProxy(_ process: Process, directory: URL) throws {
        let deadline = DispatchTime.now() + .seconds(6)
        let server = directory.appending(path: "vfkit.sock").path
        while process.isRunning, DispatchTime.now() < deadline {
            var info = stat()
            if lstat(server, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw BootFailure("Der lokale SteamOS-Netzwerkdienst antwortet nicht.")
    }

    private static func stopProxy(_ process: Process) {
        if process.isRunning {
            process.terminate()
            let deadline = DispatchTime.now() + .seconds(3)
            while process.isRunning, DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()
    }

    fileprivate static func systemError(_ operation: String, code: Int32 = errno) -> BootFailure {
        BootFailure("\(operation): \(String(cString: strerror(code))).")
    }
}

private final class AcceleratedGuestListener {
    private let descriptor: Int32

    init(path: String) throws {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw BootFailure("Der lokale SteamOS-Socketpfad ist zu lang.")
        }
        address.sun_family = sa_family_t(AF_UNIX)
        let size = MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path)! + bytes.count
        address.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { destination.copyBytes(from: $0) }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AcceleratedGuestRuntime.systemError("Lokaler SteamOS-Socket") }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(size)) }
        }
        guard bound == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0, listen(fd, 1) == 0 else {
            let failure = AcceleratedGuestRuntime.systemError("Lokaler SteamOS-Socket")
            close(fd)
            throw failure
        }
        descriptor = fd
    }

    deinit { close(descriptor) }

    func accept(until deadline: DispatchTime, child: AcceleratedGuestChild, stop: AcceleratedGuestStop) throws -> FileHandle {
        while DispatchTime.now() < min(deadline, stop.connectionDeadline ?? deadline) {
            guard child.poll() == nil else { throw BootFailure("Der VM-Helfer wurde vor dem Desktopstart beendet.") }
            var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let count = Darwin.poll(&event, 1, 200)
            if count == 0 || count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw AcceleratedGuestRuntime.systemError("SteamOS-Verbindung") }
            let fd = Darwin.accept(descriptor, nil, nil)
            if fd < 0, errno == EAGAIN || errno == EINTR { continue }
            guard fd >= 0 else { throw AcceleratedGuestRuntime.systemError("SteamOS-Verbindung") }
            let connection = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var noSignal: Int32 = 1
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw AcceleratedGuestRuntime.systemError("SteamOS-Verbindung einrichten")
            }
            return connection
        }
        throw BootFailure("SteamOS hat den Desktop nicht rechtzeitig geöffnet.")
    }
}

private final class AcceleratedGuestChild {
    private let pid: pid_t
    private var status: Int32?

    private init(pid: pid_t) { self.pid = pid }

    static func start(executable: URL, arguments: [String], inherited: [Int32], log: URL) throws -> AcceleratedGuestChild {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))
        let descriptor = open(log.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AcceleratedGuestRuntime.systemError("VM-Protokoll öffnen") }
        defer { close(descriptor) }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, descriptor, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, descriptor, STDERR_FILENO))
        for fd in inherited { try check(posix_spawn_file_actions_addinherit_np(&actions, fd)) }

        var argv = ([executable.path] + arguments).map { strdup($0) }
        var environment = [strdup("PATH=/usr/bin:/bin")]
        defer { (argv + environment).forEach { free($0) } }
        guard !(argv + environment).contains(nil) else { throw AcceleratedGuestRuntime.systemError("VM-Helfer starten", code: ENOMEM) }
        argv.append(nil)
        environment.append(nil)
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &environment))
        return AcceleratedGuestChild(pid: pid)
    }

    private static func check(_ code: Int32) throws {
        if code != 0 { throw AcceleratedGuestRuntime.systemError("VM-Helfer starten", code: code) }
    }

    func poll() -> Int32? {
        if let status { return status }
        var observed: Int32 = 0
        let result = waitpid(pid, &observed, WNOHANG)
        if result == pid { status = observed }
        if result < 0, errno != EINTR { status = -1 }
        return status
    }

    func wait(owner: AcceleratedGuestStop, monitorEvery: DispatchTimeInterval, monitor: () -> Void) throws {
        var deadline: DispatchTime?
        var nextCheck = DispatchTime.now() + monitorEvery
        while poll() == nil {
            if !owner.isRequested, DispatchTime.now() >= nextCheck {
                monitor()
                nextCheck = .now() + monitorEvery
            }
            if owner.isRequested, deadline == nil { deadline = .now() + .seconds(25) }
            if let deadline, DispatchTime.now() >= deadline {
                throw BootFailure("Der SteamOS-Testgast antwortet nicht auf das Herunterfahren.")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard status == 0 else { throw BootFailure("Der VM-Helfer wurde mit einem Fehler beendet.") }
    }

    func stopAfterFailure(owner: AcceleratedGuestStop) {
        guard poll() == nil else { return }
        owner.request()
        let deadline = DispatchTime.now() + .seconds(8)
        while poll() == nil, DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        guard poll() == nil else { return }
        // The current helper only mounts synthetic pilot disks, never an existing user's data.
        kill(pid, SIGKILL)
        var observed: Int32 = 0
        while waitpid(pid, &observed, 0) < 0 && errno == EINTR {}
        status = observed
    }
}
