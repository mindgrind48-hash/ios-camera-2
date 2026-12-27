import Foundation
import AVFoundation

/// Owns `AVCaptureDevice.RotationCoordinator` strictly on `@MainActor` per Apple guidance:
/// - Must be created on the main thread when a preview layer is attached.
/// - Observes BOTH `videoRotationAngleForHorizonLevelCapture` AND `videoRotationAngleForHorizonLevelPreview`.
@MainActor
public final class RotationManager {
    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private var captureObserver: NSKeyValueObservation?
    private var previewObserver: NSKeyValueObservation?
    private weak var lastLayer: AVCaptureVideoPreviewLayer?
    private var lastDeviceID: String?

    public init() {}

    deinit {
        captureObserver?.invalidate()
        previewObserver?.invalidate()
    }

    public func configure(
        device: AVCaptureDevice,
        previewLayer: AVCaptureVideoPreviewLayer?,
        mirrorFront: Bool,
        onCaptureAngleChange: @escaping @Sendable (CGFloat, Bool) -> Void
    ) {
        let shouldMirror = (device.position == .front) && mirrorFront

        // Always rebuild when the layer attaches/changes or the device changes so preview angles work.
        if coordinator != nil, lastDeviceID == device.uniqueID, lastLayer === previewLayer {
            applyPreviewMirroring(shouldMirror, on: previewLayer)
            if let coord = coordinator {
                onCaptureAngleChange(coord.videoRotationAngleForHorizonLevelCapture, shouldMirror)
            }
            return
        }

        captureObserver?.invalidate()
        captureObserver = nil
        previewObserver?.invalidate()
        previewObserver = nil

        let coord = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        self.coordinator = coord
        self.lastLayer = previewLayer
        self.lastDeviceID = device.uniqueID

        let initialCapture = coord.videoRotationAngleForHorizonLevelCapture
        let initialPreview = coord.videoRotationAngleForHorizonLevelPreview
        applyPreviewRotation(initialPreview, mirrored: shouldMirror, on: previewLayer)
        onCaptureAngleChange(initialCapture, shouldMirror)

        captureObserver = coord.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] _, change in
            guard let angle = change.newValue else { return }
            Task { @MainActor [weak self] in
                guard self != nil else { return }
                onCaptureAngleChange(angle, shouldMirror)
            }
        }

        previewObserver = coord.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] _, change in
            guard let angle = change.newValue else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyPreviewRotation(angle, mirrored: shouldMirror, on: self.lastLayer)
            }
        }
    }

    public func updateMirroring(_ mirrorFront: Bool, isFrontCamera: Bool) {
        applyPreviewMirroring(isFrontCamera && mirrorFront, on: lastLayer)
    }

    public func invalidate() {
        captureObserver?.invalidate()
        captureObserver = nil
        previewObserver?.invalidate()
        previewObserver = nil
        coordinator = nil
        lastLayer = nil
        lastDeviceID = nil
    }

    private func applyPreviewRotation(_ angle: CGFloat, mirrored: Bool, on layer: AVCaptureVideoPreviewLayer?) {
        guard let conn = layer?.connection else { return }
        if conn.isVideoRotationAngleSupported(angle) {
            conn.videoRotationAngle = angle
        }
        applyPreviewMirroring(mirrored, on: layer)
    }

    private func applyPreviewMirroring(_ mirrored: Bool, on layer: AVCaptureVideoPreviewLayer?) {
        guard let conn = layer?.connection, conn.isVideoMirroringSupported else { return }
        conn.automaticallyAdjustsVideoMirroring = false
        conn.isVideoMirrored = mirrored
    }
}
