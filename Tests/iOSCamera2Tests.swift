import XCTest
import CoreImage
import ImageIO
import UniformTypeIdentifiers
@testable import iOSCamera2

final class iOSCamera2Tests: XCTestCase {

    // MARK: - 1. Focused Mode & Default Settings Tests

    func testOnlyThreeCoreModesExist() {
        XCTAssertEqual(CameraMode.allCases, [.photo, .portrait, .processZero])
    }

    func testOnlyFourS3StylePresetsExist() {
        XCTAssertEqual(StylePreset.allCases, [.standard, .softSkin, .glow, .film])
    }

    @MainActor
    func testS3AutoEnabledByDefaultAndResetRestoresDefaults() {
        let suiteName = "com.mindgrind.ioscamera2.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = CameraSettingsStore(defaults: defaults)
        XCTAssertTrue(store.state.s3AutoEnabled)
        XCTAssertFalse(store.needsGPUViewfinder)

        store.state.s3AutoEnabled = false
        store.state.recipe.dualExposureShadows = 0.5
        XCTAssertTrue(store.needsGPUViewfinder)

        store.resetAll()
        XCTAssertTrue(store.state.s3AutoEnabled)
        XCTAssertEqual(store.state.recipe.dualExposureShadows, 0.0)
        XCTAssertFalse(store.needsGPUViewfinder)
    }

    // MARK: - 2. Bug Fixes: Manual Exposure Guard & Live Photo HEVC

    func testManualExposureModesBlockTapExposureReset() {
        XCTAssertFalse(ExposureModeOption.auto.locksExposureFromTap)
        XCTAssertTrue(ExposureModeOption.manual.locksExposureFromTap)
        XCTAssertTrue(ExposureModeOption.shutterPriority.locksExposureFromTap)
        XCTAssertTrue(ExposureModeOption.isoPriority.locksExposureFromTap)
    }

    func testLivePhotoForcesHEVCInsteadOfJPEG() {
        XCTAssertEqual(CaptureFormat.jpeg.resolvedForLivePhoto(enabled: true), .heif)
        XCTAssertEqual(CaptureFormat.jpeg.resolvedForLivePhoto(enabled: false), .jpeg)
        XCTAssertEqual(CaptureFormat.heif.resolvedForLivePhoto(enabled: true), .heif)
    }

    // MARK: - 3. Bug Fix: Throttled Telemetry Model

    @MainActor
    func testTelemetryDoesNotPublishWhenDisabledAndThrottlesAt6Hz() {
        let base = CFAbsoluteTimeGetCurrent()
        let telemetry = CameraTelemetry(maxUpdateHz: 5.0) // 0.2s min interval
        telemetry.isPublishingEnabled = false
        telemetry.ingest(iso: 800, now: base)
        XCTAssertEqual(telemetry.iso, 100, "Must not publish while Pro drawer is closed")

        telemetry.isPublishingEnabled = true
        telemetry.flushLatest(now: base)
        XCTAssertEqual(telemetry.iso, 800, "Opening drawer flushes latest reading")

        telemetry.ingest(iso: 1600, now: base + 0.05)
        XCTAssertEqual(telemetry.iso, 800, "Updates faster than interval must be throttled")

        telemetry.ingest(iso: 3200, now: base + 0.25)
        XCTAssertEqual(telemetry.iso, 3200, "Update after interval must publish")
    }

    // MARK: - 4. Bug Fix: EXIF Rotation & TIFF Orientation Normalization

    func testNormalizedOrientationResetsBothTopLevelAndTIFF() {
        let input: [String: Any] = [
            kCGImagePropertyOrientation as String: 6,
            kCGImagePropertyTIFFDictionary as String: [
                kCGImagePropertyTIFFOrientation as String: 6,
                kCGImagePropertyTIFFMake as String: "Apple"
            ]
        ]
        let out = Styles3Bridge.normalizedOrientationMetadata(input)
        XCTAssertEqual(out[kCGImagePropertyOrientation as String] as? Int, 1)
        let tiff = out[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        XCTAssertEqual(tiff?[kCGImagePropertyTIFFOrientation as String] as? Int, 1)
        XCTAssertEqual(tiff?[kCGImagePropertyTIFFMake as String] as? String, "Apple")
    }

    func testImageDimensionsRespectsEXIFRotation() throws {
        // Create a 40x20 raw landscape image tagged with EXIF Orientation 6 (90° CW -> 20x40 portrait).
        let w = 40, h = 20
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let cg = ctx.makeImage()!
        let mutable = NSMutableData()
        let dest = CGImageDestinationCreateWithData(mutable, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let dims = CaptureEngine.imageDimensions(from: mutable as Data)
        XCTAssertEqual(dims?.width, 20)
        XCTAssertEqual(dims?.height, 40)

        // When re-encoded after orientation normalization, dimensions stay upright with Orientation=1.
        let encoded = CaptureEngine.encodeImage(cg, as: .jpeg, metadata: [kCGImagePropertyOrientation as String: 6])!
        let src = CGImageSourceCreateWithData(encoded as CFData, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [CFString: Any]
        XCTAssertEqual((props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, 1)
    }

    // MARK: - 5. Bug Fix: Premultiplied-Alpha Blending Cannot Blow Out Brightness

    func testPremultipliedMixPreservesFlatMidGrayBrightness() {
        let renderer = MetalRenderer()
        let extent = CGRect(x: 0, y: 0, width: 16, height: 16)
        let gray = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)).cropped(to: extent)
        let mixed = SkinSmoothingEngine.premultipliedMix(original: gray, processed: gray, amount: 0.5, extent: extent)
        let rgba = renderer.renderToRGBA8(mixed, extent: extent)!
        let r = Double(rgba.bytes[0]) / 255.0
        // CIDissolveTransition performs exact linear interpolation without CIColorMatrix's w² premultiply darkening.
        XCTAssertEqual(r, 0.5, accuracy: 0.02, "Mix must preserve brightness at 0.5, got \(r)")
    }

    func testStyleLookIntensityBlendPreservesBrightness() {
        let renderer = MetalRenderer()
        let engine = StyleLookEngine()
        let extent = CGRect(x: 0, y: 0, width: 16, height: 16)
        let gray = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)).cropped(to: extent)
        var style = StyleConfig()
        style.preset = .film
        style.intensity = 0.5
        let out = engine.apply(gray, style: style, renderer: renderer)
        let rgba = renderer.renderToRGBA8(out, extent: extent)!
        let luma = (0.2126 * Double(rgba.bytes[0]) + 0.7152 * Double(rgba.bytes[1]) + 0.0722 * Double(rgba.bytes[2])) / 255.0
        XCTAssertLessThan(luma, 0.65, "Film look at 50% must not blow out mid-gray brightness")
        XCTAssertGreaterThan(luma, 0.35)
    }

    // MARK: - 6. Skin Smoothing & GCam Dual Exposure Tests

    func testSkinSmoothingReducesNoiseInsideMaskOnly() {
        let renderer = MetalRenderer()
        let engine = SkinSmoothingEngine()
        let w = 32, h = 32
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 4
                let checker: UInt8 = ((x + y) % 2 == 0) ? 20 : 0
                pixels[off] = 195 &+ checker
                pixels[off + 1] = 145 &+ checker
                pixels[off + 2] = 120 &+ checker
                pixels[off + 3] = 255
            }
        }
        let data = Data(pixels)
        let src = CIImage(bitmapData: data, bytesPerRow: w * 4, size: CGSize(width: w, height: h), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let fullMask = CIImage(color: .white).cropped(to: src.extent)

        var cfg = SkinConfig()
        cfg.mode = .appleS3
        cfg.smoothing = 0.85
        cfg.textureRetention = 0.15
        let out = engine.apply(src, config: cfg, skinMask: fullMask, renderer: renderer, isLivePreview: true)
        let srcBytes = renderer.renderToRGBA8(src)!.bytes
        let outBytes = renderer.renderToRGBA8(out)!.bytes

        func variance(_ bytes: [UInt8]) -> Double {
            var sum = 0.0, sq = 0.0
            let count = Double(w * h)
            for i in 0..<(w * h) {
                let v = Double(bytes[i * 4])
                sum += v; sq += v * v
            }
            let mean = sum / count
            return max(0, sq / count - mean * mean)
        }
        XCTAssertLessThan(variance(outBytes), variance(srcBytes) * 0.85, "Masked live S3 skin smoothing must reduce variance")
    }

    func testGCamRetouchLevelsConfigureExpectedPresets() {
        var skin = SkinConfig()
        skin.applyGCamLevel(.subtle)
        XCTAssertEqual(skin.mode, .gcamRetouch)
        XCTAssertLessThan(skin.smoothing, 0.5)
        XCTAssertGreaterThan(skin.textureRetention, 0.5)

        skin.applyGCamLevel(.smooth)
        XCTAssertGreaterThan(skin.smoothing, 0.65)

        skin.applyGCamLevel(.off)
        XCTAssertEqual(skin.mode, .off)
        XCTAssertFalse(skin.hasActiveEffect)
    }

    func testDualExposureSimultaneouslyLiftsShadowsAndPullsHighlights() {
        let renderer = MetalRenderer()
        let hdr = HDRFusionEngine()
        let ext = CGRect(x: 0, y: 0, width: 16, height: 16)
        let dark = CIImage(color: CIColor(red: 0.15, green: 0.15, blue: 0.15, alpha: 1.0)).cropped(to: ext)
        let bright = CIImage(color: CIColor(red: 0.90, green: 0.90, blue: 0.90, alpha: 1.0)).cropped(to: ext)

        let darkOut = hdr.applyDualExposure(dark, shadows: 0.9, highlights: -0.9, renderer: renderer)
        let brightOut = hdr.applyDualExposure(bright, shadows: 0.9, highlights: -0.9, renderer: renderer)

        let darkInR = renderer.renderToRGBA8(dark, extent: ext)!.bytes[0]
        let darkOutR = renderer.renderToRGBA8(darkOut, extent: ext)!.bytes[0]
        let brightInR = renderer.renderToRGBA8(bright, extent: ext)!.bytes[0]
        let brightOutR = renderer.renderToRGBA8(brightOut, extent: ext)!.bytes[0]

        XCTAssertGreaterThan(darkOutR, darkInR, "Shadow slider +0.9 must lift dark regions")
        XCTAssertLessThan(brightOutR, brightInR, "Highlight slider -0.9 must recover bright regions")
    }

    // MARK: - 7. Front Camera Zoom Presets & Aspect Ratio Stability

    func testFrontZoomPresetsIncludeGCamSteps() {
        let wide = CameraMath.frontZoomPresets(minZoom: 0.5, maxZoom: 4.0)
        XCTAssertEqual(wide.count, 3)
        XCTAssertEqual(Double(wide[0]), 0.7, accuracy: 0.01)
        XCTAssertEqual(Double(wide[1]), 1.0, accuracy: 0.01)
        XCTAssertEqual(Double(wide[2]), 1.4, accuracy: 0.01)

        let standard = CameraMath.frontZoomPresets(minZoom: 1.0, maxZoom: 3.0)
        XCTAssertEqual(standard.count, 2)
        XCTAssertEqual(Double(standard[0]), 1.0, accuracy: 0.01)
        XCTAssertEqual(Double(standard[1]), 1.4, accuracy: 0.01)
    }

    func testAspectRatioCropPreservesImageOrientation() {
        let portrait = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 3024, height: 4032))
        let cropped = CameraMath.cropToAspectRatio(portrait, option: .sixteenNine)
        XCTAssertEqual(cropped.extent.width / cropped.extent.height, 9.0 / 16.0, accuracy: 0.01)

        let landscape = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 4032, height: 3024))
        let lCropped = CameraMath.cropToAspectRatio(landscape, option: .sixteenNine)
        XCTAssertEqual(lCropped.extent.width / lCropped.extent.height, 16.0 / 9.0, accuracy: 0.01)
    }

    func testBracketOffsetsAlwaysIncludeZeroAnchorAndTrimSymmetrically() {
        let b3 = CameraMath.bracketEVOffsets(count: 3, spreadEV: 2.0)
        XCTAssertEqual(b3.count, 3)
        XCTAssertTrue(b3.contains(0.0))

        let trimmed = CameraMath.trimBracketOffsets([-2, -1, 0, 1, 2], maxCount: 3)
        XCTAssertEqual(trimmed, [-1, 0, 1])
    }

    func testStyles3BridgeDetectsNonHEICAsUnsupported() {
        let bridge = Styles3Bridge()
        XCTAssertEqual(bridge.eligibility(of: Data("not-a-heic".utf8)), .unsupported)
    }
}
