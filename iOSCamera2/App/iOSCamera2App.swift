import SwiftUI

@main
struct iOSCamera2App: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            CameraView()
                .environmentObject(appState)
                .environmentObject(appState.settings)
                .environmentObject(appState.camera)
                .environmentObject(appState.library)
                .preferredColorScheme(.dark)
        }
    }
}
