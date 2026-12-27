import Foundation
import CoreImage

/// Unified non-destructive processing pipeline.
/// Order: GCam Dual Exposure -> Style Look & Tone/Color Pad -> Skin Smoothing (S3 or GCam) -> Grain -> Aspect Crop.
/// Zero fake software portrait blur anywhere in this pipeline.
public final class ImagePipeline: @unchecked Sendable {
    public let hdrEngine = HDRFusionEngine()
    public let styleEngine = StyleLookEngine()
    public let skinEngine = SkinSmoothingEngine()

    public init() {}

    public func process(
        _ input: CIImage,
        recipe: RenderRecipe,
        skinMask: CIImage?,
        aspectRatio: AspectRatioOption?,
        renderer: MetalRenderer? = nil,
        isLivePreview: Bool = false
    ) -> CIImage {
        var out = input

        // 1. GCam simultaneous Shadows + Highlights dual exposure
        if recipe.hasDualExposureEffect {
            out = hdrEngine.applyDualExposure(
                out,
                shadows: recipe.dualExposureShadows,
                highlights: recipe.dualExposureHighlights,
                renderer: renderer
            )
        }

        // 2. Style look + Tone/Color pad (grain applied after skin smoothing for natural texture)
        if recipe.style.hasActiveEffect {
            var styleNoGrain = recipe.style
            styleNoGrain.grain = 0
            out = styleEngine.apply(out, style: styleNoGrain, renderer: renderer)
        }

        // 3. Real-time S3 Soft Skin or GCam Subtle/Smooth Retouching
        if recipe.skin.hasActiveEffect {
            out = skinEngine.apply(out, config: recipe.skin, skinMask: skinMask, renderer: renderer, isLivePreview: isLivePreview)
        }

        // 4. Optional Styles 3 Film Grain overlay (applied last so grain sits organically over skin)
        if recipe.style.grain > 0.01 {
            out = styleEngine.applyGrain(out, strength: recipe.style.grain, renderer: renderer, extent: out.extent)
        }

        // 5. Consistent oriented aspect-ratio crop
        if let aspectRatio {
            out = CameraMath.cropToAspectRatio(out, option: aspectRatio)
        }

        return out
    }
}
