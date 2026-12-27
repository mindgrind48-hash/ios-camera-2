import Foundation
import Combine
import CoreGraphics

public enum CameraMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case photo = "Photo"
    case portrait = "Portrait"
    case processZero = "0-Process"

    public var id: String { rawValue }
    public var subtitle: String {
        switch self {
        case .photo: return "Native HEIC + Dual Exposure + Styles 3"
        case .portrait: return "Native iPhone Depth & Portrait Matte"
        case .processZero: return "Halide-Style Bayer RAW (Zero Crunch)"
        }
    }
}

public enum AspectRatioOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case fourThree = "4:3"
    case oneOne = "1:1"
    case sixteenNine = "16:9"

    public var id: String { rawValue }

    /// Width / Height ratio when held upright in portrait orientation (matching iOS photo display).
    public var portraitRatio: Double {
        switch self {
        case .fourThree: return 3.0 / 4.0
        case .oneOne: return 1.0
        case .sixteenNine: return 9.0 / 16.0
        }
    }

    /// Landscape width / height ratio.
    public var landscapeRatio: Double {
        switch self {
        case .fourThree: return 4.0 / 3.0
        case .oneOne: return 1.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }

    /// Returns a target ratio oriented to match the captured image's portrait/landscape orientation
    /// so switching tabs or rotating the phone NEVER distorts or swaps width/height.
    public func orientedRatio(matching size: CGSize) -> Double {
        guard size.width > 0, size.height > 0 else { return portraitRatio }
        return (size.width >= size.height) ? landscapeRatio : portraitRatio
    }
}

public enum ResolutionOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case mp12 = "12MP"
    case mp24 = "24MP"
    case mp48 = "48MP"

    public var id: String { rawValue }
    public var targetMegapixels: Int {
        switch self {
        case .mp12: return 12
        case .mp24: return 24
        case .mp48: return 48
        }
    }
}

public enum CaptureFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case heif = "HEIF"
    case bayerRAW = "Bayer RAW"
    case proRAW = "ProRAW"
    case rawPlusHEIF = "RAW+HEIF"
    case jpeg = "JPEG"

    public var id: String { rawValue }

    public var isRAW: Bool {
        self == .bayerRAW || self == .proRAW || self == .rawPlusHEIF
    }

    public var fileExtension: String {
        switch self {
        case .heif, .rawPlusHEIF: return "heic"
        case .bayerRAW, .proRAW: return "dng"
        case .jpeg: return "jpg"
        }
    }

    /// Live Photos MUST use HEVC (never JPEG, which causes PhotoKit error 3302 on iOS 26+).
    public func resolvedForLivePhoto(enabled: Bool) -> CaptureFormat {
        if enabled && self == .jpeg { return .heif }
        return self
    }
}

public enum FlashMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case off = "Off"
    case auto = "Auto"
    case on = "On"
    case torch = "Torch"

    public var id: String { rawValue }
    public var symbolName: String {
        switch self {
        case .off: return "bolt.slash.fill"
        case .auto: return "bolt.badge.a.fill"
        case .on: return "bolt.fill"
        case .torch: return "flashlight.on.fill"
        }
    }
}

public enum ExposureModeOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case manual = "Manual"
    case shutterPriority = "Shutter"
    case isoPriority = "ISO"

    public var id: String { rawValue }

    public var locksExposureFromTap: Bool {
        self != .auto
    }
}

public enum WhiteBalancePreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case daylight = "Daylight"
    case cloudy = "Cloudy"
    case tungsten = "Tungsten"
    case fluorescent = "Fluorescent"
    case manual = "Manual"

    public var id: String { rawValue }
    public var kelvin: Double {
        switch self {
        case .auto: return 5500
        case .daylight: return 5500
        case .cloudy: return 6500
        case .tungsten: return 3200
        case .fluorescent: return 4200
        case .manual: return 5500
        }
    }
}

/// Only the 4 core Styles 3-aligned presets requested by the user (zero preset bloat).
public enum StylePreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case standard = "Standard"
    case softSkin = "Soft Skin"
    case glow = "Glow"
    case film = "Film"

    public var id: String { rawValue }
    public var shortLabel: String { rawValue }
}

/// Dual skin engine: Apple S3-style live frequency separation OR Google Camera Subtle/Smooth retouching.
public enum SkinEngineMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case off = "Off"
    case appleS3 = "S3 Skin"
    case gcamRetouch = "GCam"

    public var id: String { rawValue }
}

/// Exact Google Camera / Pixel Camera 3-step Face Retouching selector.
public enum GCamRetouchLevel: String, CaseIterable, Identifiable, Codable, Sendable {
    case off = "Off"
    case subtle = "Subtle"
    case smooth = "Smooth"

    public var id: String { rawValue }

    public var defaultSmoothness: Double {
        switch self {
        case .off: return 0.0
        case .subtle: return 0.38
        case .smooth: return 0.72
        }
    }

    public var defaultTextureRetention: Double {
        switch self {
        case .off: return 1.0
        case .subtle: return 0.68
        case .smooth: return 0.42
        }
    }

    public var defaultRednessCorrection: Double {
        switch self {
        case .off: return 0.0
        case .subtle: return 0.25
        case .smooth: return 0.45
        }
    }
}

public enum DrawerKind: String, Identifiable, Sendable {
    case style
    case skin
    case pro

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .style: return "Styles 3"
        case .skin: return "Skin Smooth"
        case .pro: return "Pro Controls"
        }
    }
}

public struct StyleConfig: Codable, Equatable, Sendable {
    public var preset: StylePreset = .standard
    public var intensity: Double = 0.85   // 0...1
    public var tonePad: Double = 0.0      // -1...1 (darker/richer <-> brighter/airier)
    public var colorPad: Double = 0.0     // -1...1 (cooler/neutral <-> warmer/vivid)
    public var glow: Double = 0.0         // 0...1
    public var grain: Double = 0.0        // 0...1

    public init() {}

    public var hasActiveEffect: Bool {
        preset != .standard ||
        abs(tonePad) > 0.01 ||
        abs(colorPad) > 0.01 ||
        glow > 0.01 ||
        grain > 0.01
    }
}

public struct SkinConfig: Codable, Equatable, Sendable {
    public var mode: SkinEngineMode = .off
    public var gcamLevel: GCamRetouchLevel = .subtle
    public var smoothing: Double = 0.45           // 0...1
    public var textureRetention: Double = 0.62    // 0...1 (higher keeps pores!)
    public var sharpnessFactor: Double = 0.55     // Inspired by YUCIHighPassSkinSmoothing
    public var rednessCorrection: Double = 0.25   // 0...1
    public var warmth: Double = 0.0               // -1...1
    public var glow: Double = 0.12                // 0...1 (used by S3 Skin)

    public init() {}

    public var hasActiveEffect: Bool {
        switch mode {
        case .off:
            return false
        case .appleS3:
            return smoothing > 0.01 || rednessCorrection > 0.01 || abs(warmth) > 0.01 || glow > 0.01
        case .gcamRetouch:
            return gcamLevel != .off && (smoothing > 0.01 || rednessCorrection > 0.01 || abs(warmth) > 0.01)
        }
    }

    public mutating func applyGCamLevel(_ level: GCamRetouchLevel) {
        gcamLevel = level
        if level == .off {
            mode = .off
        } else {
            mode = .gcamRetouch
            smoothing = level.defaultSmoothness
            textureRetention = level.defaultTextureRetention
            rednessCorrection = level.defaultRednessCorrection
        }
    }
}

public struct RenderRecipe: Codable, Equatable, Sendable {
    public var dualExposureShadows: Double = 0.0     // -1...1 (GCam shadow slider)
    public var dualExposureHighlights: Double = 0.0  // -1...1 (GCam highlight slider)
    public var hdrPlusEnabled: Bool = false          // Multi-frame exposure bracket merge
    public var processZero: Bool = false             // Halide-style minimal processing
    public var lensCorrectionEnabled: Bool = true
    public var style: StyleConfig = StyleConfig()
    public var skin: SkinConfig = SkinConfig()

    public init() {}

    public var hasDualExposureEffect: Bool {
        abs(dualExposureShadows) > 0.01 || abs(dualExposureHighlights) > 0.01
    }

    public var hasLiveVisualEffect: Bool {
        hasDualExposureEffect || style.hasActiveEffect || skin.hasActiveEffect
    }
}

public struct PersistedSettings: Codable, Equatable, Sendable {
    public var aspectRatio: AspectRatioOption = .fourThree
    public var resolution: ResolutionOption = .mp24
    public var preferredFormat: CaptureFormat = .heif
    public var flashMode: FlashMode = .off
    public var livePhotoEnabled: Bool = false
    public var mirrorFrontCamera: Bool = true
    public var smartFramingEnabled: Bool = false
    public var s3AutoEnabled: Bool = true            // Enabled by default per user request!
    public var showGrid: Bool = false
    public var showDualExposureHUD: Bool = false
    public var showFocusPeaking: Bool = false
    public var saveToSystemPhotos: Bool = true
    public var hdrBracketCount: Int = 3              // 3 or 5 frames
    public var hdrSpreadEV: Double = 2.0
    public var recipe: RenderRecipe = RenderRecipe()

    public init() {}
}

@MainActor
public final class CameraSettingsStore: ObservableObject {
    @Published public var state: PersistedSettings {
        didSet { persist() }
    }

    private let defaultsKey = "com.mindgrind.ioscamera2.settings.v1"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(PersistedSettings.self, from: data) {
            self.state = decoded
        } else {
            self.state = PersistedSettings()
        }
    }

    public func resetAll() {
        state = PersistedSettings()
    }

    /// True whenever the viewfinder must switch from 0%-GPU native `AVCaptureVideoPreviewLayer`
    /// to the GPU Metal/Core Image preview pipeline.
    public var needsGPUViewfinder: Bool {
        state.recipe.hasLiveVisualEffect || state.showFocusPeaking
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: defaultsKey)
    }
}
