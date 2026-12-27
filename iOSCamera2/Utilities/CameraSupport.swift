import Foundation
import os.log
#if canImport(UIKit)
import UIKit
#endif

public enum CamLogger {
    private static let subsystem = "com.mindgrind.ioscamera2"
    public static let camera = Logger(subsystem: subsystem, category: "Camera")
    public static let capture = Logger(subsystem: subsystem, category: "Capture")
    public static let imaging = Logger(subsystem: subsystem, category: "Imaging")
    public static let library = Logger(subsystem: subsystem, category: "Library")
    public static let styles3 = Logger(subsystem: subsystem, category: "Styles3")
    public static let vision = Logger(subsystem: subsystem, category: "Vision")
}

@MainActor
public enum CamHaptics {
    public static func softTap() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    public static func detent() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.7)
        #endif
    }

    public static func shutter() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }

    public static func success() {
        #if canImport(UIKit)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }

    public static func error() {
        #if canImport(UIKit)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        #endif
    }
}
