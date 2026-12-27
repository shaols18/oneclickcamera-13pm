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
///   · 顶部图标 / 变焦档位 transform = -phi，在机身原地转 90°，
///     经系统窗口合成后相对用户正立可读；
///   · 变焦档位行随 |sin phi| 沿机身纵向让位，旋转后与快门保持恒定 30pt 间距，不压快门；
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

    /// 变焦档位行：旋转 90° 后纵向占满整行长度（182pt），必须随旋转沿机身纵向让位，
    /// 才能与快门保持恒定间距、不被快门盖住。
    private weak var zoomHost: UIView?
    private var zoomBaseCenter: CGPoint = .zero
    private var zoomRowSize: CGSize = .zero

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

    /// 变焦档位行注册：baseCenter 为竖屏静止时的中心（与 SwiftUI .position 一致），
    /// rowSize 为整行尺寸（182×46）。旋转时中心沿 y 让位，保证与快门恒定间距。
    func registerZoomHost(_ view: UIView, baseCenter: CGPoint, rowSize: CGSize) {
        zoomHost = view
        zoomBaseCenter = baseCenter
        zoomRowSize = rowSize
        applyDisplayAngle()
    }

    func unregisterZoomHost(_ view: UIView) {
        if zoomHost === view { zoomHost = nil }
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
        // 因此预览容器绝不旋转（只保持 identity），仅顶部图标 / 变焦档位转 -phi。
        let angle = CGFloat(-displayAngle)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if previewContainer?.transform != .identity {
            previewContainer?.transform = .identity
        }
        clippingView?.applyRotation(angle: angle)
        for box in rotatingHosts {
            box.view?.transform = CGAffineTransform(rotationAngle: angle)
        }
        if let z = zoomHost {
            // v0.11.11：UIKit 的 concatenating 按行向量右乘（p * t1 * t2），
            // 所以必须先 R 后 T，才能让 (0,-68pt) 让位留在父坐标系沿 y 上移；
            // v0.11.10 写成 slide.concatenating(rotation) 导致平移被旋转成
            // +x 66pt，横持时变焦行整体偏到快门右侧而不是快门正上方。
            let rot = CGAffineTransform(rotationAngle: angle)
            let slide = CGAffineTransform(translationX: 0, y: -zoomSlide())
            z.transform = rot.concatenating(slide)
        }
        CATransaction.commit()
    }

    /// 变焦行旋转后纵向半高 = (h/2)|cos φ| + (w/2)|sin φ|；
    /// 让位量 = 该半高 − 静止半高（竖屏 0，横屏 68pt），使行底边与快门恒距 30pt。
    private func zoomSlide() -> CGFloat {
        let size = zoomRowSize.width > 1 ? zoomRowSize : CGSize(width: 182, height: 46)
        let a = abs(displayAngle)
        let halfExtent = size.height / 2 * abs(cos(a)) + size.width / 2 * abs(sin(a))
        return halfExtent - size.height / 2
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
