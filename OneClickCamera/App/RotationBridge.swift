import SwiftUI
import UIKit
import QuartzCore

/// v0.9 旋转补偿：让取景内容相对世界保持不动（与原生相机一致）。
///
/// 根因：`AVCaptureConnection.videoRotationAngle` 只有 0/90/180/270 四个离散值，
/// 且只由 AVFoundation 自己施加 layer 变换，不在系统界面旋转动画的事务里。
/// 转屏时窗口连续旋转，而连接角要等界面转完才跳变，取景画面必然先跟着手机
/// 歪一整段，再被硬拉回正——这就是 v0.6～v0.8 一直没解决的那一下。
///
/// v0.9 的做法（不依赖任何回调转发，只读画面事实）：
///   1. CADisplayLink 逐帧读取预览容器及其祖先层 presentation 的实际旋转角；
///   2. 发现界面开始旋转，就把预览容器反向旋转同样角度，逐帧抵消；
///   3. 同时容器放大到屏幕对角线，保证任意角度都盖满屏幕、不露黑角；
///   4. 界面摆正那一帧，把连接角切到目标角、容器 transform 归零（净角度 0，画面不跳）。
@MainActor
final class RotationBridge: ObservableObject {
    static let shared = RotationBridge()

    weak var camera: CameraService?
    weak var previewContainer: CameraPreviewContainer?

    /// 转场期间为 true：SwiftUI 的横竖排布局与几何冻结，结束后一次性落定
    @Published private(set) var isTransitioning = false

    private var link: CADisplayLink?
    private var compensating = false
    private var startedAt: CFTimeInterval = 0

    private init() {}

    func start() {
        guard link == nil else { return }
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    /// 预览容器及其所有祖先上实际施加的最大 z 轴旋转角（弧度）。
    /// 系统把旋转动画放在哪一层都能读到，且是 presentation 值，逐帧连续。
    private func currentRotation() -> CGFloat {
        guard let start = previewContainer else { return 0 }
        var best: CGFloat = 0
        var node: UIView? = start.superview
        while let v = node {
            if let pres = v.layer.presentation() {
                // CATransform3D 用 m11/m12 表示 xy 平面的旋转分量
                let t = pres.transform
                let a = atan2(t.m12, t.m11)
                if abs(a) > abs(best) { best = a }
            }
            node = v.superview
        }
        return best
    }

    @objc private func tick() {
        guard let container = previewContainer else { return }
        let theta = currentRotation()

        if !compensating {
            // 界面刚开始转：进入补偿
            if abs(theta) > 0.035 {
                compensating = true
                startedAt = CACurrentMediaTime()
                isTransitioning = true
                camera?.freezePreviewRotation()
                container.beginCounterRotation()
                container.applyCounterRotation(angle: -theta)
            }
            return
        }

        if abs(theta) > 0.012 {
            container.applyCounterRotation(angle: -theta)
            // 超过 1.2s 仍未摆正，说明读不到有效角度，强制归位避免卡死
            if CACurrentMediaTime() - startedAt > 1.2 { finish(container: container) }
        } else {
            finish(container: container)
        }
    }

    private func finish(container: CameraPreviewContainer) {
        compensating = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        camera?.commitPreviewRotationAfterTransition()
        container.finishCounterRotation()
        CATransaction.commit()
        isTransitioning = false
    }
}
