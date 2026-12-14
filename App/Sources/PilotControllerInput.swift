import Foundation

enum PilotControllerInput {
    private enum Complete: Error { case observed }

    static func verify(_ runtime: AcceleratedGuestRuntime) throws {
        let manifest = runtime.fixture.appending(path: "manifest.json")
        let probe = runtime.fixture.appending(path: "Guest/pilot-assets/controller-evdev-proof.py")
        let configuration = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
        guard configuration?["startSteam"] as? Bool == false,
              (try? probe.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw PresenterFailure("Die Controller-Prüfung braucht einen separaten SteamOS-Testgast.")
        }

        func packet(_ action: GuestControllerPacket.Action, _ value: UInt32 = 0) -> GuestControllerPacket {
            GuestControllerPacket(action: action, slot: 0, value: value)
        }
        let steps: [(marker: String, packets: [GuestControllerPacket])] = [
            ("ready", [packet(.attach)]),
            ("attached", [
                packet(.buttons, (1 << 0) | (1 << 11) | (1 << 14)),
                packet(.leftStick, GuestControllerPacket.pack(12_345, -23_456)),
                packet(.rightStick, GuestControllerPacket.pack(-1_111, 2_222)),
                packet(.triggers, GuestControllerPacket.pack(1_234, 30_000)),
            ]),
            ("input", [packet(.neutral)]),
            ("neutral", [packet(.detach)]),
            ("detached", []),
        ]
        let stop = AcceleratedGuestStop()
        try runtime.run(stop: stop) { display, input, console in
            defer { stop.request() }
            let relay = try GuestPointerRelay(descriptor: input.fileDescriptor, retaining: input)
            let stream = FrameStream(width: BootAssets.displayWidth, height: BootAssets.displayHeight, count: nil, format: .xrgb)
            try GuestAudioPCM.setReadTimeout(display, seconds: 5)
            var step = 0
            var nextPoll = DispatchTime.now()
            var deadline = nextPoll + .seconds(5)
            do {
                try stream.consume(input: display.fileDescriptor, output: display.fileDescriptor) { _ in
                    let now = DispatchTime.now()
                    guard now >= nextPoll else { return }
                    let current = steps[step]
                    guard now < deadline else {
                        throw PresenterFailure("Der SteamOS-Eingabetest hat „\(current.marker)“ nicht bestätigt.")
                    }
                    nextPoll = now + .milliseconds(100)
                    guard let log = try? readAcceleratedGuestConsole(console),
                          log.contains("STEAMPLASMA_GAMEPAD_PROBE=\(current.marker)") else { return }
                    if current.packets.isEmpty { throw Complete.observed }
                    for packet in current.packets { relay.send(packet) }
                    step += 1
                    deadline = now + .seconds(5)
                }
            } catch Complete.observed {
                return
            }
            throw PresenterFailure("Der Controller-Test wurde ohne Bestätigung beendet.")
        }
        print("STEAMINGAPPLE_APP_CONTROLLER=pass evdev=attach,buttons,sticks,triggers,neutral,detach")
    }
}
