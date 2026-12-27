import SwiftUI

/// Compact, TOP-pinned drawers for Style, Skin, and Pro controls.
/// Never covers the middle of the viewfinder!
public struct TopDrawerContainer: View {
    public let kind: DrawerKind
    @ObservedObject public var appState: AppState
    @ObservedObject public var settings: CameraSettingsStore
    @ObservedObject public var camera: CameraEngine
    public var onClose: () -> Void

    public init(
        kind: DrawerKind,
        appState: AppState,
        settings: CameraSettingsStore,
        camera: CameraEngine,
        onClose: @escaping () -> Void
    ) {
        self.kind = kind
        self.appState = appState
        self.settings = settings
        self.camera = camera
        self.onClose = onClose
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(kind.title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(CamTheme.amber)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(CamTheme.muted)
                }
            }

            switch kind {
            case .style:
                StyleTopDrawer(settings: settings, appState: appState)
            case .skin:
                SkinTopDrawer(settings: settings)
            case .pro:
                ProTopDrawer(settings: settings, camera: camera, telemetry: camera.telemetry)
            }
        }
        .padding(12)
        .camGlassPanel(cornerRadius: 18)
        .padding(.horizontal, 12)
    }
}

private struct StyleTopDrawer: View {
    @ObservedObject var settings: CameraSettingsStore
    @ObservedObject var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ForEach(StylePreset.allCases) { preset in
                    let selected = settings.state.recipe.style.preset == preset
                    Button {
                        CamHaptics.softTap()
                        settings.state.recipe.style.preset = preset
                    } label: {
                        Text(preset.shortLabel)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(selected ? .black : CamTheme.bone)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(selected ? CamTheme.amber : Color.white.opacity(0.10), in: Capsule())
                    }
                }
            }

            CompactSlider(title: "Tone", value: $settings.state.recipe.style.tonePad, range: -1...1, display: "%+.2f")
            CompactSlider(title: "Color", value: $settings.state.recipe.style.colorPad, range: -1...1, display: "%+.2f")
            HStack(spacing: 12) {
                CompactSlider(title: "Glow", value: $settings.state.recipe.style.glow, range: 0...1, display: "%.0f%%", scale: 100)
                CompactSlider(title: "Grain", value: $settings.state.recipe.style.grain, range: 0...1, display: "%.0f%%", scale: 100)
            }

            HStack {
                Toggle(isOn: $settings.state.s3AutoEnabled) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("S3 Auto (Apple Photos)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(CamTheme.bone)
                        Text(appState.lastStyles3Status)
                            .font(.system(size: 9))
                            .foregroundStyle(CamTheme.muted)
                    }
                }
                .tint(CamTheme.amber)
            }
        }
    }
}

private struct SkinTopDrawer: View {
    @ObservedObject var settings: CameraSettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ForEach(SkinEngineMode.allCases) { mode in
                    let selected = settings.state.recipe.skin.mode == mode
                    Button {
                        CamHaptics.softTap()
                        settings.state.recipe.skin.mode = mode
                        if mode == .gcamRetouch && settings.state.recipe.skin.gcamLevel == .off {
                            settings.state.recipe.skin.applyGCamLevel(.subtle)
                        }
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(selected ? .black : CamTheme.bone)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(selected ? CamTheme.amber : Color.white.opacity(0.10), in: Capsule())
                    }
                }
            }

            if settings.state.recipe.skin.mode == .gcamRetouch {
                HStack(spacing: 8) {
                    ForEach(GCamRetouchLevel.allCases) { level in
                        let active = settings.state.recipe.skin.gcamLevel == level
                        Button {
                            CamHaptics.softTap()
                            settings.state.recipe.skin.applyGCamLevel(level)
                        } label: {
                            Text("GCam \(level.rawValue)")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(active ? .black : CamTheme.bone)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(active ? Color.white : Color.white.opacity(0.12), in: Capsule())
                        }
                    }
                }
            }

            if settings.state.recipe.skin.mode != .off {
                CompactSlider(title: "Smooth", value: $settings.state.recipe.skin.smoothing, range: 0...1, display: "%.0f%%", scale: 100)
                HStack(spacing: 12) {
                    CompactSlider(title: "Pores", value: $settings.state.recipe.skin.textureRetention, range: 0...1, display: "%.0f%%", scale: 100)
                    CompactSlider(title: "Redness", value: $settings.state.recipe.skin.rednessCorrection, range: 0...1, display: "%.0f%%", scale: 100)
                }
                if settings.state.recipe.skin.mode == .appleS3 {
                    HStack(spacing: 12) {
                        CompactSlider(title: "Glow", value: $settings.state.recipe.skin.glow, range: 0...1, display: "%.0f%%", scale: 100)
                        CompactSlider(title: "Warmth", value: $settings.state.recipe.skin.warmth, range: -1...1, display: "%+.2f")
                    }
                }
                Text("Eyes, brows, lips & hair are excluded via Vision landmarks.")
                    .font(.system(size: 9))
                    .foregroundStyle(CamTheme.muted)
            }
        }
    }
}

/// Only this view observes `CameraTelemetry` (6 Hz max, paused when drawer is closed!).
private struct ProTopDrawer: View {
    @ObservedObject var settings: CameraSettingsStore
    @ObservedObject var camera: CameraEngine
    @ObservedObject var telemetry: CameraTelemetry

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Live throttled readouts (6 Hz)
            HStack(spacing: 12) {
                readoutChip(title: "ISO", value: "\(Int(telemetry.iso.rounded()))")
                readoutChip(title: "SS", value: CameraMath.formatShutter(telemetry.shutterSeconds))
                readoutChip(title: "FOC", value: String(format: "%.2f", telemetry.lensPosition))
                Spacer()
                if telemetry.droppedFrames > 0 {
                    Text("DROP \(telemetry.droppedFrames)")
                        .font(CamTheme.readoutFont(size: 9, weight: .bold))
                        .foregroundStyle(CamTheme.danger)
                }
            }

            // Exposure mode selector
            HStack(spacing: 6) {
                ForEach(ExposureModeOption.allCases) { mode in
                    let active = camera.exposureMode == mode
                    Button {
                        camera.setExposureMode(mode)
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(active ? .black : CamTheme.bone)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(active ? CamTheme.amber : Color.white.opacity(0.10), in: Capsule())
                    }
                }
            }

            // Format & Resolution selectors
            HStack(spacing: 6) {
                ForEach(ResolutionOption.allCases) { res in
                    let active = settings.state.resolution == res
                    Button {
                        settings.state.resolution = res
                    } label: {
                        Text(res.rawValue)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(active ? .black : CamTheme.bone)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(active ? Color.white : Color.white.opacity(0.10), in: Capsule())
                    }
                }
                Spacer()
                Menu {
                    ForEach(CaptureFormat.allCases) { fmt in
                        Button(fmt.rawValue) { settings.state.preferredFormat = fmt }
                    }
                } label: {
                    Text(settings.state.preferredFormat.rawValue)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(CamTheme.amber)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
            }

            // Manual exposure sliders when not Auto
            if camera.exposureMode != .auto {
                let isoBinding = Binding<Double>(
                    get: { Double(telemetry.iso) },
                    set: { camera.applyManualExposure(iso: Float($0), shutterSeconds: telemetry.shutterSeconds) }
                )
                CompactSlider(title: "ISO", value: isoBinding, range: Double(camera.minISO)...Double(min(camera.maxISO, 6400)), display: "%.0f")
            }

            // GCam HDR+ Burst & Peaking & Smart Framing toggles
            HStack(spacing: 12) {
                Toggle("HDR+ Burst", isOn: $settings.state.recipe.hdrPlusEnabled)
                    .font(.system(size: 10, weight: .semibold))
                    .tint(CamTheme.amber)
                Toggle("Peaking", isOn: $settings.state.showFocusPeaking)
                    .font(.system(size: 10, weight: .semibold))
                    .tint(CamTheme.amber)
            }
            .foregroundStyle(CamTheme.bone)

            if camera.activePosition == .front && camera.frontSupportsSmartFraming {
                Toggle("Center Stage Auto-Framing", isOn: Binding(
                    get: { settings.state.smartFramingEnabled },
                    set: { val in
                        settings.state.smartFramingEnabled = val
                        camera.setSmartFramingEnabled(val)
                    }
                ))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(CamTheme.bone)
                .tint(CamTheme.amber)
            }
        }
    }

    private func readoutChip(title: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(CamTheme.muted)
            Text(value)
                .font(CamTheme.readoutFont(size: 10, weight: .semibold))
                .foregroundStyle(CamTheme.bone)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.white.opacity(0.08), in: Capsule())
    }
}

private struct CompactSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let display: String
    var scale: Double = 1.0

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(CamTheme.muted)
                .frame(width: 44, alignment: .leading)
            Slider(value: $value, in: range)
                .tint(CamTheme.amber)
            Text(String(format: display, value * scale))
                .font(CamTheme.readoutFont(size: 9))
                .foregroundStyle(CamTheme.bone)
                .frame(width: 38, alignment: .trailing)
        }
    }
}
