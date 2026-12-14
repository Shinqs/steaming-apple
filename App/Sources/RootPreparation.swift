import Foundation
import Virtualization

enum RootPreparation {
    // The caller holds the profile lock through setup and the real desktop boot.
    @MainActor
    static func run(for assets: BootAssets, bundle: Bundle = .main) async throws {
        guard assets.needsRootReplica else { return }
        guard let template = bundle.url(forResource: "root", withExtension: "extents") else {
            throw BootFailure("Die Vorlage für die SteamOS-Systemkopie fehlt im App-Paket.")
        }
        let fs = FileManager.default
        let folder = assets.rootReplica.deletingLastPathComponent()
        let volume = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        if let free = volume.volumeAvailableCapacity, free < 14 * 1024 * 1024 * 1024 {
            throw BootFailure("Für die einmalige SteamOS-Einrichtung sind mindestens 14 GiB freier Speicher erforderlich.")
        }
        let staging = folder.appending(path: ".SteamRoot-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fs.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: staging) }

        let disk = staging.appending(path: "SteamRoot.raw")
        try DiskImageTemplate.root.prepare(at: disk, from: template)
        let configuration = try assets.makePreparationConfiguration(staging: disk)
        let guest = VZVirtualMachine(configuration: configuration)
        do {
            try await guest.start()
            try await waitForCopy(guest, console: assets.preparationLog)
        } catch {
            if guest.canStop { try? await guest.stop() }
            throw error
        }
        try fs.moveItem(at: disk, to: assets.rootReplica)
    }

    @MainActor
    private static func waitForCopy(_ guest: VZVirtualMachine, console: URL) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(420))
        while guest.state != .stopped {
            if guest.state == .error || clock.now >= deadline {
                throw BootFailure("Die Einrichtung der SteamOS-Systemkopie ist abgebrochen. Details stehen im Einrichtungsprotokoll.")
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        let data = try Data(contentsOf: console)
        let log = String(decoding: data, as: UTF8.self)
        guard log.split(whereSeparator: \.isNewline).contains("Steaming Apple: STEAMOS_ROOT_PREPARED") else {
            throw BootFailure("Die SteamOS-Systemkopie konnte nicht geprüft werden. Details stehen im Einrichtungsprotokoll.")
        }
    }
}
