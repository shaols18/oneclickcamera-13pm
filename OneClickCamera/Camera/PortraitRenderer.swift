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

/// 一次渲染实际走了哪条路径，写进标定 CSV 以便复盘（v0.11.16 新增）
struct PortraitRenderOutcome {
    let image: UIImage
    /// "matte" = 人像分割保人物；"depth" = 按点按深度定焦；"none" = 未虚化
    let path: String
    /// 本次实际使用的焦点距离（米；深度路径下有效）
    let focusDistance: Float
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

    // MARK: 坐标换算（显示归一化 → 传感器像素）

    /// 把「显示坐标系（左上原点、0..1 归一化）」的点换算成传感器深度缓冲的采样下标。
    ///
    /// v0.11.16 修正：`orientationTransform` 是**像素空间**的仿射变换，
    /// 其平移量与输出量级都是像素。旧代码把 0..1 的归一化点直接喂进去，
    /// 结果无论点在哪都会被夹到画面角落（示例：竖拍 768×576，输入 (0.5,0.5)
    /// 得 (575.5, 0.5) → 夹紧成 (576,0)），于是「焦点距离」取的是角落背景，
    /// 清晰带落在背景上、人物被判为远离焦点而虚化——正是「点的地方糊、背景清晰」。
    ///
    /// 正确顺序：归一化 → 乘尺寸得显示像素（CI 左下原点）→ 逆方向变换回传感器像素
    /// → 再转回缓冲的行号（缓冲行 0 在图像顶部，CI 的 y 轴在底部，故需翻转）。
    private static func sensorPixel(for displayPoint: CGPoint,
                                    bufferWidth w: Int,
                                    bufferHeight h: Int,
                                    toDisplay: CGAffineTransform) -> (x: Int, y: Int) {
        let wf = CGFloat(w)
        let hf = CGFloat(h)
        // 1) 归一化（左上原点）→ 显示像素（CI 左下原点）
        let displayPx = CGPoint(x: displayPoint.x * wf,
                                y: (1.0 - displayPoint.y) * hf)
        // 2) 逆变换回传感器像素（传感器缓冲自身的坐标，左下原点）
        let raw = displayPx.applying(toDisplay.inverted())
        // 3) 左下原点 → 缓冲行号（顶部为 0）
        let x = min(max(Int(raw.x.rounded(.down)), 0), w - 1)
        let y = min(max(Int((hf - raw.y).rounded(.down)), 0), h - 1)
        return (x, y)
    }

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
        let pt = sensorPixel(for: display, bufferWidth: w, bufferHeight: h, toDisplay: toDisplay)
        let cx = pt.x
        let cy = pt.y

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
        renderDetailed(source: source, depthData: depthData, portraitMatte: portraitMatte,
                       focusDistance: focusDistance, focusPoint: focusPoint,
                       blur: blur, beautyStrength: beautyStrength).image
    }

    /// v0.11.16：返回成像结果 + 实际渲染路径，供标定 CSV 记录。
    ///
    /// 「matte 与点按协调」规则：
    /// - 点按落在人物上（matte 前景值 > 0.35）或用户没点过 → 用 matte，保人物清晰、背景虚化；
    /// - 点按明确落在背景（matte 前景值 ≤ 0.35）→ 说明用户想让背景清晰，
    ///   此时改用「以点按处深度为中心的深度掩膜」，让背景保住、人物虚化。
    static func renderDetailed(source: UIImage,
                               depthData: AVDepthData?,
                               portraitMatte: AVPortraitEffectsMatte?,
                               focusDistance: Float,
                               focusPoint: CGPoint? = nil,
                               blur: PortraitBlurLevel,
                               beautyStrength: Double) -> PortraitRenderOutcome {
        guard blur != .off || beautyStrength > 0.01,
              let cgImage = source.cgImage else {
            return PortraitRenderOutcome(image: source, path: "none", focusDistance: focusDistance)
        }

        // CIImage(image:) 不应用 UIImage.imageOrientation，必须显式旋正到显示坐标系，
        // 否则后续 matte / 深度掩膜会与照片差 90°。
        let cgOrientation = cgPropertyOrientation(from: source.imageOrientation)
        // 焦点距离无效时（取点失败）统一按 1.5m 兜底，并把真正用的值回报给调用方，
        // 否则标定 CSV 里记 0 无法判断当时到底按什么距离算的。
        let effectiveFocus = focusDistance > 0.05 ? focusDistance : 1.5
        let rawCI = CIImage(image: source) ?? CIImage(cgImage: cgImage)
        let baseCI = rawCI.oriented(cgOrientation)
        let extent = baseCI.extent
        let faces = detectFaces(in: baseCI)
        var result = baseCI
        var pathUsed = "none"

        // 1. 背景虚化：matte 优先，点按落背景时改用深度，都没有则不虚化
        if blur != .off {
            let facePoint = largestFaceCenter(in: faces)
            let chosenPoint = focusPoint ?? facePoint ?? CGPoint(x: 0.5, y: 0.5)
            let mask: CIImage?
            // 点按位置在 matte 中的前景值：> 0.35 视为点在人物上
            let tapForeground: Double? = {
                guard let matte = portraitMatte, let point = focusPoint else { return nil }
                return matteForegroundRatio(matte, orientation: cgOrientation, at: point)
            }()
            let tapOnBackground = (tapForeground.map { $0 <= 0.35 }) ?? false

            if let matte = portraitMatte, !tapOnBackground,
               let matteMask = backgroundMask(from: matte, orientation: cgOrientation,
                                              targetSize: extent.size) {
                mask = matteMask
                pathUsed = "matte"
            } else if let depth = depthData {
                mask = makeDepthMask(depthData: depth,
                                     focusDistance: effectiveFocus,
                                     focusPoint: chosenPoint,
                                     orientation: source.imageOrientation,
                                     targetSize: extent.size)
                pathUsed = mask == nil ? "none" : "depth"
            } else if let matte = portraitMatte,
                      let matteMask = backgroundMask(from: matte, orientation: cgOrientation,
                                                     targetSize: extent.size) {
                // 点在背景但没有深度图可用时，退回 matte（总比不虚化好）
                mask = matteMask
                pathUsed = "matte"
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

        guard let outCG = ciContext.createCGImage(result, from: extent) else {
            return PortraitRenderOutcome(image: source, path: "none", focusDistance: focusDistance)
        }
        let out = UIImage(cgImage: outCG, scale: source.scale, orientation: .up)
        return PortraitRenderOutcome(image: out, path: pathUsed, focusDistance: effectiveFocus)
    }

    /// 读取 matte 在指定显示点（左上原点归一化）附近的前景占比（0 = 纯背景，1 = 纯人物）。
    /// 取 5×5 小块平均，避免单像素噪点导致误判。
    static func matteForegroundRatio(_ matte: AVPortraitEffectsMatte,
                                     orientation: CGImagePropertyOrientation,
                                     at displayPoint: CGPoint) -> Double {
        let oriented = matte.applyingExifOrientation(orientation)
        let buf = oriented.mattingImage
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard w > 8, h > 8 else { return 0 }
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return 0 }
        let rb = CVPixelBufferGetBytesPerRow(buf)
        let cx = min(max(Int(displayPoint.x * CGFloat(w)), 0), w - 1)
        // matte 是像素缓冲，行 0 在顶部，与左上原点一致，无需翻转
        let cy = min(max(Int(displayPoint.y * CGFloat(h)), 0), h - 1)
        var sum = 0.0
        var count = 0
        for y in (cy - 2)...(cy + 2) {
            guard y >= 0, y < h else { continue }
            let row = base.advanced(by: y * rb).assumingMemoryBound(to: UInt8.self)
            for x in (cx - 2)...(cx + 2) {
                guard x >= 0, x < w else { continue }
                sum += Double(row[x])
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        return sum / (255.0 * Double(count))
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
        // v0.11.16：旧代码用 rawPoint（已是像素量级）再乘 w/h，得到几十万像素，
        // 空间项对整张图恒定压 45% 模糊，主体比背景糊得更厉害。这里直接取像素坐标。
        let fp = sensorPixel(for: focusPoint, bufferWidth: w, bufferHeight: h, toDisplay: toDisplay)
        let fx = CGFloat(fp.x)
        let fy = CGFloat(fp.y)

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
