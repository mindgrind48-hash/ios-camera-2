import Foundation
import Combine

/// Dedicated throttled telemetry model (6 Hz max, paused when the Pro drawer is closed).
/// Prevents live auto-exposure KVO updates from redrawing the entire `CameraView` every frame.
@MainActor
public final class CameraTelemetry: ObservableObject {
    @Published public private(set) var iso: Float = 100
    @Published public private(set) var shutterSeconds: Double = 1.0 / 125.0
    @Published public private(set) var lensPosition: Float = 0.5
    @Published public private(set) var droppedFrames: Int = 0

    public var isPublishingEnabled: Bool = false {
        didSet {
            if isPublishingEnabled {
                flushLatest()
            }
        }
    }

    private let minIntervalSeconds: CFAbsoluteTime
    private var lastPublishTime: CFAbsoluteTime = 0
    private var pendingISO: Float = 100
    private var pendingShutter: Double = 1.0 / 125.0
    private var pendingLensPos: Float = 0.5
    private var pendingDrops: Int = 0

    public init(maxUpdateHz: Double = 6.0) {
        self.minIntervalSeconds = 1.0 / max(1.0, maxUpdateHz)
    }

    public func ingest(iso: Float? = nil, shutter: Double? = nil, lensPosition: Float? = nil, droppedFrames: Int? = nil, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        if let iso { pendingISO = iso }
        if let shutter { pendingShutter = shutter }
        if let lensPosition { pendingLensPos = lensPosition }
        if let droppedFrames { pendingDrops = droppedFrames }

        guard isPublishingEnabled else { return }
        if now >= lastPublishTime && (now - lastPublishTime) < minIntervalSeconds {
            return
        }
        flushLatest(now: now)
    }

    public func flushLatest(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        lastPublishTime = now
        if self.iso != pendingISO { self.iso = pendingISO }
        if self.shutterSeconds != pendingShutter { self.shutterSeconds = pendingShutter }
        if self.lensPosition != pendingLensPos { self.lensPosition = pendingLensPos }
        if self.droppedFrames != pendingDrops { self.droppedFrames = pendingDrops }
    }
}
