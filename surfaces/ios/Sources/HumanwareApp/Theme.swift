import HumanwareShared
import SwiftUI

extension Color {
    /// A color from six-digit RGB hex, as the instance supplies context colors.
    init(hex: String) {
        let value = UInt32(hex, radix: 16) ?? 0x808080
        self.init(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

extension CaptureContext {
    func color(_ scheme: ColorScheme) -> Color { Color(hex: scheme == .dark ? darkHex : lightHex) }
}
