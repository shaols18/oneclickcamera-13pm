import SwiftUI

/// 取景与成片的唯一几何数据源。
///
/// v0.9.7 定案（按 iPhone 的实际取景方式）：
///  · 预览层按**完整传感器比例**内接于屏幕（fit，不裁切），所以 4:3 时画面
///    上下/左右会留出黑边，按钮正好落在黑边里，不遮挡任何取景内容；
///  · 成片再从这块完整传感器画面按 sensorFraction 居中裁出，
///    「所见即成片」，不会出现拍了却在取景里看不到的东西；
///  · 非 4:3 时，传感器预览里超出成片区的部分额外压暗提示；
///  · 4:3 时 sensorFraction = (1,1)，成片区 = 预览区，只留四周黑边，
///    不额外压暗画面本身。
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

    /// 完整传感器预览在屏幕上的矩形：按传感器比例**内接**（fit）于屏幕。
    ///
    /// 428×926 竖屏：传感器 3:4 → 428×570.67，上下各留 177.7 黑边；
    /// 926×428 横屏：传感器 4:3 → 570.67×428，左右各留 177.7 黑边。
    /// 两者宽高恰好互换，所以转场落定时直接转置旧尺寸即可。
    var previewFillRect: CGRect {
        let w = max(viewSize.width, 1)
        let h = max(viewSize.height, 1)
        let t = sensorAspect
        let bw: CGFloat
        let bh: CGFloat
        if w / h > t {
            bh = h
            bw = h * t
        } else {
            bw = w
            bh = w / t
        }
        return CGRect(x: (w - bw) / 2, y: (h - bh) / 2, width: bw, height: bh)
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

    /// 有效画幅（= 最终成片）在屏幕上的矩形，居中于 sensor 预览内。
    ///
    /// 例（428×926 竖屏，预览 428×570.67）：
    ///  · 4:3  → f=(1, 1)    → 428×570.67，与预览重合；
    ///  · 16:9 → f=(0.75, 1) → 321×570.67，预览左右各 53.5 压暗；
    ///  · 1:1  → f=(1, 0.75) → 428×428，预览上下各 71.3 压暗。
    var cropRect: CGRect {
        let p = previewFillRect
        let f = sensorFraction
        let bw = p.width * f.x
        let bh = p.height * f.y
        return CGRect(x: p.midX - bw / 2, y: p.midY - bh / 2, width: bw, height: bh)
    }

    /// 成片区提示矩形（视图坐标）：恒等于 cropRect。
    /// 同时用于「非成片区压暗」和「只允许在成片区内对焦/锁定」。
    var cropHintRect: CGRect? { cropRect }

    /// previewLayer 应占据的 frame：full sensor 预览 = cropRect / sensorFraction，
    /// 与 previewFillRect 一致（videoGravity = .resizeAspectFill 正好铺满不裁）。
    var previewLayerRect: CGRect {
        let c = cropRect
        let f = sensorFraction
        let pw = c.width / f.x
        let ph = c.height / f.y
        return CGRect(x: viewSize.width / 2 - pw / 2,
                      y: viewSize.height / 2 - ph / 2,
                      width: pw, height: ph)
    }

    /// 从已按 EXIF 转正的 UIImage（比例 = sensorAspect）按同一比例裁出成片区域
    func cropRect(inImageSize size: CGSize) -> CGRect {
        let f = sensorFraction
        let cw = size.width * f.x
        let ch = size.height * f.y
        return CGRect(x: (size.width - cw) / 2,
                      y: (size.height - ch) / 2,
                      width: cw, height: ch)
    }
}
