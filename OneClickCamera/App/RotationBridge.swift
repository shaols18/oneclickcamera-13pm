import SwiftUI
import UIKit

/// v0.9.1 旋转补偿：让取景内容相对世界不动（与原生相机一致）。
///
/// 为什么必须是这条架构：
///  · `AVCaptureConnection.videoRotationAngle` 只有 0/90/180/270 四个合法值
///    （Apple 文档明确，其它值抛 NSInvalidArgumentException），无法连续跟随；
///  · SwiftUI 的横竖屏切换是重新布局，不对外层视图施加 transform，
///    所以在视图层级里读不到连续旋转角（v0.9 路线已实测失败）；
///  · 唯一能与系统旋转动画共用同一条时间曲线的，是转场协调器
///    `UIViewControllerTransitionCoordinator`。
///
/// 做法：用一个透明探测控制器接收 `viewWillTransition(to:with:)`，在
/// `animate(alongsideTransition:)` 里给预览容器施加与 `targetTransform` 严格
/// 反向的旋转，两者逐帧抵消；转场结束在同一事务里把连接角切到目标角、
/// 容器归零，净角度为 0，画面不跳。若拿不到协调器，退到设备方向通知 +
/// 与系统一致时长（0.35s）的动画兜底。
@MainActor
final class RotationBridge: ObservableObject {
    static let shared = RotationBridge()

    weak var camera: CameraService?
    weak var previewContainer: CameraPreviewContainer?

    /// 故意不加 @Published：转场期间频繁翻转会引起 SwiftUI 重绘抖动。
    /// 预览容器直接读这个值，不需要走 SwiftUI 依赖系统。
    private(set) var isTransitioning = false

    /// v0.10.4：控件层需要施加的旋转角（弧度），按 controlAngle -= delta 累积，
    /// 恒等于「-系统累计旋转角」。系统的旋转让普通 UI 相对世界正立；控件层抵消它之后
    /// 就随机身一起转，于是按钮留在机身原地、字体跟机身转 90°，与原生相机横屏一致。
    /// 竖屏恒为 0，左横 / 右横各为 ∓90°，转回竖屏必然精确归零。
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

        // 必须把 p.view 挂到 root.view 之下，与 addChild 声明的父子关系保持一致。
        // 早期版本写成 root.addChild(p) 后 window.insertSubview(p.view, at: 0)，
        // UIKit 会检测到 view 所属控制器与所在层级不符，抛
        // UIViewControllerHierarchyInconsistency 并 abort()——每次启动必崩。
        root.addChild(p)
        // 放在最底层：探测视图完全透明且不接收触摸，不能遮挡 SwiftUI 内容
        root.view.insertSubview(p.view, at: 0)
        // 挂载后再按容器实际尺寸铺满，避免 install 时机早于布局导致 0 尺寸
        p.view.frame = root.view.bounds
        p.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        p.didMove(toParent: root)
        probe = p
    }

    // MARK: - 首选触发：系统转场协调器

    func handleWillTransition(coordinator: UIViewControllerTransitionCoordinator) {
        guard !isTransitioning else { return }
        // targetTransform 描述的是「本次转场要施加的增量旋转」：
        // 竖→横 ±90°，横→竖 ∓90°，左横↔右横 ±180°。
        // v0.10.3 曾误把它当绝对目标角再减一次已存角度，导致横→竖算出 ∓180°、
        // 控件角停在 ±90°、几何不转置，正是「横屏好了竖屏坏」的根因。
        let t = coordinator.targetTransform
        let delta = atan2(t.b, t.a)
        guard abs(delta) > 0.01 else { return }
        guard let container = previewContainer else { return }

        isTransitioning = true
        camera?.freezePreviewRotation()
        container.beginCounterRotation()
        let startControl = controlAngle
        let finalControl = startControl - Double(delta)

        coordinator.animate(alongsideTransition: { [self] _ in
            // 预览与控件共用同一个 delta，同一条系统动画曲线：
            //  · 预览转场中 -delta，落定归零 + 切连接角 → 世界不动；
            //  · 控件累积 -delta → 相对机身不动、字体跟机身转 90°。
            container.setCounterTransform(angle: -delta)
            MainActor.assumeIsolated {
                withAnimation(.easeInOut(duration: 0.35)) {
                    self.controlAngle = finalControl
                }
            }
        }, completion: { [weak self] context in
            // 关键：只能读 completion 传进来的 `context`，绝不能再碰外层的 `coordinator`。
            // 系统在这次回调返回后即开始回收转场上下文，之后再对它发消息就是野指针。
            // iOS 27 的指针认证（PAC）会直接判定失败并抛 SIGSEGV，
            // 崩溃栈即 `_dispatch_call_block_and_release → objc_msgSend`。
            //
            // v0.9.3 曾把这一步放进 DispatchQueue.main.async 里延迟一跳去读
            // `coordinator.isCancelled`，等于给系统留出充分的回收时间——每次转屏必崩。
            //
            // `context.isCancelled` 在回调期间保证有效，且 completion 本身就在主线程，
            // 不需要再切队列，改成同步落定。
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
            let finalControl = self.controlAngle - Double(delta)
            UIView.animate(withDuration: 0.35, delay: 0,
                           options: [.curveEaseInOut, .beginFromCurrentState]) {
                container.setCounterTransform(angle: -delta)
            } completion: { _ in
                MainActor.assumeIsolated {
                    let quarter = abs(abs(delta) - .pi / 2) < 0.2
                    self.finishCompensation(quarterTurn: quarter, finalControlAngle: finalControl)
                }
            }
            withAnimation(.easeInOut(duration: 0.35)) {
                self.controlAngle = finalControl
            }
        }
    }

    // MARK: - 归位

    private func finishCompensation(quarterTurn: Bool, finalControlAngle: Double) {
        guard isTransitioning else { return }
        // 容器归零与连接角切换在同一帧完成（禁动画），净旋转变化为 0，画面不跳
        CATransaction.begin()
        CATransaction.setDisableActions(true)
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
        // 视图层级操作必须在主线程；didMoveToWindow 不保证已在主线程
        if Thread.isMainThread {
            MainActor.assumeIsolated { RotationBridge.shared.install(in: w) }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { RotationBridge.shared.install(in: w) }
            }
        }
    }
}
