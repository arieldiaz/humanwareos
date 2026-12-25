import Foundation
import HumanwareKit
import Testing
@testable import HumanwareOS

@Test func settingsSaysWhereThisMacIsPairedOrHowToPairIt() throws {
    #expect(SettingsWindow.pairingState(nil)
        == "This Mac is not paired, so captures wait here. Open the Devices page on your private domain and click Add this Mac.")
    let paired = PairedDevice(deviceId: "0123456789abcdef0123456789abcdef", captureURL: URL(string: "https://intake.example.com/device/capture")!,
                              pairedWith: "os.example.com", name: "Test Mac", key: try DeviceKey.generate(secureEnclave: false))
    #expect(SettingsWindow.pairingState(paired)
        == "Paired as “Test Mac” with os.example.com. Notes and audio notes go to intake.example.com.")
}
