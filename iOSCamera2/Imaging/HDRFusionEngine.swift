import Foundation
import CoreImage
import Vision

/// GCam-inspired Dual Exposure (simultaneous Shadows + Highlights) and HDR+ bracket fusion.
public final class HDRFusionEngine: @unchecked Sendable {
    public init() {}

    /// Applies simultaneous colour-preserving Shadows (-1...1) and Highlights (-1...1) adjustment.
    /// Uses Metal `cam2GCamDualExposure` when available, with a clean Core Image fallback for CPU hosts.
    public func applyDualExposure(
        _ input: CIImage,
        shadows: Double,
        highlights: Double,
        renderer: MetalRenderer?
    ) -> CIImage {
        let s = CameraMath.clamp(shadows, min: -1.0, max: 1.0)
        let h = CameraMath.clamp(highlights, min: -1.0, max: 1.0)
        guard abs(s) > 0.01 || abs(h) > 0.01 else { return input }

        if let renderer,
           let gpuOut = renderer.applyDualExposureGPU(input, shadows: s, highlights: h) {
            return gpuOut
        }
        // Core Image fallback (CIHighlightShadowAdjust maps highlight 0..1 darkening, shadow -1..1 lift).
        guard let hs = CIFilter(name: "CIHighlightShadowAdjust") else { return input }
        hs.setValue(input, forKey: kCIInputImageKey)
        hs.setValue(CameraMath.clamp(1.0 + h * 0.65, min: 0.2, max: 1.0), forKey: "inputHighlightAmount")
        hs.setValue(s * 0.85, forKey: "inputShadowAmount")
        return hs.outputImage?.cropped(to: input.extent) ?? input
    }

    /// Aligns bracketed exposure frames against the anchor frame using Vision registration
    /// with `transform.inverted()` (fixing the inverted shake-doubling bug!).
    public func fuseBracket(
        _ frames: [CIImage],
        renderer: MetalRenderer
    ) -> CIImage? {
        guard let reference = frames.first else { return nil }
        if frames.count == 1 { return reference }
        let refCG = renderer.renderToCGImage(reference)
        var aligned: [CIImage] = [reference]
        for frame in frames.dropFirst() {
            if let refCG, let floatCG = renderer.renderToCGImage(frame) {
                let t = registrationTransform(reference: refCG, floating: floatCG)
                let shifted = frame.transformed(by: t).cropped(to: reference.extent)
                aligned.append(shifted)
            } else {
                aligned.append(frame.cropped(to: reference.extent))
            }
        }
        if let fused = renderer.mergeHDRFramesGPU(reference: reference, alignedFrames: aligned) {
            return fused
        }
        // Simple balanced average fallback if Metal default library isn't available
        var acc = reference
        for (i, frame) in aligned.dropFirst().enumerated() {
            let weight = 1.0 / Double(i + 2)
            acc = SkinSmoothingEngine.premultipliedMix(original: acc, processed: frame, amount: weight, extent: reference.extent)
        }
        return acc
    }

    /// Computes the transform mapping `floating` onto `reference`.
    /// `VNTranslationalImageRegistrationRequest(targetedCGImage: floating)` performed on `reference`
    /// returns the transform from `reference -> floating`, so we MUST invert it!
    public func registrationTransform(reference: CGImage, floating: CGImage) -> CGAffineTransform {
        let req = VNTranslationalImageRegistrationRequest(targetedCGImage: floating, options: [:])
        let handler = VNImageRequestHandler(cgImage: reference, options: [:])
        do {
            try handler.perform([req])
            guard let obs = req.results?.first as? VNImageTranslationAlignmentObservation else {
                return .identity
            }
            return obs.alignmentTransform.inverted()
        } catch {
            CamLogger.imaging.warning("HDR frame alignment failed: \(error.localizedDescription)")
            return .identity
        }
    }
}
