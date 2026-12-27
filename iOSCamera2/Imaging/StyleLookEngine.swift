import Foundation
import CoreImage

/// Minimal, S3-aligned Styles engine (Standard, Soft Skin, Glow, Film + Tone/Color pad + Grain).
/// Every blend uses valid premultiplied-alpha RGB+A scaling so brightness never blows out.
public final class StyleLookEngine: @unchecked Sendable {
    public init() {}

    public func apply(_ input: CIImage, style: StyleConfig, renderer: MetalRenderer? = nil) -> CIImage {
        guard style.hasActiveEffect else { return input }
        let extent = input.extent
        let intensity = CameraMath.clamp(style.intensity, min: 0.0, max: 1.0)
        var out = input

        switch style.preset {
        case .standard:
            break
        case .softSkin:
            out = applyColorControls(out, saturation: 0.96, contrast: 0.97, brightness: 0.018)
            out = applyTempTint(out, kelvin: 6820, tint: 4.0)
            out = SkinSmoothingEngine.applySoftGlow(out, intensity: 0.24 * intensity, extent: extent)
        case .glow:
            out = applyColorControls(out, saturation: 1.03, contrast: 0.99, brightness: 0.025)
            out = applyTempTint(out, kelvin: 6950, tint: 3.0)
            out = SkinSmoothingEngine.applySoftGlow(out, intensity: 0.55 * intensity, extent: extent)
        case .film:
            out = applyColorControls(out, saturation: 0.92, contrast: 1.09, brightness: 0.0)
            out = applyTempTint(out, kelvin: 6850, tint: 4.0)
            out = applyFade(out, amount: 0.11 * intensity, extent: extent)
        }

        // Tone / Color pad (mirrors native Styles 3 palette coordinates)
        if abs(style.tonePad) > 0.01 || abs(style.colorPad) > 0.01 {
            out = applyColorControls(
                out,
                saturation: 1.0 + style.colorPad * 0.22,
                contrast: 1.0 - style.tonePad * 0.14,
                brightness: style.tonePad * 0.09
            )
            if abs(style.colorPad) > 0.01 {
                out = applyTempTint(out, kelvin: 6500 + style.colorPad * 650, tint: style.colorPad * 4.0)
            }
        }

        if style.preset != .standard && intensity < 0.995 {
            out = SkinSmoothingEngine.premultipliedMix(original: input, processed: out, amount: intensity, extent: extent)
        }

        if style.glow > 0.01 {
            out = SkinSmoothingEngine.applySoftGlow(out, intensity: style.glow, extent: extent)
        }

        if style.grain > 0.01 {
            out = applyGrain(out, strength: style.grain, renderer: renderer, extent: extent)
        }
        return out.cropped(to: extent)
    }

    public func applyGrain(_ input: CIImage, strength: Double, renderer: MetalRenderer?, extent: CGRect) -> CIImage {
        let amt = CameraMath.clamp(strength, min: 0.0, max: 1.0)
        guard amt > 0.005 else { return input }
        if let renderer, let gpuGrain = renderer.applyFilmGrainGPU(input, strength: amt) {
            return gpuGrain
        }
        // Premultiplied-alpha-safe Core Image grain fallback
        guard let noise = CIFilter(name: "CIRandomGenerator")?.outputImage?.cropped(to: extent),
              let mono = CIFilter(name: "CIColorControls"),
              let soft = CIFilter(name: "CISoftLightBlendMode") else {
            return input
        }
        mono.setValue(noise, forKey: kCIInputImageKey)
        mono.setValue(0.0, forKey: kCIInputSaturationKey)
        mono.setValue(0.65, forKey: kCIInputContrastKey)
        guard let grayNoise = mono.outputImage?.cropped(to: extent) else { return input }
        soft.setValue(grayNoise, forKey: kCIInputImageKey)
        soft.setValue(input, forKey: kCIInputBackgroundImageKey)
        guard let grainy = soft.outputImage?.cropped(to: extent) else { return input }
        return SkinSmoothingEngine.premultipliedMix(original: input, processed: grainy, amount: amt * 0.42, extent: extent)
    }

    private func applyColorControls(_ image: CIImage, saturation: Double, contrast: Double, brightness: Double) -> CIImage {
        guard let cc = CIFilter(name: "CIColorControls") else { return image }
        cc.setValue(image, forKey: kCIInputImageKey)
        cc.setValue(saturation, forKey: kCIInputSaturationKey)
        cc.setValue(contrast, forKey: kCIInputContrastKey)
        cc.setValue(brightness, forKey: kCIInputBrightnessKey)
        return cc.outputImage?.cropped(to: image.extent) ?? image
    }

    private func applyTempTint(_ image: CIImage, kelvin: Double, tint: Double) -> CIImage {
        guard let wb = CIFilter(name: "CITemperatureAndTint") else { return image }
        wb.setValue(image, forKey: kCIInputImageKey)
        wb.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
        wb.setValue(CIVector(x: CGFloat(kelvin), y: CGFloat(tint)), forKey: "inputTargetNeutral")
        return wb.outputImage?.cropped(to: image.extent) ?? image
    }

    private func applyFade(_ image: CIImage, amount: Double, extent: CGRect) -> CIImage {
        guard let mat = CIFilter(name: "CIColorMatrix") else { return image }
        let lift = CGFloat(CameraMath.clamp(amount, min: 0.0, max: 0.4))
        let scale = 1.0 - lift * 0.55
        mat.setValue(image, forKey: kCIInputImageKey)
        mat.setValue(CIVector(x: scale, y: 0, z: 0, w: 0), forKey: "inputRVector")
        mat.setValue(CIVector(x: 0, y: scale, z: 0, w: 0), forKey: "inputGVector")
        mat.setValue(CIVector(x: 0, y: 0, z: scale, w: 0), forKey: "inputBVector")
        mat.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
        mat.setValue(CIVector(x: lift * 0.42, y: lift * 0.42, z: lift * 0.42, w: 0), forKey: "inputBiasVector")
        return mat.outputImage?.cropped(to: extent) ?? image
    }
}
