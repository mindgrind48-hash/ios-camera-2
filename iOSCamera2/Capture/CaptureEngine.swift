import Foundation
import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

public struct CapturedFrameData: Sendable {
    public let processedData: Data?
    public let rawDNGData: Data?
    public let livePhotoMovieURL: URL?
    public let depthData: AVDepthData?
    public let portraitEffectsMatte: AVPortraitEffectsMatte?
    public let skinMatteCIImage: CIImage?
    public let hairMatteCIImage: CIImage?
    public let portraitMatteCIImage: CIImage?
    public let metadata: [String: Any]
    public let formatUsed: CaptureFormat
    public let wasFallbackFromRAW: Bool
    public let fallbackNote: String?
    public let exposureBiasUsed: Float
}

public enum CaptureError: LocalizedError {
    case encodingFailed
    case noImageData

    public var errorDescription: String? {
        switch self {
        case .encodingFailed: return "Failed to encode image file."
        case .noImageData: return "Camera returned no image data."
        }
    }
}

public final class CaptureEngine: NSObject, @unchecked Sendable {
    private let photoOutput: AVCapturePhotoOutput
    private var activeDelegates: [Int64: PhotoCaptureDelegateProxy] = [:]
    private let lock = NSLock()

    public init(photoOutput: AVCapturePhotoOutput) {
        self.photoOutput = photoOutput
        super.init()
    }

    public func capturePhoto(
        format: CaptureFormat,
        resolution: ResolutionOption,
        flashMode: FlashMode,
        livePhoto: Bool,
        enableDepth: Bool,
        requestSemanticMattes: Bool,
        supportedDimensions: [CMVideoDimensions]
    ) async throws -> CapturedFrameData {
        // Bug fix #4: Force HEVC whenever Live Photo is enabled (JPEG+MOV fails with PhotoKit 3302).
        let requestedFormat = format.resolvedForLivePhoto(enabled: livePhoto)
        var resolvedFormat = requestedFormat
        var fellBack = false
        var fallbackNote: String?

        let settings: AVCapturePhotoSettings
        let availableRaw = photoOutput.availableRawPhotoPixelFormatTypes
        let bayerType = availableRaw.first { !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let proRAWType = availableRaw.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }

        switch requestedFormat {
        case .bayerRAW:
            if let bayer = bayerType {
                settings = AVCapturePhotoSettings(rawPixelFormatType: bayer)
            } else if let pro = proRAWType, photoOutput.isAppleProRAWEnabled {
                settings = AVCapturePhotoSettings(rawPixelFormatType: pro)
                resolvedFormat = .proRAW
                fellBack = true
                fallbackNote = "Bayer RAW unavailable on this lens; captured Apple ProRAW DNG."
            } else {
                settings = makeProcessedSettings(codec: .hevc)
                resolvedFormat = .heif
                fellBack = true
                fallbackNote = "RAW unavailable on this lens; captured HEIF."
            }
        case .proRAW:
            if let pro = proRAWType, photoOutput.isAppleProRAWEnabled {
                settings = AVCapturePhotoSettings(rawPixelFormatType: pro)
            } else if let bayer = bayerType {
                settings = AVCapturePhotoSettings(rawPixelFormatType: bayer)
                resolvedFormat = .bayerRAW
                fellBack = true
                fallbackNote = "ProRAW unavailable; captured Bayer RAW DNG."
            } else {
                settings = makeProcessedSettings(codec: .hevc)
                resolvedFormat = .heif
                fellBack = true
                fallbackNote = "ProRAW unavailable on this lens; captured HEIF."
            }
        case .rawPlusHEIF:
            if let raw = bayerType ?? proRAWType {
                let processed: [String: Any] = photoOutput.availablePhotoCodecTypes.contains(.hevc)
                    ? [AVVideoCodecKey: AVVideoCodecType.hevc]
                    : [AVVideoCodecKey: AVVideoCodecType.jpeg]
                settings = AVCapturePhotoSettings(rawPixelFormatType: raw, processedFormat: processed)
            } else {
                settings = makeProcessedSettings(codec: .hevc)
                resolvedFormat = .heif
                fellBack = true
                fallbackNote = "RAW+HEIF unavailable on this lens; captured HEIF."
            }
        case .jpeg:
            settings = makeProcessedSettings(codec: .jpeg)
        case .heif:
            settings = makeProcessedSettings(codec: .hevc)
        }

        // Flash mapping
        switch flashMode {
        case .off, .torch: settings.flashMode = .off
        case .auto: settings.flashMode = photoOutput.supportedFlashModes.contains(.auto) ? .auto : .off
        case .on: settings.flashMode = photoOutput.supportedFlashModes.contains(.on) ? .on : .off
        }

        // Sync requested resolution against output ceiling
        let ceiling = photoOutput.maxPhotoDimensions
        if let targetDims = CapabilityManager.bestPhotoDimensions(from: supportedDimensions, preference: resolution, outputCeiling: ceiling) {
            settings.maxPhotoDimensions = targetDims
        } else if ceiling.width > 0 && ceiling.height > 0 {
            settings.maxPhotoDimensions = ceiling
        }

        // Apple docs requirement: Bayer RAW requires .speed prioritization.
        settings.photoQualityPrioritization = (resolvedFormat == .bayerRAW)
            ? .speed
            : photoOutput.maxPhotoQualityPrioritization

        // Apple docs contract: semantic segmentation mattes require BOTH depth AND portrait matte delivery enabled!
        let allowAux = !resolvedFormat.isRAW && resolvedFormat != .jpeg
        let canDeliverDepth = photoOutput.isDepthDataDeliverySupported && photoOutput.isDepthDataDeliveryEnabled
        let canDeliverPortraitMatte = canDeliverDepth
            && photoOutput.isPortraitEffectsMatteDeliverySupported
            && photoOutput.isPortraitEffectsMatteDeliveryEnabled
        if allowAux && (enableDepth || requestSemanticMattes) && canDeliverDepth {
            settings.isDepthDataDeliveryEnabled = true
            settings.embedsDepthDataInPhoto = enableDepth
            if canDeliverPortraitMatte {
                settings.isPortraitEffectsMatteDeliveryEnabled = true
                settings.embedsPortraitEffectsMatteInPhoto = enableDepth
                let mattes = photoOutput.enabledSemanticSegmentationMatteTypes
                if !mattes.isEmpty {
                    settings.enabledSemanticSegmentationMatteTypes = mattes
                }
            }
        }

        // Live Photo movie (only non-RAW HEVC captures)
        if livePhoto && !resolvedFormat.isRAW && resolvedFormat != .jpeg && photoOutput.isLivePhotoCaptureEnabled {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cam2_live_\(UUID().uuidString).mov")
            settings.livePhotoMovieFileURL = tempURL
        }

        let targetFormat = resolvedFormat
        let didFallback = fellBack
        let note = fallbackNote

        return try await withCheckedThrowingContinuation { cont in
            let id = settings.uniqueID
            let proxy = PhotoCaptureDelegateProxy(
                expectedFormat: targetFormat,
                wasFallback: didFallback,
                fallbackNote: note,
                exposureBiasUsed: 0
            ) { [weak self] result in
                self?.removeDelegate(id: id)
                cont.resume(with: result)
            }
            self.storeDelegate(proxy, id: id)
            self.photoOutput.capturePhoto(with: settings, delegate: proxy)
        }
    }

    public func captureExposureBracket(
        frameCount: Int,
        spreadEV: Double,
        resolution: ResolutionOption,
        supportedDimensions: [CMVideoDimensions]
    ) async throws -> [CapturedFrameData] {
        let offsets = CameraMath.bracketEVOffsets(count: frameCount, spreadEV: spreadEV)
        let trimmed = CameraMath.trimBracketOffsets(offsets, maxCount: max(1, photoOutput.maxBracketedCapturePhotoCount))
        let bracketed = trimmed.map { AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: $0) }
        let processedFmt: [String: Any] = [AVVideoCodecKey: photoOutput.availablePhotoCodecTypes.contains(.hevc) ? AVVideoCodecType.hevc : AVVideoCodecType.jpeg]
        let settings = AVCapturePhotoBracketSettings(rawPixelFormatType: 0, processedFormat: processedFmt, bracketedSettings: bracketed)

        let ceiling = photoOutput.maxPhotoDimensions
        if let targetDims = CapabilityManager.bestPhotoDimensions(from: supportedDimensions, preference: resolution, outputCeiling: ceiling) {
            settings.maxPhotoDimensions = targetDims
        } else if ceiling.width > 0 && ceiling.height > 0 {
            settings.maxPhotoDimensions = ceiling
        }
        settings.isLensStabilizationEnabled = photoOutput.isLensStabilizationDuringBracketedCaptureSupported

        return try await withCheckedThrowingContinuation { cont in
            let id = settings.uniqueID
            let proxy = BracketCaptureDelegateProxy(offsets: trimmed, format: .heif) { [weak self] result in
                self?.removeDelegate(id: id)
                cont.resume(with: result)
            }
            self.storeDelegate(proxy, id: id)
            self.photoOutput.capturePhoto(with: settings, delegate: proxy)
        }
    }

    /// Reads EXIF-oriented pixel dimensions from encoded image bytes without full decode.
    public static func imageDimensions(from data: Data) -> CGSize? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        let orient = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if orient >= 5 && orient <= 8 {
            return CGSize(width: h, height: w)
        }
        return CGSize(width: w, height: h)
    }

    /// Encodes already-upright CGImage pixels, resetting BOTH top-level and TIFF orientation tags to `1`.
    /// Preserves MakerApple keys (such as Live Photo content identifier key `17`) when present in `metadata`.
    public static func encodeImage(
        _ cgImage: CGImage,
        as format: CaptureFormat,
        metadata: [String: Any] = [:],
        quality: Double = 0.94,
        depthData: AVDepthData? = nil,
        portraitEffectsMatte: AVPortraitEffectsMatte? = nil
    ) -> Data? {
        let utType: UTType = (format == .jpeg) ? .jpeg : .heic
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, utType.identifier as CFString, 1, nil) else {
            return nil
        }
        var props = Styles3Bridge.normalizedOrientationMetadata(metadata)
        props[kCGImageDestinationLossyCompressionQuality as String] = CameraMath.clamp(quality, min: 0.4, max: 1.0)
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)

        if utType == .heic {
            if let depthData {
                var auxType: NSString?
                if let info = depthData.dictionaryRepresentation(forAuxiliaryDataType: &auxType), let auxType {
                    CGImageDestinationAddAuxiliaryDataInfo(dest, auxType, info as CFDictionary)
                }
            }
            if let portraitEffectsMatte {
                var auxType: NSString?
                if let info = portraitEffectsMatte.dictionaryRepresentation(forAuxiliaryDataType: &auxType), let auxType {
                    CGImageDestinationAddAuxiliaryDataInfo(dest, auxType, info as CFDictionary)
                }
            }
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }

    private func makeProcessedSettings(codec: AVVideoCodecType) -> AVCapturePhotoSettings {
        if photoOutput.availablePhotoCodecTypes.contains(codec) {
            return AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
        }
        return AVCapturePhotoSettings()
    }

    private func storeDelegate(_ delegate: PhotoCaptureDelegateProxy, id: Int64) {
        lock.lock(); activeDelegates[id] = delegate; lock.unlock()
    }

    private func removeDelegate(id: Int64) {
        lock.lock(); activeDelegates.removeValue(forKey: id); lock.unlock()
    }
}

// MARK: - Orientation-Safe, RAW+HEIF-Safe Delegate Proxies

private class PhotoCaptureDelegateProxy: NSObject, AVCapturePhotoCaptureDelegate {
    let expectedFormat: CaptureFormat
    let wasFallback: Bool
    let fallbackNote: String?
    let exposureBiasUsed: Float
    private let completion: (Result<CapturedFrameData, Error>) -> Void

    private var processedData: Data?
    private var rawData: Data?
    private var depthData: AVDepthData?
    private var portraitEffectsMatte: AVPortraitEffectsMatte?
    private var skinMatte: CIImage?
    private var hairMatte: CIImage?
    private var portraitMatteCI: CIImage?
    private var metadata: [String: Any] = [:]
    private var movieURL: URL?
    private var didFinish = false

    init(
        expectedFormat: CaptureFormat,
        wasFallback: Bool,
        fallbackNote: String?,
        exposureBiasUsed: Float,
        completion: @escaping (Result<CapturedFrameData, Error>) -> Void
    ) {
        self.expectedFormat = expectedFormat
        self.wasFallback = wasFallback
        self.fallbackNote = fallbackNote
        self.exposureBiasUsed = exposureBiasUsed
        self.completion = completion
    }

    static func orientedMatteImage(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> CIImage {
        let oriented = CIImage(cvPixelBuffer: pixelBuffer).oriented(forExifOrientation: Int32(orientation.rawValue))
        let ext = oriented.extent
        return oriented.transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }

        // Preserve non-RAW metadata, depth, and mattes across dual callbacks (RAW+HEIF).
        if !photo.metadata.isEmpty && (!photo.isRawPhoto || metadata.isEmpty) {
            metadata = photo.metadata
        }
        let rawOrient = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
        let exifOrient = CGImagePropertyOrientation(rawValue: rawOrient) ?? .up

        if photo.isRawPhoto {
            rawData = photo.fileDataRepresentation() ?? rawData
            return
        }

        processedData = photo.fileDataRepresentation() ?? processedData
        if let d = photo.depthData {
            depthData = d.applyingExifOrientation(exifOrient)
        }
        if let m = photo.portraitEffectsMatte {
            let oriented = m.applyingExifOrientation(exifOrient)
            portraitEffectsMatte = oriented
            portraitMatteCI = CIImage(cvPixelBuffer: oriented.mattingImage)
        }
        if let skin = photo.semanticSegmentationMatte(for: .skin) {
            skinMatte = Self.orientedMatteImage(skin.mattingImage, orientation: exifOrient)
        }
        if let hair = photo.semanticSegmentationMatte(for: .hair) {
            hairMatte = Self.orientedMatteImage(hair.mattingImage, orientation: exifOrient)
        }
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
        duration: CMTime,
        photoDisplayTime: CMTime,
        resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        if error == nil {
            movieURL = outputFileURL
        } else {
            CamLogger.capture.warning("Live Photo movie failed: \(error?.localizedDescription ?? "unknown")")
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        let frame = CapturedFrameData(
            processedData: processedData,
            rawDNGData: rawData,
            livePhotoMovieURL: movieURL,
            depthData: depthData,
            portraitEffectsMatte: portraitEffectsMatte,
            skinMatteCIImage: skinMatte,
            hairMatteCIImage: hairMatte,
            portraitMatteCIImage: portraitMatteCI,
            metadata: metadata,
            formatUsed: expectedFormat,
            wasFallbackFromRAW: wasFallback,
            fallbackNote: fallbackNote,
            exposureBiasUsed: exposureBiasUsed
        )
        finish(.success(frame))
    }

    fileprivate func finish(_ result: Result<CapturedFrameData, Error>) {
        guard !didFinish else { return }
        didFinish = true
        completion(result)
    }
}

private final class BracketCaptureDelegateProxy: PhotoCaptureDelegateProxy {
    private let offsets: [Float]
    private var frames: [CapturedFrameData] = []
    private let bracketCompletion: (Result<[CapturedFrameData], Error>) -> Void
    private var finished = false

    init(offsets: [Float], format: CaptureFormat, completion: @escaping (Result<[CapturedFrameData], Error>) -> Void) {
        self.offsets = offsets
        self.bracketCompletion = completion
        super.init(expectedFormat: format, wasFallback: false, fallbackNote: nil, exposureBiasUsed: 0) { _ in }
    }

    override func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            if !finished { finished = true; bracketCompletion(.failure(error)) }
            return
        }
        let rawOrient = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
        let exifOrient = CGImagePropertyOrientation(rawValue: rawOrient) ?? .up
        let idx = frames.count
        let bias = idx < offsets.count ? offsets[idx] : 0
        let orientedDepth = photo.depthData?.applyingExifOrientation(exifOrient)
        let orientedPortrait = photo.portraitEffectsMatte?.applyingExifOrientation(exifOrient)

        frames.append(CapturedFrameData(
            processedData: photo.isRawPhoto ? nil : photo.fileDataRepresentation(),
            rawDNGData: photo.isRawPhoto ? photo.fileDataRepresentation() : nil,
            livePhotoMovieURL: nil,
            depthData: orientedDepth,
            portraitEffectsMatte: orientedPortrait,
            skinMatteCIImage: photo.semanticSegmentationMatte(for: .skin).map { Self.orientedMatteImage($0.mattingImage, orientation: exifOrient) },
            hairMatteCIImage: photo.semanticSegmentationMatte(for: .hair).map { Self.orientedMatteImage($0.mattingImage, orientation: exifOrient) },
            portraitMatteCIImage: orientedPortrait.map { CIImage(cvPixelBuffer: $0.mattingImage) },
            metadata: photo.metadata,
            formatUsed: expectedFormat,
            wasFallbackFromRAW: false,
            fallbackNote: nil,
            exposureBiasUsed: bias
        ))
    }

    override func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        guard !finished else { return }
        finished = true
        if let error {
            bracketCompletion(.failure(error))
        } else {
            bracketCompletion(.success(frames))
        }
    }
}
