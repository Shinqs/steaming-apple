import CryptoKit
import Darwin
import Foundation

/// Persists one guest checkpoint. Call the mutating methods while holding GuestLock.
struct GuestCheckpoint {
    private static let version = 1
    private static let snapshotName = "Guest.vzvmsave"
    private static let manifestName = "Manifest.json"

    private let assets: BootAssets
    private let files = FileManager.default
    private let directory: URL
    private var runningConfiguration: ConfigurationFingerprint?

    init(assets: BootAssets) {
        self.assets = assets
        directory = assets.state.appending(path: "Checkpoint", directoryHint: .isDirectory).standardizedFileURL
    }

    private var available: URL { directory.appending(path: "Available", directoryHint: .isDirectory) }

    var exists: Bool {
        // A positive result is for the UI only. Restore always claims and validates the files.
        files.fileExists(atPath: available.path)
    }

    mutating func rememberConfiguration() throws {
        runningConfiguration = try configurationFingerprint()
    }

    func beginSave() throws -> URL {
        _ = try verifiedRunningConfiguration()
        try openPrivateDirectory(create: true)
        cleanAbandonedDirectories()
        guard try metadata(at: available) == nil else {
            throw BootFailure("Es gibt bereits einen gespeicherten SteamOS-Zustand.")
        }
        let staging = temporaryDirectory(prefix: "staging-")
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return staging.appending(path: Self.snapshotName)
    }

    /// The guest has already stopped. The disk timestamps now describe the saved VM's disks.
    func commitSave(from url: URL) throws {
        let configuration = try verifiedRunningConfiguration()
        try openPrivateDirectory(create: false)
        let staging = try directory(containing: url, prefixes: ["staging-"])
        guard let info = try metadata(at: staging), isOwnedDirectory(info) else {
            throw BootFailure("Der vorbereitete SteamOS-Zustand fehlt.")
        }
        let snapshot = staging.appending(path: Self.snapshotName)
        let fingerprint = try Fingerprint(configuration: configuration, home: stamp(assets.homeDisk.resolvingSymlinksInPath()))
        let manifest = Manifest(version: Self.version, snapshot: try stamp(snapshot), inputs: fingerprint)
        let record = staging.appending(path: Self.manifestName)
        try JSONEncoder().encode(manifest).write(to: record, options: .withoutOverwriting)
        try synchronize(snapshot, directory: false)
        try synchronize(record, directory: false)
        try synchronize(staging, directory: true)
        try moveExclusively(staging, to: available)
        try synchronize(directory, directory: true)
    }

    func prepareRestore() throws -> URL? {
        guard try metadata(at: directory) != nil else { return nil }
        do {
            return try claimSnapshot()
        } catch {
            // Detach the old checkpoint before allowing a cold boot to write to its disk.
            let rejected = assets.state.appending(path: "RejectedCheckpoint-\(UUID().uuidString)", directoryHint: .isDirectory)
            try moveExclusively(directory, to: rejected)
            try synchronize(assets.state, directory: true)
            return nil
        }
    }

    private func claimSnapshot() throws -> URL? {
        try openPrivateDirectory(create: false)
        cleanAbandonedDirectories()
        guard try metadata(at: available) != nil else { return nil }

        // Restore is single-use, including when the app is interrupted before it finishes.
        let claimed = temporaryDirectory(prefix: "claimed-")
        try moveExclusively(available, to: claimed)
        try synchronize(directory, directory: true)
        let snapshot = claimed.appending(path: Self.snapshotName)
        if let info = try? metadata(at: claimed), isOwnedDirectory(info), isValidSnapshot(snapshot) {
            return snapshot
        }
        try? discard(snapshot)
        return nil
    }

    func discard(_ url: URL) throws {
        let folder = try directory(containing: url, prefixes: ["staging-", "claimed-"])
        guard try metadata(at: directory) != nil else { return }
        try openPrivateDirectory(create: false)
        guard let info = try metadata(at: folder) else { return }
        guard isOwnedDirectory(info) else {
            throw BootFailure("Der SteamOS-Zustand liegt nicht in einem eigenen Arbeitsordner.")
        }
        try files.removeItem(at: folder)
    }

    private struct Manifest: Codable {
        let version: Int
        let snapshot: FileStamp
        let inputs: Fingerprint
    }

    private struct Fingerprint: Codable, Equatable {
        let configuration: ConfigurationFingerprint
        let home: FileStamp
    }

    private struct ConfigurationFingerprint: Codable, Equatable {
        let recovery: FileStamp
        let root: FileStamp?
        let buildID: String
        let digests: [String: String]
    }

    private struct FileStamp: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private func verifiedRunningConfiguration() throws -> ConfigurationFingerprint {
        let current = try configurationFingerprint()
        guard current == runningConfiguration else {
            throw BootFailure("Die installierte App oder die SteamOS-Startdateien wurden während der Sitzung aktualisiert.")
        }
        return current
    }

    private func fingerprint() throws -> Fingerprint {
        try Fingerprint(configuration: configurationFingerprint(), home: stamp(assets.homeDisk.resolvingSymlinksInPath()))
    }

    private func configurationFingerprint() throws -> ConfigurationFingerprint {
        guard let executable = Bundle.main.executableURL else {
            throw BootFailure("Die Version von Steaming Apple konnte nicht geprüft werden.")
        }
        var inputs = [
            "app": executable, "machine": assets.machineID, "kernel": assets.kernel,
            "initramfs": assets.initramfs, "commandLine": assets.commandLine, "homeTemplate": assets.homeTemplate
        ]
        for resource in ["steaming-init.sh", "desktop-profile.sh", "steaming-software-gl.tar.gz",
                         "prepare-root.sh", "verify-root.py", "root.extents"] {
            inputs[resource] = assets.resources.appending(path: resource)
        }
        return try ConfigurationFingerprint(
            recovery: stamp(assets.disk.resolvingSymlinksInPath()),
            root: assets.needsRootReplica ? nil : stamp(assets.rootReplica.resolvingSymlinksInPath()),
            buildID: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            digests: inputs.mapValues(digest)
        )
    }

    private func isValidSnapshot(_ snapshot: URL) -> Bool {
        do {
            let record = snapshot.deletingLastPathComponent().appending(path: Self.manifestName)
            guard try stamp(record).size <= 65_536 else { return false }
            let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: record))
            guard manifest.version == Self.version, try stamp(snapshot) == manifest.snapshot else { return false }
            return try fingerprint() == manifest.inputs
        } catch {
            return false
        }
    }

    private func digest(_ url: URL) throws -> String {
        let file = url.resolvingSymlinksInPath()
        _ = try stamp(file)
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var hash = SHA256()
        while let data = try reader.read(upToCount: 1024 * 1024), !data.isEmpty {
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func stamp(_ url: URL) throws -> FileStamp {
        guard let info = try metadata(at: url), info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            throw BootFailure("Eine benötigte Datei des SteamOS-Zustands ist ungültig.")
        }
        return FileStamp(info)
    }

    private func openPrivateDirectory(create: Bool) throws {
        if create, try metadata(at: directory) == nil {
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard let info = try metadata(at: directory), isOwnedDirectory(info), info.st_mode & 0o077 == 0 else {
            throw BootFailure("Der Ordner für den gespeicherten SteamOS-Zustand muss privat und beschreibbar sein.")
        }
    }

    private func cleanAbandonedDirectories() {
        guard let children = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for child in children where isManaged(child, prefixes: ["staging-", "claimed-"]) {
            if let info = try? metadata(at: child), isOwnedDirectory(info) {
                try? files.removeItem(at: child)
            }
        }
    }

    private func directory(containing url: URL, prefixes: [String]) throws -> URL {
        let snapshot = url.standardizedFileURL
        let parent = snapshot.deletingLastPathComponent()
        guard snapshot.lastPathComponent == Self.snapshotName,
              parent.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              isManaged(parent, prefixes: prefixes) else {
            throw BootFailure("Ungültiger Pfad für den gespeicherten SteamOS-Zustand.")
        }
        return parent
    }

    private func temporaryDirectory(prefix: String) -> URL {
        directory.appending(path: prefix + UUID().uuidString, directoryHint: .isDirectory)
    }

    private func isManaged(_ url: URL, prefixes: [String]) -> Bool {
        let name = url.lastPathComponent
        return prefixes.contains { prefix in
            name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
        }
    }

    private func isOwnedDirectory(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid()
    }

    private func metadata(at url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw fileError()
    }

    private func moveExclusively(_ from: URL, to: URL) throws {
        guard renameatx_np(AT_FDCWD, from.path, AT_FDCWD, to.path, UInt32(RENAME_EXCL)) == 0 else {
            throw fileError()
        }
    }

    private func synchronize(_ url: URL, directory: Bool) throws {
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | (directory ? O_DIRECTORY : 0)
        let descriptor = open(url.path, flags)
        guard descriptor >= 0 else { throw fileError() }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw fileError() }
    }

    private func fileError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
