import SwiftUI
import UIKit
import QuartzCore

/// v0.11.0 旋转架构：回到 iPhone 原生相机的机制——预览不反旋、不压制。
///
/// 系统横竖屏转场的真相（Apple QA1890 "Preventing a View From Rotating"）：
///  · autorotation 是给 UIWindow 施加旋转 transform 并同时动画 bounds；
///  · 手机转 +90° 时窗口转 -90°，两者抵消，所以整个视图树相对世界正立；
///  · AVCaptureDevice.RotationCoordinator 提供的 videoRotationAngleForHorizonLevelPreview
///    正是配合这一机制计算的：窗口 transform 归零与连接角切换在同一帧净值为 0。
/// 因此 AVCam 官方文档只做一件事：KVO 到了角度就直接写 connection.videoRotationAngle，
/// 完全没有反旋补偿、没有几何冻结后的瞬间甩回。
///
/// v0.9~v0.10.4 的错误就在这里：我们给预览容器加 -delta 反旋，把系统的连续旋转
/// 抵消成「压住不动」，再在转场结束把 transform 归零 + 几何转置 + 连接角切换一次性
/// 执行，于是在最后一帧把 90° 一次性甩出去——这就是录屏里测到的 45° 回跳和
/// 全段最大结构突变，也就是用户说的「一抖」「画面切片」。
///
/// 本版做法：
///  · 预览容器全程 transform = identity，随窗口动画连续转 90°，与 iPhone 完全一致；
///  · 连接角在转场期间冻结、落定帧随窗口 transform 归零同帧提交，净值为 0；
///  · 控件层需要「留在机身原地、字体横躺 90°」，故须抵消窗口旋转；
///    用一根与窗口共用同一转场事务的透明驱动视图 + CADisplayLink 逐帧读
///    presentation transform，让控件角与窗口角逐帧严格反向、同一条曲线，
///    取代 v0.10.4 另起的 withAnimation(.easeInOut(0.35)) 第二条曲线。
@MainActor
final class RotationBridge: ObservableObject {
    static let shared = RotationBridge()

    weak var camera: CameraService?
    weak var previewContainer: CameraPreviewContainer?

    /// 故意不加 @Published：转场期间频繁翻转会引起 SwiftUI 重绘抖动。
    private(set) var isTransitioning = false

    /// 控件层需要施加的旋转角（弧度），按 -窗口实时角逐帧更新。
    /// 竖屏恒为 0，左横 / 右横各为 ∓90°，转回竖屏必然精确归零。
    @Published private(set) var controlAngle: Double = 0

    private var probe: RotationProbeController?
    private weak var hostWindow: UIWindow?
    private var lastOrientation: UIInterfaceOrientation = .portrait
    private var observer: NSObjectProtocol?
    private var generating = false

    /// 与窗口共用同一转场动画事务的角度驱动视图：它的 transform 从 0 动画到 delta，
    /// 曲线、时长、可打断性都与系统窗口旋转完全相同。
    private weak var angleDriver: UIView?
    private var displayLink: CADisplayLink?
    private var displayStartControl: Double = 0

    private init() {}

    // MARK: - 安装

    func install(in window: UIWindow) {
        guard hostWindow !== window else { return }
        hostWindow = window
        lastOrientation = currentOrientation()

        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: UIDevice.orientationDidChangeNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated { RotationBridge.shared.orientationChanged() }
            }
        }
        if !generating {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            generating = true
        }

        guard probe == nil, let root = window.rootViewController else { return }
        let p = RotationProbeController()
        p.view.backgroundColor = .clear
        p.view.isUserInteractionEnabled = false

        // 必须把 p.view 挂到 root.view 之下，与 addChild 声明的父子关系保持一致。
        root.addChild(p)
        root.view.insertSubview(p.view, at: 0)
        p.view.frame = root.view.bounds
        p.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        p.didMove(toParent: root)
        probe = p

        // 透明驱动视图：只承载 transform 动画，不参与命中测试与绘制
        let driver = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        driver.backgroundColor = .clear
        driver.isUserInteractionEnabled = false
        driver.alpha = 0
        root.view.addSubview(driver)
        angleDriver = driver
    }

    // MARK: - 首选触发：系统转场协调器

    func handleWillTransition(coordinator: UIViewControllerTransitionCoordinator) {
        guard !isTransitioning else { return }
        // targetTransform 是「本次转场要施加的增量旋转」：
        // 竖→横 ±90°，横→竖 ∓90°，左横↔右横 ±180°。
        let t = coordinator.targetTransform
        let delta = atan2(t.b, t.a)
        guard abs(delta) > 0.01 else { return }
        guard let container = previewContainer else { return }

        isTransitioning = true
        // 连接角冻结到落定帧，与窗口 transform 归零同帧提交（净角度 0，不跳）
        camera?.freezePreviewRotation()
        container.beginCounterRotation()
        let startControl = controlAngle
        let finalControl = startControl - Double(delta)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        angleDriver?.transform = .identity
        CATransaction.commit()

        coordinator.animate(alongsideTransition: { [weak self] _ in
            // 关键：预览容器不做任何反旋，随窗口连续转，与 iPhone 原生相机一致。
            // 只有驱动视图承担 delta 动画，供控件角逐帧取反。
            MainActor.assumeIsolated {
                self?.angleDriver?.transform = CGAffineTransform(rotationAngle: delta)
                self?.startDisplayLink(startControl: startControl)
            }
        }, completion: { [weak self] context in
            // 只能读 completion 传进来的 context，绝不能再碰外层的 coordinator。
            // iOS 27 PAC 会对已回收的转场上下文直接判 SIGSEGV（v0.9.3 崩溃根因）。
            let cancelled = context.isCancelled
            let quarter = abs(abs(delta) - .pi / 2) < 0.2
            MainActor.assumeIsolated {
                self?.finishCompensation(quarterTurn: quarter && !cancelled,
                                         finalControlAngle: cancelled ? startControl : finalControl)
            }
        })
    }

    // MARK: - 兜底触发：设备方向通知

    private func orientationChanged() {
        DispatchQueue.main.async {
            let new = self.currentOrientation()
            let old = self.lastOrientation
            guard new != old else { return }
            self.lastOrientation = new
            guard !self.isTransitioning, let container = self.previewContainer else { return }

            let delta = Self.angle(for: new) - Self.angle(for: old)
            guard abs(delta) > 0.01 else { return }

            self.isTransitioning = true
            self.camera?.freezePreviewRotation()
            container.beginCounterRotation()
            let startControl = self.controlAngle
            let finalControl = startControl - Double(delta)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.angleDriver?.transform = .identity
            CATransaction.commit()

            UIView.animate(withDuration: 0.35, delay: 0,
                           options: [.curveEaseInOut, .beginFromCurrentState]) {
                self.angleDriver?.transform = CGAffineTransform(rotationAngle: delta)
            }
            self.startDisplayLink(startControl: startControl)
            // 兜底路径没有协调器的 completion，按同 duration 落定
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in
                self?.finishCompensation(quarterTurn: abs(abs(delta) - .pi / 2) < 0.2,
                                         finalControlAngle: finalControl)
            }
        }
    }

    // MARK: - 逐帧同步控件角（与窗口完全同一条曲线）

    private func startDisplayLink(startControl: Double) {
        displayStartControl = startControl
        stopDisplayLink()
        let link = CADisplayLink(target: self, selector: #selector(syncControlAngle))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc nonisolated private func syncControlAngle() {
        MainActor.assumeIsolated {
            guard isTransitioning else { return }
            guard let driver = angleDriver else { return }
            // presentation() 是动画事务里正在逐帧插值的真实 transform；
            // 若尚未起步则回退到 model transform。
            let t3 = driver.layer.presentation()?.transform ?? driver.layer.transform
            let t = CATransform3DGetAffineTransform(t3)
            let theta = atan2(t.b, t.a)
            let target = displayStartControl - Double(theta)
            if abs(target - controlAngle) > 0.001 {
                controlAngle = target
            }
        }
    }

    // MARK: - 归位

    private func finishCompensation(quarterTurn: Bool, finalControlAngle: Double) {
        guard isTransitioning else { return }
        stopDisplayLink()

        // 预览容器 transform 始终为 identity，无需归零；
        // 落定只做几何转置 + 连接角切换，与系统窗口 transform 归零同帧抵消。
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        angleDriver?.transform = .identity
        previewContainer?.finishCounterRotation(quarterTurn: quarterTurn)
        camera?.commitPreviewRotationAfterTransition()
        CATransaction.commit()

        controlAngle = finalControlAngle
        isTransitioning = false
        lastOrientation = currentOrientation()
    }

    // MARK: - 工具

    private func currentOrientation() -> UIInterfaceOrientation {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.interfaceOrientation ?? .portrait
    }

    /// 界面方向对应的屏幕内旋转角（顺时针为正）
    private static func angle(for o: UIInterfaceOrientation) -> CGFloat {
        switch o {
        case .portrait:           return 0
        case .landscapeRight:     return .pi / 2
        case .portraitUpsideDown: return .pi
        case .landscapeLeft:      return -.pi / 2
        default:                  return 0
        }
    }
}

/// 透明探测控制器：只做一件事——接住系统横竖屏转场的协调器
final class RotationProbeController: UIViewController {
    override var shouldAutorotate: Bool { true }

    override func viewWillTransition(to size: CGSize,
                                     with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        MainActor.assumeIsolated {
            RotationBridge.shared.handleWillTransition(coordinator: coordinator)
        }
    }
}

/// 挂在 SwiftUI 上的透明锚点：等真正上窗后，把探测控制器装到根控制器下
struct RotationProbeInstaller: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeAnchorView { ProbeAnchorView() }
    func updateUIView(_ uiView: ProbeAnchorView, context: Context) {}
}

final class ProbeAnchorView: UIView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let w = window else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { RotationBridge.shared.install(in: w) }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { RotationBridge.shared.install(in: w) }
            }
        }
    }
}
