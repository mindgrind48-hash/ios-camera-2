import Foundation
import Metal
import CoreImage
import CoreGraphics

private struct Cam2SkinParams {
    var smoothStrength: Float
    var textureRetention: Float
    var rednessCorrection: Float
    var warmth: Float
}

private struct Cam2DualExposureParams {
    var highlights: Float
    var shadows: Float
}

private struct Cam2HDRMergeParams {
    var ghostThreshold: Float
    var wellExposedSigma: Float
    var isFirstFrame: Float
}

private struct Cam2GrainParams {
    var strength: Float
    var size: Float
    var seed: Float
}

private struct Cam2PeakingParams {
    var threshold: Float
}

public final class MetalRenderer: @unchecked Sendable {
    public let device: MTLDevice?
    public let commandQueue: MTLCommandQueue?
    public let ciContext: CIContext
    public let workingColorSpace: CGColorSpace

    private let skinPipeline: MTLComputePipelineState?
    private let dualExpPipeline: MTLComputePipelineState?
    private let hdrMergePipeline: MTLComputePipelineState?
    private let hdrNormPipeline: MTLComputePipelineState?
    private let grainPipeline: MTLComputePipelineState?
    private let peakingPipeline: MTLComputePipelineState?

    public init() {
        let mtlDevice = MTLCreateSystemDefaultDevice()
        self.device = mtlDevice
        self.commandQueue = mtlDevice?.makeCommandQueue()
        let cs = CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        self.workingColorSpace = cs

        if let mtlDevice {
            self.ciContext = CIContext(mtlDevice: mtlDevice, options: [
                .workingColorSpace: cs,
                .outputColorSpace: cs,
                .cacheIntermediates: false
            ])
        } else {
            self.ciContext = CIContext(options: [
                .workingColorSpace: cs,
                .outputColorSpace: cs,
                .cacheIntermediates: false
            ])
        }

        if let mtlDevice, let lib = mtlDevice.makeDefaultLibrary() {
            self.skinPipeline = Self.makePipeline(device: mtlDevice, library: lib, name: "cam2BilateralSkinSmooth")
            self.dualExpPipeline = Self.makePipeline(device: mtlDevice, library: lib, name: "cam2GCamDualExposure")
            self.hdrMergePipeline = Self.makePipeline(device: mtlDevice, library: lib, name: "cam2HDRMerge")
            self.hdrNormPipeline = Self.makePipeline(device: mtlDevice, library: lib, name: "cam2HDRNormalize")
            self.grainPipeline = Self.makePipeline(device: mtlDevice, library: lib, name: "cam2FilmGrain")
            self.peakingPipeline = Self.makePipeline(device: mtlDevice, library: lib, name: "cam2FocusPeaking")
        } else {
            self.skinPipeline = nil
            self.dualExpPipeline = nil
            self.hdrMergePipeline = nil
            self.hdrNormPipeline = nil
            self.grainPipeline = nil
            self.peakingPipeline = nil
        }
    }

    private static func makePipeline(device: MTLDevice, library: MTLLibrary, name: String) -> MTLComputePipelineState? {
        guard let fn = library.makeFunction(name: name) else { return nil }
        return try? device.makeComputePipelineState(function: fn)
    }

    public var hasMetalLibrary: Bool {
        dualExpPipeline != nil && skinPipeline != nil
    }

    public func renderToCGImage(_ image: CIImage) -> CGImage? {
        let extent = image.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? workingColorSpace
        return ciContext.createCGImage(image, from: extent, format: .RGBA8, colorSpace: srgb)
    }

    public func renderToRGBA8(_ image: CIImage, extent: CGRect? = nil) -> (bytes: [UInt8], width: Int, height: Int)? {
        let bounds = (extent ?? image.extent).integral
        let w = Int(bounds.width)
        let h = Int(bounds.height)
        guard w > 0, h > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        bytes.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            ciContext.render(image, toBitmap: base, rowBytes: w * 4, bounds: bounds, format: .RGBA8, colorSpace: srgb)
        }
        return (bytes, w, h)
    }

    // MARK: - GPU Compute Kernels

    public func applyDualExposureGPU(_ image: CIImage, shadows: Double, highlights: Double) -> CIImage? {
        guard let pipeline = dualExpPipeline,
              let inTex = makeTexture(from: image, format: .rgba16Float),
              let outTex = makeEmptyTexture(width: inTex.width, height: inTex.height, format: .rgba16Float),
              let cmd = commandQueue?.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }
        var params = Cam2DualExposureParams(
            highlights: Float(CameraMath.clamp(highlights, min: -1.0, max: 1.0)),
            shadows: Float(CameraMath.clamp(shadows, min: -1.0, max: 1.0))
        )
        enc.setComputePipelineState(pipeline)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&params, length: MemoryLayout<Cam2DualExposureParams>.stride, index: 0)
        dispatch(enc, pipeline: pipeline, width: inTex.width, height: inTex.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return ciImage(from: outTex, origin: image.extent.origin)
    }

    public func applyBilateralSkinSmoothGPU(
        _ image: CIImage,
        mask: CIImage,
        smoothStrength: Double,
        textureRetention: Double,
        rednessCorrection: Double,
        warmth: Double
    ) -> CIImage? {
        guard let pipeline = skinPipeline else { return nil }
        let extent = image.extent.integral
        let sx = extent.width / max(mask.extent.width, 1)
        let sy = extent.height / max(mask.extent.height, 1)
        let alignedMask = mask
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: extent.minX - mask.extent.minX * sx, y: extent.minY - mask.extent.minY * sy))
            .cropped(to: extent)

        guard let inTex = makeTexture(from: image, format: .rgba8Unorm),
              let maskTex = makeTexture(from: alignedMask, format: .r8Unorm),
              let outTex = makeEmptyTexture(width: inTex.width, height: inTex.height, format: .rgba8Unorm),
              let cmd = commandQueue?.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }
        var params = Cam2SkinParams(
            smoothStrength: Float(CameraMath.clamp(smoothStrength, min: 0.0, max: 1.0)),
            textureRetention: Float(CameraMath.clamp(textureRetention, min: 0.0, max: 1.0)),
            rednessCorrection: Float(CameraMath.clamp(rednessCorrection, min: 0.0, max: 1.0)),
            warmth: Float(CameraMath.clamp(warmth, min: -1.0, max: 1.0))
        )
        enc.setComputePipelineState(pipeline)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(maskTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&params, length: MemoryLayout<Cam2SkinParams>.stride, index: 0)
        dispatch(enc, pipeline: pipeline, width: inTex.width, height: inTex.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return ciImage(from: outTex, origin: extent.origin)
    }

    public func mergeHDRFramesGPU(
        reference: CIImage,
        alignedFrames: [CIImage],
        ghostThreshold: Float = 0.24,
        wellExposedSigma: Float = 0.28
    ) -> CIImage? {
        guard let mergePipe = hdrMergePipeline,
              let normPipe = hdrNormPipeline,
              !alignedFrames.isEmpty,
              let refTex = makeTexture(from: reference, format: .rgba16Float) else {
            return nil
        }
        let w = refTex.width
        let h = refTex.height
        guard let accColorA = makeEmptyTexture(width: w, height: h, format: .rgba16Float),
              let accColorB = makeEmptyTexture(width: w, height: h, format: .rgba16Float),
              let accWeightA = makeEmptyTexture(width: w, height: h, format: .r16Float),
              let accWeightB = makeEmptyTexture(width: w, height: h, format: .r16Float),
              let outTex = makeEmptyTexture(width: w, height: h, format: .rgba16Float),
              let cmd = commandQueue?.makeCommandBuffer() else {
            return nil
        }

        var readC = accColorA
        var writeC = accColorB
        var readW = accWeightA
        var writeW = accWeightB

        for (index, frame) in alignedFrames.enumerated() {
            let resized = frame.cropped(to: reference.extent)
            guard let frameTex = makeTexture(from: resized, format: .rgba16Float),
                  let enc = cmd.makeComputeCommandEncoder() else { continue }
            var params = Cam2HDRMergeParams(
                ghostThreshold: ghostThreshold,
                wellExposedSigma: wellExposedSigma,
                isFirstFrame: index == 0 ? 1.0 : 0.0
            )
            enc.setComputePipelineState(mergePipe)
            enc.setTexture(refTex, index: 0)
            enc.setTexture(frameTex, index: 1)
            enc.setTexture(readC, index: 2)
            enc.setTexture(readW, index: 3)
            enc.setTexture(writeC, index: 4)
            enc.setTexture(writeW, index: 5)
            enc.setBytes(&params, length: MemoryLayout<Cam2HDRMergeParams>.stride, index: 0)
            dispatch(enc, pipeline: mergePipe, width: w, height: h)
            enc.endEncoding()
            swap(&readC, &writeC)
            swap(&readW, &writeW)
        }

        guard let normEnc = cmd.makeComputeCommandEncoder() else { return nil }
        normEnc.setComputePipelineState(normPipe)
        normEnc.setTexture(readC, index: 0)
        normEnc.setTexture(readW, index: 1)
        normEnc.setTexture(outTex, index: 2)
        dispatch(normEnc, pipeline: normPipe, width: w, height: h)
        normEnc.endEncoding()

        cmd.commit()
        cmd.waitUntilCompleted()
        return ciImage(from: outTex, origin: reference.extent.origin)
    }

    public func applyFilmGrainGPU(_ image: CIImage, strength: Double, size: Double = 1.4, seed: Float = 17.0) -> CIImage? {
        guard let pipeline = grainPipeline,
              let inTex = makeTexture(from: image, format: .rgba8Unorm),
              let outTex = makeEmptyTexture(width: inTex.width, height: inTex.height, format: .rgba8Unorm),
              let cmd = commandQueue?.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }
        var params = Cam2GrainParams(
            strength: Float(CameraMath.clamp(strength, min: 0.0, max: 1.0)),
            size: Float(max(0.5, size)),
            seed: seed
        )
        enc.setComputePipelineState(pipeline)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&params, length: MemoryLayout<Cam2GrainParams>.stride, index: 0)
        dispatch(enc, pipeline: pipeline, width: inTex.width, height: inTex.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return ciImage(from: outTex, origin: image.extent.origin)
    }

    public func applyFocusPeakingGPU(_ image: CIImage, threshold: Double = 0.22) -> CIImage? {
        guard let pipeline = peakingPipeline,
              let inTex = makeTexture(from: image, format: .rgba8Unorm),
              let outTex = makeEmptyTexture(width: inTex.width, height: inTex.height, format: .rgba8Unorm),
              let cmd = commandQueue?.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }
        var params = Cam2PeakingParams(threshold: Float(CameraMath.clamp(threshold, min: 0.05, max: 0.9)))
        enc.setComputePipelineState(pipeline)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&params, length: MemoryLayout<Cam2PeakingParams>.stride, index: 0)
        dispatch(enc, pipeline: pipeline, width: inTex.width, height: inTex.height)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return ciImage(from: outTex, origin: image.extent.origin)
    }

    // MARK: - Texture Helpers

    private func makeEmptyTexture(width: Int, height: Int, format: MTLPixelFormat) -> MTLTexture? {
        guard let device, width > 0, height > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)
    }

    private func makeTexture(from image: CIImage, format: MTLPixelFormat) -> MTLTexture? {
        let extent = image.extent.integral
        let w = Int(extent.width)
        let h = Int(extent.height)
        guard let tex = makeEmptyTexture(width: w, height: h, format: format),
              let cmd = commandQueue?.makeCommandBuffer() else {
            return nil
        }
        let targetOrigin = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let colorSpace: CGColorSpace = (format == .r8Unorm) ? CGColorSpaceCreateDeviceGray() : workingColorSpace
        ciContext.render(
            targetOrigin,
            to: tex,
            commandBuffer: cmd,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            colorSpace: colorSpace
        )
        cmd.commit()
        cmd.waitUntilCompleted()
        return tex
    }

    private func ciImage(from texture: MTLTexture, origin: CGPoint) -> CIImage? {
        guard let ci = CIImage(mtlTexture: texture, options: [.colorSpace: workingColorSpace]) else {
            return nil
        }
        // Core Image uses bottom-left origin while Metal textures use top-left origin.
        let flipped = ci
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1))
            .transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(texture.height)))
        if origin == .zero { return flipped }
        return flipped.transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
    }

    private func dispatch(_ encoder: MTLComputeCommandEncoder, pipeline: MTLComputePipelineState, width: Int, height: Int) {
        let tw = max(1, min(16, pipeline.threadExecutionWidth))
        let th = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / tw))
        let tg = MTLSize(width: tw, height: th, depth: 1)
        let grid = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: tg)
    }
}
