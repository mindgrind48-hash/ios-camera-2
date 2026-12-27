import Foundation
import AVFoundation
import CoreMedia
import Metal

public struct LensDescriptor: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let focalLengthMM: Double
    public let position: AVCaptureDevice.Position
    public let isOpticalSensorCrop: Bool
    public let zoomFactor: CGFloat
    public let maxPhotoMegapixels: Int
    public let supportsBayerRAW: Bool
    public let supportsProRAW: Bool
    public let supportsDepth: Bool
}

public struct DeviceCapabilityReport: Sendable {
    public let deviceModelName: String
    public let osVersionString: String
    public let metalDeviceName: String
    public let availableLenses: [LensDescriptor]
    public let supports48MP: Bool
    public let supportsBayerRAW: Bool
    public let supportsAppleProRAW: Bool
    public let supportsLivePhotos: Bool
    public let supportsDepthDelivery: Bool
    public let rearHasDepthCamera: Bool
    public let frontHasDepthCamera: Bool

    public static let placeholder = DeviceCapabilityReport(
        deviceModelName: "iPhone",
        osVersionString: "iOS 26",
        metalDeviceName: "Metal GPU",
        availableLenses: [],
        supports48MP: false,
        supportsBayerRAW: false,
        supportsAppleProRAW: false,
        supportsLivePhotos: false,
        supportsDepthDelivery: false,
        rearHasDepthCamera: false,
        frontHasDepthCamera: false
    )
}

public final class CapabilityManager: @unchecked Sendable {
    public static let shared = CapabilityManager()
    private init() {}

    /// Always invoke off the main thread during startup so app launch is instantaneous.
    public func probeCapabilities(
        photoOutput: AVCapturePhotoOutput? = nil,
        activeDeviceUniqueID: String? = nil
    ) -> DeviceCapabilityReport {
        var lenses: [LensDescriptor] = []
        let rearTypes: [AVCaptureDevice.DeviceType] = [
            .builtInUltraWideCamera,
            .builtInWideAngleCamera,
            .builtInTelephotoCamera
        ]
        let rearDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: rearTypes,
            mediaType: .video,
            position: .back
        )

        var any48MP = false
        var anyBayer = false
        var anyProRAW = false
        var anyDepth = false

        for device in rearDiscovery.devices {
            let maxDim = Self.maxPhotoDimensions(for: device)
            let mp = Int((Double(maxDim.width) * Double(maxDim.height) / 1_000_000.0).rounded())
            if mp >= 40 { any48MP = true }

            let rawCheck: (bayer: Bool, proRAW: Bool)
            if let po = photoOutput, activeDeviceUniqueID == device.uniqueID {
                let bayer = !po.availableRawPhotoPixelFormatTypes.filter { !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }.isEmpty
                rawCheck = (bayer, po.isAppleProRAWSupported)
            } else {
                rawCheck = Self.deviceSupportsRAW(device)
            }
            if rawCheck.bayer { anyBayer = true }
            if rawCheck.proRAW { anyProRAW = true }
            let depthOk = Self.deviceSupportsDepth(device)
            if depthOk { anyDepth = true }

            let (label, eqMM) = Self.rearLensMetadata(for: device)
            lenses.append(LensDescriptor(
                id: device.uniqueID,
                displayName: label,
                focalLengthMM: eqMM,
                position: .back,
                isOpticalSensorCrop: false,
                zoomFactor: 1.0,
                maxPhotoMegapixels: max(12, mp),
                supportsBayerRAW: rawCheck.bayer,
                supportsProRAW: rawCheck.proRAW,
                supportsDepth: depthOk
            ))

            if device.deviceType == .builtInWideAngleCamera && mp >= 40 {
                lenses.append(LensDescriptor(
                    id: device.uniqueID + "_2x_crop",
                    displayName: "2×",
                    focalLengthMM: eqMM * 2.0,
                    position: .back,
                    isOpticalSensorCrop: true,
                    zoomFactor: 2.0,
                    maxPhotoMegapixels: 12,
                    supportsBayerRAW: false,
                    supportsProRAW: rawCheck.proRAW,
                    supportsDepth: depthOk
                ))
            }
            if device.deviceType == .builtInTelephotoCamera && mp >= 40 {
                lenses.append(LensDescriptor(
                    id: device.uniqueID + "_8x_crop",
                    displayName: "8×",
                    focalLengthMM: eqMM * 2.0,
                    position: .back,
                    isOpticalSensorCrop: true,
                    zoomFactor: 2.0,
                    maxPhotoMegapixels: 12,
                    supportsBayerRAW: false,
                    supportsProRAW: rawCheck.proRAW,
                    supportsDepth: depthOk
                ))
            }
        }

        let rearLogicalTypes: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInLiDARDepthCamera
        ]
        let rearDepthDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: rearLogicalTypes,
            mediaType: .video,
            position: .back
        )
        let rearHasDepth = rearDepthDiscovery.devices.contains { Self.deviceSupportsDepth($0) }
        if rearHasDepth { anyDepth = true }

        let frontDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTrueDepthCamera, .builtInWideAngleCamera],
            mediaType: .video,
            position: .front
        )
        let frontHasDepth = frontDiscovery.devices.contains { Self.deviceSupportsDepth($0) }
        if let front = frontDiscovery.devices.first(where: { $0.deviceType == .builtInWideAngleCamera }) ?? frontDiscovery.devices.first {
            let maxDim = Self.maxPhotoDimensions(for: front)
            let mp = Int((Double(maxDim.width) * Double(maxDim.height) / 1_000_000.0).rounded())
            let rawCheck: (bayer: Bool, proRAW: Bool)
            if let po = photoOutput, activeDeviceUniqueID == front.uniqueID {
                let bayer = !po.availableRawPhotoPixelFormatTypes.filter { !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }.isEmpty
                rawCheck = (bayer, po.isAppleProRAWSupported)
            } else {
                rawCheck = Self.deviceSupportsRAW(front)
            }
            lenses.append(LensDescriptor(
                id: front.uniqueID,
                displayName: "Front",
                focalLengthMM: 23.0,
                position: .front,
                isOpticalSensorCrop: false,
                zoomFactor: 1.0,
                maxPhotoMegapixels: max(12, mp),
                supportsBayerRAW: rawCheck.bayer,
                supportsProRAW: rawCheck.proRAW,
                supportsDepth: frontHasDepth
            ))
        }

        lenses.sort {
            if $0.position != $1.position { return $0.position == .back }
            return $0.focalLengthMM < $1.focalLengthMM
        }

        let os = ProcessInfo.processInfo.operatingSystemVersion
        return DeviceCapabilityReport(
            deviceModelName: Self.hardwareIdentifier(),
            osVersionString: "iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            metalDeviceName: MTLCreateSystemDefaultDevice()?.name ?? "CPU Core Image Fallback",
            availableLenses: lenses,
            supports48MP: any48MP,
            supportsBayerRAW: anyBayer,
            supportsAppleProRAW: anyProRAW,
            supportsLivePhotos: photoOutput?.isLivePhotoCaptureSupported ?? false,
            supportsDepthDelivery: photoOutput?.isDepthDataDeliverySupported ?? anyDepth,
            rearHasDepthCamera: rearHasDepth,
            frontHasDepthCamera: frontHasDepth
        )
    }

    public static func maxPhotoDimensions(for device: AVCaptureDevice) -> CMVideoDimensions {
        var best = CMVideoDimensions(width: 0, height: 0)
        for fmt in device.formats {
            for dim in fmt.supportedMaxPhotoDimensions {
                if Int64(dim.width) * Int64(dim.height) > Int64(best.width) * Int64(best.height) {
                    best = dim
                }
            }
        }
        return best
    }

    /// Always query activeFormat (never scan all formats) to satisfy AVCapturePhotoOutput contracts.
    public static func activeFormatMaxPhotoDimensions(for device: AVCaptureDevice) -> CMVideoDimensions {
        device.activeFormat.supportedMaxPhotoDimensions.max {
            Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
        } ?? CMVideoDimensions(width: 0, height: 0)
    }

    public static func bestPhotoDimensions(
        from supported: [CMVideoDimensions],
        preference: ResolutionOption,
        outputCeiling: CMVideoDimensions? = nil
    ) -> CMVideoDimensions? {
        let valid = supported.filter { dim in
            guard dim.width > 0 && dim.height > 0 else { return false }
            if let ceil = outputCeiling, ceil.width > 0 && ceil.height > 0 {
                return Int64(dim.width) * Int64(dim.height) <= Int64(ceil.width) * Int64(ceil.height)
            }
            return true
        }
        guard !valid.isEmpty else { return nil }
        let targetPixels = Double(preference.targetMegapixels) * 1_000_000.0
        return valid.min { a, b in
            let da = abs(Double(Int64(a.width) * Int64(a.height)) - targetPixels)
            let db = abs(Double(Int64(b.width) * Int64(b.height)) - targetPixels)
            return da < db
        }
    }

    public static func preferredPixelFormat(from available: [OSType]) -> OSType {
        if available.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
            return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }
        if available.contains(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
            return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        return available.first ?? kCVPixelFormatType_32BGRA
    }

    public static func deviceSupportsDepth(_ device: AVCaptureDevice) -> Bool {
        device.formats.contains { !$0.supportedDepthDataFormats.isEmpty }
    }

    private static func rearLensMetadata(for device: AVCaptureDevice) -> (String, Double) {
        switch device.deviceType {
        case .builtInUltraWideCamera: return ("0.5×", 13.0)
        case .builtInWideAngleCamera: return ("1×", 24.0)
        case .builtInTelephotoCamera: return ("4×", 100.0)
        default: return ("1×", 24.0)
        }
    }

    private static func deviceSupportsRAW(_ device: AVCaptureDevice) -> (bayer: Bool, proRAW: Bool) {
        let session = AVCaptureSession()
        let output = AVCapturePhotoOutput()
        guard let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input),
              session.canAddOutput(output) else {
            return (false, false)
        }
        session.beginConfiguration()
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()
        let bayer = !output.availableRawPhotoPixelFormatTypes.filter { !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }.isEmpty
        return (bayer, output.isAppleProRAWSupported)
    }

    public static func hardwareIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let id = Mirror(reflecting: systemInfo.machine).children.reduce("") { acc, elem in
            guard let v = elem.value as? Int8, v != 0 else { return acc }
            return acc + String(UnicodeScalar(UInt8(v)))
        }
        return id.isEmpty ? "iPhone" : id
    }
}
