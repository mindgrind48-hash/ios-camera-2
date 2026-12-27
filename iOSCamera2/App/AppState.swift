import Foundation
import SwiftUI
import CoreImage
import Combine
import AVFoundation

@MainActor
public final class AppState: ObservableObject {
    @Published public var selectedMode: CameraMode = .photo
    @Published public var activeDrawer: DrawerKind? = nil
    @Published public var isCapturing = false
    @Published public var statusToast: String? = nil
    @Published public var lastStyles3Status: String = "S3 Auto Ready"
    @Published public var previewCIImage: CIImage? = nil
    @Published public var showingLibrary = false
    @Published public var shutterFlash = false

    public let settings = CameraSettingsStore()
    public let camera = CameraEngine()
    public let library = PhotoLibraryEngine()
    public let renderer = MetalRenderer()
    public let pipeline = ImagePipeline()
    public let rawZeroEngine = RAWZeroEngine()
    public let styles3Bridge = Styles3Bridge()
    public let skinMaskEngine = SkinMaskEngine()
    public lazy var captureEngine = CaptureEngine(photoOutput: camera.photoOutput)

    private var toastTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    private final class LiveVisionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var lastMask: CIImage?
        private var lastRunTime: CFAbsoluteTime = 0
        private var isAnalyzing = false

        func getMask() -> CIImage? {
            lock.lock(); defer { lock.unlock() }; return lastMask
        }
        func setMask(_ mask: CIImage?) {
            lock.lock(); lastMask = mask; isAnalyzing = false; lock.unlock()
        }
        func beginIfReady(now: CFAbsoluteTime, minInterval: CFAbsoluteTime = 0.28) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if isAnalyzing || (now - lastRunTime < minInterval) { return false }
            isAnalyzing = true
            lastRunTime = now
            return true
        }
    }
    private let visionBox = LiveVisionBox()

    // Lock-protected live preview config snapshot read on videoDataQueue
    private final class LiveRenderConfigBox: @unchecked Sendable {
        private let lock = NSLock()
        private var recipe = RenderRecipe()
        private var aspect: AspectRatioOption = .fourThree
        private var peaking = false

        func update(recipe: RenderRecipe, aspect: AspectRatioOption, peaking: Bool) {
            lock.lock()
            self.recipe = recipe
            self.aspect = aspect
            self.peaking = peaking
            lock.unlock()
        }
        func snapshot() -> (recipe: RenderRecipe, aspect: AspectRatioOption, peaking: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (recipe, aspect, peaking)
        }
    }
    private let liveConfigBox = LiveRenderConfigBox()

    public init() {
        wireLivePipeline()
        syncLiveFrameGate()
    }

    public func start() async {
        await camera.requestPermissionsAndStart(
            mirrorFront: settings.state.mirrorFrontCamera,
            smartFraming: settings.state.smartFramingEnabled,
            aspectRatio: settings.state.aspectRatio
        )
    }

    public func selectMode(_ mode: CameraMode) {
        guard selectedMode != mode else { return }
        CamHaptics.detent()
        selectedMode = mode
        // Switch camera hardware ONLY for real native Portrait depth; keep aspect ratio untouched!
        camera.setPortraitDepthEnabled(mode == .portrait)
        if mode == .processZero {
            showToast("0-Process · Bayer RAW DNG")
        } else if mode == .portrait {
            showToast("Portrait · Native iPhone Depth")
        }
    }

    public func toggleDrawer(_ drawer: DrawerKind) {
        CamHaptics.softTap()
        if activeDrawer == drawer {
            activeDrawer = nil
        } else {
            activeDrawer = drawer
        }
        // Only publish throttled ISO/shutter telemetry while Pro drawer is actually open!
        camera.telemetry.isPublishingEnabled = (activeDrawer == .pro)
    }

    public func setAspectRatio(_ option: AspectRatioOption) {
        settings.state.aspectRatio = option
        camera.setAspectRatio(option)
        syncLiveFrameGate()
    }

    public func setShowingLibrary(_ show: Bool) {
        showingLibrary = show
        camera.setSuspended(show)
    }

    public func syncLiveFrameGate() {
        liveConfigBox.update(
            recipe: settings.state.recipe,
            aspect: settings.state.aspectRatio,
            peaking: settings.state.showFocusPeaking
        )
        let active = settings.needsGPUViewfinder
        camera.isLiveFrameProcessingEnabled = active
        if !active {
            previewCIImage = nil
        }
    }

    private func wireLivePipeline() {
        settings.$state
            .sink { [weak self] st in
                guard let self else { return }
                self.liveConfigBox.update(recipe: st.recipe, aspect: st.aspectRatio, peaking: st.showFocusPeaking)
                let needed = st.recipe.hasLiveVisualEffect || st.showFocusPeaking
                self.camera.isLiveFrameProcessingEnabled = needed
                if !needed {
                    self.previewCIImage = nil
                }
            }
            .store(in: &cancellables)

        let pipeline = self.pipeline
        let renderer = self.renderer
        let maskEngine = self.skinMaskEngine
        let visionBox = self.visionBox
        let configBox = self.liveConfigBox

        camera.onLiveVideoFrame = { [weak self] pixelBuffer, _ in
            let snap = configBox.snapshot()
            let inputCI = CIImage(cvPixelBuffer: pixelBuffer)

            // Refresh Vision landmark skin mask asynchronously off the hot frame path.
            if snap.recipe.skin.hasActiveEffect && visionBox.beginIfReady(now: CFAbsoluteTimeGetCurrent()) {
                let smallScale = min(1.0, 480.0 / max(inputCI.extent.width, inputCI.extent.height))
                let smallCI = inputCI.transformed(by: CGAffineTransform(scaleX: smallScale, y: smallScale))
                DispatchQueue.global(qos: .userInitiated).async {
                    if let cg = renderer.renderToCGImage(smallCI) {
                        let regions = maskEngine.buildSkinRegions(for: cg, renderer: renderer)
                        let scaledBack = regions.skinMask?.transformed(
                            by: CGAffineTransform(scaleX: 1.0 / smallScale, y: 1.0 / smallScale)
                        )
                        visionBox.setMask(scaledBack)
                    } else {
                        visionBox.setMask(nil)
                    }
                }
            }

            var rendered = pipeline.process(
                inputCI,
                recipe: snap.recipe,
                skinMask: snap.recipe.skin.hasActiveEffect ? visionBox.getMask() : nil,
                aspectRatio: snap.aspect,
                renderer: renderer,
                isLivePreview: true
            )

            if snap.peaking, let peaked = renderer.applyFocusPeakingGPU(rendered) {
                rendered = peaked
            }

            Task { @MainActor [weak self] in
                self?.previewCIImage = rendered
            }
        }
    }

    // MARK: Capture

    public func capture() async {
        guard !isCapturing else { return }
        isCapturing = true
        shutterFlash = true
        CamHaptics.shutter()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 110_000_000)
            self?.shutterFlash = false
        }
        defer { isCapturing = false }

        let mode = selectedMode
        let st = settings.state
        var recipe = st.recipe
        let wantsPortrait = (mode == .portrait)
        let wantsZero = (mode == .processZero)
        recipe.processZero = wantsZero

        let effectiveLivePhoto = st.livePhotoEnabled && !wantsZero
        let requestedFormat: CaptureFormat = wantsZero
            ? .bayerRAW
            : st.preferredFormat.resolvedForLivePhoto(enabled: effectiveLivePhoto)
        let wantsStyles3 = st.s3AutoEnabled && !effectiveLivePhoto && !wantsZero && requestedFormat != .jpeg
        let supportedDims = camera.currentSupportedMaxPhotoDimensions()
        let lensLabel = camera.activeCameraName

        do {
            let captured: CapturedFrameData
            var hdrFusedCI: CIImage?
            var hdrLabel = ""

            if !wantsZero && !wantsPortrait && recipe.hdrPlusEnabled && !effectiveLivePhoto {
                let bracket = try await captureEngine.captureExposureBracket(
                    frameCount: st.hdrBracketCount,
                    spreadEV: st.hdrSpreadEV,
                    resolution: st.resolution,
                    supportedDimensions: supportedDims
                )
                guard let anchor = bracket.first else { throw CaptureError.noImageData }
                captured = anchor
                let ciFrames = bracket.compactMap { $0.processedData.flatMap { CIImage(data: $0, options: [.applyOrientationProperty: true]) } }
                if ciFrames.count >= 2 {
                    let renderer = self.renderer
                    let hdrEngine = self.pipeline.hdrEngine
                    hdrFusedCI = await Task.detached(priority: .userInitiated) {
                        hdrEngine.fuseBracket(ciFrames, renderer: renderer)
                    }.value
                    hdrLabel = " · HDR+(\(ciFrames.count))"
                }
            } else {
                captured = try await captureEngine.capturePhoto(
                    format: requestedFormat,
                    resolution: st.resolution,
                    flashMode: st.flashMode,
                    livePhoto: effectiveLivePhoto,
                    enableDepth: wantsPortrait,
                    requestSemanticMattes: wantsPortrait || wantsStyles3 || recipe.skin.hasActiveEffect,
                    supportedDimensions: supportedDims
                )
            }

            if captured.wasFallbackFromRAW, let note = captured.fallbackNote {
                showToast(note)
            }

            let originalData = captured.rawDNGData ?? captured.processedData ?? Data()
            guard !originalData.isEmpty else { throw CaptureError.noImageData }

            // Check whether aspect ratio crop differs from the captured upright photo
            let actualSize = captured.processedData.flatMap { CaptureEngine.imageDimensions(from: $0) }
                ?? captured.rawDNGData.flatMap { CaptureEngine.imageDimensions(from: $0) }
            let needsAspectCrop: Bool
            if let sz = actualSize, sz.height > 0 {
                let targetR = st.aspectRatio.orientedRatio(matching: sz)
                needsAspectCrop = abs(Double(sz.width / sz.height) - targetR) > 0.025
            } else {
                needsAspectCrop = false
            }

            let hasSoftwareEdits =
                hdrFusedCI != nil ||
                recipe.hasDualExposureEffect ||
                recipe.style.hasActiveEffect ||
                recipe.skin.hasActiveEffect ||
                needsAspectCrop ||
                wantsZero ||
                captured.rawDNGData != nil

            let hasDepth = (captured.depthData != nil)

            // Fast native HEIC path (preserves native Apple HDR gain map, depth, Portrait matte, and Live Photo!)
            if !hasSoftwareEdits, let nativeHEIC = captured.processedData {
                var finalData = nativeHEIC
                var s3Unlocked = false
                var s3Note: String? = nil
                if wantsStyles3 {
                    let s3 = await applyStyles3ToHEIC(nativeHEIC)
                    finalData = s3.data
                    s3Unlocked = s3.unlocked
                    s3Note = s3.note
                }
                let meta = RAWZeroEngine.inspectMetadata(data: nativeHEIC)
                let saved = try await library.saveCapture(
                    renderedData: finalData,
                    originalData: nativeHEIC,
                    rawData: nil,
                    format: captured.formatUsed,
                    livePhotoMovieURL: captured.livePhotoMovieURL,
                    lensLabel: lensLabel,
                    modeLabel: mode.rawValue,
                    isProcessZero: false,
                    hasNativeDepth: hasDepth,
                    styles3Unlocked: s3Unlocked,
                    styles3Note: s3Note,
                    metadata: meta,
                    saveToSystemPhotos: st.saveToSystemPhotos
                )
                let depthTag = wantsPortrait ? (hasDepth ? " · Depth" : " · No Depth") : ""
                let s3Tag = s3Unlocked ? " · S3" : ""
                let warnTag = saved.photosWarning != nil ? " (vault)" : ""
                showToast("Saved \(mode.rawValue)\(depthTag)\(s3Tag)\(warnTag)")
                CamHaptics.success()
                return
            }

            // Software imaging pipeline (Dual Exposure, Style, Skin, HDR+ fusion, 0-Process RAW, Crop)
            let sourceCI: CIImage?
            if let fused = hdrFusedCI {
                sourceCI = fused
            } else if let raw = captured.rawDNGData {
                sourceCI = rawZeroEngine.developZeroProcess(
                    data: raw,
                    lensCorrection: recipe.lensCorrectionEnabled
                ) ?? captured.processedData.flatMap { CIImage(data: $0, options: [.applyOrientationProperty: true]) }
            } else {
                sourceCI = captured.processedData.flatMap { CIImage(data: $0, options: [.applyOrientationProperty: true]) }
            }
            guard let inputCI = sourceCI else { throw CaptureError.noImageData }

            // Build upright skin mask (only when skin smoothing is active!)
            var skinMask = captured.skinMatteCIImage
            if recipe.skin.hasActiveEffect, let srcCG = renderer.renderToCGImage(inputCI) {
                let regions = skinMaskEngine.buildSkinRegions(
                    for: srcCG,
                    semanticSkinMatte: captured.skinMatteCIImage,
                    includePersonSegmentation: false,
                    renderer: renderer
                )
                skinMask = regions.skinMask ?? skinMask
            }

            let finalCI = pipeline.process(
                inputCI,
                recipe: recipe,
                skinMask: skinMask,
                aspectRatio: needsAspectCrop ? st.aspectRatio : nil,
                renderer: renderer,
                isLivePreview: false
            )

            // Preserve native EXIF-oriented depth & portrait matte whenever geometry wasn't altered!
            let geometryChanged = (hdrFusedCI != nil) || needsAspectCrop
            let embedDepth = wantsPortrait && !geometryChanged && captured.depthData != nil
            let outputFormat: CaptureFormat = (captured.formatUsed == .jpeg) ? .jpeg : .heif

            guard let finalCG = renderer.renderToCGImage(finalCI),
                  var finalData = CaptureEngine.encodeImage(
                      finalCG,
                      as: outputFormat,
                      metadata: captured.metadata,
                      depthData: embedDepth ? captured.depthData : nil,
                      portraitEffectsMatte: embedDepth ? captured.portraitEffectsMatte : nil
                  ) else {
                throw CaptureError.encodingFailed
            }

            var s3Unlocked = false
            var s3Note: String? = nil
            if wantsStyles3 && outputFormat == .heif {
                // Direct HEIC patch preserves embedded depth when present; otherwise re-encode cleanly with normalized EXIF.
                if let direct = try? styles3Bridge.unlockStyles3(heicData: finalData, analyzePhoto: true, detectPeople: true, allowSDR: true) {
                    finalData = direct.data
                    s3Unlocked = true
                    s3Note = direct.textureSummary
                    lastStyles3Status = "OK (\(direct.modeLabel))"
                } else if let converted = try? styles3Bridge.unlockStyles3FromImage(finalCI, renderer: renderer, metadata: captured.metadata, detectPeople: true) {
                    finalData = converted.data
                    s3Unlocked = true
                    s3Note = converted.textureSummary
                    lastStyles3Status = "OK (\(converted.modeLabel))"
                } else {
                    lastStyles3Status = "S3 skipped"
                }
            }

            let meta = RAWZeroEngine.inspectMetadata(data: originalData)
            let saved = try await library.saveCapture(
                renderedData: finalData,
                originalData: originalData,
                rawData: captured.rawDNGData,
                format: captured.formatUsed,
                livePhotoMovieURL: captured.livePhotoMovieURL,
                lensLabel: lensLabel,
                modeLabel: mode.rawValue,
                isProcessZero: wantsZero,
                hasNativeDepth: embedDepth,
                styles3Unlocked: s3Unlocked,
                styles3Note: s3Note,
                metadata: meta,
                saveToSystemPhotos: st.saveToSystemPhotos
            )
            let rawTag = (captured.rawDNGData != nil) ? " DNG+HEIF" : ""
            let depthTag = wantsPortrait ? (embedDepth ? " · Depth" : " · No Depth") : ""
            let s3Tag = s3Unlocked ? " · S3" : ""
            let warnTag = saved.photosWarning != nil ? " (vault)" : ""
            showToast("Saved \(mode.rawValue)\(rawTag)\(hdrLabel)\(depthTag)\(s3Tag)\(warnTag)")
            CamHaptics.success()
        } catch {
            CamHaptics.error()
            showToast("Capture failed: \(error.localizedDescription)")
        }
    }

    private func applyStyles3ToHEIC(_ data: Data) async -> (data: Data, unlocked: Bool, note: String?) {
        let bridge = self.styles3Bridge
        let outcome = await Task.detached(priority: .userInitiated) { () -> (Data, Bool, String, String?) in
            do {
                let res = try bridge.unlockStyles3(heicData: data, analyzePhoto: true, detectPeople: true, allowSDR: true)
                return (res.data, true, "OK (\(res.modeLabel))", res.textureSummary)
            } catch {
                return (data, false, "S3 err: \(error.localizedDescription)", error.localizedDescription)
            }
        }.value
        lastStyles3Status = outcome.2
        return (outcome.0, outcome.1, outcome.3)
    }

    public func showToast(_ message: String) {
        withAnimation(.spring(response: 0.28)) {
            statusToast = message
        }
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                self?.statusToast = nil
            }
        }
    }
}
