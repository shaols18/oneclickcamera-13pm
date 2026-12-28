import AVFoundation
import CoreImage
import Vision

/// 从单帧照片里分割出「主体」，**不依赖深度图**。人和物都支持。
///
/// 为什么必须有它：iPhone 13 Pro Max 上 `.builtInWideAngleCamera`（单颗物理广角）
/// 拿不到 depthData —— Apple 文档明确要求深度采集必须用 `.builtInDualCamera` /
/// `.builtInTripleCamera` 这类虚拟设备。于是 `photo.depthData` 恒为 nil，
/// 旧的「深度阈值 + 焦点带」人像虚化 100% 静默失效
/// （标定日志 `calibration_13pm.csv` 的 render_path 恒为 `-`）。
///
/// 语义分割只要 RGB 就能用，任何镜头都行；而且它回答的是「这是不是主体」，
/// 比深度更贴合用户诉求——深度只给距离，同一只手处在不同距离就会被切成两半，
/// 而「我点的主体要完整清晰」需要的是身份判断，不是距离判断。
///
/// v0.11.17 起同时覆盖**非人主体**：拍咖啡杯、静物、美食时，
/// 人像分割会因为「画面里没人」而整体退化成不虚化。因此加入
/// `VNGenerateForegroundInstanceMaskRequest`（iOS 17，分割显著前景物体，不限人）。
enum SubjectSegmenter {

    struct Result {
        /// 低分辨率前景 mask（OneComponent8）：255 = 目标主体，0 = 背景/其他物体
        let mask: CVPixelBuffer
        /// 点按落点是否命中某个主体（nil tapPoint 时恒为 true）
        let tappedSubject: Bool
        /// 画面里识别到几个主体
        let subjectCount: Int
        /// 实际走的路径，写进标定 CSV：
        /// "person" / "object" = 分主体；"person-all" / "object-all" = 全体；
        /// "miss" = 点在主体外，未虚化
        let path: String
    }

    /// 分割输入用的长边上限。Vision 内部也会缩放，但自己控制输入尺寸
    /// 能保证 4032×3024 的原图不会让 `.accurate` 卡到几百毫秒。
    private static let maxSide: CGFloat = 1024

    static func segment(_ image: CIImage, tapPoint: CGPoint?) -> Result? {
        let scaled = downscale(image)
        if #available(iOS 17.0, *) {
            // 先按人分：人物边缘（发丝、手指）明显优于通用物体分割，
            // 画面里有人时优先走这条。
            let person = segment(image: scaled, tapPoint: tapPoint, kind: .person)
            // 人物分割「命中」才直接用。若它判为 miss（用户点的是杯子而不是人），
            // 不能就此收工——画面里可能同时有人和杯，用户要的是他点的那个。
            // 这时继续按通用前景物体分一次，把杯子找出来。
            if let p = person, p.path != "miss" { return p }
            // 没有人（咖啡杯、静物、美食）→ 按通用前景物体分。
            let object = segment(image: scaled, tapPoint: tapPoint, kind: .object)
            if let o = object { return o }
            return person
        }
        // iOS 16 回退：只能整体分人，分不出个体也认不了物体。
        return segmentAllPeople(scaled, tapPoint: tapPoint)
    }

    // MARK: iOS 17+ 分主体（点谁保谁）

    @available(iOS 17.0, *)
    private enum Kind { case person, object }

    @available(iOS 17.0, *)
    private static func segment(image: CIImage, tapPoint: CGPoint?, kind: Kind) -> Result? {
        let req: VNImageBasedRequest
        switch kind {
        case .person: req = VNGeneratePersonInstanceMaskRequest()
        case .object: req = VNGenerateForegroundInstanceMaskRequest()
        }
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        do {
            try handler.perform([req])
        } catch {
            return nil
        }
        guard let obs = req.results?.first as? VNInstanceMaskObservation else { return nil }
        let buf = obs.instanceMask
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard w > 8, h > 8,
              CVPixelBufferGetPixelFormatType(buf) == kCVPixelFormatType_OneComponent8 else {
            return nil
        }

        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let src = CVPixelBufferGetBaseAddress(buf) else { return nil }
        let srcRB = CVPixelBufferGetBytesPerRow(buf)

        // instanceMask 用不同整数值标记各实例：0 = 背景，1/2/3… = 第 n 个主体。
        // 直接读像素值就知道「点中的是第几个」，不必依赖 instanceAtPoint
        // （那个 API 会再跑一遍，白花时间）。
        var targetValue: UInt8 = 0
        if let p = tapPoint {
            let cx = min(max(Int(p.x * CGFloat(w)), 0), w - 1)
            // Vision 输出的缓冲行 0 在图像顶部，与左上原点归一化坐标一致
            let cy = min(max(Int(p.y * CGFloat(h)), 0), h - 1)
            let row = src.advanced(by: cy * srcRB).assumingMemoryBound(to: UInt8.self)
            targetValue = row[cx]
        }

        var distinct = Set<UInt8>()
        // 同时统计每个实例的像素数，用来在「点空」时选出最大主体。
        // 用固定 256 大小的数组，比 Dictionary 遍历更快，也不会在热路径上分配。
        var pixelCount = [Int](repeating: 0, count: 256)
        for y in 0..<h {
            let row = src.advanced(by: y * srcRB).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w where row[x] != 0 {
                distinct.insert(row[x])
                pixelCount[Int(row[x])] += 1
            }
        }
        let count = distinct.count
        guard count > 0 else { return nil }

        let base = (kind == .person) ? "person" : "object"

        // v0.11.18：点空不再直接放弃虚化。
        // 旧行为是「点在背景上 → 不虚化 + 提示未识别到主体」，但实测这会被
        // 当成「功能又坏了」：用户点歪一点就得不到任何景深，观感上等于失效。
        // iPhone 的做法是点哪都有景深，因此这里改为**自动保最大主体清晰**。
        var keepValue = targetValue
        var tappedHit = (tapPoint == nil) || targetValue != 0
        if !tappedHit {
            // 选出像素数最多的实例（最大主体）作为保清晰对象
            var bestValue: UInt8 = 0
            var bestCount = 0
            for v in distinct {
                let c = pixelCount[Int(v)]
                if c > bestCount {
                    bestCount = c
                    bestValue = v
                }
            }
            guard bestValue != 0 else { return nil }
            keepValue = bestValue
            tappedHit = false   // 记录「这是兜底选的，不是点中的」，写进标定 CSV
        }

        // keep = 要保留的实例值。tapPoint 为 nil 时保留全部主体。
        let keep: Set<UInt8> = tapPoint == nil ? distinct : [keepValue]
        guard let out = makeMask(w, h),
              let dst = CVPixelBufferGetBaseAddress(out) else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        let dstRB = CVPixelBufferGetBytesPerRow(out)
        var kept = 0
        let total = w * h
        for y in 0..<h {
            let sRow = src.advanced(by: y * srcRB).assumingMemoryBound(to: UInt8.self)
            let dRow = dst.advanced(by: y * dstRB).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                if keep.contains(sRow[x]) {
                    dRow[x] = 255
                    kept += 1
                } else {
                    dRow[x] = 0
                }
            }
        }
        // 覆盖率保护：分割偶尔会给出退化结果（几乎全黑 = 没分到主体，
        // 或几乎全白 = 把整幅背景都当成主体）。两种情况都必须跳过虚化——
        // 否则全黑 mask 反转成全白，会把整张照片糊成一片。
        let ratio = Double(kept) / Double(max(total, 1))
        if ratio < 0.005 || ratio > 0.98 {
            guard let blank = makeMask(w, h) else { return nil }
            return Result(mask: blank, tappedSubject: false,
                          subjectCount: count, path: "miss")
        }
        // path 区分：`person`/`object` = 点中；`person-auto`/`object-auto` = 点空后兜底；
        // `-all` = 无点按信息保留全部主体。
        let path: String
        if tapPoint == nil {
            path = "\(base)-all"
        } else if tappedHit {
            path = base
        } else {
            path = "\(base)-auto"
        }
        return Result(mask: out, tappedSubject: tappedHit, subjectCount: count, path: path)
    }

    // MARK: iOS 16 回退（全体人分割）

    private static func segmentAllPeople(_ image: CIImage, tapPoint: CGPoint?) -> Result? {
        let req = VNGeneratePersonSegmentationRequest()
        req.qualityLevel = .accurate
        req.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        do {
            try handler.perform([req])
        } catch {
            return nil
        }
        guard let obs = req.results?.first else { return nil }
        let buf = obs.pixelBuffer
        // 回退路径分不出个体、也认不了物体，只能全体保清晰。
        // 点按位置无法判定命中与否，因此不做「点在背景就不虚化」——
        // 宁可虚化也不静默失效（静默失效正是 v0.11.16 之前的老毛病）。
        _ = tapPoint
        return Result(mask: buf, tappedSubject: true, subjectCount: 0, path: "person-all")
    }

    // MARK: 工具

    /// 缩小到长边不超过 maxSide，保持比例；已经够小则原样返回。
    private static func downscale(_ image: CIImage) -> CIImage {
        let e = image.extent
        let longest = max(e.width, e.height)
        guard longest > maxSide, longest > 0 else { return image }
        let scale = maxSide / longest
        return image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    }

    /// 建一张全 0（= 全部不保留）的 OneComponent8 缓冲。
    /// 建不出来就返回 nil，让调用方跳过虚化——
    /// 绝不能返回假缓冲，否则 CIBlendWithMask 会拿垃圾数据乱糊。
    private static func makeMask(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                  kCVPixelFormatType_OneComponent8,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let out = pb else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        if let base = CVPixelBufferGetBaseAddress(out) {
            let rb = CVPixelBufferGetBytesPerRow(out)
            for y in 0..<h {
                memset(base.advanced(by: y * rb), 0, w)
            }
        }
        CVPixelBufferUnlockBaseAddress(out, [])
        return out
    }
}
