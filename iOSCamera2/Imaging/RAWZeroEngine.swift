import Foundation
import CoreImage
import ImageIO

public struct RAWMetadataSummary: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let isDNG: Bool
    public let iso: Double?
    public let shutterSeconds: Double?
    public let fNumber: Double?
    public let focalLengthMM: Double?
    public let cameraModel: String?
    public let make: String?
}

/// Halide "Process Zero"-inspired Bayer RAW DNG developer.
/// Strips Apple's default Smart HDR boost, luminance denoise, contrast crunch, and sharpening.
public final class RAWZeroEngine: @unchecked Sendable {
    public init() {}

    public func developZeroProcess(data: Data, lensCorrection: Bool = true, exposureEV: Double = 0.0) -> CIImage? {
        guard let filter = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else {
            CamLogger.imaging.warning("CIRAWFilter failed to decode RAW payload (\(data.count) bytes).")
            return nil
        }
        filter.exposure = Float(CameraMath.clamp(exposureEV, min: -4.0, max: 4.0))
        filter.boostAmount = 0.08                // Flat filmic highlight latitude (no synthetic HDR crunch)
        filter.boostShadowAmount = 0.0           // Preserve genuine shadow roll-off
        filter.luminanceNoiseReductionAmount = 0.0
        filter.colorNoiseReductionAmount = 0.08  // Tiny chroma cleanup only to avoid harsh magenta speckles
        filter.sharpnessAmount = 0.0             // Zero artificial edge halos
        filter.contrastAmount = -0.05
        filter.detailAmount = 0.0
        filter.isLensCorrectionEnabled = lensCorrection
        filter.isDraftModeEnabled = false
        return filter.outputImage
    }

    public static func inspectMetadata(data: Data) -> RAWMetadataSummary? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            return nil
        }
        let w = (props[kCGImagePropertyPixelWidth as String] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight as String] as? Int) ?? 0
        let uti = CGImageSourceGetType(source) as String? ?? ""
        let isDNG = uti.lowercased().contains("raw") || uti.lowercased().contains("dng") || props[kCGImagePropertyDNGDictionary as String] != nil
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let isoArr = exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [Double]
        return RAWMetadataSummary(
            width: w,
            height: h,
            isDNG: isDNG,
            iso: isoArr?.first,
            shutterSeconds: exif?[kCGImagePropertyExifExposureTime as String] as? Double,
            fNumber: exif?[kCGImagePropertyExifFNumber as String] as? Double,
            focalLengthMM: (exif?[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Double)
                ?? (exif?[kCGImagePropertyExifFocalLength as String] as? Double),
            cameraModel: tiff?[kCGImagePropertyTIFFModel as String] as? String,
            make: tiff?[kCGImagePropertyTIFFMake as String] as? String
        )
    }
}
