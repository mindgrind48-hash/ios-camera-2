# iOS Camera 2

A clean, focused iPhone camera app built from scratch for **iPhone 17 Pro Max** and **iPhone 18 Pro Max** (iOS 26.0+, with iOS 27 Apple Photos unlocking native Styles 3 editing).

No bloat — Video, Panorama, Macro, Astrophotography, Action Pan, and bloated style presets are completely removed. Only **3 modes**: **Photo**, **Portrait** (native iPhone depth — zero fake software blur), and **0-Process** (Halide-style Bayer RAW DNG).

## The Three Core Pillars

1. **Native iPhone 18 Pro Max-Style Soft Skin & Editable Styles 3**
   - **Live Preview & Capture:** Real-time GPU Metal/Core Image frequency-separation Soft Skin masked with Vision face landmarks (strictly protects eyes, eyebrows, eyelashes, lips, and pupils) plus optional film grain and glow.
   - **Post-Capture Editable in Apple Photos (iOS 27):** Reuses `StylePortCore` from [nathanatgit/Shalielie](https://github.com/nathanatgit/Shalielie) (`MITNC-1.0`). Always enables on-device `detectPeople` so Soft Skin has the face regions, skin matte, person matte, and person instances it requires—even when zoomed or shot outside Portrait mode. Native iPhone 18 Pro Max HEICs that already contain Styles 3 are detected and skipped automatically.
   - *Honest limitation:* Apple's private ISP Styles 3 shader is not exposed to third-party apps. Live preview uses our independent Metal/Core Image engine; `StylePortCore` writes the HEIC metadata so Apple Photos renders native Soft Skin, Glow, Film, and Grain in Edit. Live Photos skip still-only Styles 3 patching to prevent upstream-documented Photos editor crashes.

2. **Google Camera-Style Face Retouching & Selfie Zoom**
   - Exact **Off · Subtle · Smooth** GCam retouching modes powered by edge-preserving Metal bilateral smoothing + high-pass texture retention (inspired by MIT `SkinSmoothingFilter` and `YUCIHighPassSkinSmoothing`) + redness evening.
   - Google Camera-style **Front Camera Zoom** buttons (`0.7×` / `1×` / `1.4×`, dynamically clamped to the hardware's zoom range, supporting the iPhone 17 Pro Max square Center Stage sensor).

3. **GCam Dual Exposure (Simultaneous Shadows + Highlights) & Halide "0-Process" Mode**
   - Adjust **Shadows (-1…+1)** and **Highlights (-1…+1)** simultaneously in real time with a colour-preserving proportional EV Metal shader (`cam2GCamDualExposure`).
   - Optional **HDR+ Burst Merge** (3-frame exposure bracket aligned with Vision `t.inverted()` and merged via ghost-rejected Mertens well-exposedness in Metal).
   - **0-Process Mode:** Captures genuine **Bayer RAW DNG** (never silently disguised; falls back explicitly if a lens only supports ProRAW/HEIF) using `photoQualityPrioritization = .speed` and `CIRAWFilter` with zero synthetic sharpening/luminance denoise and flat highlight latitude (`boostAmount ≈ 0.15`). Saved to Photos with DNG as `.photo` and developed HEIF as `.alternatePhoto`.

## Key Bugs Fixed From Previous Builds

- **Native Portrait Depth:** Selects `.builtInTripleCamera` / `.builtInDualWideCamera` / `.builtInDualCamera` / `.builtInLiDARDepthCamera` on rear and `.builtInTrueDepthCamera` on front; filters formats to `!supportedDepthDataFormats.isEmpty`; assigns `device.activeDepthDataFormat`; zero fake bokeh blur.
- **No `NSInvalidArgumentException` on Semantic Mattes:** Only requests `enabledSemanticSegmentationMatteTypes` when both depth delivery and Portrait Effects Matte delivery are enabled and supported.
- **90° Rotation Fixed End-to-End:** Applies `oriented(forExifOrientation:)` to semantic mattes, `applyingExifOrientation(_:)` to `AVDepthData` and `AVPortraitEffectsMatte`, and resets **both** top-level `kCGImagePropertyOrientation = 1` and nested `kCGImagePropertyTIFFOrientation = 1` on rendered exports & Styles 3 exports.
- **Premultiplied-Alpha Blending Fixed:** Every Core Image blend scales R, G, B, and A equally.
- **Tap-to-Focus Respects Manual Mode:** Never switches Manual exposure back to auto, and checks `isExposureModeSupported(.locked)` / `isFocusModeSupported(.locked)`.
- **Zero Frame-Drop Telemetry Redraws:** ISO/shutter/lens-position telemetry is isolated in a separate `CameraTelemetry` object throttled to 6 Hz and published only when the Pro drawer is open.
- **Main-Actor `RotationCoordinator`:** Created and owned on `@MainActor` after preview layer attachment, observing **both** preview and capture angles.
- **Live Photo JPEG Fix:** Forces HEVC whenever Live Photo is enabled (avoiding PhotoKit error 3302), retries save without `.pairedVideo` on failure, and cleans up temp files.
- **Smart Framing Format Selection:** Prioritizes formats where `isSmartFramingSupported` is true on iOS 26+ before enabling the monitor.
- **Async Startup Probing:** Hardware capability probing runs off the main thread for fast launch.
- **Top-Positioned Drawers & Fixed Aspect Ratio:** Style, Skin, and Pro drawers open at the top of the screen; aspect ratio stays locked across mode switches and zoom changes.
- **HDR+ Vision Alignment:** Uses `transform.inverted()` instead of doubling camera shake.
- **RAW+HEIF Delegate Safety:** Second callback never overwrites metadata, depth, or mattes with `nil`.

## Building & Sideloading

Push to `main` (or trigger manually in **Actions**) to build, test on iOS Simulator, and download the unsigned `iOSCamera2.ipa` artifact. Sign and install with SideStore, AltStore, Sideloadly, or Feather.
