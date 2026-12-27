import Foundation
import CoreGraphics
import CoreImage

public enum PreviewFitMode: Equatable, Sendable {
    case fit
    case fill
}

public enum CameraMath {
    public static func clamp<T: Comparable>(_ value: T, min minValue: T, max maxValue: T) -> T {
        Swift.max(minValue, Swift.min(maxValue, value))
    }

    public static func lerp(_ a: Double, _ b: Double, t: Double) -> Double {
        a + (b - a) * t
    }

    /// Smooth YCbCr skin-tone probability in [0, 1] used to protect hair, eyes, lips, and background.
    public static func skinToneProbability(r: Double, g: Double, b: Double) -> Double {
        let rr = clamp(r, min: 0.0, max: 1.0) * 255.0
        let gg = clamp(g, min: 0.0, max: 1.0) * 255.0
        let bb = clamp(b, min: 0.0, max: 1.0) * 255.0
        let y  =  0.299 * rr + 0.587 * gg + 0.114 * bb
        let cb = 128.0 - 0.168736 * rr - 0.331264 * gg + 0.5 * bb
        let cr = 128.0 + 0.5 * rr - 0.418688 * gg - 0.081312 * bb
        let cbW = smoothstep(70.0, 86.0, cb) * (1.0 - smoothstep(122.0, 138.0, cb))
        let crW = smoothstep(127.0, 139.0, cr) * (1.0 - smoothstep(170.0, 186.0, cr))
        let lumW = smoothstep(22.0, 55.0, y)
        return clamp(cbW * crW * lumW, min: 0.0, max: 1.0)
    }

    public static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = clamp((x - edge0) / Swift.max(edge1 - edge0, 1e-6), min: 0.0, max: 1.0)
        return t * t * (3.0 - 2.0 * t)
    }

    /// Centered crop rectangle inside `size` matching `aspectRatio` (width / height).
    public static func aspectCropRect(for size: CGSize, aspectRatio: Double) -> CGRect {
        guard size.width > 0, size.height > 0, aspectRatio > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        let current = Double(size.width / size.height)
        if abs(current - aspectRatio) < 0.005 {
            return CGRect(origin: .zero, size: size)
        }
        if current > aspectRatio {
            let newW = CGFloat(Double(size.height) * aspectRatio)
            return CGRect(x: (size.width - newW) * 0.5, y: 0, width: newW, height: size.height)
        } else {
            let newH = CGFloat(Double(size.width) / aspectRatio)
            return CGRect(x: 0, y: (size.height - newH) * 0.5, width: size.width, height: newH)
        }
    }

    /// Crops a CIImage cleanly to the oriented target aspect ratio and translates its origin to (0, 0).
    public static func cropToAspectRatio(_ image: CIImage, option: AspectRatioOption) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return image }
        let ratio = option.orientedRatio(matching: extent.size)
        let localCrop = aspectCropRect(for: extent.size, aspectRatio: ratio)
        let worldCrop = localCrop.offsetBy(dx: extent.minX, dy: extent.minY).integral
        guard abs(worldCrop.width - extent.width) > 2 || abs(worldCrop.height - extent.height) > 2 else {
            return image
        }
        let cropped = image.cropped(to: worldCrop)
        return cropped.transformed(by: CGAffineTransform(translationX: -cropped.extent.minX, y: -cropped.extent.minY))
    }

    /// Display rect of an image inside a container using aspect-fit or aspect-fill.
    public static func imageDisplayRect(
        imageSize: CGSize,
        containerSize: CGSize,
        fitMode: PreviewFitMode
    ) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return CGRect(origin: .zero, size: containerSize)
        }
        let scaleX = containerSize.width / imageSize.width
        let scaleY = containerSize.height / imageSize.height
        let scale = (fitMode == .fit) ? Swift.min(scaleX, scaleY) : Swift.max(scaleX, scaleY)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: (containerSize.width - w) * 0.5,
            y: (containerSize.height - h) * 0.5,
            width: w,
            height: h
        )
    }

    /// Maps a tap point in SwiftUI view coordinates to a normalized [0, 1] image point.
    public static func normalizedImagePoint(
        fromViewTap tap: CGPoint,
        imageSize: CGSize,
        cropOption: AspectRatioOption?,
        containerSize: CGSize,
        fitMode: PreviewFitMode
    ) -> CGPoint? {
        let effectiveSize: CGSize
        if let cropOption, imageSize.width > 0, imageSize.height > 0 {
            effectiveSize = aspectCropRect(for: imageSize, aspectRatio: cropOption.orientedRatio(matching: imageSize)).size
        } else {
            effectiveSize = imageSize
        }
        let disp = imageDisplayRect(imageSize: effectiveSize, containerSize: containerSize, fitMode: fitMode)
        guard disp.width > 0, disp.height > 0 else { return nil }
        let nx = (tap.x - disp.minX) / disp.width
        let ny = (tap.y - disp.minY) / disp.height
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        return CGPoint(x: nx, y: ny)
    }

    /// Inverse mapping from normalized [0, 1] image point back to SwiftUI view coordinates.
    public static func viewPoint(
        fromNormalizedImagePoint norm: CGPoint,
        imageSize: CGSize,
        cropOption: AspectRatioOption?,
        containerSize: CGSize,
        fitMode: PreviewFitMode
    ) -> CGPoint {
        let effectiveSize: CGSize
        if let cropOption, imageSize.width > 0, imageSize.height > 0 {
            effectiveSize = aspectCropRect(for: imageSize, aspectRatio: cropOption.orientedRatio(matching: imageSize)).size
        } else {
            effectiveSize = imageSize
        }
        let disp = imageDisplayRect(imageSize: effectiveSize, containerSize: containerSize, fitMode: fitMode)
        return CGPoint(
            x: disp.minX + norm.x * disp.width,
            y: disp.minY + norm.y * disp.height
        )
    }

    /// Converts upright normalized view point [0, 1] to AVFoundation sensor point-of-interest coordinates.
    public static func devicePointForViewPoint(
        _ point: CGPoint,
        rotationAngle: CGFloat,
        isMirrored: Bool
    ) -> CGPoint {
        var x = clamp(Double(point.x), min: 0.0, max: 1.0)
        let y = clamp(Double(point.y), min: 0.0, max: 1.0)
        if isMirrored { x = 1.0 - x }
        let snapped = (Int((rotationAngle / 90.0).rounded()) * 90 % 360 + 360) % 360
        switch snapped {
        case 90:
            return CGPoint(x: y, y: 1.0 - x)
        case 180:
            return CGPoint(x: 1.0 - x, y: 1.0 - y)
        case 270:
            return CGPoint(x: 1.0 - y, y: x)
        default:
            return CGPoint(x: x, y: y)
        }
    }

    /// Balanced EV offsets for GCam-style HDR+ bracket capture (always includes 0 EV anchor frame).
    public static func bracketEVOffsets(count: Int, spreadEV: Double) -> [Float] {
        let n = Swift.max(1, Swift.min(count, 5))
        if n == 1 { return [0] }
        let half = Swift.max(0.5, Swift.min(spreadEV, 3.0))
        if n == 3 {
            return [Float(-half), 0.0, Float(half * 0.65)]
        }
        if n == 5 {
            return [Float(-half), Float(-half * 0.5), 0.0, Float(half * 0.4), Float(half * 0.8)]
        }
        return (0..<n).map { i in
            let t = Double(i) / Double(n - 1)
            return Float(lerp(-half, half * 0.65, t: t))
        }
    }

    /// Trims bracket offsets symmetrically around 0 EV when hardware `maxBracketedCapturePhotoCount` is smaller.
    public static func trimBracketOffsets(_ offsets: [Float], maxCount: Int) -> [Float] {
        guard offsets.count > maxCount, maxCount > 0 else { return offsets }
        return Array(offsets.sorted { abs($0) < abs($1) }.prefix(maxCount)).sorted()
    }

    /// GCam-style front-camera zoom presets dynamically clamped to real device zoom bounds.
    /// Returns e.g. [0.7, 1.0, 1.4] when wide enough, or [1.0, 1.4] when minZoom == 1.0.
    public static func frontZoomPresets(minZoom: CGFloat, maxZoom: CGFloat) -> [CGFloat] {
        var presets: [CGFloat] = []
        if minZoom <= 0.78 {
            presets.append(clamp(0.7, min: minZoom, max: maxZoom))
        }
        presets.append(clamp(1.0, min: minZoom, max: maxZoom))
        if maxZoom >= 1.38 {
            presets.append(clamp(1.4, min: minZoom, max: maxZoom))
        }
        var unique: [CGFloat] = []
        for p in presets {
            if !unique.contains(where: { abs($0 - p) < 0.05 }) {
                unique.append(p)
            }
        }
        return unique
    }

    public static func formatZoomLabel(_ factor: CGFloat) -> String {
        let rounded = (factor * 10).rounded() / 10
        if abs(rounded - rounded.rounded()) < 0.01 {
            return String(format: "%.0f×", rounded)
        }
        return String(format: "%.1f×", rounded)
    }

    public static func formatShutter(_ seconds: Double) -> String {
        guard seconds > 0 else { return "—" }
        if seconds >= 0.8 {
            return String(format: "%.1fs", seconds)
        }
        return String(format: "1/%d", Swift.max(1, Int((1.0 / seconds).rounded())))
    }
}
