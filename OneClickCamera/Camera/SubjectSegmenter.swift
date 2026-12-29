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
///
/// v0.11.20 修的是**回退链断裂**：v0.11.19 在「person 与 object 两个实例请求
/// 都返回 nil」时直接 `return person`（= nil），永远走不到
/// `VNGeneratePersonSegmentationRequest`，更走不到显著性兜底。
/// 标定 CSV 的硬证据是 render_path = `none` + subject_count = 0
/// （已经进了渲染分支，但分割器交不出 mask）。
/// 现在改成严格四级回退，任何一级拿不到可用 mask 都**交给下一级**，不允许提前返回 nil：
///   1. 实例分割（分人 / 分物，点谁保谁）
///   2. 全体人分割（iOS 15+，最稳，但分不出个体也认不了物体）
///   3. 显著性兜底（iOS 13+，自适应阈值，不要求画面里有人/有可识别物体）
///   4. nil（真的什么都分不出来 → 不虚化，但仍会写标定 CSV 留下证据）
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
        /// "saliency" = 显著性兜底；"miss" = 点在主体外，未虚化
        let path: String
        /// v0.11.21：保留区域占全画面比例（0..1）。
        /// 用于两路交叉仲裁，也写进标定 CSV 便于事后复盘谁误检。
        var coverage: Double = 0
        /// v0.11.21：点按处所属实例的覆盖率（0..1）；nil tapPoint 时 = coverage。
        /// 这个值比 coverage 更能说明「分割器认为用户点的那个东西有多大」。
        var tapCoverage: Double = 0
        /// v0.11.21：结果由哪一路给出（person/object/saliency），仅用于诊断列。
        var source: String = ""
    }

    /// 分割输入用的长边上限。Vision 内部也会缩放，但自己控制输入尺寸
    /// 能保证 4032×3024 的原图不会让 `.accurate` 卡到几百毫秒。
    private static let maxSide: CGFloat = 1024

    static func segment(_ image: CIImage, tapPoint: CGPoint?) -> Result? {
        let scaled = downscale(image)

        if #available(iOS 17.0, *) {
            // v0.11.21：人像分割**不再无条件优先**。
            //
            // 硬证据（标定 CSV 05:12:27）：画面里只有杯子和咖啡，没有人，
            // 但 VNGeneratePersonInstanceMaskRequest 报了 subject_count=1，
            // 于是 path=person 被直接采纳。那片"人"实际覆盖了左上大片背景，
            // 结果整片背景保持清晰——量测显示画面上部 1/3 的 lapvar 是
            // 1165~2075，而 iPhone 人像同一区域是 8.6~11.5（彻底糊掉）。
            // 观感就是"背景没虚化干净、主体不像主体"。
            //
            // 现在两路都跑，交叉仲裁：只在人像结果"足够像一个人"时才采纳。
            let person = segment(image: scaled, tapPoint: tapPoint, kind: .person)
            let object = segment(image: scaled, tapPoint: tapPoint, kind: .object)
            if let pick = arbitrate(person: person, object: object, tapPoint: tapPoint) {
                return pick
            }
        }

        // 第 2 级：全体人分割。iOS 16 上这是唯一路径，iOS 17 上是兜底。
        // 必须校验 mask 真有内容——全黑 mask 一旦被当成"成功"返回，
        // 后面两级就没有机会了，等于把链条又焊断一次。
        if let all = segmentAllPeople(scaled, tapPoint: tapPoint),
           maskHasContent(all.mask) {
            return all
        }

        // 第 3 级：显著性兜底。不要求画面里有人，也不要求物体可被实例化识别，
        // 只要"有一块比周围更吸引注意的区域"就能出 mask。
        if let sal = segmentBySaliency(scaled) {
            return sal
        }

        // 第 4 级：真的分不出来 → 不虚化。上层会跳过虚化并写标定 CSV 留下证据，
        // 绝不拿垃圾 mask 去糊整张照片。
        return nil
    }

    /// 人像 vs 物体两路结果的仲裁。
    ///
    /// 判据不是"谁先成功"，而是"谁更像用户点的那个东西"：
    ///  · 人像结果若判定用户点中的实例占画面超过 `personMaxTapCoverage`，
    ///    基本可以断定是误检（一个人不可能占满画面），降级到物体分割；
    ///  · 人像结果整体覆盖率过大（超过 `personMaxTotalCoverage`）同理；
    ///  · 物体结果若比人像结果"更贴点"（点中实例更小、更聚焦），优先物体；
    ///  · 其余情况仍按原优先级走人像——人体边缘（发丝、手指）确实更好。
    @available(iOS 17.0, *)
    private static func arbitrate(person: Result?, object: Result?,
                                  tapPoint: CGPoint?) -> Result? {
        /// 点中实例占画面超过这个比例 → 人像结果不可信
        let personMaxTapCoverage = 0.60
        /// 人像整体保留区域上限（一张人像照里人占 60% 已经算特写）
        let personMaxTotalCoverage = 0.75
        /// 点中实例覆盖率下限：小于这个值说明点在了极细碎的噪点上，同样不可信
        let minTapCoverage = 0.002

        guard let p = person else { return rejectIfDegenerate(object) }
        guard let o = object else {
            // 没有物体结果可比对，只能单独审人像结果
            return personLooksPlausible(p, tapMax: personMaxTapCoverage,
                                        totalMax: personMaxTotalCoverage,
                                        tapMin: minTapCoverage) ? p : nil
        }

        let pOK = personLooksPlausible(p, tapMax: personMaxTapCoverage,
                                       totalMax: personMaxTotalCoverage,
                                       tapMin: minTapCoverage)
        let oOK = objectLooksPlausible(o)

        if pOK && oOK {
            // 两路都说得通。此时按「点中实例谁更聚焦」取舍：
            // 人像误检的典型特征就是点中实例异常大，物体分割给出的是杯子本体。
            if tapPoint != nil, p.tapCoverage > personMaxTapCoverage * 0.6,
               o.tapCoverage > 0, o.tapCoverage < p.tapCoverage * 0.8 {
                return o
            }
            return p
        }
        if pOK { return p }
        if oOK { return o }

        // 两路都不可信：宁可交给下一级兜底，也不拿可疑 mask 去糊照片。
        return nil
    }

    /// 人像结果是否可信（覆盖率维度）。
    @available(iOS 17.0, *)
    private static func personLooksPlausible(_ r: Result,
                                             tapMax: Double, totalMax: Double,
                                             tapMin: Double) -> Bool {
        guard r.path != "miss" else { return false }
        if r.tapCoverage > tapMax { return false }      // 点中的"人"大得不像人
        if r.coverage > totalMax { return false }        // 整体保留区太大
        if r.tapCoverage > 0 && r.tapCoverage < tapMin { return false }  // 太小像噪点
        return true
    }

    /// 物体结果是否可信：只要不退化（不是几乎全图或几乎全无）就接受。
    @available(iOS 17.0, *)
    private static func objectLooksPlausible(_ r: Result) -> Bool {
        guard r.path != "miss" else { return false }
        if r.coverage <= 0.002 { return false }
        if r.coverage > 0.92 { return false }
        return true
    }

    @available(iOS 17.0, *)
    private static func rejectIfDegenerate(_ r: Result?) -> Result? {
        guard let r else { return nil }
        return objectLooksPlausible(r) ? r : nil
    }

    // MARK: 第 1 级：iOS 17+ 分主体（点谁保谁）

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
        // 一个实例都没有 = 这一级没结果，交给下一级（不是"判 miss"）。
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
        guard let out = makeMask(w, h) else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let dst = CVPixelBufferGetBaseAddress(out) else { return nil }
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
            // 关键：这里**不返回 miss**，而是返回 nil 让下一级接手。
            // 退化 mask 只说明这一级没分好，不代表画面里没有主体。
            return nil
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
        // v0.11.21：写出覆盖率诊断值，供两路交叉仲裁与事后复盘。
        // tapCoverage 是「点中那个实例」占画面的比例——判断误检的关键指标：
        // 人在画面里不可能占 60% 以上，一旦超了就是分割器把背景当成了人。
        //
        // 注意 tapPoint == nil 的情况：此时 keep = distinct（保留全部主体），
        // keepValue 从未被赋值，仍是 0。若直接拿 pixelCount[0] 会得到 0，
        // 会让人像结果被误判成"点中区域太小"而错误降级。所以这里回退成整体覆盖率。
        let tapCoverage: Double
        if tapPoint == nil || keepValue == 0 {
            tapCoverage = ratio
        } else {
            tapCoverage = Double(pixelCount[Int(keepValue)]) / Double(max(total, 1))
        }
        return Result(mask: out, tappedSubject: tappedHit, subjectCount: count, path: path,
                      coverage: ratio, tapCoverage: tapCoverage, source: base)
    }

    // MARK: 第 2 级：全体人分割（iOS 15+）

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
        // 全黑 mask 会被上层判为"没内容"，从而继续往下走显著性兜底。
        return Result(mask: buf, tappedSubject: true, subjectCount: 0,
                      path: "person-all", source: "person-all")
    }

    // MARK: 第 3 级：显著性兜底（iOS 13+）

    /// 注意力显著性热力图 → 二值 mask。
    ///
    /// 为什么需要这一级：13PM 单广角拍咖啡杯这类场景，`VNGeneratePersonInstanceMaskRequest`
    /// 会因为「没人」直接返回空，`VNGenerateForegroundInstanceMaskRequest` 在主体不够
    /// "显著可实例化"时同样可能返回空。两者都空就彻底没 mask 了。
    /// 显著性图不要求语义类别，只要画面里存在对比更强的区域就给分，能救回这类场景。
    ///
    /// 阈值取 `mean + 0.5σ` 自适应：亮场景、暗场景、高对比、低对比都能自动贴合，
    /// 不用人工调参（固定阈值在美食这种大面积暖色画面必翻车）。
    /// 边缘用两段阈值做羽化（0 → 255 线性过渡），避免 CIBlendWithMask 出硬边。
    private static func segmentBySaliency(_ image: CIImage) -> Result? {
        let req = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        do {
            try handler.perform([req])
        } catch {
            return nil
        }
        guard let obs = req.results?.first as? VNSaliencyImageObservation else { return nil }
        let buf = obs.pixelBuffer
        let fmt = CVPixelBufferGetPixelFormatType(buf)
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard w > 8, h > 8 else { return nil }

        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return nil }
        let rb = CVPixelBufferGetBytesPerRow(buf)

        let n = w * h
        // 显著性图原始值是热力权重（0~1）。统一归一化成 Float 数组再处理，
        // 这样 32F / 8U 两种输出格式走同一套阈值逻辑。
        var v = [Float](repeating: 0, count: n)
        var sum = 0.0
        var sum2 = 0.0
        if fmt == kCVPixelFormatType_OneComponent32Float {
            for y in 0..<h {
                let row = base.advanced(by: y * rb).assumingMemoryBound(to: Float.self)
                for x in 0..<w {
                    let f = row[x].isFinite ? row[x] : 0
                    v[y * w + x] = f
                    sum += Double(f)
                    sum2 += Double(f) * Double(f)
                }
            }
        } else if fmt == kCVPixelFormatType_OneComponent8 {
            for y in 0..<h {
                let row = base.advanced(by: y * rb).assumingMemoryBound(to: UInt8.self)
                for x in 0..<w {
                    let f = Float(row[x]) / 255.0
                    v[y * w + x] = f
                    sum += Double(f)
                    sum2 += Double(f) * Double(f)
                }
            }
        } else {
            return nil
        }

        let dn = Double(max(n, 1))
        let mean = sum / dn
        let variance = max(sum2 / dn - mean * mean, 0)
        let sigma = variance.squareRoot()
        let hi = Float(mean + 0.6 * sigma)
        // 羽化下界：低于它算纯背景。上限必须严格大于下限，否则除零。
        let lo = Float(max(mean + 0.1 * sigma, 0.001))
        guard hi > lo else { return nil }

        guard let out = makeMask(w, h) else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let dst = CVPixelBufferGetBaseAddress(out) else { return nil }
        let dstRB = CVPixelBufferGetBytesPerRow(out)

        // 只统计"硬阈值"像素数用于健康度判断；羽化区不算，
        // 否则大面积渐变会让比例失真。
        var hard = 0
        let span = hi - lo
        for y in 0..<h {
            let dRow = dst.advanced(by: y * dstRB).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                let f = v[y * w + x]
                if f >= hi {
                    dRow[x] = 255
                    hard += 1
                } else if f > lo {
                    // 线性羽化：lo → 0，hi → 255
                    let a = (f - lo) / span
                    dRow[x] = UInt8(min(max(a * 255.0, 0), 255))
                } else {
                    dRow[x] = 0
                }
            }
        }

        // 保护：显著性图几乎必然"有一块最亮"，所以只挡两种病态情况——
        // 硬阈值区太大（把全图当主体）或几乎没有硬阈值区（等于没分出来）。
        let total = Double(max(w * h, 1))
        let hardRatio = Double(hard) / total
        guard hardRatio >= 0.01, hardRatio <= 0.90 else { return nil }

        return Result(mask: out, tappedSubject: true, subjectCount: 1,
                      path: "saliency", coverage: hardRatio, source: "saliency")
    }

    // MARK: 工具

    /// mask 是否真的有内容：255 像素占比落在 0.5%~98% 之间才算可用。
    /// 全黑 mask 会让整张照片一糊到底（反转后全白 → 全体当背景），
    /// 必须能在这一层被识别出来并放行给下一级。
    private static func maskHasContent(_ mask: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent8 else {
            return false
        }
        let w = CVPixelBufferGetWidth(mask)
        let h = CVPixelBufferGetHeight(mask)
        guard w > 8, h > 8 else { return false }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return false }
        let rb = CVPixelBufferGetBytesPerRow(mask)
        var hit = 0
        for y in 0..<h {
            let row = base.advanced(by: y * rb).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w where row[x] > 127 { hit += 1 }
        }
        let ratio = Double(hit) / Double(max(w * h, 1))
        return ratio >= 0.005 && ratio <= 0.98
    }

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
