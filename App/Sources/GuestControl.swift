import Foundation
import Virtualization

@MainActor
final class GuestControl: NSObject, VZVirtioConsoleDeviceDelegate {
    private let input = Pipe()
    private let output = Pipe()
    private var isOpen = false
    private var pendingShutdown = false

    func console(output: VZSerialPortAttachment) -> VZVirtioConsoleDeviceConfiguration {
        let system = VZVirtioConsolePortConfiguration()
        system.isConsole = true
        system.attachment = output

        let power = VZVirtioConsolePortConfiguration()
        power.name = "org.steamingapple.power"
        power.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: input.fileHandleForReading, fileHandleForWriting: self.output.fileHandleForWriting
        )

        let console = VZVirtioConsoleDeviceConfiguration()
        console.ports[0] = system
        console.ports[1] = power
        return console
    }

    func observe(in guest: VZVirtualMachine) {
        (guest.consoleDevices.first as? VZVirtioConsoleDevice)?.delegate = self
    }

    func requestShutdown() throws {
        pendingShutdown = true
        try sendIfReady()
    }

    func cancelPendingShutdown() { pendingShutdown = false }

    private func sendIfReady() throws {
        guard isOpen, pendingShutdown else { return }
        try input.fileHandleForWriting.write(contentsOf: Data("poweroff\n".utf8))
        pendingShutdown = false
    }

    nonisolated func consoleDevice(_ consoleDevice: VZVirtioConsoleDevice, didOpen consolePort: VZVirtioConsolePort) {
        guard consolePort.name == "org.steamingapple.power" else { return }
        MainActor.assumeIsolated {
            isOpen = true
            try? sendIfReady()
        }
    }

    nonisolated func consoleDevice(_ consoleDevice: VZVirtioConsoleDevice, didClose consolePort: VZVirtioConsolePort) {
        guard consolePort.name == "org.steamingapple.power" else { return }
        MainActor.assumeIsolated { isOpen = false }
    }
}
