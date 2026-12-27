import SwiftUI
import AVFoundation
import MetalKit
import CoreImage

/// Zero-GPU-heat hardware preview layer backed by `AVCaptureVideoPreviewLayer`.
/// Active automatically whenever no live Dual Exposure / Style / Skin / Peaking filter is enabled.
public struct HardwarePreviewView: UIViewRepresentable {
    public let camera: CameraEngine
    public let fitMode: PreviewFitMode

    public init(camera: CameraEngine, fitMode: PreviewFitMode = .fit) {
        self.camera = camera
        self.fitMode = fitMode
    }

    public func makeUIView(context: Context) -> PreviewHostView {
        let view = PreviewHostView()
        view.backgroundColor = .black
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = (fitMode == .fit) ? .resizeAspect : .resizeAspectFill
        camera.attachedPreviewLayer = view.previewLayer
        return view
    }

    public func updateUIView(_ uiView: PreviewHostView, context: Context) {
        uiView.previewLayer.videoGravity = (fitMode == .fit) ? .resizeAspect : .resizeAspectFill
        if camera.attachedPreviewLayer !== uiView.previewLayer {
            camera.attachedPreviewLayer = uiView.previewLayer
        }
    }

    public final class PreviewHostView: UIView {
        public override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        public var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

/// GPU-backed `MTKView` preview used only when live effects (S3 Skin, GCam Retouch, Dual Exposure,
/// Styles, or Focus Peaking) are switched on.
public struct MetalPreviewView: UIViewRepresentable {
    public let image: CIImage?
    public let renderer: MetalRenderer

    public init(image: CIImage?, renderer: MetalRenderer) {
        self.image = image
        self.renderer = renderer
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(renderer: renderer)
    }

    public func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = renderer.device
        view.framebufferOnly = false
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.backgroundColor = .black
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.delegate = context.coordinator
        return view
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.latestImage = image
        uiView.setNeedsDisplay()
    }

    public final class Coordinator: NSObject, MTKViewDelegate {
        private let renderer: MetalRenderer
        var latestImage: CIImage?

        init(renderer: MetalRenderer) {
            self.renderer = renderer
        }

        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        public func draw(in view: MTKView) {
            guard let image = latestImage,
                  let drawable = view.currentDrawable,
                  let cmd = renderer.commandQueue?.makeCommandBuffer() else { return }
            let drawSize = view.drawableSize
            guard drawSize.width > 0, drawSize.height > 0 else { return }

            let extent = image.extent
            guard extent.width > 0, extent.height > 0 else { return }
            let scale = min(drawSize.width / extent.width, drawSize.height / extent.height)
            let centered = image
                .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let dx = (drawSize.width - extent.width * scale) * 0.5
            let dy = (drawSize.height - extent.height * scale) * 0.5
            let positioned = centered.transformed(by: CGAffineTransform(translationX: dx, y: dy))

            let clear = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: drawSize))
            let composited = positioned.composited(over: clear)

            let dest = CIRenderDestination(
                width: Int(drawSize.width),
                height: Int(drawSize.height),
                pixelFormat: view.colorPixelFormat,
                commandBuffer: cmd,
                mtlTextureProvider: { drawable.texture }
            )
            dest.colorSpace = renderer.workingColorSpace
            _ = try? renderer.ciContext.startTask(toRender: composited, to: dest)
            cmd.present(drawable)
            cmd.commit()
        }
    }
}
