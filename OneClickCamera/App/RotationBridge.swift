import SwiftUI
import UIKit
import QuartzCore
import CoreMotion

/// v0.11.3 旋转架构：窗口锁定竖屏 + CoreMotion 单一连续角度自驱。
///
/// 彻底退出 UIKit 窗口自动旋转链路（没有 targetTransform、bounds 插值、
/// 连接角离散切换、落定帧硬甩），因此从结构上不存在「切片抖动」。
///
/// 唯一角度源 phi(t)（重力矢量 + 45° 滞回吸附到 90° 整数倍 + smoothstep 平滑）：
///   · 预览连接角恒定 90°，容器 transform = -phi  → 景物相对世界全程不动；
///     容器是对角线正方形，任意中间角都盖满屏幕，无黑三角；
///   · 顶部三个图标的 UIKit 宿主 transform = -phi  → 留在机身顶部原地、自身转 90° 横躺；
///   · 底部控件 transform = 0                     → 留在机身底部不动；
///   · 压暗 / 九宫格在预览容器内，自动跟随 -phi；
///   · 拍照连接角 = 90° - snappedPhi，由 CoreMotion 独立驱动，保证横屏成片方向正确。
///
/// 所有逐帧变换都直接改 UIView.transform，不写 @Published、不触发 SwiftUI 重绘。
@MainActor
final class RotationBridge: ObservableObject {
    static let shared = RotationBridge()

    weak var camera: CameraService? {
        didSet { syncCaptureAngle() }
    }
    weak var previewContainer: CameraPreviewContainer? {
        didSet { applyDisplayAngle() }
    }

    /// 顶部图标宿主：只旋转自身（位置不动），逐帧由 UIKit 直驱
    private final class WeakView {
        weak var view: UIView?
        init(_ v: UIView) { view = v }
    }
    private var topIconHosts: [WeakView] = []

    /// 落定到 90° 整数倍时更新一次，供水平仪/显示参考（非逐帧）
    @Published private(set) var snappedQuarter: Int = 0
    var snappedAngle: Double { Double(targetQuarter) * (.pi / 2) }
    private(set) var isTransitioning = false

    private let motion = CMMotionManager()
    private var displayLink: CADisplayLink?
    private var running = false

    private var stableAngle: Double = 0        // 低通后的重力角（弧度，顺时针为正）
    private var targetQuarter: Int = 0         // 吸附目标 = targetQuarter * 90°
    private var lastMotionTimestamp: TimeInterval = 0

    private var displayAngle: Double = 0       // 当前实际显示角（弧度，连续）
    private var animStartAngle: Double = 0
    private var animTargetAngle: Double = 0
    private var animStartTime: CFTimeInterval = 0
    private var animDuration: Double = 0.38
    private var animating = false

    private init() {}

    // MARK: - 生命周期

    func start() {
        guard !running, motion.isDeviceMotionAvailable else { return }
        running = true
        motion.deviceMotionUpdateInterval = 1.0 / 60.0
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let data else { return }
            MainActor.assumeIsolated { self?.handleMotion(data) }
        }
        let link = CADisplayLink(target: self, selector: #selector(displayTick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        syncCaptureAngle()
        applyDisplayAngle()
    }

    func stop() {
        guard running else { return }
        running = false
        motion.stopDeviceMotionUpdates()
        displayLink?.invalidate()
        displayLink = nil
    }

    // MARK: - 宿主注册

    func registerTopIconHost(_ view: UIView) {
        topIconHosts.removeAll { $0.view == nil || $0.view === view }
        topIconHosts.append(WeakView(view))
        applyDisplayAngle(to: view)
    }

    func unregisterTopIconHost(_ view: UIView) {
        topIconHosts.removeAll { $0.view == nil || $0.view === view }
    }

    // MARK: - 重力 → 连续角

    private func handleMotion(_ data: CMDeviceMotion) {
        let g = data.gravity
        let planar = hypot(g.x, g.y)
        // 平放桌面时重力主要在 z 轴，角度不可信，保持当前状态
        guard planar > 0.25 else { return }

        // 设备竖持：g ≈ (0, -1, 0) → 0；顺时针转 90°：g ≈ (1, 0, 0) → +π/2
        let raw = atan2(g.x, -g.y)
        let dt = min(max(data.timestamp - lastMotionTimestamp, 0.001), 0.1)
        lastMotionTimestamp = data.timestamp
        let alpha = 1.0 - exp(-dt / 0.05)

        // 展开到最近分支，避免 ±π 处跳变
        var delta = raw - stableAngle
        while delta > .pi { delta -= 2 * .pi }
        while delta < -.pi { delta += 2 * .pi }
        stableAngle += delta * alpha

        let targetRad = Double(targetQuarter) * (.pi / 2)
        // 45° + 余量滞回：接近 45° 不来回吸附，过阈值才切下一档
        if abs(stableAngle - targetRad) > .pi / 4 + 0.10 {
            let next = Int((stableAngle / (.pi / 2)).rounded())
            if next != targetQuarter {
                targetQuarter = next
                snappedQuarter = next
                syncCaptureAngle()
                beginEase(to: Double(next) * (.pi / 2))
            }
        }
    }

    private func beginEase(to target: Double) {
        let diff = abs(target - displayAngle)
        if diff < 0.001 {
            displayAngle = target
            applyDisplayAngle()
            return
        }
        animStartAngle = displayAngle
        animTargetAngle = target
        animStartTime = CACurrentMediaTime()
        // 90° 走 0.38s（smoothstep 峰值 5.6°/帧 @60fps，与 iPhone 实测同量级）
        animDuration = min(max(0.38 * diff / (.pi / 2), 0.16), 0.55)
        animating = true
    }

    @objc private nonisolated func displayTick(_ link: CADisplayLink) {
        MainActor.assumeIsolated { stepAnimation() }
    }

    private func stepAnimation() {
        guard animating else { return }
        let t = min(max((CACurrentMediaTime() - animStartTime) / animDuration, 0), 1)
        let eased = t * t * (3.0 - 2.0 * t)
        displayAngle = animStartAngle + (animTargetAngle - animStartAngle) * eased
        applyDisplayAngle()
        if t >= 1 {
            animating = false
            displayAngle = animTargetAngle
            applyDisplayAngle()
        }
    }

    // MARK: - 应用变换（纯 UIKit，无 SwiftUI 重绘）

    private func applyDisplayAngle() {
        let angle = CGFloat(-displayAngle)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewContainer?.transform = CGAffineTransform(rotationAngle: angle)
        for box in topIconHosts {
            box.view?.transform = CGAffineTransform(rotationAngle: angle)
        }
        CATransaction.commit()
    }

    private func applyDisplayAngle(to view: UIView) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.transform = CGAffineTransform(rotationAngle: CGFloat(-displayAngle))
        CATransaction.commit()
    }

    /// 拍照连接角由物理方向独立驱动：竖持 90°，顺时针横持 0°，逆时针横持 180°，倒置 270°
    private func syncCaptureAngle() {
        let deg = CGFloat(90 - targetQuarter * 90)
        let landscape = targetQuarter % 2 != 0
        camera?.setPhysicalCaptureAngle(deg, isLandscape: landscape)
    }
}
