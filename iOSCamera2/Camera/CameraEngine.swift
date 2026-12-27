import Foundation
import AVFoundation
import CoreImage
import CoreMedia
import Combine
import UIKit

@MainActor
public final class CameraEngine: NSObject, ObservableObject {
    // MARK: Published State (excluding high-frequency telemetry — see `telemetry`!)
    @Published public private(set) var isRunning = false
    @Published public private(set) var isAuthorized = false
    @Published public private(set) var authorizationMessage: String? = nil
    @Published public private(set) var capabilityReport: DeviceCapabilityReport = .placeholder
    @Published public private(set) var activeLens: LensDescriptor?
    @Published public private(set) var activeCameraName: String = "24mm Main"
    @Published public private(set) var activePosition: AVCaptureDevice.Position = .back
    @Published public private(set) var activeIsMirrored: Bool = false
    @Published public private(set) var activeDepthAvailable: Bool = false
    @Published public private(set) var activePreviewImageSize: CGSize = CGSize(width: 3, height: 4)
    @Published public private(set) var frontMaxNativeMegapixels: Int = 12
    @Published public private(set) var frontSupportsSmartFraming: Bool = false
    @Published public private(set) var zoomFactor: CGFloat = 1.0
    @Published public private(set) var minZoomFactor: CGFloat = 1.0
    @Published public private(set) var maxZoomFactor: CGFloat = 10.0

    @Published public private(set) var minISO: Float = 32
    @Published public private(set) var maxISO: Float = 3200
    @Published public private(set) var minShutterSeconds: Double = 1.0 / 12000.0
    @Published public private(set) var maxShutterSeconds: Double = 1.0
    @Published public private(set) var exposureBias: Float = 0.0
    @Published public private(set) var minExposureBias: Float = -3.0
    @Published public private(set) var maxExposureBias: Float = 3.0
    @Published public private(set) var whiteBalanceKelvin: Double = 5500
    @Published public private(set) var exposureMode: ExposureModeOption = .auto
    @Published public private(set) var whiteBalancePreset: WhiteBalancePreset = .auto
    @Published public private(set) var isManualFocusActive = false
    @Published public private(set) var isAELocked = false
    @Published public private(set) var isAFLocked = false
    @Published public private(set) var flashMode: FlashMode = .off

    // Normalized [0, 1] reticle points
    @Published public var focusPoint: CGPoint? = nil
    @Published public var exposurePoint: CGPoint? = nil

    // Dedicated throttled telemetry object (6 Hz max, paused when Pro drawer is closed)
    public let telemetry = CameraTelemetry(maxUpdateHz: 6.0)

    // AVFoundation graph
    public let session = AVCaptureSession()
    public let photoOutput = AVCapturePhotoOutput()
    public let videoDataOutput = AVCaptureVideoDataOutput()
    public let sessionQueue = DispatchQueue(label: "com.mindgrind.ioscamera2.session", qos: .userInitiated)
    public let videoDataQueue = DispatchQueue(label: "com.mindgrind.ioscamera2.videodata", qos: .userInteractive)

    // Main-actor RotationCoordinator owner (Apple contract: create & observe on @MainActor!)
    private let rotationManager = RotationManager()

    // Lock-protected callback & state boxes (zero data races with videoDataQueue!)
    private final class FrameCallbackBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable (CVPixelBuffer, CMTime) -> Void)?
        private var liveProcessingEnabled = false
        private var droppedFrameCounter = 0

        func setHandler(_ fn: (@Sendable (CVPixelBuffer, CMTime) -> Void)?) {
            lock.lock(); handler = fn; lock.unlock()
        }
        func setLiveEnabled(_ enabled: Bool) {
            lock.lock(); liveProcessingEnabled = enabled; lock.unlock()
        }
        func isLiveEnabled() -> Bool {
            lock.lock(); defer { lock.unlock() }; return liveProcessingEnabled
        }
        func invoke(_ buffer: CVPixelBuffer, pts: CMTime) {
            lock.lock()
            let fn = liveProcessingEnabled ? handler : nil
            lock.unlock()
            fn?(buffer, pts)
        }
        func incrementDropCount() -> Int {
            lock.lock()
            droppedFrameCounter += 1
            let count = droppedFrameCounter
            lock.unlock()
            return count
        }
    }
    private let frameBox = FrameCallbackBox()

    public var onLiveVideoFrame: (@Sendable (CVPixelBuffer, CMTime) -> Void)? {
        didSet { frameBox.setHandler(onLiveVideoFrame) }
    }

    nonisolated public var isLiveFrameProcessingEnabled: Bool {
        get { frameBox.isLiveEnabled() }
        set { frameBox.setLiveEnabled(newValue) }
    }

    /// Bound strictly on @MainActor so RotationCoordinator is always created on the main thread.
    public weak var attachedPreviewLayer: AVCaptureVideoPreviewLayer? {
        didSet {
            rebuildRotationCoordinatorOnMain()
        }
    }

    private var activeInput: AVCaptureDeviceInput?
    private var currentDevice: AVCaptureDevice?
    private var isConfigured = false
    private var isSuspended = false
    private var activeDepthRequested = false
    private var requestedLensID: String?
    private var currentMirrorFront = true
    private var smartFramingEnabled = false
    private var currentRotationAngle: CGFloat = 90.0
    private var currentIsMirrored = false
    private var targetExposureMode: ExposureModeOption = .auto
    private var targetAspectRatio: AspectRatioOption = .fourThree

    private var telemetryObservers: [NSKeyValueObservation] = []
    private var smartFramingObserver: NSKeyValueObservation?
    private weak var smartFramingDevice: AVCaptureDevice?
    private var sessionObservers: [NSObjectProtocol] = []

    public override init() {
        super.init()
        installLifecycleObservers()
        // Off-main startup capability probe so app launch never blocks waiting on temporary AVCaptureSessions!
        Task.detached(priority: .utility) { [weak self] in
            let report = CapabilityManager.shared.probeCapabilities()
            await MainActor.run { [weak self] in
                guard let self, self.capabilityReport.availableLenses.isEmpty else { return }
                self.capabilityReport = report
            }
        }
    }

    deinit {
        for obs in sessionObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        sessionObservers.removeAll()
        telemetryObservers.removeAll()
        smartFramingObserver?.invalidate()
    }

    private func installLifecycleObservers() {
        let nc = NotificationCenter.default
        let inter = nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.isRunning = false }
        }
        let ended = nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            let running = self.session.isRunning
            Task { @MainActor [weak self] in self?.isRunning = running }
        }
        let rtErr = nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let desc = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "Unknown camera error"
            CamLogger.camera.error("AVCaptureSession runtime error: \(desc)")
            Task { @MainActor [weak self] in self?.isRunning = false }
        }
        sessionObservers = [inter, ended, rtErr]
    }

    // MARK: Startup & Lifecycle

    public func requestPermissionsAndStart(mirrorFront: Bool, smartFraming: Bool, aspectRatio: AspectRatioOption) async {
        currentMirrorFront = mirrorFront
        smartFramingEnabled = smartFraming
        targetAspectRatio = aspectRatio

        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            isAuthorized = true
            startSession()
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            isAuthorized = granted
            if granted {
                startSession()
            } else {
                authorizationMessage = "Camera access denied. Enable it in Settings → Privacy → Camera."
            }
        default:
            isAuthorized = false
            authorizationMessage = "Camera access denied. Enable it in Settings → Privacy → Camera."
        }
    }

    public func startSession() {
        let mirror = currentMirrorFront
        let smart = smartFramingEnabled
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentMirrorFront = mirror
            self.smartFramingEnabled = smart
            if !self.isConfigured {
                self.configureSessionLocked(position: .back, lensID: nil)
            }
            if !self.isSuspended && !self.session.isRunning {
                self.session.startRunning()
            }
            let running = self.session.isRunning
            let activeID = self.currentDevice?.uniqueID
            let report = CapabilityManager.shared.probeCapabilities(
                photoOutput: self.photoOutput,
                activeDeviceUniqueID: activeID
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRunning = running
                self.capabilityReport = report
                self.rebuildRotationCoordinatorOnMain()
            }
        }
    }

    public func setSuspended(_ suspended: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.isSuspended = suspended
            if suspended {
                if self.session.isRunning { self.session.stopRunning() }
                Task { @MainActor [weak self] in self?.isRunning = false }
            } else if self.isConfigured && !self.session.isRunning {
                self.session.startRunning()
                let running = self.session.isRunning
                Task { @MainActor [weak self] in self?.isRunning = running }
            }
        }
    }

    /// Switches seamlessly between native depth-capable Portrait cameras and standard Photo / 0-Process cameras.
    public func setPortraitDepthEnabled(_ enabled: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, self.activeDepthRequested != enabled else { return }
            self.activeDepthRequested = enabled
            let pos = self.currentDevice?.position ?? .back
            self.configureSessionLocked(position: pos, lensID: self.requestedLensID)
        }
    }

    // MARK: Session Configuration (Serial Queue Only)

    private func configureSessionLocked(position: AVCaptureDevice.Position, lensID: String?) {
        requestedLensID = lensID
        session.beginConfiguration()
        var ok = false
        defer {
            session.commitConfiguration()
            isConfigured = ok
        }

        session.sessionPreset = .photo
        stopSmartFramingLocked()
        telemetryObservers.removeAll()

        if let existing = activeInput {
            session.removeInput(existing)
            activeInput = nil
        }

        guard let device = selectDevice(position: position, lensID: lensID),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            CamLogger.camera.error("Unable to select/attach camera for position \(position.rawValue)")
            return
        }
        session.addInput(input)
        activeInput = input
        currentDevice = device

        selectBestPhotoFormatLocked(for: device)

        // Photo output setup order per Apple contract: Responsive capture BEFORE Fast capture prioritization.
        if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
        }
        photoOutput.maxPhotoQualityPrioritization = .quality
        photoOutput.isAppleProRAWEnabled = photoOutput.isAppleProRAWSupported
        photoOutput.isLivePhotoCaptureEnabled = photoOutput.isLivePhotoCaptureSupported

        let canDeliverDepth = activeDepthRequested && photoOutput.isDepthDataDeliverySupported
        photoOutput.isDepthDataDeliveryEnabled = canDeliverDepth
        let canDeliverPortraitMatte = canDeliverDepth && photoOutput.isPortraitEffectsMatteDeliverySupported
        photoOutput.isPortraitEffectsMatteDeliveryEnabled = canDeliverPortraitMatte
        photoOutput.isAutoDeferredPhotoDeliveryEnabled = false
        photoOutput.isResponsiveCaptureEnabled = photoOutput.isResponsiveCaptureSupported
        photoOutput.isFastCapturePrioritizationEnabled = photoOutput.isFastCapturePrioritizationSupported
        // Apple contract: semantic segmentation mattes require BOTH depth and portrait matte delivery enabled.
        photoOutput.enabledSemanticSegmentationMatteTypes = canDeliverPortraitMatte
            ? photoOutput.availableSemanticSegmentationMatteTypes
            : []

        if !session.outputs.contains(videoDataOutput), session.canAddOutput(videoDataOutput) {
            session.addOutput(videoDataOutput)
            videoDataOutput.alwaysDiscardsLateVideoFrames = true
            videoDataOutput.setSampleBufferDelegate(self, queue: videoDataQueue)
        }
        let chosenPix = CapabilityManager.preferredPixelFormat(from: videoDataOutput.availableVideoPixelFormatTypes)
        videoDataOutput.videoSettings = [kCVPixelFormatBufferKey: chosenPix]

        // Reset zoom cleanly to base uncropped FOV on camera switch.
        do {
            try device.lockForConfiguration()
            device.cancelVideoZoomRamp()
            device.videoZoomFactor = max(1.0, device.minAvailableVideoZoomFactor)
            device.unlockForConfiguration()
        } catch {
            CamLogger.camera.error("Zoom reset failed: \(error.localizedDescription)")
        }

        // Sync maxPhotoDimensions strictly from activeFormat.
        let maxDim = CapabilityManager.activeFormatMaxPhotoDimensions(for: device)
        if maxDim.width > 0 && maxDim.height > 0 {
            photoOutput.maxPhotoDimensions = maxDim
        }

        // Preserve user's dynamic aspect ratio on square Center Stage sensors (iOS 26+).
        applyDynamicAspectRatioLocked(device: device, option: targetAspectRatio)

        // Configure Smart Framing monitor BEFORE startRunning() per Apple's contract.
        configureSmartFramingLocked(for: device, enabled: smartFramingEnabled)
        observeDeviceTelemetryLocked(device)

        ok = (activeInput != nil && session.outputs.contains(photoOutput) && session.outputs.contains(videoDataOutput))
        publishDeviceMetadata(device, depthAvailable: canDeliverDepth)

        // Build/refresh RotationCoordinator strictly on @MainActor!
        Task { @MainActor [weak self] in
            self?.rebuildRotationCoordinatorOnMain()
        }
    }

    private var kCVPixelFormatBufferKey: String {
        kCVPixelBufferPixelFormatTypeKey as String
    }

    /// Selects the highest-resolution photo format matching active constraints:
    /// - When Portrait depth is requested: strictly filters to formats with `!supportedDepthDataFormats.isEmpty`
    ///   AND assigns `device.activeDepthDataFormat`.
    /// - When Smart Framing is enabled on iOS 26+: prioritizes formats where `isSmartFramingSupported == true`.
    private func selectBestPhotoFormatLocked(for device: AVCaptureDevice) {
        let depthFormats = device.formats.filter { !$0.supportedDepthDataFormats.isEmpty }
        var candidates: [AVCaptureDevice.Format] = (activeDepthRequested && !depthFormats.isEmpty)
            ? depthFormats
            : device.formats

        if #available(iOS 26.0, *), smartFramingEnabled && !activeDepthRequested {
            let smartCandidates = candidates.filter { $0.isSmartFramingSupported }
            if !smartCandidates.isEmpty {
                candidates = smartCandidates
            }
        }

        var bestFormat: AVCaptureDevice.Format?
        var bestPhotoPixels: Int64 = 0
        var bestVideoPixels: Int64 = 0
        var bestHasDynamicRatio = false
        var bestHasSmartFraming = false

        for format in candidates {
            let maxDim = format.supportedMaxPhotoDimensions.max {
                Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
            }
            let photoPixels = Int64(maxDim?.width ?? 0) * Int64(maxDim?.height ?? 0)
            let videoDim = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let videoPixels = Int64(videoDim.width) * Int64(videoDim.height)
            var hasDynamicRatio = false
            var hasSmartFraming = false
            if #available(iOS 26.0, *) {
                hasDynamicRatio = !format.supportedDynamicAspectRatios.isEmpty
                hasSmartFraming = format.isSmartFramingSupported
            }

            let better: Bool
            if smartFramingEnabled && hasSmartFraming != bestHasSmartFraming {
                better = hasSmartFraming
            } else if photoPixels != bestPhotoPixels {
                better = photoPixels > bestPhotoPixels
            } else if hasDynamicRatio != bestHasDynamicRatio {
                better = hasDynamicRatio
            } else {
                better = videoPixels > bestVideoPixels
            }
            if better {
                bestFormat = format
                bestPhotoPixels = photoPixels
                bestVideoPixels = videoPixels
                bestHasDynamicRatio = hasDynamicRatio
                bestHasSmartFraming = hasSmartFraming
            }
        }
        guard let bestFormat else { return }

        let chosenDepth = activeDepthRequested
            ? bestFormat.supportedDepthDataFormats.max {
                let a = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                let b = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
                return Int64(a.width) * Int64(a.height) < Int64(b.width) * Int64(b.height)
            }
            : nil

        do {
            try device.lockForConfiguration()
            device.activeFormat = bestFormat
            device.activeDepthDataFormat = chosenDepth
            device.unlockForConfiguration()
            if activeDepthRequested && chosenDepth == nil {
                CamLogger.camera.warning("Portrait depth requested, but no compatible depth format found on \(device.localizedName).")
            }
        } catch {
            CamLogger.camera.error("Unable to apply photo/depth format: \(error.localizedDescription)")
        }
    }

    private func selectDevice(position: AVCaptureDevice.Position, lensID: String?) -> AVCaptureDevice? {
        if let lensID {
            let cleanID = lensID.replacingOccurrences(of: "_2x_crop", with: "").replacingOccurrences(of: "_8x_crop", with: "")
            if let exact = AVCaptureDevice(uniqueID: cleanID) {
                if !activeDepthRequested || CapabilityManager.deviceSupportsDepth(exact) {
                    return exact
                }
                CamLogger.camera.warning("Selected lens lacks depth format; switching to depth-capable camera for Portrait.")
            }
        }
        if activeDepthRequested, let depthDev = preferredDepthDevice(position: position) {
            return depthDev
        }
        if position == .front {
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    private func preferredDepthDevice(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        if position == .front {
            if let td = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front),
               CapabilityManager.deviceSupportsDepth(td) {
                return td
            }
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInTrueDepthCamera, .builtInWideAngleCamera],
                mediaType: .video,
                position: .front
            )
            return discovery.devices.first(where: CapabilityManager.deviceSupportsDepth)
        }
        let rearTypes: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInLiDARDepthCamera
        ]
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: rearTypes, mediaType: .video, position: .back)
        for type in rearTypes {
            if let dev = discovery.devices.first(where: { $0.deviceType == type && CapabilityManager.deviceSupportsDepth($0) }) {
                return dev
            }
        }
        return nil
    }

    // MARK: Rotation Coordinator (@MainActor)

    private func rebuildRotationCoordinatorOnMain() {
        let layer = attachedPreviewLayer
        let mirror = currentMirrorFront
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.rotationManager.configure(device: device, previewLayer: layer, mirrorFront: mirror) { [weak self] captureAngle, isMirrored in
                    guard let self else { return }
                    self.sessionQueue.async { [weak self] in
                        guard let self else { return }
                        self.currentRotationAngle = captureAngle
                        self.currentIsMirrored = isMirrored
                        if let conn = self.videoDataOutput.connection(with: .video) {
                            if conn.isVideoRotationAngleSupported(captureAngle) { conn.videoRotationAngle = captureAngle }
                            if conn.isVideoMirroringSupported { conn.isVideoMirrored = isMirrored }
                        }
                        if let pConn = self.photoOutput.connection(with: .video) {
                            if pConn.isVideoRotationAngleSupported(captureAngle) { pConn.videoRotationAngle = captureAngle }
                            if pConn.isVideoMirroringSupported { pConn.isVideoMirrored = isMirrored }
                        }
                        if let dev = self.currentDevice {
                            self.publishDeviceMetadata(dev, depthAvailable: self.activeDepthRequested && self.photoOutput.isDepthDataDeliveryEnabled)
                        }
                    }
                    Task { @MainActor [weak self] in
                        self?.activeIsMirrored = isMirrored
                    }
                }
            }
        }
    }

    // MARK: Preferences & Dynamic Aspect Ratio

    public func setAspectRatio(_ option: AspectRatioOption) {
        targetAspectRatio = option
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            self.applyDynamicAspectRatioLocked(device: device, option: option)
            self.publishDeviceMetadata(device, depthAvailable: self.activeDepthRequested && self.photoOutput.isDepthDataDeliveryEnabled)
        }
    }

    private func applyDynamicAspectRatioLocked(device: AVCaptureDevice, option: AspectRatioOption) {
        guard #available(iOS 26.0, *) else { return }
        let supported = device.activeFormat.supportedDynamicAspectRatios
        guard !supported.isEmpty else { return }
        let desired: AVCaptureDevice.AspectRatio
        switch option {
        case .oneOne: desired = .ratio1x1
        case .fourThree: desired = .ratio3x4
        case .sixteenNine: desired = .ratio9x16
        }
        let chosen = supported.contains(desired) ? desired : (supported.first ?? desired)
        do {
            try device.lockForConfiguration()
            device.setDynamicAspectRatio(chosen, completionHandler: nil)
            device.unlockForConfiguration()
        } catch {
            CamLogger.camera.error("Dynamic aspect ratio error: \(error.localizedDescription)")
        }
    }

    public func setMirrorFrontCamera(_ mirror: Bool) {
        currentMirrorFront = mirror
        let isFront = (activePosition == .front)
        rotationManager.updateMirroring(mirror, isFrontCamera: isFront)
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            let m = (device.position == .front) && mirror
            self.currentIsMirrored = m
            if let conn = self.videoDataOutput.connection(with: .video), conn.isVideoMirroringSupported {
                conn.isVideoMirrored = m
            }
            if let pConn = self.photoOutput.connection(with: .video), pConn.isVideoMirroringSupported {
                pConn.isVideoMirrored = m
            }
            Task { @MainActor [weak self] in self?.activeIsMirrored = m }
        }
    }

    public func setSmartFramingEnabled(_ enabled: Bool) {
        smartFramingEnabled = enabled
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.smartFramingEnabled = enabled
            guard let device = self.currentDevice else { return }
            self.session.beginConfiguration()
            self.selectBestPhotoFormatLocked(for: device)
            let maxDim = CapabilityManager.activeFormatMaxPhotoDimensions(for: device)
            if maxDim.width > 0 { self.photoOutput.maxPhotoDimensions = maxDim }
            self.session.commitConfiguration()
            self.configureSmartFramingLocked(for: device, enabled: enabled)
            self.publishDeviceMetadata(device, depthAvailable: self.activeDepthRequested && self.photoOutput.isDepthDataDeliveryEnabled)
        }
    }

    private func stopSmartFramingLocked() {
        smartFramingObserver?.invalidate()
        smartFramingObserver = nil
        if #available(iOS 26.0, *), let old = smartFramingDevice, let mon = old.smartFramingMonitor {
            if (try? old.lockForConfiguration()) != nil {
                mon.stopMonitoring()
                old.unlockForConfiguration()
            }
        }
        smartFramingDevice = nil
    }

    private func configureSmartFramingLocked(for device: AVCaptureDevice, enabled: Bool) {
        stopSmartFramingLocked()
        guard #available(iOS 26.0, *),
              let monitor = device.smartFramingMonitor,
              !monitor.supportedFramings.isEmpty else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if enabled {
                monitor.enabledFramings = monitor.supportedFramings
                try monitor.startMonitoring()
                smartFramingDevice = device
                smartFramingObserver = monitor.observe(\.recommendedFraming, options: [.new]) { [weak self, weak device] mon, _ in
                    guard let self, let targetDev = device, let rec = mon.recommendedFraming else { return }
                    self.sessionQueue.async {
                        guard let dev = self.currentDevice, dev === targetDev, self.smartFramingDevice === targetDev else { return }
                        do {
                            try dev.lockForConfiguration()
                            defer { dev.unlockForConfiguration() }
                            if dev.activeFormat.supportedDynamicAspectRatios.contains(rec.aspectRatio) {
                                dev.setDynamicAspectRatio(rec.aspectRatio, completionHandler: nil)
                            }
                            let z = CameraMath.clamp(CGFloat(rec.zoomFactor), min: dev.minAvailableVideoZoomFactor, max: dev.maxAvailableVideoZoomFactor)
                            dev.ramp(toVideoZoomFactor: z, withRate: 6.0)
                            Task { @MainActor [weak self] in self?.zoomFactor = z }
                        } catch {
                            CamLogger.camera.error("Smart framing apply error: \(error.localizedDescription)")
                        }
                    }
                }
            } else {
                monitor.stopMonitoring()
            }
        } catch {
            CamLogger.camera.error("Smart framing error: \(error.localizedDescription)")
        }
    }

    // MARK: Telemetry (Throttled to 6 Hz, published only when Pro drawer is open!)

    private func observeDeviceTelemetryLocked(_ device: AVCaptureDevice) {
        telemetryObservers.removeAll()
        telemetryObservers.append(
            device.observe(\.iso, options: [.new]) { [weak self] dev, _ in
                let iso = dev.iso
                Task { @MainActor [weak self] in self?.telemetry.ingest(iso: iso) }
            }
        )
        telemetryObservers.append(
            device.observe(\.exposureDuration, options: [.new]) { [weak self] dev, _ in
                let sec = CMTimeGetSeconds(dev.exposureDuration)
                Task { @MainActor [weak self] in self?.telemetry.ingest(shutter: sec) }
            }
        )
        telemetryObservers.append(
            device.observe(\.lensPosition, options: [.new]) { [weak self] dev, _ in
                let pos = dev.lensPosition
                Task { @MainActor [weak self] in self?.telemetry.ingest(lensPosition: pos) }
            }
        )
    }

    private func publishDeviceMetadata(_ device: AVCaptureDevice, depthAvailable: Bool) {
        let minIso = device.activeFormat.minISO
        let maxIso = device.activeFormat.maxISO
        let minDur = max(1.0 / 64000.0, CMTimeGetSeconds(device.activeFormat.minExposureDuration))
        let maxDur = min(2.0, CMTimeGetSeconds(device.activeFormat.maxExposureDuration))
        let minBias = device.minExposureTargetBias
        let maxBias = device.maxExposureTargetBias
        let minZ = device.minAvailableVideoZoomFactor
        let maxZ = min(device.maxAvailableVideoZoomFactor, 25.0)
        let curZ = device.videoZoomFactor
        let name = device.localizedName
        let pos = device.position
        let maxDim = CapabilityManager.maxPhotoDimensions(for: device)
        let mp = max(12, Int((Double(maxDim.width) * Double(maxDim.height) / 1_000_000.0).rounded()))
        let vDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let rawSize = CGSize(width: CGFloat(vDims.width), height: CGFloat(vDims.height))
        let snapped = (Int((currentRotationAngle / 90.0).rounded()) * 90 % 360 + 360) % 360
        let orientedSize = (snapped == 90 || snapped == 270)
            ? CGSize(width: rawSize.height, height: rawSize.width)
            : rawSize

        // Only advertise Smart Framing when the active monitor actually exposes supported framings!
        var smartOk = false
        if #available(iOS 26.0, *) {
            smartOk = !(device.smartFramingMonitor?.supportedFramings.isEmpty ?? true)
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.activePosition = pos
            self.activeCameraName = name
            self.activeDepthAvailable = depthAvailable
            self.activePreviewImageSize = orientedSize
            self.minISO = minIso
            self.maxISO = maxIso
            self.minShutterSeconds = minDur
            self.maxShutterSeconds = maxDur
            self.minExposureBias = minBias
            self.maxExposureBias = maxBias
            self.minZoomFactor = minZ
            self.maxZoomFactor = maxZ
            self.zoomFactor = curZ
            if pos == .front {
                self.frontMaxNativeMegapixels = mp
                self.frontSupportsSmartFraming = smartOk
            }
        }
    }

    // MARK: Lens Switching & Zoom

    public func selectLens(_ lens: LensDescriptor) {
        CamHaptics.detent()
        activeLens = lens
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let physicalID = lens.id.replacingOccurrences(of: "_2x_crop", with: "").replacingOccurrences(of: "_8x_crop", with: "")
            if self.currentDevice?.uniqueID != physicalID {
                self.configureSessionLocked(position: lens.position, lensID: lens.id)
            }
            guard let device = self.currentDevice else { return }
            let z = CameraMath.clamp(lens.zoomFactor, min: device.minAvailableVideoZoomFactor, max: device.maxAvailableVideoZoomFactor)
            do {
                try device.lockForConfiguration()
                device.cancelVideoZoomRamp()
                device.videoZoomFactor = z
                device.unlockForConfiguration()
                Task { @MainActor [weak self] in self?.zoomFactor = z }
            } catch {
                CamLogger.camera.error("Lens zoom error: \(error.localizedDescription)")
            }
        }
    }

    public func toggleFrontRearCamera() {
        CamHaptics.detent()
        let nextPos: AVCaptureDevice.Position = (activePosition == .back) ? .front : .back
        activeLens = nil
        sessionQueue.async { [weak self] in
            self?.configureSessionLocked(position: nextPos, lensID: nil)
        }
    }

    public func setZoomFactor(_ factor: CGFloat, animated: Bool = false) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            let clamped = CameraMath.clamp(factor, min: device.minAvailableVideoZoomFactor, max: min(device.maxAvailableVideoZoomFactor, 25.0))
            do {
                try device.lockForConfiguration()
                if animated {
                    device.ramp(toVideoZoomFactor: clamped, withRate: 14.0)
                } else {
                    device.cancelVideoZoomRamp()
                    device.videoZoomFactor = clamped
                }
                device.unlockForConfiguration()
                Task { @MainActor [weak self] in self?.zoomFactor = clamped }
            } catch {
                CamLogger.camera.error("Zoom error: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Exposure, Focus, WB, Flash (Respects Manual Mode!)

    public func setExposureMode(_ mode: ExposureModeOption) {
        exposureMode = mode
        targetExposureMode = mode
        if mode == .auto { isAELocked = false }
        applyManualExposure(iso: telemetry.iso, shutterSeconds: telemetry.shutterSeconds)
    }

    public func applyManualExposure(iso: Float, shutterSeconds: Double) {
        let mode = exposureMode
        targetExposureMode = mode
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            let clampedISO = CameraMath.clamp(iso, min: device.activeFormat.minISO, max: device.activeFormat.maxISO)
            let clampedDur = CameraMath.clamp(
                shutterSeconds,
                min: CMTimeGetSeconds(device.activeFormat.minExposureDuration),
                max: CMTimeGetSeconds(device.activeFormat.maxExposureDuration)
            )
            let cmDur = CMTimeMakeWithSeconds(clampedDur, preferredTimescale: 1_000_000)
            do {
                try device.lockForConfiguration()
                switch self.targetExposureMode {
                case .auto:
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                case .manual:
                    if device.isExposureModeSupported(.custom) {
                        device.setExposureModeCustom(duration: cmDur, iso: clampedISO)
                    }
                case .shutterPriority:
                    if device.isExposureModeSupported(.custom) {
                        device.setExposureModeCustom(duration: cmDur, iso: AVCaptureDevice.currentISO)
                    }
                case .isoPriority:
                    if device.isExposureModeSupported(.custom) {
                        device.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration, iso: clampedISO)
                    }
                }
                device.unlockForConfiguration()
            } catch {
                CamLogger.camera.error("Exposure config error: \(error.localizedDescription)")
            }
        }
    }

    public func setExposureBias(_ ev: Float) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            let clamped = CameraMath.clamp(ev, min: device.minExposureTargetBias, max: device.maxExposureTargetBias)
            do {
                try device.lockForConfiguration()
                device.setExposureTargetBias(clamped)
                device.unlockForConfiguration()
                Task { @MainActor [weak self] in self?.exposureBias = clamped }
            } catch {
                CamLogger.camera.error("EV bias error: \(error.localizedDescription)")
            }
        }
    }

    public func setManualFocus(lensPosition: Float) {
        isManualFocusActive = true
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice,
                  device.isFocusModeSupported(.locked),
                  device.isLockingFocusWithCustomLensPositionSupported else { return }
            let clamped = CameraMath.clamp(lensPosition, min: 0.0, max: 1.0)
            do {
                try device.lockForConfiguration()
                device.setFocusModeLocked(lensPosition: clamped)
                device.unlockForConfiguration()
                Task { @MainActor [weak self] in self?.telemetry.ingest(lensPosition: clamped) }
            } catch {
                CamLogger.camera.error("Manual focus error: \(error.localizedDescription)")
            }
        }
    }

    public func setAutoFocus() {
        isManualFocusActive = false
        isAFLocked = false
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                device.unlockForConfiguration()
            } catch {
                CamLogger.camera.error("AF reset error: \(error.localizedDescription)")
            }
        }
    }

    /// Bug fix #1: Tap-to-focus NEVER overrides Manual / Shutter / ISO exposure mode!
    public func handleTapToFocus(at normPoint: CGPoint) {
        setSeparateFocusPoint(normPoint, lock: false)
        if !exposureMode.locksExposureFromTap {
            setSeparateExposurePoint(normPoint, lock: false)
        }
    }

    public func setSeparateFocusPoint(_ point: CGPoint, lock: Bool = false) {
        focusPoint = point
        isAFLocked = lock
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice,
                  device.isFocusPointOfInterestSupported else { return }
            let devPt = CameraMath.devicePointForViewPoint(
                point,
                rotationAngle: self.currentRotationAngle,
                isMirrored: self.currentIsMirrored
            )
            do {
                try device.lockForConfiguration()
                device.focusPointOfInterest = devPt
                if lock && device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                } else if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                device.unlockForConfiguration()
            } catch {
                CamLogger.camera.error("Focus POI error: \(error.localizedDescription)")
            }
        }
    }

    public func setSeparateExposurePoint(_ point: CGPoint, lock: Bool = false) {
        // Double guard on both MainActor and sessionQueue so Manual exposure is never clobbered.
        guard !exposureMode.locksExposureFromTap else { return }
        exposurePoint = point
        isAELocked = lock
        sessionQueue.async { [weak self] in
            guard let self,
                  !self.targetExposureMode.locksExposureFromTap,
                  let device = self.currentDevice,
                  device.isExposurePointOfInterestSupported else { return }
            let devPt = CameraMath.devicePointForViewPoint(
                point,
                rotationAngle: self.currentRotationAngle,
                isMirrored: self.currentIsMirrored
            )
            do {
                try device.lockForConfiguration()
                device.exposurePointOfInterest = devPt
                if lock && device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                } else if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                } else if device.isExposureModeSupported(.autoExpose) {
                    device.exposureMode = .autoExpose
                }
                device.unlockForConfiguration()
            } catch {
                CamLogger.camera.error("Exposure POI error: \(error.localizedDescription)")
            }
        }
    }

    public func setWhiteBalance(preset: WhiteBalancePreset, kelvin: Double? = nil) {
        whiteBalancePreset = preset
        let k = kelvin ?? preset.kelvin
        whiteBalanceKelvin = k
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                if preset == .auto {
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                        device.whiteBalanceMode = .continuousAutoWhiteBalance
                    }
                } else if device.isWhiteBalanceModeSupported(.locked) {
                    let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                        temperature: Float(CameraMath.clamp(k, min: 2000, max: 10000)),
                        tint: 0
                    )
                    let raw = device.deviceWhiteBalanceGains(for: tt)
                    let maxG = device.maxWhiteBalanceGain
                    let gains = AVCaptureDevice.WhiteBalanceGains(
                        redGain: CameraMath.clamp(raw.redGain, min: 1.0, max: maxG),
                        greenGain: CameraMath.clamp(raw.greenGain, min: 1.0, max: maxG),
                        blueGain: CameraMath.clamp(raw.blueGain, min: 1.0, max: maxG)
                    )
                    device.setWhiteBalanceModeLocked(with: gains)
                }
                device.unlockForConfiguration()
            } catch {
                CamLogger.camera.error("WB config error: \(error.localizedDescription)")
            }
        }
    }

    public func setFlashMode(_ mode: FlashMode) {
        flashMode = mode
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice, device.hasTorch else { return }
            do {
                try device.lockForConfiguration()
                device.torchMode = (mode == .torch && device.isTorchModeSupported(.on)) ? .on : .off
                device.unlockForConfiguration()
            } catch {
                CamLogger.camera.error("Torch error: \(error.localizedDescription)")
            }
        }
    }

    public func currentSupportedMaxPhotoDimensions() -> [CMVideoDimensions] {
        currentDevice?.activeFormat.supportedMaxPhotoDimensions ?? []
    }
}

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard frameBox.isLiveEnabled(),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frameBox.invoke(pixelBuffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }

    nonisolated public func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Never spawn a Task per dropped frame — accumulate under lock and ingest throttled!
        let count = frameBox.incrementDropCount()
        if count % 15 == 1 {
            Task { @MainActor [weak self] in self?.telemetry.ingest(droppedFrames: count) }
        }
    }
}
