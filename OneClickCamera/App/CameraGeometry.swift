import SwiftUI

/// 取景与成片的唯一几何数据源。
///
/// 预览层按传感器比例 4:3（横）/ 3:4（竖）铺开，有效画幅 cropRect 是其中
/// 按 effectiveAspect 居中的子矩形；成片从原始 4:3 传感器图按同一
/// sensorFraction (fx, fy) 居中裁切，因此预览与成片严格所见即所得。
/// 4:3 时 fx = fy = 1，完整传感器不裁、不重编码。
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

    /// 有效画幅在屏幕中的矩形（居中内接于 viewSize）
    var cropRect: CGRect {
        let w = max(viewSize.width, 1)
        let h = max(viewSize.height, 1)
        let t = effectiveAspect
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

    /// previewLayer 应占据的 frame：以屏幕中心为中心按传感器比例铺开，
    /// 使 cropRect 恰好对应成片裁切区域（videoGravity = .resizeAspectFill）。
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
