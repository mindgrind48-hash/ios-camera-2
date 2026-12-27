import Foundation
import Vision
import CoreImage
import CoreGraphics

public struct DetectedSkinRegions: Sendable {
    public let imageSize: CGSize
    public let faceBounds: [CGRect]
    public let protectedPolygons: [[CGPoint]]
    public let skinMask: CIImage?
    public let personMask: CIImage?
}

/// On-device Vision face landmark + person segmentation skin mask engine.
/// Protects eyes, eyebrows, eyelashes, lips, inner mouth, and pupils from smoothing.
public final class SkinMaskEngine: @unchecked Sendable {
    private static let fallbackContext = CIContext(options: [.cacheIntermediates: false])

    public init() {}

    public func buildSkinRegions(
        for cgImage: CGImage,
        semanticSkinMatte: CIImage? = nil,
        includePersonSegmentation: Bool = false,
        renderer: MetalRenderer? = nil
    ) -> DetectedSkinRegions {
        let size = CGSize(width: cgImage.width, height: cgImage.height)
        var faceRects: [CGRect] = []
        var protected: [[CGPoint]] = []
        var faceOvals: [[CGPoint]] = []

        let landmarkReq = VNDetectFaceLandmarksRequest()
        var requests: [VNRequest] = [landmarkReq]
        var personReq: VNGeneratePersonSegmentationRequest?
        if includePersonSegmentation {
            let req = VNGeneratePersonSegmentationRequest()
            req.qualityLevel = .balanced
            req.outputPixelFormat = kCVPixelFormatType_OneComponent8
            personReq = req
            requests.append(req)
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform(requests)
        } catch {
            CamLogger.vision.warning("Vision landmark detection skipped: \(error.localizedDescription)")
        }

        if let faces = landmarkReq.results {
            for face in faces {
                let bb = face.boundingBox
                let rect = CGRect(
                    x: bb.origin.x * size.width,
                    y: bb.origin.y * size.height,
                    width: bb.size.width * size.width,
                    height: bb.size.height * size.height
                )
                faceRects.append(rect)

                guard let lm = face.landmarks else {
                    faceOvals.append(Self.ellipsePoints(in: rect, insetX: 0.08, insetY: 0.05))
                    continue
                }

                if let contour = lm.faceContour {
                    var pts = Self.convertNormalized(contour.normalizedPoints, in: rect)
                    if let first = pts.first, let last = pts.last {
                        let foreheadY = min(size.height, max(first.y, last.y) + rect.height * 0.24)
                        pts.append(CGPoint(x: rect.midX, y: foreheadY))
                    }
                    faceOvals.append(pts)
                } else {
                    faceOvals.append(Self.ellipsePoints(in: rect, insetX: 0.08, insetY: 0.05))
                }

                let excluded: [VNFaceLandmarkRegion2D?] = [
                    lm.leftEye, lm.rightEye,
                    lm.leftEyebrow, lm.rightEyebrow,
                    lm.outerLips, lm.innerLips,
                    lm.leftPupil, lm.rightPupil
                ]
                for region in excluded {
                    if let region {
                        protected.append(Self.convertNormalized(region.normalizedPoints, in: rect))
                    }
                }
            }
        }

        var personMask: CIImage?
        if let personReq, let obs = personReq.results?.first {
            let pMask = CIImage(cvPixelBuffer: obs.pixelBuffer)
            let sx = size.width / max(pMask.extent.width, 1)
            let sy = size.height / max(pMask.extent.height, 1)
            personMask = pMask.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }

        let baseMask: CIImage?
        if let matte = semanticSkinMatte {
            let sx = size.width / max(matte.extent.width, 1)
            let sy = size.height / max(matte.extent.height, 1)
            let scaled = matte
                .transformed(by: CGAffineTransform(translationX: -matte.extent.minX, y: -matte.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            baseMask = subtractProtectedPolygons(from: scaled, protected: protected, size: size)
        } else if !faceOvals.isEmpty {
            baseMask = renderFaceMask(includeOvals: faceOvals, excludePolygons: protected, size: size)
        } else if let renderer {
            baseMask = Self.buildChromaSkinProbabilityMask(from: CIImage(cgImage: cgImage), renderer: renderer)
        } else {
            baseMask = nil
        }

        return DetectedSkinRegions(
            imageSize: size,
            faceBounds: faceRects,
            protectedPolygons: protected,
            skinMask: baseMask,
            personMask: personMask
        )
    }

    public static func buildChromaSkinProbabilityMask(from input: CIImage, renderer: MetalRenderer? = nil) -> CIImage? {
        let bounds = input.extent.integral
        let w = Int(bounds.width)
        let h = Int(bounds.height)
        guard w > 0, h > 0 else { return nil }

        let bytes: [UInt8]
        if let renderer, let rendered = renderer.renderToRGBA8(input, extent: bounds) {
            bytes = rendered.bytes
        } else {
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            buf.withUnsafeMutableBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                fallbackContext.render(input, toBitmap: base, rowBytes: w * 4, bounds: bounds, format: .RGBA8, colorSpace: cs)
            }
            bytes = buf
        }

        var mask = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let off = i * 4
            let p = CameraMath.skinToneProbability(
                r: Double(bytes[off]) / 255.0,
                g: Double(bytes[off + 1]) / 255.0,
                b: Double(bytes[off + 2]) / 255.0
            )
            mask[i] = UInt8(CameraMath.clamp((p * 255.0).rounded(), min: 0, max: 255))
        }
        guard let provider = CGDataProvider(data: Data(mask) as CFData),
              let cgMask = CGImage(
                  width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else {
            return nil
        }
        return CIImage(cgImage: cgMask).transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
    }

    public func renderFaceMask(includeOvals: [[CGPoint]], excludePolygons: [[CGPoint]], size: CGSize) -> CIImage? {
        let w = max(1, Int(size.width))
        let h = max(1, Int(size.height))
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }

        ctx.setFillColor(gray: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        ctx.setFillColor(gray: 1.0, alpha: 1.0)
        for poly in includeOvals where poly.count >= 3 {
            ctx.beginPath()
            ctx.move(to: poly[0])
            for pt in poly.dropFirst() { ctx.addLine(to: pt) }
            ctx.closePath()
            ctx.fillPath()
        }

        ctx.setFillColor(gray: 0.0, alpha: 1.0)
        ctx.setStrokeColor(gray: 0.0, alpha: 1.0)
        ctx.setLineWidth(max(4.0, CGFloat(min(w, h)) * 0.012))
        ctx.setLineJoin(.round)
        for poly in excludePolygons where poly.count >= 3 {
            ctx.beginPath()
            ctx.move(to: poly[0])
            for pt in poly.dropFirst() { ctx.addLine(to: pt) }
            ctx.closePath()
            ctx.drawPath(using: .fillStroke)
        }

        guard let cg = ctx.makeImage() else { return nil }
        let maskCI = CIImage(cgImage: cg)
        let blurRadius = max(2.0, min(14.0, Double(min(w, h)) * 0.008))
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(maskCI.clampedToExtent(), forKey: kCIInputImageKey)
            blur.setValue(blurRadius, forKey: kCIInputRadiusKey)
            return blur.outputImage?.cropped(to: CGRect(origin: .zero, size: size)) ?? maskCI
        }
        return maskCI
    }

    private func subtractProtectedPolygons(from base: CIImage, protected: [[CGPoint]], size: CGSize) -> CIImage {
        guard !protected.isEmpty,
              let punch = renderFaceMask(includeOvals: [[
                  CGPoint(x: 0, y: 0),
                  CGPoint(x: size.width, y: 0),
                  CGPoint(x: size.width, y: size.height),
                  CGPoint(x: 0, y: size.height)
              ]], excludePolygons: protected, size: size),
              let mult = CIFilter(name: "CIMultiplyCompositing") else {
            return base
        }
        mult.setValue(punch, forKey: kCIInputImageKey)
        mult.setValue(base, forKey: kCIInputBackgroundImageKey)
        return mult.outputImage?.cropped(to: CGRect(origin: .zero, size: size)) ?? base
    }

    private static func convertNormalized(_ pts: [CGPoint], in rect: CGRect) -> [CGPoint] {
        pts.map { CGPoint(x: rect.origin.x + $0.x * rect.size.width, y: rect.origin.y + $0.y * rect.size.height) }
    }

    private static func ellipsePoints(in rect: CGRect, insetX: CGFloat, insetY: CGFloat) -> [CGPoint] {
        let rx = rect.width * (0.5 - insetX)
        let ry = rect.height * (0.5 - insetY)
        return (0..<24).map { i in
            let a = Double(i) / 24.0 * 2.0 * .pi
            return CGPoint(x: rect.midX + rx * CGFloat(cos(a)), y: rect.midY + ry * CGFloat(sin(a)))
        }
    }
}
