import SwiftUI

public enum CamTheme {
    public static let obsidian = Color(red: 0.04, green: 0.04, blue: 0.05)
    public static let glass = Color.black.opacity(0.62)
    public static let amber = Color(red: 0.95, green: 0.72, blue: 0.29)
    public static let bone = Color(red: 0.96, green: 0.96, blue: 0.94)
    public static let muted = Color.white.opacity(0.62)
    public static let danger = Color(red: 1.0, green: 0.34, blue: 0.30)
    public static let hairline = Color.white.opacity(0.14)

    public static func readoutFont(size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

public extension View {
    func camGlassPanel(cornerRadius: CGFloat = 18) -> some View {
        self
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(CamTheme.hairline, lineWidth: 0.75)
            )
    }

    func camPill() -> some View {
        self
            .background(Color.black.opacity(0.55), in: Capsule())
            .overlay(Capsule().strokeBorder(CamTheme.hairline, lineWidth: 0.6))
    }
}
