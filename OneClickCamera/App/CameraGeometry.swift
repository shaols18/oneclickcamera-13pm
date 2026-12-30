import SwiftUI

/// 取景与成片的唯一几何数据源。
///
/// v0.10.2 统一定案（一条规则管住全部 3 种比例 × 2 种方向）：
///  · 成片区始终沿屏幕**短边铺满**——竖屏满宽、横屏满高，再按有效比例算另一边；
///  · 完整传感器预览 = 成片尺寸 / sensorFraction，始终严格等于传感器比例，不拉伸；
///  · 因此压暗/黑边只出现在长边多余的上下（竖屏）或左右（横屏）：
///    竖屏绝不出现左右压黑，横屏绝不出现上下压黑；
///  · 所有比例预览尺寸在横竖之间严格互为转置，旋转补偿不需要特殊分支。
struct CameraGeometry {
    let viewSize: CGSize
    let aspect: PhotoAspect
    let isLandscape: Bool
    /// 预览连接真实旋转后的传感器形状：90°/270° 为竖置 3:4，0°/180° 为横置 4:3
    let sensorIsPortrait: Bool

    init(viewSize: CGSize, aspect: PhotoAspect, isLandscape: Bool, sensorIsPortrait: Bool? = nil) {
        self.viewSize = viewSize
        self.aspect = aspect
        self.isLandscape = isLandscape
        self.sensorIsPortrait = sensorIsPortrait ?? !isLandscape
    }

    var sensorAspect: CGFloat { sensorIsPortrait ? 3.0 / 4.0 : 4.0 / 3.0 }

    /// 按设备方向解释画幅：竖持 16:9 即 9:16，竖持 4:3 即 3:4，与原生相机一致。
    var effectiveAspect: CGFloat {
        switch aspect {
        case .fourThree:   return isLandscape ? 4.0 / 3.0 : 3.0 / 4.0
        case .square:      return 1.0
        case .sixteenNine: return isLandscape ? 16.0 / 9.0 : 9.0 / 16.0
        }
    }

    /// 从完整传感器裁成有效画幅时，保留的宽、高比例
    var sensorFraction: (x: CGFloat, y: CGFloat) {
        let s = sensorAspect
        let t = effectiveAspect
        if s > t {
            return (t / s, 1.0)
        } else {
            return (1.0, s / t)
        }
    }

    /// 有效画幅（= 最终成片）：沿屏幕短边铺满，按有效比例算另一边。
    ///
    /// 428×926 竖屏：4:3→428×570.7、16:9→428×760.9、1:1→428×428（均满宽）；
    /// 926×428 横屏：4:3→570.7×428、16:9→760.9×428、1:1→428×428（均满高）。
    /// v0.11.14：竖直方向不再居中，而是按 iPhone 原生相机把取景框中心上移
    /// 9.5% 的竖直余量，使压黑呈「顶 40.5% / 底 59.5%」的不对称分配。
    /// 三张原生截图（1023×2215，对应 430×932pt）实测：
    /// 16:9 顶 67.3pt / 底 99.7pt，4:3 顶 146.0pt / 底 211.6pt，1:1 顶 202.0pt / 底 299.6pt。
    var cropRect: CGRect {
        let w = max(viewSize.width, 1)
        let h = max(viewSize.height, 1)
        let t = effectiveAspect
        let bw: CGFloat
        let bh: CGFloat
        if isLandscape {
            bh = h
            bw = h * t
        } else {
            bw = w
            bh = w / t
        }
        let offsetY = -0.095 * max(h - bh, 0)
        return CGRect(x: (w - bw) / 2, y: (h - bh) / 2 + offsetY, width: bw, height: bh)
    }

    /// 取景框中心相对屏幕中心的竖直偏移（负值 = 向设备顶部上移）。
    /// 仅供覆盖层定位；预览、九宫格、对焦 hitArea、成片裁切均由 cropRect 派生。
    var frameOffsetY: CGFloat {
        -0.095 * max(viewSize.height - cropRect.height, 0)
    }

    /// 完整传感器预览：由成片反推，始终等于传感器比例（videoGravity=.resizeAspectFill 不裁不拉伸）。
    /// 竖屏 16:9 为 570.7×760.9；横屏 16:9 为 760.9×570.7，两者严格互为转置。
    var previewFillRect: CGRect {
        let c = cropRect
        let f = sensorFraction
        let pw = c.width / f.x
        let ph = c.height / f.y
        return CGRect(x: c.midX - pw / 2, y: c.midY - ph / 2, width: pw, height: ph)
    }

    /// 成片区提示矩形（视图坐标）：恒等于 cropRect。
    /// 同时用于「非成片区压暗」和「只允许在成片区内对焦/锁定」。
    var cropHintRect: CGRect? { cropRect }

    /// previewLayer 应占据的 frame，与 previewFillRect 一致。
    var previewLayerRect: CGRect { previewFillRect }

    /// 从已按 EXIF 转正的 UIImage（比例 = sensorAspect）按同一比例裁出成片区域。
    ///
    /// v0.14.0 修（确证的双重偏移）：预览侧 `cropRect` 的 `-0.095 × 余量` 是把
    /// **整幅传感器预览连同取景框一起**在屏幕上上移（`PreviewClippingView`
    /// 同时平移 spinView 与 overlay），成片侧的裁切框与预览取景框以同一个
    /// center 对齐，因此这里必须**居中裁切**，不能再叠一次偏移。
    /// v0.11.16 在这里加了 `-0.095 × slackY`，导致 1:1 竖/横屏成片相对
    /// 取景框额外上移 0.02375 × 传感器高度（约 13.6pt，画幅的 3%）；
    /// 16:9 与 4:3 因 f.y = 1（slackY = 0）恰好不受影响，所以此前很难发现。
    func cropRect(inImageSize size: CGSize) -> CGRect {
        let f = sensorFraction
        let cw = size.width * f.x
        let ch = size.height * f.y
        return CGRect(x: (size.width - cw) / 2,
                      y: (size.height - ch) / 2,
                      width: cw, height: ch)
    }
}
