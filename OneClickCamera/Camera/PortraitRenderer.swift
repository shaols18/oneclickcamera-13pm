import AVFoundation
import CoreImage
import UIKit
import Vision

// MARK: - 景深档位

enum PortraitBlurLevel: String, CaseIterable, Identifiable {
    case off = "关"
    case light = "弱"
    case medium = "中"
    case strong = "强"
    var id: String { rawValue }

    /// 相对照片宽度的模糊半径系数
    var radiusFactor: CGFloat {
        switch self {
        case .off: return 0
        case .light: return 0.006
        case .medium: return 0.014
        case .strong: return 0.026
        }
    }
}

// MARK: - 人像深度虚化 + 轻度美颜（纯端侧，Core Image + Vision）

struct PortraitSource {
    let image: UIImage
    let depthData: AVDepthData
    let focusDistance: Float
}

enum PortraitRenderer {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// 从 AVDepthData 读取 float32 深度，取中心区域有效值中位数作为焦点距离。
    static func estimateFocusDistance(_ depth: AVDepthData) -> Float {
        let fd = depth.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let buf = fd.depthDataMap
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard w > 0, h > 0 else { return 0 }
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return 0 }
        let rb = CVPixelBufferGetBytesPerRow(buf)
        var samples: [Float] = []
        let x0 = w / 3, x1 = w * 2 / 3
        let y0 = h / 3, y1 = h * 2 / 3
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

    /// 主渲染入口。深度无效或全部关闭时安全返回原图。
    static func render(source: UIImage,
                       depthData: AVDepthData,
                       focusDistance: Float,
                       blur: PortraitBlurLevel,
                       beautyStrength: Double) -> UIImage {
        guard blur != .off || beautyStrength > 0.01,
              let cgImage = source.cgImage else { return source }

        let oriented = source
        let baseCI = CIImage(image: oriented) ?? CIImage(cgImage: cgImage)
        let extent = baseCI.extent
        var result = baseCI

        // 1. 景深虚化（深度图需按照片 EXIF 方向旋正后才能与 CIImage 对齐）
        if blur != .off,
           let mask = makeDepthMask(depthData: depthData,
                                    focusDistance: focusDistance,
                                    targetSize: extent.size,
                                    orientation: source.imageOrientation) {
            let radius = extent.width * blur.radiusFactor
            let blurred = baseCI.clampedToExtent().applyingFilter("CIGaussianBlur",
                                                                  parameters: ["inputRadius": radius])
                .cropped(to: extent)
            let softMask = mask.applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 3.0])
            result = CIFilter(name: "CIBlendWithMask", parameters: [
                "inputImage": blurred,
                "inputBackgroundImage": baseCI,
                "inputMaskImage": softMask
            ])?.outputImage ?? baseCI
        }

        // 2. 轻度美颜：仅人脸区域轻度柔化 + 提亮，不做瘦脸/大眼变形
        if beautyStrength > 0.01 {
            result = applyLightBeauty(to: result, strength: min(max(beautyStrength, 0), 1))
        }

        // CIImage(image:) 已按 source.imageOrientation 旋正像素，输出必须为 .up，
        // 否则横拍时贴回原 orientation 会让成片再旋转 90°。
        guard let outCG = ciContext.createCGImage(result, from: extent) else { return source }
        return UIImage(cgImage: outCG, scale: source.scale, orientation: .up)
    }

    /// 生成与照片同尺寸的灰度 mask：黑 = 清晰（焦点附近），白 = 虚化（远离焦点）
    private static func makeDepthMask(depthData: AVDepthData,
                                      focusDistance: Float,
                                      targetSize: CGSize,
                                      orientation: UIImage.Orientation) -> CIImage? {
        let fd = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let buf = fd.depthDataMap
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
                                  attrs as CFDictionary, &pixelBuffer) != kCVReturnSuccess,
              let maskBuf = pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(maskBuf, [])
        defer { CVPixelBufferUnlockBaseAddress(maskBuf, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(maskBuf) else { return nil }
        let dstRB = CVPixelBufferGetBytesPerRow(maskBuf)

        let focus = focusDistance > 0.05 ? focusDistance : 1.5
        // 焦点附近的清晰带宽度随焦点距离缩放，远景给更大景深
        let clearBand = max(0.12, focus * 0.18)
        let falloff = max(0.35, focus * 0.55)

        for y in 0..<h {
            let srcRow = srcBase.advanced(by: y * srcRB).assumingMemoryBound(to: Float.self)
            let dstRow = dstBase.advanced(by: y * dstRB).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                let d = srcRow[x]
                let maskValue: Float
                if d.isFinite && d > 0.05 && d < 30 {
                    let delta = abs(d - focus)
                    let t = (delta - clearBand) / falloff
                    maskValue = min(max(t, 0), 1)
                } else {
                    // 深度无效处不强行虚化，避免主体反光面被糊掉
                    maskValue = 0
                }
                dstRow[x] = UInt8(maskValue * 255)
            }
        }

        let rawMask = CIImage(cvPixelBuffer: maskBuf)
            .oriented(forExifOrientation: Int32(orientation.rawValue))
        let orientedExtent = rawMask.extent
        let normalized = rawMask.transformed(
            by: CGAffineTransform(translationX: -orientedExtent.origin.x,
                                  y: -orientedExtent.origin.y))
        let scaleX = targetSize.width / max(orientedExtent.width, 1)
        let scaleY = targetSize.height / max(orientedExtent.height, 1)
        return normalized.applyingFilter("CILanczosScaleTransform", parameters: [
            "inputScale": scaleX,
            "inputAspectRatio": scaleY / max(scaleX, 0.0001)
        ])
    }

    /// Vision 检测人脸，对人脸区域做极轻的柔化与提亮
    private static func applyLightBeauty(to image: CIImage, strength: Double) -> CIImage {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        try? handler.perform([request])
        guard let faces = request.results, !faces.isEmpty else { return image }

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
            // Vision 使用归一化坐标且原点在左下，与 CIImage 一致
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
