# Third-Party Notices

## StylePortCore (`Vendor/StylePortCore`)
- **Upstream:** https://github.com/nathanatgit/Shalielie (v0.7.5, `swiftPort/Sources/StylePortCore` & `Resources/Profiles`)
- **Copyright:** Copyright (c) 2026 nathanatgit
- **License:** MIT + NO CLAUDE License (`MITNC-1.0`), full license text bundled in `Vendor/StylePortCore/LICENSE`.
- **Purpose:** Writes ISO-BMFF Photographic Styles 3 (`texture_styles`), 12 semantic matte descriptors, and per-face Soft Skin metadata into HEIC captures so iOS 27 Apple Photos exposes editable Styles 3, Texture, and Grain controls on iPhone 17 Pro Max and older devices.

## Skin Smoothing Algorithm Inspiration
- **High-Pass Frequency Separation:** Informed by the MIT-licensed technique in `shima11/SkinSmoothingFilter` (https://github.com/shima11/SkinSmoothingFilter) and `YuAo/YUCIHighPassSkinSmoothing` (https://github.com/YuAo/YUCIHighPassSkinSmoothing). Reimplemented natively in Metal and Core Image with Vision face-landmark masking and premultiplied-alpha compositing.

## Important Trademarks & Disclaimers
iOS Camera 2 is an independent project and is not affiliated with, endorsed by, or authorized by Apple Inc. or Google LLC. Apple's proprietary iPhone 18 Pro Max camera ISP shader is private and cannot be copied; live preview smoothing uses an independent Metal/Core Image/Vision renderer, while post-capture HEIC metadata preparation enables Apple Photos' own Styles 3 renderer on iOS 27.
