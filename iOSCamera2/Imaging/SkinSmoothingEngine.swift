import Foundation
import CoreImage

/// Dual-engine natural skin smoothing:
/// - **Apple S3 mode:** Pore-preserving high-pass frequency separation (inspired by MIT
///   `SkinSmoothingFilter` & `YUCIHighPassSkinSmoothing`) with premultiplied-alpha RGB+A scaling,
///   gentle highlight glow, and crisp landmark masking.
/// - **GCam Retouch mode (Off / Subtle / Smooth):** Edge-preserving Metal bilateral smoothing
///   plus micro-texture sharpening (`amount * sharpnessFactor`) and redness evening.
public final class SkinSmoothingEngine: @unchecked Sendable {
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public init() {}

    public func apply(
        _ input: CIImage,
        config: SkinConfig,
        skinMask: CIImage?,
        renderer: MetalRenderer? = nil,
        isLivePreview: Bool = false
    ) -> CIImage {
        guard config.hasActiveEffect else { return input }
        let extent = input.extent

        // During live preview never perform synchronous CPU pixel scans while Vision refreshes asynchronously.
        let mask: CIImage
        if let provided = skinMask {
            mask = provided.cropped(to: extent)
        } else if isLivePreview {
            return input
        } else {
            guard let chromaMask = SkinMaskEngine.buildChromaSkinProbabilityMask(from: input, renderer: renderer) else {
                return input
            }
            mask = chromaMask.cropped(to: extent)
        }

        switch config.mode {
        case .off:
            return input

        case .gcamRetouch:
            let smoothAmt = CameraMath.clamp(config.smoothing, min: 0.0, max: 1.0)
            if let renderer,
               let gpuOut = renderer.applyBilateralSkinSmoothGPU(
                   input,
                   mask: mask,
                   smoothStrength: smoothAmt,
                   textureRetention: config.textureRetention,
                   rednessCorrection: config.rednessCorrection,
                   warmth: config.warmth
               ) {
                // Restore micro-contrast on brows/lashes/pores scaled by amount * sharpnessFactor (YUCIHighPassSkinSmoothing rule).
                return applyDetailSharpen(gpuOut, extent: extent, amount: smoothAmt, factor: config.sharpnessFactor * 0.55)
            }
            // Safe Core Image fallback when Metal default library is unavailable (e.g., CPU test host).
            var treated = frequencySeparationSmooth(
                input,
                extent: extent,
                smoothAmount: smoothAmt,
                textureRetention: config.textureRetention,
                sharpnessFactor: config.sharpnessFactor
            )
            if config.rednessCorrection > 0.005 {
                treated = applyRednessCorrection(treated, amount: config.rednessCorrection)
            }
            return blendWithMask(treated: treated, original: input, mask: mask, extent: extent)

        case .appleS3:
            let smoothAmt = CameraMath.clamp(config.smoothing, min: 0.0, max: 1.0)
            var treated = frequencySeparationSmooth(
                input,
                extent: extent,
                smoothAmount: smoothAmt,
                textureRetention: config.textureRetention,
                sharpnessFactor: config.sharpnessFactor
            )
            if config.rednessCorrection > 0.005 {
                treated = applyRednessCorrection(treated, amount: config.rednessCorrection * 0.85)
            }
            if abs(config.warmth) > 0.005, let wb = CIFilter(name: "CITemperatureAndTint") {
                wb.setValue(treated, forKey: kCIInputImageKey)
                wb.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
                wb.setValue(CIVector(x: CGFloat(6500.0 + config.warmth * 750.0), y: 2.0), forKey: "inputTargetNeutral")
                if let out = wb.outputImage { treated = out.cropped(to: extent) }
            }
            if config.glow > 0.005 {
                treated = Self.applySoftGlow(treated, intensity: config.glow * 0.45, extent: extent)
            }
            return blendWithMask(treated: treated, original: input, mask: mask, extent: extent)
        }
    }

    /// Frequency separation using valid premultiplied-alpha compositing (scales R, G, B, and A equally!).
    public func frequencySeparationSmooth(
        _ input: CIImage,
        extent: CGRect,
        smoothAmount: Double,
        textureRetention: Double,
        sharpnessFactor: Double
    ) -> CIImage {
        guard smoothAmount > 0.005 else { return input }
        let radius = max(1.6, min(14.0, Double(min(extent.width, extent.height)) * (0.007 + smoothAmount * 0.015)))
        guard let blur = CIFilter(name: "CIGaussianBlur") else { return input }
        blur.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        blur.setValue(radius, forKey: kCIInputRadiusKey)
        guard let lowFreq = blur.outputImage?.cropped(to: extent) else { return input }

        let keepHigh = CameraMath.clamp(textureRetention, min: 0.0, max: 0.95)
        let mixFactor = CameraMath.clamp(smoothAmount * (1.0 - keepHigh * 0.65), min: 0.0, max: 0.86)
        let blended = Self.premultipliedMix(original: input, processed: lowFreq, amount: mixFactor, extent: extent)
        return applyDetailSharpen(blended, extent: extent, amount: smoothAmount, factor: sharpnessFactor)
    }

    /// Safe premultiplied-alpha linear interpolation: `processed * t + original * (1 - t)`.
    /// Scales R, G, B, AND A identically so brightness can never blow out to 2×!
    public static func premultipliedMix(original: CIImage, processed: CIImage, amount: Double, extent: CGRect) -> CIImage {
        let t = CameraMath.clamp(amount, min: 0.0, max: 1.0)
        if t <= 0.001 { return original.cropped(to: extent) }
        if t >= 0.999 { return processed.cropped(to: extent) }
        let w = CGFloat(t)
        guard let mat = CIFilter(name: "CIColorMatrix"),
              let comp = CIFilter(name: "CISourceOverCompositing") else {
            return original.cropped(to: extent)
        }
        mat.setValue(processed.cropped(to: extent), forKey: kCIInputImageKey)
        mat.setValue(CIVector(x: w, y: 0, z: 0, w: 0), forKey: "inputRVector")
        mat.setValue(CIVector(x: 0, y: w, z: 0, w: 0), forKey: "inputGVector")
        mat.setValue(CIVector(x: 0, y: 0, z: w, w: 0), forKey: "inputBVector")
        mat.setValue(CIVector(x: 0, y: 0, z: 0, w: w), forKey: "inputAVector")
        guard let weighted = mat.outputImage else { return original.cropped(to: extent) }
        comp.setValue(weighted, forKey: kCIInputImageKey)
        comp.setValue(original.cropped(to: extent), forKey: kCIInputBackgroundImageKey)
        return comp.outputImage?.cropped(to: extent) ?? original.cropped(to: extent)
    }

    public static func applySoftGlow(_ input: CIImage, intensity: Double, extent: CGRect) -> CIImage {
        let amt = CameraMath.clamp(intensity, min: 0.0, max: 1.0)
        guard amt > 0.005,
              let bloom = CIFilter(name: "CIBloom") else { return input }
        bloom.setValue(input.clampedToExtent(), forKey: kCIInputImageKey)
        bloom.setValue(max(4.0, min(28.0, Double(min(extent.width, extent.height)) * 0.02)), forKey: kCIInputRadiusKey)
        bloom.setValue(amt * 0.65, forKey: kCIInputIntensityKey)
        guard let out = bloom.outputImage?.cropped(to: extent) else { return input }
        return premultipliedMix(original: input, processed: out, amount: amt * 0.55, extent: extent)
    }

    private func applyDetailSharpen(_ image: CIImage, extent: CGRect, amount: Double, factor: Double) -> CIImage {
        let sharpness = CameraMath.clamp(amount * factor * 0.42, min: 0.0, max: 0.45)
        guard sharpness > 0.01, let sharp = CIFilter(name: "CISharpenLuminance") else { return image }
        sharp.setValue(image, forKey: kCIInputImageKey)
        sharp.setValue(sharpness, forKey: kCIInputSharpnessKey)
        sharp.setValue(0.65, forKey: "inputRadius")
        return sharp.outputImage?.cropped(to: extent) ?? image
    }

    private func blendWithMask(treated: CIImage, original: CIImage, mask: CIImage, extent: CGRect) -> CIImage {
        guard let blend = CIFilter(name: "CIBlendWithMask") else { return original }
        blend.setValue(treated.cropped(to: extent), forKey: kCIInputImageKey)
        blend.setValue(original.cropped(to: extent), forKey: kCIInputBackgroundImageKey)
        blend.setValue(mask.cropped(to: extent), forKey: kCIInputMaskImageKey)
        return blend.outputImage?.cropped(to: extent) ?? original
    }

    private func applyRednessCorrection(_ input: CIImage, amount: Double) -> CIImage {
        let dim = 17
        var floats = [Float](repeating: 0, count: dim * dim * dim * 4)
        let amt = CameraMath.clamp(amount, min: 0.0, max: 1.0)
        let maxIdx = Float(dim - 1)
        var i = 0
        for bi in 0..<dim {
            let b = Double(Float(bi) / maxIdx)
            for gi in 0..<dim {
                let g = Double(Float(gi) / maxIdx)
                for ri in 0..<dim {
                    let r = Double(Float(ri) / maxIdx)
                    let w = CameraMath.skinToneProbability(r: r, g: g, b: b)
                    let excessRed = max(0.0, r - max(g, b) * 1.15)
                    floats[i]     = Float(CameraMath.clamp(r - excessRed * amt * w * 0.56, min: 0.0, max: 1.0))
                    floats[i + 1] = Float(CameraMath.clamp(g + excessRed * amt * w * 0.14, min: 0.0, max: 1.0))
                    floats[i + 2] = Float(CameraMath.clamp(b, min: 0.0, max: 1.0))
                    floats[i + 3] = 1.0
                    i += 4
                }
            }
        }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let cube = CIFilter(name: "CIColorCubeWithColorSpace") else { return input }
        cube.setValue(input, forKey: kCIInputImageKey)
        cube.setValue(dim, forKey: "inputCubeDimension")
        cube.setValue(data, forKey: "inputCubeData")
        cube.setValue(srgb, forKey: "inputColorSpace")
        return cube.outputImage?.cropped(to: input.extent) ?? input
    }
}
