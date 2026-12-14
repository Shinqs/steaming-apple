import Darwin
import CryptoKit
import Foundation
import Virtualization

struct BootAssets {
    static let displayWidth = 1280
    static let displayHeight = 800
    let local: URL
    let resources: URL

    var disk: URL { local.appending(path: "Valve/SteamOS.raw") }
    var rootReplica: URL { local.appending(path: "Valve/SteamRoot.raw") }
    var needsRootReplica: Bool { !FileManager.default.fileExists(atPath: rootReplica.path) }
    var kernel: URL { local.appending(path: "Boot/Alpine-3.22.8/Image") }
    var initramfs: URL { local.appending(path: "Boot/Alpine-3.22.8/initramfs.cpio.gz") }
    var commandLine: URL { local.appending(path: "Boot/command-line.txt") }
    var homeTemplate: URL { local.appending(path: "Boot/home.extents") }
    var state: URL { local.appending(path: "State", directoryHint: .isDirectory) }
    var consoleLog: URL { state.appending(path: "console.log") }
    var preparationLog: URL { state.appending(path: "prepare-root.log") }
    var machineID: URL { state.appending(path: "Machine.id") }
    var homeDisk: URL { state.appending(path: "Home.raw") }
    var lockfile: URL { state.appending(path: "VM.lock") }

    init(bundle: Bundle = .main) {
        let folder = bundle.bundleURL.deletingLastPathComponent()
        local = folder.appending(path: "Local", directoryHint: .isDirectory)
        resources = bundle.bundleURL.appending(path: "Contents/Resources", directoryHint: .isDirectory)
    }

    var needsValve: Bool { !FileManager.default.fileExists(atPath: disk.path) }
    var needsAlpine: Bool {
        [kernel, initramfs].contains { !FileManager.default.isReadableFile(atPath: $0.path) }
    }

    var missing: [String] {
        let fs = FileManager.default
        return [
            ("Valve-Systemabbild", disk),
            ("ARM64-Gastkernel", kernel),
            ("Linux-Startumgebung", initramfs),
            ("Boot-Konfiguration", commandLine),
            ("Vorlage für den Benutzerdatenträger", homeTemplate)
        ].compactMap { label, url in
            guard fs.isReadableFile(atPath: url.path),
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0 else { return label }
            return nil
        }
    }

    @MainActor
    func makeConfiguration(control: GuestControl? = nil, preparedArchive: URL? = nil) throws -> VZVirtualMachineConfiguration {
        let missing = missing
        guard missing.isEmpty else {
            throw BootFailure("Beim Start fehlen Dateien. " + missing.joined(separator: ", "))
        }
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)

        let bootArgs = try String(contentsOf: commandLine, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bootArgs.isEmpty, bootArgs.utf8.count <= 4096,
              !bootArgs.utf8.contains(0), !bootArgs.contains("\n") else {
            throw BootFailure("Die Boot-Konfiguration muss eine einzelne Linux-Befehlszeile enthalten.")
        }
        let hasRootReplica = !needsRootReplica
        if hasRootReplica {
            let info = try rootReplica.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard info.isRegularFile == true, info.fileSize == 12 * 1024 * 1024 * 1024 else {
                throw BootFailure("Die lokale SteamOS-Systemkopie hat ein ungültiges Format oder eine ungültige Größe.")
            }
        }
        var arguments = bootArgs
        if hasRootReplica { arguments += " steaming.root-replica=ext4" }
        if control != nil { arguments += " steaming.control=1" }
        let bootloader = try makeBootloader(arguments: arguments, preparedArchive: preparedArchive)

        let platform = VZGenericPlatformConfiguration()
        if FileManager.default.fileExists(atPath: machineID.path) {
            guard let id = VZGenericMachineIdentifier(dataRepresentation: try Data(contentsOf: machineID)) else {
                throw BootFailure("Die gespeicherte VM-Kennung ist ungültig.")
            }
            platform.machineIdentifier = id
        } else {
            let id = VZGenericMachineIdentifier()
            try id.dataRepresentation.write(to: machineID, options: .atomic)
            platform.machineIdentifier = id
        }

        let systemStorage = try VZDiskImageStorageDeviceAttachment(url: disk, readOnly: true)
        try DiskImageTemplate.home.prepare(at: homeDisk, from: homeTemplate)
        let userStorage = try VZDiskImageStorageDeviceAttachment(
            url: homeDisk, readOnly: false, cachingMode: .automatic, synchronizationMode: .fsync
        )
        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = [
            VZVirtioGraphicsScanoutConfiguration(widthInPixels: Self.displayWidth, heightInPixels: Self.displayHeight)
        ]
        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        var addressBytes = Array(SHA256.hash(data: platform.machineIdentifier.dataRepresentation).prefix(6))
        addressBytes[0] = (addressBytes[0] & 0xfc) | 0x02
        let addressText = addressBytes.map { String(format: "%02x", $0) }.joined(separator: ":")
        guard let address = VZMACAddress(string: addressText) else {
            throw BootFailure("Die Netzwerkkennung der VM konnte nicht erstellt werden.")
        }
        network.macAddress = address

        let output = VZVirtioSoundDeviceOutputStreamConfiguration()
        output.sink = VZHostAudioOutputStreamSink()
        let sound = VZVirtioSoundDeviceConfiguration()
        sound.streams = [output]
        let serialLog = try VZFileSerialPortAttachment(url: consoleLog, append: false)

        let config = VZVirtualMachineConfiguration()
        config.bootLoader = bootloader
        config.platform = platform
        config.cpuCount = min(3, ProcessInfo.processInfo.activeProcessorCount)
        config.memorySize = UInt64(3) << 30
        config.storageDevices = [
            VZVirtioBlockDeviceConfiguration(attachment: systemStorage),
            VZVirtioBlockDeviceConfiguration(attachment: userStorage)
        ]
        if hasRootReplica {
            let replicaStorage = try VZDiskImageStorageDeviceAttachment(url: rootReplica, readOnly: true)
            config.storageDevices.append(VZVirtioBlockDeviceConfiguration(attachment: replicaStorage))
        }
        config.graphicsDevices = [graphics]
        config.keyboards = [VZUSBKeyboardConfiguration()]
        config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.networkDevices = [network]
        config.audioDevices = [sound]
        if let control {
            config.consoleDevices = [control.console(output: serialLog)]
        } else {
            let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
            serial.attachment = serialLog
            config.serialPorts = [serial]
        }
        try config.validate()
        return config
    }

    func makePreparationConfiguration(staging: URL) throws -> VZVirtualMachineConfiguration {
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let bootloader = try makeBootloader(
            arguments: "console=tty0 console=hvc0 rdinit=/steaming-init steaming.mode=prepare-root steaming.root=/dev/vda3"
        )

        let source = try VZDiskImageStorageDeviceAttachment(url: disk, readOnly: true)
        let destination = try VZDiskImageStorageDeviceAttachment(
            url: staging, readOnly: false, cachingMode: .automatic, synchronizationMode: .full
        )
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = try VZFileSerialPortAttachment(url: preparationLog, append: false)

        let config = VZVirtualMachineConfiguration()
        config.bootLoader = bootloader
        config.platform = VZGenericPlatformConfiguration()
        config.cpuCount = 2
        config.memorySize = 2 << 30
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.storageDevices = [
            VZVirtioBlockDeviceConfiguration(attachment: source),
            VZVirtioBlockDeviceConfiguration(attachment: destination)
        ]
        config.serialPorts = [serial]
        try config.validate()
        return config
    }

    func prepareBootArchive() throws -> URL {
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let effectiveArchive = state.appending(path: "guest-initramfs.cpio")
        try MediaSetup.prepareGuestArchive(base: initramfs, resources: resources, output: effectiveArchive)
        return effectiveArchive
    }

    private func makeBootloader(arguments: String, preparedArchive: URL? = nil) throws -> VZLinuxBootLoader {
        let bootloader = VZLinuxBootLoader(kernelURL: kernel)
        bootloader.initialRamdiskURL = try preparedArchive ?? prepareBootArchive()
        bootloader.commandLine = arguments
        return bootloader
    }
}

struct BootFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

final class GuestLock {
    private let descriptor: Int32

    init(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw BootFailure("Der Arbeitsordner ist nicht schreibbar.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw BootFailure("Das SteamOS-Abbild wird bereits von einer laufenden VM benutzt.")
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}
