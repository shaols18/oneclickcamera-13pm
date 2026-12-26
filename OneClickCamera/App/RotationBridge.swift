import SwiftUI
import UIKit
import QuartzCore
import CoreMotion

/// v0.11.4 旋转架构：窗口锁定竖屏 + CoreMotion 单角实时跟手自驱。
///
/// 相比 v0.11.3 去掉「45° 阈值触发 + 0.38s 固定 smoothstep」的延迟动画：
///   · displayAngle 每帧指数逼近低通后的重力角（τ=0.035s，仅约 2 帧跟手延迟）；
///   · 只在设备接近静止且已贴近 90° 整数倍时做连续指数轻吸附（τ=0.14s），
///     没有固定时长收尾、没有末帧硬跳；
///   · 预览连接角恒定 90°、全程零切换；预览容器 transform = -phi 逐帧直驱；
///   · 旋转宿主（顶部三图标、变焦档位）transform = -phi 逐帧直驱；
///   · 九宫格 / 压暗由 PreviewClippingView 的固定覆盖层绘制，转场中隐藏、
///     落定后按旋转后的成片区几何显示，全程不斜转；
///   · 拍照连接角 = 90° - targetQuarter*90°，由滞回象限独立保证成片方向正确。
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
    weak var clippingView: PreviewClippingView? {
        didSet { applyDisplayAngle() }
    }

    private final class WeakView {
        weak var view: UIView?
        init(_ v: UIView) { view = v }
    }
    private var rotatingHosts: [WeakView] = []

    /// 象限（0/±1/±2）：仅用于拍照角与水平仪参考，非逐帧显示角
    private(set) var targetQuarter: Int = 0
    var snappedAngle: Double { Double(targetQuarter) * (.pi / 2) }
    private(set) var isTransitioning = false

    private let motion = CMMotionManager()
    private var displayLink: CADisplayLink?
    private var running = false

    private var stableAngle: Double = 0        // 低通后的重力角（弧度，顺时针为正）
    private var displayAngle: Double = 0       // 当前实际显示角（弧度，连续）
    private var lastMotionTimestamp: TimeInterval = 0
    private var lastTickTime: CFTimeInterval = 0
    private var recentSpeed: Double = 0        // 最近一次运动角速度（rad/s）
    private var lastMotionWallTime: CFTimeInterval = 0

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
        lastTickTime = CACurrentMediaTime()
        lastMotionWallTime = lastTickTime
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

    // MARK: - 宿主注册（顶部图标 / 变焦档位）

    func registerRotatingHost(_ view: UIView) {
        rotatingHosts.removeAll { $0.view == nil || $0.view === view }
        rotatingHosts.append(WeakView(view))
        applyDisplayAngle(to: view)
    }

    func unregisterRotatingHost(_ view: UIView) {
        rotatingHosts.removeAll { $0.view == nil || $0.view === view }
    }

    // MARK: - 重力 → 连续角（实时跟手）

    private func handleMotion(_ data: CMDeviceMotion) {
        let g = data.gravity
        let planar = hypot(g.x, g.y)
        // 平放桌面时重力主要在 z 轴，角度不可信，保持当前状态
        guard planar > 0.25 else { return }

        // 设备竖持：g ≈ (0, -1, 0) → 0；顺时针转 90°：g ≈ (1, 0, 0) → +π/2
        let raw = atan2(g.x, -g.y)
        let dt = min(max(data.timestamp - lastMotionTimestamp, 0.001), 0.1)
        lastMotionTimestamp = data.timestamp
        let alpha = 1.0 - exp(-dt / 0.035)

        // 展开到最近分支，避免 ±π 处跳变
        var delta = raw - stableAngle
        while delta > .pi { delta -= 2 * .pi }
        while delta < -.pi { delta += 2 * .pi }
        stableAngle += delta * alpha
        recentSpeed = abs(delta) / dt
        lastMotionWallTime = CACurrentMediaTime()

        // 象限滞回只驱动拍照角（预览角恒定 90°，不参与显示）
        let targetRad = Double(targetQuarter) * (.pi / 2)
        if abs(stableAngle - targetRad) > .pi / 4 + 0.10 {
            let next = Int((stableAngle / (.pi / 2)).rounded())
            if next != targetQuarter {
                targetQuarter = next
                syncCaptureAngle()
            }
        }
    }

    @objc private nonisolated func displayTick(_ link: CADisplayLink) {
        MainActor.assumeIsolated { stepDisplay() }
    }

    /// 每帧一步指数逼近：跟手 τ=0.035s；静止且贴近整档时轻吸附 τ=0.14s。
    /// 无分段曲线、无固定时长、无末帧归零，因此不产生「最后跳一下」。
    private func stepDisplay() {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastTickTime, 0.001), 0.05)
        lastTickTime = now
        let still = (now - lastMotionWallTime) > 0.12 || recentSpeed < 0.12

        let nearest = (stableAngle / (.pi / 2)).rounded() * (.pi / 2)
        let snap = still && abs(stableAngle - nearest) < 0.09   // 约 5.2°
        let goal = snap ? nearest : stableAngle
        let tau = snap ? 0.14 : 0.035
        let a = 1.0 - exp(-dt / tau)
        displayAngle += (goal - displayAngle) * a
        if abs(goal - displayAngle) < 0.0004 { displayAngle = goal }

        isTransitioning = abs(displayAngle - (displayAngle / (.pi / 2)).rounded() * (.pi / 2)) > 0.012
        applyDisplayAngle()
    }

    // MARK: - 应用变换（纯 UIKit，无 SwiftUI 重绘）

    private func applyDisplayAngle() {
        let angle = CGFloat(-displayAngle)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewContainer?.transform = CGAffineTransform(rotationAngle: angle)
        clippingView?.applyRotation(angle: angle)
        for box in rotatingHosts {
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

    /// 拍照连接角由物理象限独立驱动：竖持 90°，顺时针横持 0°，逆时针横持 180°，倒置 270°
    private func syncCaptureAngle() {
        let deg = CGFloat(90 - targetQuarter * 90)
        let landscape = targetQuarter % 2 != 0
        camera?.setPhysicalCaptureAngle(deg, isLandscape: landscape)
    }
}
