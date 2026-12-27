import SwiftUI
import AVFoundation

public struct CameraView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var settings: CameraSettingsStore
    @EnvironmentObject private var camera: CameraEngine
    @EnvironmentObject private var library: PhotoLibraryEngine
    @Environment(\.scenePhase) private var scenePhase

    @State private var baseZoomFactor: CGFloat = 1.0
    @State private var isPinching = false
    @State private var showReticle = false

    public init() {}

    public var body: some View {
        GeometryReader { geo in
            ZStack {
                CamTheme.obsidian.ignoresSafeArea()

                // MARK: Viewfinder (Zero-Heat Native Hardware OR Live GPU Metal Preview)
                let usingGPU = settings.needsGPUViewfinder
                ZStack {
                    if usingGPU {
                        MetalPreviewView(image: appState.previewCIImage, renderer: appState.renderer)
                            .ignoresSafeArea()
                    } else {
                        HardwarePreviewView(camera: camera, fitMode: .fit)
                            .ignoresSafeArea()
                            .overlay {
                                aspectMaskOverlay(size: geo.size)
                            }
                    }

                    if settings.state.showGrid {
                        ruleOfThirdsOverlay(size: geo.size, usingGPU: usingGPU)
                            .allowsHitTesting(false)
                    }

                    if let fp = camera.focusPoint, showReticle {
                        let cropOpt: AspectRatioOption? = usingGPU ? settings.state.aspectRatio : nil
                        let pt = CameraMath.viewPoint(
                            fromNormalizedImagePoint: fp,
                            imageSize: camera.activePreviewImageSize,
                            cropOption: cropOpt,
                            containerSize: geo.size,
                            fitMode: .fit
                        )
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(camera.isAFLocked ? CamTheme.amber : Color.white, lineWidth: 1.5)
                            .frame(width: 64, height: 64)
                            .position(pt)
                            .allowsHitTesting(false)
                    }

                    if appState.shutterFlash {
                        Color.white.opacity(0.65).ignoresSafeArea().allowsHitTesting(false)
                    }

                    if !camera.isAuthorized, let msg = camera.authorizationMessage {
                        VStack(spacing: 12) {
                            Image(systemName: "camera.metering.unknown")
                                .font(.system(size: 40))
                                .foregroundStyle(CamTheme.amber)
                            Text("Camera Permission Needed")
                                .font(.headline)
                                .foregroundStyle(CamTheme.bone)
                            Text(msg)
                                .font(.caption)
                                .foregroundStyle(CamTheme.muted)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 36)
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture().onEnded { tap in
                        let cropOpt: AspectRatioOption? = usingGPU ? settings.state.aspectRatio : nil
                        guard let norm = CameraMath.normalizedImagePoint(
                            fromViewTap: tap.location,
                            imageSize: camera.activePreviewImageSize,
                            cropOption: cropOpt,
                            containerSize: geo.size,
                            fitMode: .fit
                        ) else { return }
                        camera.handleTapToFocus(at: norm)
                        withAnimation(.spring(response: 0.25)) { showReticle = true }
                        CamHaptics.softTap()
                    }
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { value in
                            if !isPinching {
                                isPinching = true
                                baseZoomFactor = camera.zoomFactor
                            }
                            camera.setZoomFactor(baseZoomFactor * value)
                        }
                        .onEnded { _ in
                            baseZoomFactor = camera.zoomFactor
                            isPinching = false
                        }
                )

                // MARK: Chrome Overlay
                VStack(spacing: 0) {
                    topBar
                        .padding(.horizontal, 14)
                        .padding(.top, max(8, geo.safeAreaInsets.top))

                    // Status badges & Toast
                    HStack(alignment: .top) {
                        if appState.selectedMode == .portrait {
                            let label = camera.activeDepthAvailable ? "NATIVE DEPTH" : "NO DEPTH HW"
                            Text(label)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(camera.activeDepthAvailable ? .cyan : CamTheme.danger)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .camPill()
                        } else if appState.selectedMode == .processZero {
                            Text("0-PROCESS RAW")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(CamTheme.amber)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .camPill()
                        }
                        Spacer()
                        if let toast = appState.statusToast {
                            Text(toast)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(CamTheme.amber, in: Capsule())
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 8)

                    // TOP-positioned drawers (Style / Skin / Pro) — never in the middle of the screen!
                    if let drawer = appState.activeDrawer {
                        TopDrawerContainer(
                            kind: drawer,
                            appState: appState,
                            settings: settings,
                            camera: camera,
                            onClose: { appState.toggleDrawer(drawer) }
                        )
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    Spacer()

                    // Simultaneous GCam Dual Exposure HUD (Shadows + Highlights)
                    if settings.state.showDualExposureHUD {
                        HStack {
                            Spacer()
                            DualExposureHUD(
                                shadows: $settings.state.recipe.dualExposureShadows,
                                highlights: $settings.state.recipe.dualExposureHighlights,
                                onReset: {
                                    settings.state.recipe.dualExposureShadows = 0
                                    settings.state.recipe.dualExposureHighlights = 0
                                }
                            )
                            .padding(.trailing, 12)
                        }
                        .padding(.bottom, 10)
                    }

                    // Lens / GCam Front-Camera Zoom Buttons
                    zoomSelectorRow
                        .padding(.bottom, 10)

                    // Quick feature chips -> open TOP drawers!
                    featureChipsRow
                        .padding(.bottom, 10)

                    // Minimal 3-mode rail: Photo · Portrait · 0-Process
                    modeRail
                        .padding(.bottom, 12)

                    // Bottom Shutter Bar
                    shutterBar
                        .padding(.horizontal, 26)
                        .padding(.bottom, max(18, geo.safeAreaInsets.bottom + 6))
                }
            }
        }
        .task {
            await appState.start()
        }
        .onChange(of: scenePhase) { _, phase in
            camera.setSuspended(phase != .active || appState.showingLibrary)
        }
        .sheet(isPresented: Binding(
            get: { appState.showingLibrary },
            set: { appState.setShowingLibrary($0) }
        )) {
            LibraryView()
                .environmentObject(appState)
                .environmentObject(library)
        }
    }

    // MARK: Top Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            // Flash cycle
            Button {
                let all = FlashMode.allCases
                let next = all[((all.firstIndex(of: settings.state.flashMode) ?? 0) + 1) % all.count]
                settings.state.flashMode = next
                camera.setFlashMode(next)
            } label: {
                Image(systemName: settings.state.flashMode.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(settings.state.flashMode == .off ? CamTheme.bone : CamTheme.amber)
                    .frame(width: 34, height: 34)
                    .camPill()
            }

            // Live Photo toggle (forces HEVC automatically!)
            Button {
                settings.state.livePhotoEnabled.toggle()
                if settings.state.livePhotoEnabled && settings.state.preferredFormat == .jpeg {
                    settings.state.preferredFormat = .heif
                    appState.showToast("Live Photo uses HEVC")
                }
            } label: {
                Image(systemName: "livephoto")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(settings.state.livePhotoEnabled ? CamTheme.amber : CamTheme.bone.opacity(0.65))
                    .frame(width: 34, height: 34)
                    .camPill()
            }

            Spacer()

            // Fixed Aspect Ratio selector
            Button {
                let all = AspectRatioOption.allCases
                let next = all[((all.firstIndex(of: settings.state.aspectRatio) ?? 0) + 1) % all.count]
                appState.setAspectRatio(next)
            } label: {
                Text(settings.state.aspectRatio.rawValue)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(CamTheme.bone)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .camPill()
            }

            // Grid toggle
            Button {
                settings.state.showGrid.toggle()
            } label: {
                Image(systemName: "grid")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(settings.state.showGrid ? CamTheme.amber : CamTheme.bone.opacity(0.7))
                    .frame(width: 34, height: 34)
                    .camPill()
            }

            // GCam Dual Exposure HUD toggle (simultaneous Shadows + Highlights)
            Button {
                withAnimation(.spring(response: 0.25)) {
                    settings.state.showDualExposureHUD.toggle()
                }
            } label: {
                Image(systemName: "plusminus.circle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(
                        (settings.state.showDualExposureHUD || settings.state.recipe.hasDualExposureEffect)
                        ? CamTheme.amber
                        : CamTheme.bone.opacity(0.8)
                    )
                    .frame(width: 34, height: 34)
                    .camPill()
            }

            // S3 Auto pill
            Button {
                settings.state.s3AutoEnabled.toggle()
                appState.showToast(settings.state.s3AutoEnabled ? "S3 Auto ON (Photos)" : "S3 Auto OFF")
            } label: {
                Text("S3")
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(settings.state.s3AutoEnabled ? .black : CamTheme.muted)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(settings.state.s3AutoEnabled ? CamTheme.amber : Color.black.opacity(0.55), in: Capsule())
                    .overlay(Capsule().strokeBorder(CamTheme.hairline, lineWidth: 0.6))
            }
        }
    }

    // MARK: Lens / GCam Front Camera Zoom

    private var zoomSelectorRow: some View {
        HStack(spacing: 8) {
            if camera.activePosition == .front {
                let presets = CameraMath.frontZoomPresets(minZoom: camera.minZoomFactor, maxZoom: camera.maxZoomFactor)
                ForEach(presets, id: \.self) { factor in
                    let active = abs(camera.zoomFactor - factor) < 0.08
                    Button {
                        CamHaptics.detent()
                        camera.setZoomFactor(factor, animated: true)
                    } label: {
                        Text(CameraMath.formatZoomLabel(factor))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(active ? CamTheme.amber : CamTheme.bone)
                            .frame(width: 40, height: 34)
                            .background(active ? Color.black.opacity(0.82) : Color.black.opacity(0.45), in: Circle())
                            .overlay(Circle().strokeBorder(active ? CamTheme.amber : CamTheme.hairline, lineWidth: active ? 1.2 : 0.6))
                    }
                }
            } else {
                let rearLenses = camera.capabilityReport.availableLenses.filter { $0.position == .back }
                if rearLenses.isEmpty {
                    Text("1×")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(CamTheme.amber)
                        .frame(width: 38, height: 34)
                        .camPill()
                } else {
                    ForEach(rearLenses) { lens in
                        let isSelected = (camera.activeLens?.id == lens.id) || (camera.activeLens == nil && lens.displayName == "1×")
                        Button {
                            camera.selectLens(lens)
                        } label: {
                            Text(lens.displayName)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(isSelected ? CamTheme.amber : CamTheme.bone)
                                .frame(minWidth: 38, minHeight: 34)
                                .background(isSelected ? Color.black.opacity(0.82) : Color.black.opacity(0.42), in: Circle())
                                .overlay(Circle().strokeBorder(isSelected ? CamTheme.amber : CamTheme.hairline, lineWidth: isSelected ? 1.2 : 0.5))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .camPill()
    }

    private var featureChipsRow: some View {
        HStack(spacing: 10) {
            drawerChip(.style, label: "Style", active: settings.state.recipe.style.hasActiveEffect)
            drawerChip(.skin, label: "Skin", active: settings.state.recipe.skin.hasActiveEffect)
            drawerChip(.pro, label: "Pro", active: camera.exposureMode != .auto || settings.state.recipe.hdrPlusEnabled)
        }
    }

    private func drawerChip(_ kind: DrawerKind, label: String, active: Bool) -> some View {
        let open = (appState.activeDrawer == kind)
        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                appState.toggleDrawer(kind)
            }
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(open ? .black : (active ? CamTheme.amber : CamTheme.bone))
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(open ? CamTheme.amber : Color.black.opacity(0.55), in: Capsule())
                .overlay(Capsule().strokeBorder(active ? CamTheme.amber.opacity(0.7) : CamTheme.hairline, lineWidth: 0.7))
        }
    }

    private var modeRail: some View {
        HStack(spacing: 22) {
            ForEach(CameraMode.allCases) { mode in
                let selected = (appState.selectedMode == mode)
                Button {
                    appState.selectMode(mode)
                } label: {
                    Text(mode.rawValue.uppercased())
                        .font(.system(size: 11, weight: selected ? .heavy : .medium))
                        .foregroundStyle(selected ? CamTheme.amber : CamTheme.bone.opacity(0.68))
                        .tracking(0.6)
                }
            }
        }
    }

    private var shutterBar: some View {
        HStack {
            // Vault thumbnail
            Button {
                appState.setShowingLibrary(true)
            } label: {
                Group {
                    if let thumb = library.latestThumbnail {
                        Image(uiImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "photo")
                            .font(.system(size: 18))
                            .foregroundStyle(CamTheme.bone)
                    }
                }
                .frame(width: 50, height: 50)
                .background(Color.white.opacity(0.10))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(CamTheme.hairline, lineWidth: 1))
            }

            Spacer()

            // Main Shutter button
            Button {
                Task { await appState.capture() }
            } label: {
                let ringColor: Color = (appState.selectedMode == .processZero)
                    ? CamTheme.amber
                    : (appState.selectedMode == .portrait ? .cyan : .white)
                ZStack {
                    Circle()
                        .stroke(ringColor, lineWidth: 3.5)
                        .frame(width: 76, height: 76)
                    Circle()
                        .fill(appState.isCapturing ? CamTheme.muted : .white)
                        .frame(width: 62, height: 62)
                }
            }
            .disabled(appState.isCapturing)

            Spacer()

            // Front / Rear camera flip
            Button {
                camera.toggleFrontRearCamera()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(CamTheme.bone)
                    .frame(width: 50, height: 50)
                    .background(Color.white.opacity(0.12), in: Circle())
                    .overlay(Circle().strokeBorder(CamTheme.hairline, lineWidth: 0.7))
            }
        }
    }

    // MARK: Overlays

    private func aspectMaskOverlay(size: CGSize) -> some View {
        let disp = CameraMath.imageDisplayRect(imageSize: camera.activePreviewImageSize, containerSize: size, fitMode: .fit)
        let targetRatio = settings.state.aspectRatio.orientedRatio(matching: camera.activePreviewImageSize)
        let crop = CameraMath.aspectCropRect(for: disp.size, aspectRatio: targetRatio)
            .offsetBy(dx: disp.minX, dy: disp.minY)
        return Group {
            if abs(crop.width - disp.width) > 2 || abs(crop.height - disp.height) > 2 {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    path.addRect(crop)
                }
                .fill(Color.black.opacity(0.45), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
            }
        }
    }

    private func ruleOfThirdsOverlay(size: CGSize, usingGPU: Bool) -> some View {
        let effSize: CGSize = usingGPU
            ? CameraMath.aspectCropRect(
                for: camera.activePreviewImageSize,
                aspectRatio: settings.state.aspectRatio.orientedRatio(matching: camera.activePreviewImageSize)
              ).size
            : camera.activePreviewImageSize
        let rect = CameraMath.imageDisplayRect(imageSize: effSize, containerSize: size, fitMode: .fit)
        return Path { p in
            for i in 1...2 {
                let x = rect.minX + rect.width * CGFloat(i) / 3.0
                p.move(to: CGPoint(x: x, y: rect.minY))
                p.addLine(to: CGPoint(x: x, y: rect.maxY))
                let y = rect.minY + rect.height * CGFloat(i) / 3.0
                p.move(to: CGPoint(x: rect.minX, y: y))
                p.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
        }
        .stroke(Color.white.opacity(0.28), lineWidth: 0.7)
    }
}
