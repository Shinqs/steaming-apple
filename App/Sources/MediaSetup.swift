import CryptoKit
import Foundation
import zlib

enum MediaSetup {
    enum Source: Sendable {
        case valve, alpine

        var download: URL {
            switch self {
            case .valve: URL(string: "https://store.steampowered.com/steamos/download/?ver=steamframe")!
            case .alpine: URL(string: "https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/aarch64/alpine-virt-3.22.8-aarch64.iso")!
            }
        }
    }

    static func importValve(_ archive: URL, into disk: URL, progress: @MainActor @Sendable (Double) -> Void) async throws {
        let archiveSize = 4_068_109_407
        let diskSize = 7_516_192_768
        let rawDigest = "081a38c051e99c09db6ae91be994b67ef3347ea71f330d803ab861f0ba8cc654"
        let invalid = BootFailure("Wähle Valves Steam-Frame-Abbild steamframe-oobe-repair-20260922.5153644-0.3.0.img.bz2 aus.")
        let sourceInfo = try archive.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard sourceInfo.isRegularFile == true, sourceInfo.fileSize == archiveSize else { throw invalid }
        let folder = disk.deletingLastPathComponent()
        let fs = FileManager.default
        guard !fs.fileExists(atPath: disk.path) else { throw BootFailure("Das SteamOS-Abbild ist bereits eingerichtet.") }
        try fs.createDirectory(at: folder, withIntermediateDirectories: true)
        let staging = folder.appending(path: ".import-\(UUID().uuidString)")
        try fs.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: staging) }
        let temporary = staging.appending(path: "SteamOS.raw")
        try Data().write(to: temporary, options: .withoutOverwriting)

        let input = try FileHandle(forReadingFrom: archive)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: temporary)
        defer { try? output.close() }
        let pipe = Pipe()
        let decoder = Process()
        decoder.executableURL = URL(filePath: "/usr/bin/bzip2")
        decoder.arguments = ["-dc"]
        decoder.standardInput = input
        decoder.standardOutput = pipe
        decoder.standardError = FileHandle.nullDevice
        try decoder.run()
        defer {
            if decoder.isRunning { decoder.terminate() }
            decoder.waitUntilExit()
        }

        let blockSize = 4 * 1024 * 1024
        let zero = Data(count: blockSize)
        var digest = SHA256()
        var copied = 0
        var reported = 0
        while let data = try pipe.fileHandleForReading.read(upToCount: blockSize), !data.isEmpty {
            try Task.checkCancellation()
            copied += data.count
            guard copied <= diskSize else { throw invalid }
            digest.update(data: data)
            if data == zero.prefix(data.count) {
                try output.seek(toOffset: UInt64(copied))
            } else {
                try output.write(contentsOf: data)
            }
            if copied - reported >= 64 * 1024 * 1024 {
                reported = copied
                await progress(Double(copied) / Double(diskSize))
            }
        }
        decoder.waitUntilExit()
        guard decoder.terminationStatus == 0, copied == diskSize,
              hex(digest.finalize()) == rawDigest else { throw invalid }
        try output.truncate(atOffset: UInt64(copied))
        try output.synchronize()
        try fs.moveItem(at: temporary, to: disk)
        await progress(1)
    }

    static func importAlpine(_ iso: URL, into folder: URL) throws {
        let digest = "dd3cec79d32a726d40bace8fc97c2d04f58d7da9dd9084e62a817ed6228181b7"
        let invalid = BootFailure("Wähle alpine-virt-3.22.8-aarch64.iso für die ARM64-Startumgebung aus.")
        let info = try iso.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard info.isRegularFile == true, info.fileSize == 80_646_144,
              hex(SHA256.hash(data: try Data(contentsOf: iso, options: .mappedIfSafe))) == digest else { throw invalid }

        let packagedKernel = try extract("boot/vmlinuz-virt", from: iso)
        let initramfs = try extract("boot/initramfs-virt", from: iso)
        let modules = try extract("boot/modloop-virt", from: iso)
        let fs = FileManager.default
        let parent = folder.deletingLastPathComponent()
        try fs.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appending(path: ".kernel-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fs.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: staging) }
        try kernelImage(from: packagedKernel).write(to: staging.appending(path: "Image"), options: .atomic)

        var entries = Data()
        appendCPIO("steaming-modloop.sqfs", mode: 0o100644, data: modules, archive: &entries)
        appendCPIO("TRAILER!!!", mode: 0, data: Data(), archive: &entries)
        // Linux accepts consecutive initramfs archives, including mixed compression.
        var bootArchive = initramfs
        bootArchive.append(Data(count: (4 - bootArchive.count % 4) % 4))
        bootArchive.append(entries)
        try bootArchive.write(to: staging.appending(path: "initramfs.cpio.gz"), options: .atomic)
        try fs.moveItem(at: staging, to: folder)
    }

    static func prepareGuestArchive(base: URL, resources: URL, output: URL) throws {
        let entries = [
            ("steaming-init.sh", "steaming-init", 0o100755),
            ("desktop-profile.sh", "steaming-desktop-profile.sh", 0o100755),
            ("steaming-software-gl.tar.gz", "steaming-software-gl.tar.gz", 0o100644),
            ("prepare-root.sh", "steaming-prepare-root.sh", 0o100644),
            ("verify-root.py", "steaming-verify-root.py", 0o100644)
        ]
        // The app's signed boot files supersede old versions already present in imported initramfs archives.
        var archive = try Data(contentsOf: base)
        archive.append(Data(count: (4 - archive.count % 4) % 4))
        var additions = Data()
        for (resource, name, mode) in entries {
            let data = try Data(contentsOf: resources.appending(path: resource))
            appendCPIO(name, mode: mode, data: data, archive: &additions)
        }
        appendCPIO("TRAILER!!!", mode: 0, data: Data(), archive: &additions)
        archive.append(additions)
        try archive.write(to: output, options: .atomic)
    }

    private static func extract(_ member: String, from iso: URL) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/tar")
        process.arguments = ["-xOf", iso.path, member]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw BootFailure("Alpine-Startdatei fehlt. \(member)") }
        return data
    }

    private static func kernelImage(from data: Data) throws -> Data {
        let imageMagic = Data("ARMd".utf8)
        if data.count >= 60, data[56..<60] == imageMagic { return data }
        // The pinned Alpine ARM64 virt ISO wraps its Image in a gzip EFI zboot payload.
        let gzipMagic = Data([0x1f, 0x8b, 0x08])
        var cursor = 0
        while let marker = data.range(of: gzipMagic, in: cursor..<data.count) {
            if let image = inflateKernel(data, at: marker.lowerBound), image[56..<60] == imageMagic { return image }
            cursor = marker.lowerBound + 1
        }
        throw BootFailure("Der Alpine-ARM64-Kernel konnte nicht entpackt werden.")
    }

    private static func inflateKernel(_ compressed: Data, at offset: Int) -> Data? {
        var stream = z_stream()
        guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var image = Data(count: 64 * 1024 * 1024)
        let result = compressed.withUnsafeBytes { source in
            image.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: UInt8.self).baseAddress!.advanced(by: offset))
                stream.avail_in = UInt32(source.count - offset)
                stream.next_out = destination.bindMemory(to: UInt8.self).baseAddress!
                stream.avail_out = UInt32(destination.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard result == Z_STREAM_END, stream.total_out >= 60 else { return nil }
        image.count = Int(stream.total_out)
        return image
    }

    private static func appendCPIO(_ name: String, mode: Int, data: Data, archive: inout Data) {
        let header = [archive.count + 1, mode, 0, 0, 1, 0, data.count, 0, 0, 0, 0, name.utf8.count + 1, 0]
        archive.append(contentsOf: "070701".utf8)
        for field in header { archive.append(contentsOf: String(format: "%08x", field).utf8) }
        archive.append(contentsOf: name.utf8)
        archive.append(0)
        archive.append(Data(count: (4 - archive.count % 4) % 4))
        archive.append(data)
        archive.append(Data(count: (4 - archive.count % 4) % 4))
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
