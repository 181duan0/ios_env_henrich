import SwiftUI

enum AppTheme {
    static let bgCanvas = Color(hex: 0x0A1319)
    static let bgInset = Color(hex: 0x0D1B23)
    static let bgSurface = Color(hex: 0x112029)
    static let bgCard = Color(hex: 0x152732)
    static let bgCardElevated = Color(hex: 0x1B3240)
    static let strokeSubtle = Color(hex: 0x233D4D)

    static let accentTeal = Color(hex: 0x20C997)
    static let accentTealDim = Color(hex: 0x183D37)
    static let accentTemp = Color(hex: 0xFF9F43)
    static let accentTempDim = Color(hex: 0x332515)
    static let accentRh = Color(hex: 0x38BDF8)
    static let accentRhDim = Color(hex: 0x122D3D)
    static let accentPress = Color(hex: 0xA78BFA)
    static let accentPressDim = Color(hex: 0x251D3D)

    static let statusOk = Color(hex: 0x22C55E)
    static let statusWarn = Color(hex: 0xF59E0B)
    static let statusErr = Color(hex: 0xEF4444)
    static let statusOta = Color(hex: 0xFB923C)

    static let textPrimary = Color(hex: 0xF1F7FA)
    static let textSecondary = Color(hex: 0x94B0C2)
    static let textMuted = Color(hex: 0x5F7D90)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

struct TacticalCardModifier: ViewModifier {
    var borderColor: Color = AppTheme.strokeSubtle
    var cornerRadius: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(AppTheme.bgCard)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(borderColor, lineWidth: 1)
            )
    }
}

extension View {
    func tacticalCard(border: Color = AppTheme.strokeSubtle, radius: CGFloat = 16) -> some View {
        modifier(TacticalCardModifier(borderColor: border, cornerRadius: radius))
    }
}

struct StatusPill: View {
    let text: String
    let fg: Color
    let bg: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(fg)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(bg))
    }
}
