import SwiftUI

/// Google Camera-inspired simultaneous Dual Exposure sliders (Shadows & Highlights together).
public struct DualExposureHUD: View {
    @Binding public var shadows: Double
    @Binding public var highlights: Double
    public var onReset: () -> Void

    public init(
        shadows: Binding<Double>,
        highlights: Binding<Double>,
        onReset: @escaping () -> Void
    ) {
        self._shadows = shadows
        self._highlights = highlights
        self.onReset = onReset
    }

    public var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                VerticalExposureSlider(
                    label: "SHD",
                    symbol: "circle.lefthalf.filled",
                    value: $shadows
                )
                VerticalExposureSlider(
                    label: "HLT",
                    symbol: "sun.max.fill",
                    value: $highlights
                )
            }
            Button(action: onReset) {
                Text("Reset")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(CamTheme.amber)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.6), in: Capsule())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
        .camGlassPanel(cornerRadius: 16)
    }
}

private struct VerticalExposureSlider: View {
    let label: String
    let symbol: String
    @Binding var value: Double

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(abs(value) > 0.01 ? CamTheme.amber : CamTheme.bone.opacity(0.75))

            GeometryReader { geo in
                let h = max(1, geo.size.height)
                let normalized = CGFloat((value + 1.0) * 0.5) // 0 bottom, 1 top
                let knobY = h * (1.0 - normalized)
                ZStack {
                    Capsule()
                        .fill(Color.white.opacity(0.20))
                        .frame(width: 4)
                    // Center zero tick
                    Rectangle()
                        .fill(Color.white.opacity(0.55))
                        .frame(width: 10, height: 1.5)
                        .position(x: geo.size.width * 0.5, y: h * 0.5)
                    Circle()
                        .fill(abs(value) > 0.01 ? CamTheme.amber : CamTheme.bone)
                        .frame(width: 16, height: 16)
                        .shadow(color: .black.opacity(0.5), radius: 2)
                        .position(x: geo.size.width * 0.5, y: knobY)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            let t = 1.0 - CameraMath.clamp(Double(drag.location.y / h), min: 0.0, max: 1.0)
                            value = t * 2.0 - 1.0
                        }
                )
            }
            .frame(width: 28, height: 128)

            Text(String(format: "%+.1f", value))
                .font(CamTheme.readoutFont(size: 9, weight: .semibold))
                .foregroundStyle(CamTheme.bone.opacity(0.9))
            Text(label)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(CamTheme.muted)
        }
    }
}
