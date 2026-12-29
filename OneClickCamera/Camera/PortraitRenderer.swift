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
    /// "person"/"object" = iOS17 分主体，点谁保谁；
    /// "person-all"/"object-all" = 全体主体保清晰；
    /// "miss" = 点在主体外，未虚化；"matte" = 系统 matte；
    /// "depth" = 深度回退；"none" = 未虚化
    let path: String
    /// 本次实际使用的焦点距离（米；深度路径下有效）
    let focusDistance: Float
    /// 画面里识别到几个主体（iOS17 分主体路径下有值）
    var subjectCount: Int = 0
    /// 点按是否命中主体
    var tappedSubject: Bool = true
    /// v0.11.21 诊断：保留区域占画面比例、点中实例占比、结果来源。
    /// 用来复盘"分割器是否把背景误判成主体"——这正是 0.11.20 拍杯子时
    /// path=person 却糊不干净上部背景的原因。
    var coverage: Double = 0
    var tapCoverage: Double = 0
    var segmentSource: String = ""
    /// v0.11.23 诊断：色温校正实际用的目标值 / 参考值。
    /// 记录**实际生效**的值而不是调用方传进来的值：目标色温不合法时函数会原样返回，
    /// 若照抄入参，CSV 会写着「已校色 3200K」而画面根本没变，反而误导排查。
    var wbTargetKelvin: Float = -1
    var wbCurrentKelvin: Float = -1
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
    /// v0.11.17：虚化 mask 改为**语义人物分割优先**。
    ///
    /// 为什么不再优先 matte / 深度：
    /// 1x 走 `.builtInWideAngleCamera`（单颗物理广角），Apple 明确要求深度采集必须
    /// 用 dual/triple 虚拟设备，因此 `photo.depthData` 与 `portraitEffectsMatte`
    /// 在本机恒为 nil——实测标定日志 render_path 一直是 `-`，虚化从未生效。
    /// 语义分割只需要 RGB，任何镜头都能用，且回答的是「这是不是人」，
    /// 比「这个像素离镜头几米」更贴合「我点的人要完整清晰」。
    ///
    /// 优先级：语义分割（分人/全体人）→ 系统 matte → 深度 → 不虚化。
    static func renderDetailed(source: UIImage,
                               depthData: AVDepthData?,
                               portraitMatte: AVPortraitEffectsMatte?,
                               focusDistance: Float,
                               focusPoint: CGPoint? = nil,
                               blur: PortraitBlurLevel,
                               beautyStrength: Double,
                               targetKelvin: Float = 0,
                               currentKelvin: Float = 0) -> PortraitRenderOutcome {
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
        let orientedCI = rawCI.oriented(cgOrientation)
        // v0.11.23：软件层色温校正放在虚化之前。
        // 顺序很重要：先校色再模糊，模糊处理的才是最终颜色，
        // 否则色温变化会让已经糊好的背景边缘重新出现色差。
        // 单颗广角硬件层已做过色温时，这里 current≈target，几乎不产生变换。
        let baseCI: CIImage
        var wbUsedTarget: Float = -1
        var wbUsedCurrent: Float = -1
        if targetKelvin > 1000 {
            let (img, usedCurrent) = applySoftwareWhiteBalance(orientedCI,
                                                               currentKelvin: currentKelvin,
                                                               targetKelvin: targetKelvin)
            baseCI = img
            wbUsedTarget = targetKelvin
            wbUsedCurrent = usedCurrent
        } else {
            baseCI = orientedCI
        }
        let extent = baseCI.extent
        let faces = detectFaces(in: baseCI)
        var result = baseCI
        var pathUsed = "none"
        var subjectCount = 0
        var tappedSubject = true
        var segCoverage: Double = 0
        var segTapCoverage: Double = 0
        var segSource = ""

        // 1. 背景虚化
        //
        // v0.11.23：改为「深度优先 + 分割修正」，与 iPhone 的做法同构。
        //
        // 旧逻辑是「语义分割 → matte → 深度」三级互斥回退，问题在于：
        //  · 单颗广角没有深度图，分割只能二值切一刀，没有纵深感；
        //  · 一旦切到双摄拿到深度图，旧逻辑又会因为分割**先**返回而
        //    根本用不上深度图（分割优先命中，深度是第三级）。
        //
        // 现在的顺序：
        //  · 有深度图 → 用深度算纵深带状 mask（近处清晰、远处渐糊），
        //    再用语义分割做**边界收紧**（把主体外的深度带压回虚化）；
        //  · 没深度图 → 退回纯分割（老路径，保证单颗广角仍可用）。
        if blur != .off {
            let facePoint = largestFaceCenter(in: faces)
            let chosenPoint = focusPoint ?? facePoint ?? CGPoint(x: 0.5, y: 0.5)
            var mask: CIImage?

            // 语义分割结果先算出来：无论走深度还是纯分割都要用（做边界修正）
            var segMaskForEdge: CIImage?
            var seg: SubjectSegmenter.Result?
            if let s = SubjectSegmenter.segment(baseCI, tapPoint: focusPoint) {
                seg = s
                subjectCount = s.subjectCount
                tappedSubject = s.tappedSubject
                segCoverage = s.coverage
                segTapCoverage = s.tapCoverage
                segSource = s.source
                // 分割输出 255 = 保留（主体），反转后才是「白 = 虚化」。
                segMaskForEdge = invertedMask(from: s.mask,
                                              orientation: cgOrientation,
                                              targetSize: extent.size)
            }

            if let depth = depthData {
                // 有真深度：以深度为主。这条路只有在双摄/三摄虚拟设备上才会进。
                let depthMask = makeDepthMask(depthData: depth,
                                              focusDistance: effectiveFocus,
                                              focusPoint: chosenPoint,
                                              orientation: source.imageOrientation,
                                              targetSize: extent.size)
                if let dm = depthMask {
                    if let sm = segMaskForEdge {
                        // 两者相乘：既要「在主体之外的深度范围」又要「不是主体」。
                        // 这样主体边缘由分割收紧，纵深由深度决定，各取所长。
                        mask = multiplyMask(dm, sm)
                        pathUsed = "depth+seg"
                    } else {
                        mask = dm
                        pathUsed = "depth"
                    }
                }
            }

            if mask == nil, let sm = segMaskForEdge, let s = seg {
                // 无深度（单颗广角）或深度算失败：退回纯语义分割。
                mask = sm
                pathUsed = s.path
            } else if mask == nil, let matte = portraitMatte,
                      let matteMask = backgroundMask(from: matte, orientation: cgOrientation,
                                                     targetSize: extent.size) {
                mask = matteMask
                pathUsed = "matte"
            }

            // v0.11.18：判断依据从 `tappedSubject` 改为 `path != "miss"`。
            // 原因：点空后兜底保最大主体（path 为 "person-auto"/"object-auto"）
            // 时 tappedSubject 故意记为 false（表示「不是点中的，是兜底选的」，
            // 写进标定 CSV 用），但虚化**必须照做**。若仍用 tappedSubject 当门槛，
            // 兜底路径会被静默跳过，等于又把虚化关掉了。
            // 只有真正的退化情况（path == "miss"，mask 全黑）才跳过，
            // 否则反转成全白会把整张照片糊成一片。
            if let mask = mask, pathUsed != "miss" {
                let radius = extent.width * blur.radiusFactor
                let blurred = baseCI.clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": radius])
                    .cropped(to: extent)
                // v0.11.23：羽化半径从 2.5 提到 4.0。
                // 实测（09:48 那张杯子）上部残留 lapvar 44~522，说明边界漏细节。
                // 加宽羽化让「清晰 → 虚化」的过渡更连续，观感接近光学的渐变。
                let softMask = mask.applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 4.0])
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
            return PortraitRenderOutcome(image: source, path: "none",
                                         focusDistance: effectiveFocus,
                                         wbTargetKelvin: wbUsedTarget,
                                         wbCurrentKelvin: wbUsedCurrent)
        }
        let out = UIImage(cgImage: outCG, scale: source.scale, orientation: .up)
        return PortraitRenderOutcome(image: out, path: pathUsed,
                                     focusDistance: effectiveFocus,
                                     subjectCount: subjectCount,
                                     tappedSubject: tappedSubject,
                                     coverage: segCoverage,
                                     tapCoverage: segTapCoverage,
                                     segmentSource: segSource,
                                     wbTargetKelvin: wbUsedTarget,
                                     wbCurrentKelvin: wbUsedCurrent)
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

    /// 把分割器输出的前景 mask（255 = 主体）反转成 CIBlendWithMask 需要的「背景 mask」
    /// （白 = 用模糊图）。**不依赖深度图**。
    ///
    /// 关键：分割跑在 `baseCI` 上，而 `baseCI` 已经 `oriented(cgOrientation)` 旋正到
    /// 显示方向，所以 Vision 回来的 mask 也**已经是显示方向**。这里绝不能再按 EXIF
    /// 方向旋一次，否则竖拍会整体转 90°、贴到错误的边上。只需反转 + 缩放到成片尺寸。
    private static func invertedMask(from mask: CVPixelBuffer,
                                     orientation: CGImagePropertyOrientation,
                                     targetSize: CGSize) -> CIImage? {
        // orientation 仅作为调用契约保留（分割输入已旋正，此处不再施加）
        _ = orientation
        let w = CVPixelBufferGetWidth(mask)
        let h = CVPixelBufferGetHeight(mask)
        guard w > 8, h > 8,
              CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent8 else {
            return nil
        }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let srcBase = CVPixelBufferGetBaseAddress(mask) else { return nil }
        let srcRB = CVPixelBufferGetBytesPerRow(mask)

        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_OneComponent8,
                                  attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
              let out = pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(out) else { return nil }
        let dstRB = CVPixelBufferGetBytesPerRow(out)

        for y in 0..<h {
            let sRow = srcBase.advanced(by: y * srcRB).assumingMemoryBound(to: UInt8.self)
            let dRow = dstBase.advanced(by: y * dstRB).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                dRow[x] = 255 - sRow[x]
            }
        }
        return fitToExtent(CIImage(cvPixelBuffer: out), targetSize: targetSize)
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
    /// 两张 mask 逐像素相乘（都是「白 = 虚化」语义）。
    ///
    /// 用于把「深度决定的虚化范围」和「分割决定的主体外区域」取交集：
    /// 结果只在**既不属于主体、又处在非焦点景深**的地方虚化。
    /// 这样主体边界由分割收紧（深度图边缘模糊，会产生光晕），
    /// 纵深层次由深度给出（分割完全给不了）。iPhone 人像正是这么做的。
    private static func multiplyMask(_ a: CIImage, _ b: CIImage) -> CIImage {
        let e = a.extent
        let bb = b.extent
        // 尺寸不一致时先把 b 拉到 a 的尺寸再乘，否则乘积只覆盖重叠区，
        // 边缘会出现一条未处理的硬边。
        //
        // 注意：缩放必须以原点为基准。mask 图的 extent 不一定从 (0,0) 起
        // （CIGaussianBlur 会向外扩张 extent），直接 scale 会把平移量一起放大，
        // 结果是两张 mask 错位——那比不做交集更糟。所以先归零再缩放。
        let fitted: CIImage
        if abs(bb.width - e.width) > 0.5 || abs(bb.height - e.height) > 0.5 {
            let sx = e.width / max(bb.width, 1)
            let sy = e.height / max(bb.height, 1)
            fitted = b
                .transformed(by: CGAffineTransform(translationX: -bb.origin.x,
                                                   y: -bb.origin.y))
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        } else {
            fitted = b
        }
        return a.applyingFilter("CIMultiplyBlendMode", parameters: [
            "inputBackgroundImage": fitted
        ]).cropped(to: e)
    }

    /// 软件层色温校正（v0.11.23）。
    ///
    /// 为什么需要：实测 `builtInDualCamera` / `builtInDualWideCamera` 的
    /// `isLockingWhiteBalanceWithCustomDeviceGainsSupported = false`，
    /// 硬件层无法指定精确色温。但色温本质是通道增益的数学运算，
    /// 完全可以放到出片阶段用 `CITemperatureAndTint` 做。
    ///
    /// 做法：先拿到相机当前实际白平衡（`deviceWhiteBalanceGains` 换算成色温），
    /// 把它作为 `inputNeutral`（"当前看起来是中性的色温"），
    /// 目标色温作为 `inputTargetNeutral`（"我想让它看起来是中性的色温"）。
    /// 这样无论自动白平衡漂到哪里，输出都会收敛到预设值。
    ///
    /// - Returns: 校色后的图，以及实际用作「当前色温」的参考值
    ///   （调用方传入未知色温时这里会替换成 5500K，CSV 需要记真实值）。
    @discardableResult
    static func applySoftwareWhiteBalance(_ image: CIImage,
                                          currentKelvin: Float,
                                          targetKelvin: Float) -> (CIImage, Float) {
        guard targetKelvin > 1000, targetKelvin < 20000 else { return (image, -1) }
        // 当前色温未知时，以 5500K（日光）为中性参考做相对校正。
        // 不追求绝对准确，至少保证「预设之间色温有可辨差异」。
        let neutral = (currentKelvin > 1000 && currentKelvin < 20000) ? currentKelvin : 5500
        guard abs(neutral - targetKelvin) > 30 else { return (image, neutral) }
        let f = CIFilter(name: "CITemperatureAndTint", parameters: [
            "inputImage": image,
            // inputNeutral / inputTargetNeutral 是 CIVector(x: 色温, y: 色调)
            "inputNeutral": CIVector(x: CGFloat(neutral), y: 0),
            "inputTargetNeutral": CIVector(x: CGFloat(targetKelvin), y: 0)
        ])
        return (f?.outputImage ?? image, neutral)
    }

    /// 把相机的白平衡增益换算成近似色温，供软件色温校正当参考。
    ///
    /// 必须做区间钳制：`temperatureAndTintValues(for:)` 对超出
    /// 1...maxWhiteBalanceGain 的增益会抛 Objective-C 异常（不是返回错误），
    /// 一旦抛就是闪退。双摄虚拟设备上白平衡处于 continuousAuto 模式，
    /// 增益由系统随时改写，无法假设它一定合法，所以自己先夹一遍。
    static func currentKelvin(from device: AVCaptureDevice) -> Float {
        let maxGain = max(device.maxWhiteBalanceGain, 1)
        var g = device.deviceWhiteBalanceGains
        g.redGain = min(max(g.redGain, 1), maxGain)
        g.greenGain = min(max(g.greenGain, 1), maxGain)
        g.blueGain = min(max(g.blueGain, 1), maxGain)
        let tt = device.temperatureAndTintValues(for: g)
        // 换算结果偶尔会落在物理区间外（增益极端时），超出就当未知处理，
        // 让 applySoftwareWhiteBalance 退回 5500K 中性参考，不至于画出鬼色。
        guard tt.temperature > 1000, tt.temperature < 20000 else { return 0 }
        return tt.temperature
    }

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
