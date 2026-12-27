import SwiftUI
import UIKit
import QuartzCore
import CoreMotion

/// v0.11.5 旋转架构：窗口锁定竖屏 + CoreMotion 单角实时跟手自驱。
///
/// 角度符号（v0.11.11 定案，纠正 v0.11.6 的预览二次旋转误判）：
///   · phi = 机身顺时针重力角（竖持 0，顺时针横持 +π/2）；
///   · 预览连接角恒定 90°（WWDC23 10106 竖屏锁定相机配方），世界相对重力正立
///     由连接角单独保证；spinView 绝不施加 -phi 旋转，否则横持视角景物再歪 90°；
///   · 顶部图标 / 三个变焦档位 / EV 滑块 / 水平仪基底统一取离散吸附角 -snappedAngle，
///     各自钉在竖屏位置原地一次切 90°、落定后固定不跟手摆动；
///     连续 displayAngle 只用于覆盖层转场淡入淡出（水平仪实线另按 level.roll 实时摆动）；
///   · 九宫格 / 压暗由固定覆盖层绘制，帧缓冲内成片区恒为居中矩形（不转置），
///     转场中按偏离整档角度淡出、落定淡入；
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

    /// 象限（0/±1/±2）：离散吸附角，驱动控件固定朝向与世界水平仪基准；
    /// 跨阈值才切换一次，@Published 让 EV 滑块位置等布局同步更新。
    @Published private(set) var targetQuarter: Int = 0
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
        // iOS 可能在机身转向时把预览连接角改回 RotationCoordinator 的姿态角
        // （横持真机实测被改成 0°，与 -phi 补偿叠加后世界相对用户歪 90°）；
        // 逐帧重申 90°，不改变数值时只是读取，零开销。
        camera?.enforcePreviewAngle()
        applyDisplayAngle()
    }

    // MARK: - 应用变换（纯 UIKit，无 SwiftUI 重绘）

    private func applyDisplayAngle() {
        // v0.11.11：预览连接角恒 90°，系统窗口合成已抵消机身旋转，
        // 因此预览容器绝不旋转（只保持 identity）。
        // v0.11.13：所有控件宿主（顶部图标 / 变焦三档 / EV 滑块 / 水平仪基底）
        // 统一用离散吸附角 -snappedAngle，跨阈值一次切 90°、落定后固定不随手摆动；
        // 连续 displayAngle 只传给覆盖层做转场淡入淡出。
        let hostAngle = CGFloat(-snappedAngle)
        let hostTransform = CGAffineTransform(rotationAngle: hostAngle)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if previewContainer?.transform != .identity {
            previewContainer?.transform = .identity
        }
        clippingView?.applyRotation(angle: CGFloat(-displayAngle))
        for box in rotatingHosts {
            if box.view?.transform != hostTransform {
                box.view?.transform = hostTransform
            }
        }
        CATransaction.commit()
    }

    private func applyDisplayAngle(to view: UIView) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.transform = CGAffineTransform(rotationAngle: CGFloat(-snappedAngle))
        CATransaction.commit()
    }

    /// 拍照连接角由物理象限独立驱动：竖持 90°，顺时针横持 0°，逆时针横持 180°，倒置 270°
    private func syncCaptureAngle() {
        let deg = CGFloat(90 - targetQuarter * 90)
        let landscape = targetQuarter % 2 != 0
        camera?.setPhysicalCaptureAngle(deg, isLandscape: landscape)
    }
}
