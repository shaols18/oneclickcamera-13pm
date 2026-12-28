import AVFoundation
import CoreImage
import ImageIO
import UIKit
import Vision

// MARK: - 景深档位

enum PortraitBlurLevel: String, CaseIterable, Identifiable {
    case off = "关"
    case light = "弱"
    case medium = "中"
    case strong = "强"
    var id: String { rawValue }

    /// 相对照片宽度的模糊半径系数（v0.11.15 调强，使背景虚化肉眼明确）
    var radiusFactor: CGFloat {
        switch self {
        case .off: return 0
        case .light: return 0.012
        case .medium: return 0.026
        case .strong: return 0.045
        }
    }
}

// MARK: - 人像深度虚化 + 轻度美颜（系统人像分割 matte 优先，深度图回退）

struct PortraitSource {
    let image: UIImage
    let depthData: AVDepthData?
    let portraitMatte: AVPortraitEffectsMatte?
    let focusDistance: Float
    let focusPoint: CGPoint?
}

enum PortraitRenderer {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// UIImage.Orientation 与 CGImagePropertyOrientation 语义同名但原始数值不同，
    /// 按 Apple 官方兼容性映射转换（不能直接用 rawValue 或构造器）。
    private static func cgPropertyOrientation(from ui: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch ui {
        case .up: return .up
        case .upMirrored: return .upMirrored
        case .down: return .down
        case .downMirrored: return .downMirrored
        case .left: return .left
        case .leftMirrored: return .leftMirrored
        case .right: return .right
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }

    // MARK: 焦点距离

    /// 在显示坐标系的 focusPoint（左上原点归一化）处取深度中位数。
    /// 未指定时优先取 Vision 检测到的人脸中心，再退回画面中心。
    /// 通过 Core Image 的方向变换逆矩阵把显示坐标映射回传感器深度缓冲坐标，
    /// 因此竖拍/横拍/镜像都不会取错位置。
    static func estimateFocusDistance(_ depth: AVDepthData,
                                      source: UIImage? = nil,
                                      focusPoint: CGPoint? = nil) -> Float {
        let orientation = source?.imageOrientation ?? .up
        let fd = depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let buf = fd.depthDataMap
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard w > 0, h > 0 else { return 0 }
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return 0 }
        let rb = CVPixelBufferGetBytesPerRow(buf)

        let detected = source.flatMap { preferredFocusPoint(in: $0) }
        let display = focusPoint ?? detected ?? CGPoint(x: 0.5, y: 0.5)
        let cgOrientation = cgPropertyOrientation(from: orientation)
        let toDisplay = CIImage(cvPixelBuffer: buf).orientationTransform(for: cgOrientation)
        let raw = display.applying(toDisplay.inverted())
        let cx = min(max(Int(raw.x.rounded()), 0), w - 1)
        let cy = min(max(Int(raw.y.rounded()), 0), h - 1)

        let rx = max(4, w / 8), ry = max(4, h / 8)
        let x0 = max(0, cx - rx), x1 = min(w, cx + rx)
        let y0 = max(0, cy - ry), y1 = min(h, cy + ry)
        var samples: [Float] = []
        for y in stride(from: y0, to: y1, by: 2) {
            let row = base.advanced(by: y * rb).assumingMemoryBound(to: Float.self)
            for x in stride(from: x0, to: x1, by: 2) {
                let d = row[x]
                if d.isFinite && d > 0.05 && d < 30 { samples.append(d) }
            }
        }
        guard !samples.isEmpty else { return 0 }
        samples.sort()
        return samples[samples.count / 2]
    }

    // MARK: 主渲染入口

    static func render(source: UIImage,
                       depthData: AVDepthData?,
                       portraitMatte: AVPortraitEffectsMatte?,
                       focusDistance: Float,
                       focusPoint: CGPoint? = nil,
                       blur: PortraitBlurLevel,
                       beautyStrength: Double) -> UIImage {
        guard blur != .off || beautyStrength > 0.01,
              let cgImage = source.cgImage else { return source }

        // CIImage(image:) 不应用 UIImage.imageOrientation，必须显式旋正到显示坐标系，
        // 否则后续 matte / 深度掩膜会与照片差 90°。
        let cgOrientation = cgPropertyOrientation(from: source.imageOrientation)
        let rawCI = CIImage(image: source) ?? CIImage(cgImage: cgImage)
        let baseCI = rawCI.oriented(cgOrientation)
        let extent = baseCI.extent
        let faces = detectFaces(in: baseCI)
        var result = baseCI

        // 1. 背景虚化：系统人像分割 matte 优先，未拿到时退回深度+焦点带
        if blur != .off {
            let facePoint = largestFaceCenter(in: faces)
            let chosenPoint = focusPoint ?? facePoint ?? CGPoint(x: 0.5, y: 0.5)
            let mask: CIImage?
            if let matte = portraitMatte,
               let matteMask = backgroundMask(from: matte, orientation: cgOrientation,
                                              targetSize: extent.size) {
                mask = matteMask
            } else if let depth = depthData {
                mask = makeDepthMask(depthData: depth,
                                     focusDistance: focusDistance,
                                     focusPoint: chosenPoint,
                                     orientation: source.imageOrientation,
                                     targetSize: extent.size)
            } else {
                mask = nil
            }
            if let mask = mask {
                let radius = extent.width * blur.radiusFactor
                let blurred = baseCI.clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": radius])
                    .cropped(to: extent)
                let softMask = mask.applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 2.5])
                result = CIFilter(name: "CIBlendWithMask", parameters: [
                    "inputImage": blurred,
                    "inputBackgroundImage": baseCI,
                    "inputMaskImage": softMask
                ])?.outputImage ?? baseCI
            }
        }

        // 2. 轻度美颜：仅人脸区域轻度柔化 + 提亮，不做瘦脸/大眼变形
        if beautyStrength > 0.01 {
            result = applyLightBeauty(to: result, strength: min(max(beautyStrength, 0), 1),
                                      faces: faces)
        }

        guard let outCG = ciContext.createCGImage(result, from: extent) else { return source }
        return UIImage(cgImage: outCG, scale: source.scale, orientation: .up)
    }

    // MARK: 人像效果 matte（白 = 人物前景，黑 = 背景）

    /// 把 AVPortraitEffectsMatte 旋正并反转为「背景虚化 mask」（黑 = 人物清晰，白 = 背景虚化）。
    /// 当 matte 退化成全白/全黑时返回 nil，让调用方回退到深度图。
    private static func backgroundMask(from matte: AVPortraitEffectsMatte,
                                       orientation: CGImagePropertyOrientation,
                                       targetSize: CGSize) -> CIImage? {
        let oriented = matte.applyingExifOrientation(orientation)
        let buf = oriented.mattingImage
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard w > 8, h > 8 else { return nil }
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let srcBase = CVPixelBufferGetBaseAddress(buf) else { return nil }
        let srcRB = CVPixelBufferGetBytesPerRow(buf)

        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_OneComponent8,
                                  attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let maskBuf = pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(maskBuf, [])
        defer { CVPixelBufferUnlockBaseAddress(maskBuf, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(maskBuf) else { return nil }
        let dstRB = CVPixelBufferGetBytesPerRow(maskBuf)

        var foregroundSum: Double = 0
        for y in 0..<h {
            let srcRow = srcBase.advanced(by: y * srcRB).assumingMemoryBound(to: UInt8.self)
            let dstRow = dstBase.advanced(by: y * dstRB).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                let fg = srcRow[x]
                foregroundSum += Double(fg)
                dstRow[x] = 255 - fg
            }
        }
        let fgRatio = foregroundSum / (255.0 * Double(w * h))
        guard fgRatio > 0.02 && fgRatio < 0.98 else { return nil }

        return fitToExtent(CIImage(cvPixelBuffer: maskBuf), targetSize: targetSize)
    }

    // MARK: 深度图回退掩膜

    /// 生成与照片同尺寸的灰度 mask：黑 = 焦点附近清晰，白 = 远离焦点虚化。
    private static func makeDepthMask(depthData: AVDepthData,
                                      focusDistance: Float,
                                      focusPoint: CGPoint,
                                      orientation: UIImage.Orientation,
                                      targetSize: CGSize) -> CIImage? {
        let fd = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let buf = fd.depthDataMap
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard w > 8, h > 8 else { return nil }

        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let srcBase = CVPixelBufferGetBaseAddress(buf) else { return nil }
        let srcRB = CVPixelBufferGetBytesPerRow(buf)
        let cgOrientation = cgPropertyOrientation(from: orientation)
        let toDisplay = CIImage(cvPixelBuffer: buf).orientationTransform(for: cgOrientation)
        let rawPoint = focusPoint.applying(toDisplay.inverted())
        let fx = CGFloat(w) * rawPoint.x
        let fy = CGFloat(h) * rawPoint.y

        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_OneComponent8,
                                  attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let maskBuf = pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(maskBuf, [])
        defer { CVPixelBufferUnlockBaseAddress(maskBuf, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(maskBuf) else { return nil }
        let dstRB = CVPixelBufferGetBytesPerRow(maskBuf)

        let focus = focusDistance > 0.05 ? focusDistance : 1.5
        // v0.11.15 收紧清晰带、缩短衰减距离，让背景在常规人像距离下明显变糊
        let clearBand = max(0.05, focus * 0.07)
        let falloff = max(0.16, focus * 0.28)
        let spatialBand = CGFloat(max(w, h)) * 0.10

        for y in 0..<h {
            let srcRow = srcBase.advanced(by: y * srcRB).assumingMemoryBound(to: Float.self)
            let dstRow = dstBase.advanced(by: y * dstRB).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                let d = srcRow[x]
                let maskValue: Float
                if d.isFinite && d > 0.05 && d < 30 {
                    let depthDelta = abs(d - focus)
                    let spatialDelta = hypot(CGFloat(x) - fx, CGFloat(y) - fy)
                    let tDepthRaw = Float((depthDelta - clearBand) / falloff)
                    let tDepth = min(max(tDepthRaw, 0), 1)
                    let tSpatialRaw = Float((spatialDelta - spatialBand) / (spatialBand * 3.0))
                    let tSpatial = min(max(tSpatialRaw, 0), 1) * 0.45
                    let t = max(tDepth, tSpatial)
                    maskValue = min(max(t, 0), 1)
                } else {
                    // 深度无效处不强行虚化，避免主体反光面被糊掉
                    maskValue = 0
                }
                dstRow[x] = UInt8(maskValue * 255)
            }
        }

        let rawMask = CIImage(cvPixelBuffer: maskBuf).oriented(cgOrientation)
        return fitToExtent(rawMask, targetSize: targetSize)
    }

    /// 把任意 CIImage 对齐到目标尺寸与原点（0,0）
    private static func fitToExtent(_ image: CIImage, targetSize: CGSize) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return image }
        let normalized = image.transformed(by: CGAffineTransform(translationX: -e.origin.x,
                                                                 y: -e.origin.y))
        let sx = targetSize.width / e.width
        let sy = targetSize.height / e.height
        if abs(sx - 1) < 0.001 && abs(sy - 1) < 0.001 { return normalized }
        return normalized.applyingFilter("CILanczosScaleTransform", parameters: [
            "inputScale": sx,
            "inputAspectRatio": sy / sx
        ])
    }

    // MARK: 人脸检测与轻度美颜

    private static func detectFaces(in image: CIImage) -> [VNFaceObservation] {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        try? handler.perform([request])
        return request.results ?? []
    }

    /// 在旋正后的成片上找最大人脸中心（显示坐标系，左上原点归一化）
    static func preferredFocusPoint(in source: UIImage) -> CGPoint? {
        let cgOrientation = cgPropertyOrientation(from: source.imageOrientation)
        guard let rawCI = CIImage(image: source) else { return nil }
        return largestFaceCenter(in: detectFaces(in: rawCI.oriented(cgOrientation)))
    }

    private static func largestFaceCenter(in faces: [VNFaceObservation]) -> CGPoint? {
        guard let face = faces.max(by: {
            $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height
        }) else { return nil }
        let r = face.boundingBox
        // Vision 归一化坐标原点在左下，转成左上原点
        return CGPoint(x: r.midX, y: 1.0 - r.midY)
    }

    private static func applyLightBeauty(to image: CIImage, strength: Double,
                                         faces: [VNFaceObservation]) -> CIImage {
        guard !faces.isEmpty else { return image }

        let extent = image.extent
        let blurRadius = max(1.2, extent.width * 0.0014)
        let softened = image.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": blurRadius])
            .cropped(to: extent)
        let brightened = softened.applyingFilter("CIColorControls", parameters: [
            "inputBrightness": 0.035 * strength,
            "inputSaturation": 1.0 - 0.06 * strength,
            "inputContrast": 1.0
        ])

        var result = image
        for obs in faces {
            let rect = obs.boundingBox
            let facePx = CGRect(x: rect.origin.x * extent.width + extent.origin.x,
                                y: rect.origin.y * extent.height + extent.origin.y,
                                width: rect.width * extent.width,
                                height: rect.height * extent.height)
            var mask = radialMask(for: facePx)
            if strength < 0.999 {
                mask = CIFilter(name: "CIColorMatrix", parameters: [
                    "inputImage": mask,
                    "inputRVector": CIVector(x: CGFloat(strength), y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: CGFloat(strength), z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(strength), w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
                ])?.outputImage ?? mask
            }
            result = CIFilter(name: "CIBlendWithMask", parameters: [
                "inputImage": brightened,
                "inputBackgroundImage": result,
                "inputMaskImage": mask
            ])?.outputImage ?? result
        }
        return result
    }

    /// 在人脸范围内生成柔和椭圆羽化 mask（黑底白椭圆）
    private static func radialMask(for rect: CGRect) -> CIImage {
        let w = max(64, Int(rect.width / 2))
        let h = max(64, Int(rect.height / 2))
        let wf = CGFloat(w)
        let hf = CGFloat(h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w, space: colorSpace,
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)
        ctx?.setFillColor(UIColor.black.cgColor)
        ctx?.fill(CGRect(x: 0, y: 0, width: wf, height: hf))
        ctx?.setFillColor(UIColor.white.cgColor)
        let ellipse = CGRect(x: wf * 0.12, y: hf * 0.12, width: wf * 0.76, height: hf * 0.76)
        ctx?.fillEllipse(in: ellipse)
        guard let cg = ctx?.makeImage() else {
            return CIImage(color: CIColor.black).cropped(to: CGRect(x: 0, y: 0, width: wf, height: hf))
        }
        let ci = CIImage(cgImage: cg)
        let feathered = ci.applyingFilter("CIGaussianBlur", parameters: ["inputRadius": wf * 0.14])
            .cropped(to: ci.extent)
        let scaleX = rect.width / wf
        let scaleY = rect.height / hf
        return feathered.applyingFilter("CILanczosScaleTransform", parameters: [
            "inputScale": scaleX,
            "inputAspectRatio": scaleY / max(scaleX, 0.0001)
        ]).transformed(by: CGAffineTransform(translationX: rect.origin.x, y: rect.origin.y))
    }
}
