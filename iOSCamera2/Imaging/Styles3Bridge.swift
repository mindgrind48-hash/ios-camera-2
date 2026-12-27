import Foundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

public enum Styles3Eligibility: String, Sendable {
    case canPort = "Can Unlock Styles 3"
    case canAddTexture = "Can Add Texture & Grain"
    case alreadyHasStyles3 = "Already Has Styles 3"
    case unsupported = "Needs HEIC Conversion"
}

public struct Styles3BridgeResult: Sendable {
    public let data: Data
    public let modeLabel: String
    public let textureSummary: String
    public let estimatedPeople: Bool
    public let warnings: [String]
}

/// Bridge to `Vendor/StylePortCore` (nathanatgit/Shalielie v0.7.5, MITNC-1.0).
/// Packages HEIC captures with ISO-BMFF `texture_styles` + 12 semantic mattes + per-face
/// Soft Skin data so iOS 27 Apple Photos exposes editable Styles 3, Soft Skin, Glow, Film, and Grain.
public final class Styles3Bridge: @unchecked Sendable {
    private let porter = StylePorter()

    public init() {}

    public func eligibility(of data: Data, allowSDR: Bool = true) -> Styles3Eligibility {
        switch StylePorter.eligibility(of: data, allowSDR: allowSDR) {
        case .port: return .canPort
        case .addTexture: return .canAddTexture
        case .alreadyStyled: return .alreadyHasStyles3
        case .unsupported: return .unsupported
        }
    }

    /// Patches an existing HEIC photo directly (preserving original pixels, depth, and native mattes).
    /// Always runs `detectPeople: true` so Soft Skin works even when zoomed or shot outside Portrait mode.
    public func unlockStyles3(
        heicData: Data,
        analyzePhoto: Bool = true,
        detectPeople: Bool = true,
        allowSDR: Bool = true
    ) throws -> Styles3BridgeResult {
        if eligibility(of: heicData, allowSDR: allowSDR) == .alreadyHasStyles3 {
            return Styles3BridgeResult(
                data: heicData,
                modeLabel: "already-styled",
                textureSummary: "Native Styles 3 and Texture/Grain already present",
                estimatedPeople: false,
                warnings: []
            )
        }
        let options = StylePortOptions(
            analyzePhoto: analyzePhoto,
            texture: true,
            livePhoto: false,
            sdr: allowSDR,
            converted: false,
            detectPeople: detectPeople
        )
        let result = try porter.patch(heicData, options: options)
        return Styles3BridgeResult(
            data: result.data,
            modeLabel: result.report.mode.rawValue,
            textureSummary: result.report.texture,
            estimatedPeople: result.report.estimatedPeople,
            warnings: result.report.warnings
        )
    }

    /// Encodes an already-oriented `CIImage` into HEIC with embedded thumbnail and patches it via
    /// `StylePorter` (`converted: true`). Resets BOTH top-level and TIFF orientation tags to `1`
    /// so portrait photos never rotate 90° sideways in Photos!
    public func unlockStyles3FromImage(
        _ image: CIImage,
        renderer: MetalRenderer,
        metadata: [String: Any] = [:],
        detectPeople: Bool = true
    ) throws -> Styles3BridgeResult {
        guard let cg = renderer.renderToCGImage(image) else {
            throw CaptureError.encodingFailed
        }
        let heicData = try Self.encodeHEICWithThumbnail(cgImage: cg, metadata: metadata)
        let options = StylePortOptions(
            analyzePhoto: true,
            texture: true,
            livePhoto: false,
            sdr: true,
            converted: true,
            detectPeople: detectPeople
        )
        let result = try porter.patch(heicData, options: options)
        return Styles3BridgeResult(
            data: result.data,
            modeLabel: result.report.mode.rawValue,
            textureSummary: result.report.texture,
            estimatedPeople: result.report.estimatedPeople,
            warnings: result.report.warnings
        )
    }

    public static func encodeHEICWithThumbnail(cgImage: CGImage, metadata: [String: Any]) throws -> Data {
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.heic.identifier as CFString, 1, nil) else {
            throw CaptureError.encodingFailed
        }
        var props = normalizedOrientationMetadata(metadata)
        props[kCGImageDestinationLossyCompressionQuality as String] = 0.94
        props[kCGImageDestinationEmbedThumbnail as String] = true
        props[kCGImageDestinationOptimizeColorForSharing as String] = true
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw CaptureError.encodingFailed
        }
        return mutable as Data
    }

    /// Normalizes BOTH top-level EXIF orientation and nested TIFF Orientation to `1` (upright).
    public static func normalizedOrientationMetadata(_ metadata: [String: Any]) -> [String: Any] {
        var props = metadata
        props[kCGImagePropertyOrientation as String] = 1
        var tiff = (props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        props[kCGImagePropertyTIFFDictionary as String] = tiff
        return props
    }
}
