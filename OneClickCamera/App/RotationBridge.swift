import SwiftUI
import UIKit
import QuartzCore

/// v0.11.2 旋转架构：系统窗口连续旋转，预览「世界不动」，控件随机身转 90°。
///
/// 坐标推导（以竖 → 右横为例，手机物理转 +90°）：
///  · 系统给 UIWindow 施加 transform = -90°·t，并把 bounds 从 428×926 插值到 926×428；
///    两者叠加的结果是「视图树相对世界正立」，只有屏幕裁剪窗口跟着手机转。
///  · 预览层连接角在转场期间冻结，两层预览铺满全屏、压暗与九宫格临时隐藏：
///    于是转场全程是一整幅连续、无斜黑边、无裁切窗口跳变的真实画面，相对世界不动。
///    落定帧窗口 transform 归零，与连接角切换同帧提交，两者净值 0，画面不跳。
///  · 控件层转场中**不做任何反旋**，因此随窗口连续转 -90°·t——相对机身原地、
///    字体横躺 90°，与 iPhone 原生相机一致。落定帧窗口 transform 归零时，
///    控件层同帧一次性施加 -delta（= +90°），视觉角度与前一帧严格相等。
///
/// v0.11.0/11.1 的错误：用 CADisplayLink 逐帧把 controlAngle 从 0 补偿到 +90°，
/// 恰好把窗口的 -90°·t 全程抵消掉，控件在转场中相对屏幕始终正立（「控件没旋转」），
/// 而且 @Published 每帧触发整棵 SwiftUI 树重绘。本版彻底删除该逐帧补偿。
@MainActor
final class RotationBridge: ObservableObject {
    static let shared = RotationBridge()

    weak var camera: CameraService?
    weak var previewContainer: CameraPreviewContainer?

    /// 故意不加 @Published：转场期间频繁翻转会引起 SwiftUI 重绘抖动。
    private(set) var isTransitioning = false

    /// 控件层在落定态需要施加的旋转角（弧度）。
    /// 竖屏 0，左横 / 右横各为 ∓90°，转回竖屏精确归零。
    /// 转场过程中保持旧值不变，只在落定帧一次性切到新值（与窗口 transform 归零同帧）。
    @Published private(set) var controlAngle: Double = 0

    private var probe: RotationProbeController?
    private weak var hostWindow: UIWindow?
    private var lastOrientation: UIInterfaceOrientation = .portrait
    private var observer: NSObjectProtocol?
    private var generating = false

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

        root.addChild(p)
        root.view.insertSubview(p.view, at: 0)
        p.view.frame = root.view.bounds
        p.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        p.didMove(toParent: root)
        probe = p
    }

    // MARK: - 首选触发：系统转场协调器

    func handleWillTransition(coordinator: UIViewControllerTransitionCoordinator) {
        guard !isTransitioning else { return }
        // targetTransform 是「本次转场要施加到视图上的增量旋转」：
        // 竖→横 ∓90°，横→竖 ±90°，左横↔右横 ±180°。
        let t = coordinator.targetTransform
        let delta = atan2(t.b, t.a)
        guard abs(delta) > 0.01 else { return }
        guard let container = previewContainer else { return }

        isTransitioning = true
        // 连接角冻结到落定帧；预览两层铺满全屏、压暗/网格临时隐藏
        camera?.freezePreviewRotation()
        container.beginCounterRotation()
        let startControl = controlAngle
        let finalControl = startControl - Double(delta)

        // 注意：这里刻意不改 controlAngle，让控件随窗口连续转（原地 + 横躺 90°）。
        coordinator.animate(alongsideTransition: { _ in
            // 与系统窗口动画同事务、同曲线，无需额外驱动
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

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in
                self?.finishCompensation(quarterTurn: abs(abs(delta) - .pi / 2) < 0.2,
                                         finalControlAngle: finalControl)
            }
        }
    }

    // MARK: - 归位（与窗口 transform 归零同帧提交）

    private func finishCompensation(quarterTurn: Bool, finalControlAngle: Double) {
        guard isTransitioning else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        controlAngle = finalControlAngle
        previewContainer?.finishCounterRotation(quarterTurn: quarterTurn)
        camera?.commitPreviewRotationAfterTransition()
        CATransaction.commit()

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
