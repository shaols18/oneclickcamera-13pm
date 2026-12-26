import SwiftUI
import UIKit
import AVFoundation
import CoreMotion

// MARK: - 预览层容器（v0.9：中心基准坐标 + 转场反向抵消）

/// 裁剪到屏幕边界的外壳，防止转场时放大的对角容器露出屏幕外
final class PreviewClippingView: UIView {
    let spinView: CameraPreviewContainer

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        self.spinView = CameraPreviewContainer(previewLayer: previewLayer)
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        addSubview(spinView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.size
        spinView.center = CGPoint(x: s.width / 2, y: s.height / 2)
        if !RotationBridge.shared.isTransitioning {
            spinView.setScreenSize(s)
        }
    }
}

final class CameraPreviewContainer: UIView {
    private let previewLayer: AVCaptureVideoPreviewLayer
    /// previewLayer 尺寸（= CameraGeometry.previewLayerRect.size）
    private var targetSize: CGSize = .zero
    /// 有效画幅尺寸（= CameraGeometry.cropRect.size），用于画四周遮罩
    private var targetCrop: CGSize = .zero
    /// 有效画幅四周的暗色遮罩，顺序：上、下、左、右
    private let shadeLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    /// 三分构图网格。必须与遮罩同处容器内：它标注的是「有效画幅」，
    /// 而画幅在转场中是静止的，若留在 SwiftUI 层就会随屏幕正转而错位。
    private let gridLayer = CAShapeLayer()
    private var normalSize: CGSize = .zero
    /// 转场进行中：冻结一切几何，避免与反旋叠加产生「打开」动作
    private var geometryFrozen = false
    /// 是否显示构图网格（由 SwiftUI 侧注入）
    var showsGrid: Bool = true {
        didSet {
            guard showsGrid != oldValue else { return }
            gridLayer.isHidden = !showsGrid
            // 从隐藏切回显示时 path 可能已过期（隐藏期间没有重算），补一次
            if showsGrid { updateLayerFrames() }
        }
    }
    var onWindowAttach: (() -> Void)?

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        super.init(frame: .zero)
        backgroundColor = .black
        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(previewLayer)

        // 遮罩必须放在容器内部，与 previewLayer 同处一个坐标系：
        // 转场时容器整体反向旋转，遮罩与画面一起保持世界坐标静止，两者严格对齐。
        // 若把遮罩留在 SwiftUI 层（AspectMask），它会跟着屏幕正转，
        // 而画面在反旋——旋转途中就会有一道斜的黑边扫过画面中央，
        // 这正是用户看到的「上下打开 / 左右打开」的另一半。
        for s in shadeLayers {
            s.backgroundColor = UIColor.black.withAlphaComponent(0.55).cgColor
            layer.addSublayer(s)
        }

        gridLayer.fillColor = nil
        gridLayer.strokeColor = UIColor.white.withAlphaComponent(0.26).cgColor
        gridLayer.lineWidth = 0.7
        layer.addSublayer(gridLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// bounds 以中心为原点：center 固定，frame 自动等于中心对齐的 size，1:1 不缩放
    private func applyCenterBasedSize(_ size: CGSize) {
        let s = CGSize(width: max(size.width, 1), height: max(size.height, 1))
        let r = CGRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height)
        guard bounds != r else { return }
        bounds = r
    }

    func setScreenSize(_ size: CGSize) {
        // 转场进行中不改容器尺寸，否则会与反旋叠加产生「打开」动作
        if geometryFrozen {
            normalSize = size
            return
        }
        normalSize = size
        applyCenterBasedSize(boundsSize(for: size))
        updateLayerFrames()
    }

    /// 容器边长取屏幕对角线，做成正方形。
    /// 正方形绕中心旋转任意角度都与自身重合，因此转场期间容器始终完整盖住屏幕，
    /// 无需任何 resize——这是「画面不胀开」的前提。
    private func boundsSize(for screen: CGSize) -> CGSize {
        guard screen.width > 1, screen.height > 1 else { return screen }
        let d = hypot(screen.width, screen.height)
        return CGSize(width: d, height: d)
    }

    func update(size: CGSize, crop: CGSize) {
        guard targetSize != size || targetCrop != crop else { return }
        // 转场进行中一律丢弃 SwiftUI 推来的几何：此时上层正按新横竖屏重排，
        // 中途推来的是半成品（一个转场里可能连推多个不同值）。
        // 若逐帧套用，previewLayer 会随反旋同步被拉伸/缩放，视觉上就是
        // 用户报的「左右/上下打开」。终值在 finishCounterRotation 里由
        // 转置旧尺寸直接得出，与 SwiftUI 最终推来的值严格相等。
        if geometryFrozen { return }
        targetSize = size
        targetCrop = crop
        updateLayerFrames()
    }

    private func updateLayerFrames() {
        // 容器本身是对角线正方形（边长远大于屏幕），绝不能拿 bounds.size 当画面尺寸，
        // 否则 previewLayer 会被铺成正方形、比例全错。几何未就绪时直接不动。
        guard targetSize.width > 1, targetSize.height > 1 else { return }
        let s = targetSize
        let c = (targetCrop.width > 1 && targetCrop.height > 1) ? targetCrop : s
        // 遮罩要盖到可见区之外。容器是正方形，取边长一半即可完整覆盖；
        // 首次布局前 bounds 可能还是 0，用画面自身的半对角兜底。
        let half = max(max(bounds.width, bounds.height) / 2,
                       hypot(s.width, s.height) / 2)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // 与 CameraGeometry.previewLayerRect 同尺寸，但在中心基准坐标下居中
        let f = CGRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height)
        if previewLayer.frame != f { previewLayer.frame = f }

        // 有效画幅居中，四周用暗色盖到容器边界之外（由外层 clipsToBounds 收边）
        let cw = c.width / 2, ch = c.height / 2
        shadeLayers[0].frame = CGRect(x: -half, y: -half, width: half * 2, height: max(half - ch, 0))
        shadeLayers[1].frame = CGRect(x: -half, y: ch, width: half * 2, height: max(half - ch, 0))
        shadeLayers[2].frame = CGRect(x: -half, y: -ch, width: max(half - cw, 0), height: c.height)
        shadeLayers[3].frame = CGRect(x: cw, y: -ch, width: max(half - cw, 0), height: c.height)

        if !gridLayer.isHidden {
            let p = UIBezierPath()
            for i in 1..<3 {
                let x = -cw + c.width * CGFloat(i) / 3
                p.move(to: CGPoint(x: x, y: -ch))
                p.addLine(to: CGPoint(x: x, y: ch))
                let y = -ch + c.height * CGFloat(i) / 3
                p.move(to: CGPoint(x: -cw, y: y))
                p.addLine(to: CGPoint(x: cw, y: y))
            }
            gridLayer.path = p.cgPath
            gridLayer.frame = CGRect(x: -half, y: -half, width: half * 2, height: half * 2)
        }

        CATransaction.commit()
    }

    /// 转场开始：只打标记。容器自启动起就是对角线正方形，旋转期间始终盖满全屏，
    /// 无需任何 resize。
    func beginCounterRotation() {
        geometryFrozen = true
    }

    /// 反向旋转：容器已足够大，只需纯旋转。纯旋转不改变尺寸，起止两帧无缩放跳变。
    func setCounterTransform(angle: CGFloat) {
        transform = CGAffineTransform(rotationAngle: angle)
    }

    /// 转场落定：transform 归零、画面尺寸转置、连接角切换必须在同一帧同一事务完成，
    /// 净旋转变化为 0，画面才不跳。
    ///
    /// 为什么尺寸可以直接转置：`previewLayerRect = cropRect / sensorFraction`，
    /// 而 90° 旋转会让 cropRect 与 sensorFraction 的分量同时互换，两次互换相抵，
    /// 结果恰是原宽高的互换。已逐项验算（428×926 屏幕）：
    ///   4:3  竖 428×570.67 → 横 570.67×428
    ///   16:9 竖 570.67×761.33 → 横 761.33×570.67
    ///   1:1  竖 428×428 → 横 428×428（不需要转置）
    /// 转置后视频按 resizeAspectFill 铺进新矩形时，视频比例与新矩形比例一致，
    /// **缩放系数保持 1**，所以画面不会放大或缩小，只是换了一个朝向的裁切窗口。
    ///
    /// 为什么必须"瞬切"而不是平滑变形：画幅从竖条变横条时，aspectFill 的铺满
    /// 系数会随中间形状连续变化（半途接近正方形时会被放大约 1.33 倍），
    /// 任何渐变都会表现为一次可见的缩放。原生相机也是在一次转动里完成换形，
    /// 靠旋转本身的运动掩盖这一帧，因此这里同样用同帧原子切换。
    /// - Parameter quarterTurn: 是否发生了 90°/270° 转动（180° 与取消转场均不转置）
    func finishCounterRotation(quarterTurn: Bool) {
        if let s = superview?.bounds.size, s.width > 1, s.height > 1 { normalSize = s }
        geometryFrozen = false

        if quarterTurn, targetSize.width > 1, targetSize.height > 1 {
            targetSize = CGSize(width: targetSize.height, height: targetSize.width)
            targetCrop = CGSize(width: targetCrop.height, height: targetCrop.width)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        transform = .identity
        // 容器始终是对角线正方形：横竖屏的 hypot 相同，尺寸前后完全一致，无 resize
        applyCenterBasedSize(boundsSize(for: normalSize))
        updateLayerFrames()
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onWindowAttach?() }
    }
}

struct PreviewView: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer
    let geometry: CameraGeometry
    var showsGrid: Bool = true
    var onWindowAttach: (() -> Void)?

    func makeUIView(context: Context) -> PreviewClippingView {
        let v = PreviewClippingView(previewLayer: layer)
        v.spinView.onWindowAttach = onWindowAttach
        v.spinView.showsGrid = showsGrid
        v.spinView.update(size: geometry.previewLayerRect.size, crop: geometry.cropRect.size)
        RotationBridge.shared.previewContainer = v.spinView
        return v
    }

    func updateUIView(_ uiView: PreviewClippingView, context: Context) {
        uiView.spinView.onWindowAttach = onWindowAttach
        uiView.spinView.showsGrid = showsGrid
        uiView.spinView.update(size: geometry.previewLayerRect.size, crop: geometry.cropRect.size)
        RotationBridge.shared.previewContainer = uiView.spinView
    }
}

// MARK: - 全屏手势宿主（捏合 / 点按对焦 / 双击切焦段 / 长按锁 AE-AF）

final class GestureCoordinator {
    var pinchStart: CGFloat = 1.0
    var onTap: ((CGPoint, CGPoint) -> Void)?      // (预览归一化坐标, 设备坐标)
    var onDoubleTap: (() -> Void)?
    var onLongPress: ((CGPoint, CGPoint) -> Void)?
    var onPinchBegin: (() -> Void)?
    var onPinchChange: ((CGFloat) -> Void)?
    var onPinchEnd: (() -> Void)?
}

final class GestureHost: UIView {
    let coord = GestureCoordinator()
    private weak var previewLayer: AVCaptureVideoPreviewLayer?

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        super.init(frame: .zero)
        backgroundColor = .clear
        isMultipleTouchEnabled = true

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.require(toFail: doubleTap)
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45

        addGestureRecognizer(pinch)
        addGestureRecognizer(doubleTap)
        addGestureRecognizer(singleTap)
        addGestureRecognizer(longPress)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func points(for gesture: UIGestureRecognizer) -> (CGPoint, CGPoint) {
        let loc = gesture.location(in: self)
        let w = max(bounds.width, 1)
        let h = max(bounds.height, 1)
        let norm = CGPoint(x: loc.x / w, y: loc.y / h)
        // captureDevicePointConverted 需要 previewLayer 自身 bounds 坐标；
        // 直接用 CALayer.convert 从全屏手势宿主换算，兼容中心基准坐标系与转场容器变换。
        let layerPoint: CGPoint
        if let pl = previewLayer, let gl = gesture.view?.layer {
            layerPoint = pl.convert(loc, from: gl)
        } else {
            layerPoint = loc
        }
        let device = previewLayer?.captureDevicePointConverted(fromLayerPoint: layerPoint) ?? norm
        return (norm, device)
    }

    @objc private func handleSingleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        let (norm, device) = points(for: g)
        coord.onTap?(norm, device)
    }

    @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        coord.onDoubleTap?()
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        let (norm, device) = points(for: g)
        coord.onLongPress?(norm, device)
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        if g.state == .began {
            coord.pinchStart = g.scale
            coord.onPinchBegin?()
        } else if g.state == .changed {
            coord.onPinchChange?(g.scale / max(coord.pinchStart, 0.001))
        } else if g.state == .ended || g.state == .cancelled {
            coord.onPinchEnd?()
        }
    }
}

struct GestureHostView: UIViewRepresentable {
    let previewLayer: AVCaptureVideoPreviewLayer
    var onTap: ((CGPoint, CGPoint) -> Void)?
    var onDoubleTap: (() -> Void)?
    var onLongPress: ((CGPoint, CGPoint) -> Void)?
    var onPinchBegin: (() -> Void)?
    var onPinchChange: ((CGFloat) -> Void)?
    var onPinchEnd: (() -> Void)?

    func makeUIView(context: Context) -> GestureHost {
        let v = GestureHost(previewLayer: previewLayer)
        sync(v)
        return v
    }

    func updateUIView(_ uiView: GestureHost, context: Context) { sync(uiView) }

    private func sync(_ v: GestureHost) {
        v.coord.onTap = onTap
        v.coord.onDoubleTap = onDoubleTap
        v.coord.onLongPress = onLongPress
        v.coord.onPinchBegin = onPinchBegin
        v.coord.onPinchChange = onPinchChange
        v.coord.onPinchEnd = onPinchEnd
    }
}

// MARK: - 快门按钮（UIControl touchDown / touchUpInside：单击零延迟，长按连拍）

final class ShutterCoordinator {
    var onTap: (() -> Void)?
    var onBurstStart: (() -> Void)?
    var onBurstEnd: (() -> Void)?
}

final class ShutterControl: UIControl {
    let coord = ShutterCoordinator()
    private var holdTimer: Timer?
    private var isHolding = false
    private var bursting = false

    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        isExclusiveTouch = true
        isUserInteractionEnabled = true

        let outer = CAShapeLayer()
        outer.strokeColor = UIColor.white.withAlphaComponent(0.92).cgColor
        outer.lineWidth = 3
        outer.fillColor = UIColor.clear.cgColor
        let inner = CAShapeLayer()
        inner.fillColor = UIColor.white.cgColor
        layer.addSublayer(outer)
        layer.addSublayer(inner)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        let outerR = side * 0.5 - 2
        let innerR = side * 0.5 - 9
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        (layer.sublayers?[0] as? CAShapeLayer)?.path = UIBezierPath(arcCenter: c, radius: outerR,
                                                                   startAngle: 0, endAngle: .pi * 2, clockwise: true).cgPath
        (layer.sublayers?[1] as? CAShapeLayer)?.path = UIBezierPath(arcCenter: c, radius: innerR,
                                                                   startAngle: 0, endAngle: .pi * 2, clockwise: true).cgPath
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        isHolding = true
        bursting = false
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: false) { [weak self] _ in
            guard let self = self, self.isHolding else { return }
            self.bursting = true
            self.coord.onBurstStart?()
        }
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        guard isHolding else { return }
        isHolding = false
        holdTimer?.invalidate()
        holdTimer = nil
        if bursting {
            bursting = false
            coord.onBurstEnd?()
        } else {
            coord.onTap?()
        }
    }

    override func cancelTracking(with event: UIEvent?) {
        isHolding = false
        holdTimer?.invalidate()
        holdTimer = nil
        if bursting {
            bursting = false
            coord.onBurstEnd?()
        }
    }
}

struct ShutterButton: UIViewRepresentable {
    var onTap: () -> Void
    var onBurstStart: () -> Void
    var onBurstEnd: () -> Void

    func makeUIView(context: Context) -> ShutterControl {
        let v = ShutterControl()
        sync(v)
        return v
    }

    func updateUIView(_ uiView: ShutterControl, context: Context) { sync(uiView) }

    private func sync(_ v: ShutterControl) {
        v.coord.onTap = onTap
        v.coord.onBurstStart = onBurstStart
        v.coord.onBurstEnd = onBurstEnd
    }
}

// MARK: - 对焦框旁竖向调亮滑条（按需出现）

struct VerticalEVSlider: View {
    @Binding var value: Double
    let onInteract: () -> Void
    @State private var dragStart: Double?

    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: "sun.max.fill")
                .font(.caption)
                .foregroundStyle(.yellow)
            ZStack(alignment: .bottom) {
                Capsule().fill(Color.white.opacity(0.32)).frame(width: 3, height: 104)
                Capsule().fill(Color.yellow)
                    .frame(width: 3, height: CGFloat((value + 2.0) / 4.0) * 104)
                Circle().fill(Color.yellow)
                    .frame(width: 13, height: 13)
                    // 底对齐坐标：圆点中心始终贴合黄色填充顶端（距底 f*104）
                    .offset(y: 6.5 - CGFloat((value + 2.0) / 4.0) * 104)
            }
            .frame(width: 34, height: 104)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if dragStart == nil {
                            dragStart = value
                            onInteract()
                        }
                        let base = dragStart ?? 0
                        let raw = base - Double(g.translation.height / 104.0) * 4.0
                        value = min(max(round(raw * 10) / 10, -2.0), 2.0)
                    }
                    .onEnded { _ in dragStart = nil }
            )
            Text(String(format: "%+.1f", value))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 8)
        .background(.black.opacity(0.52), in: Capsule())
    }
}

// MARK: - 构图辅助
//
// 三分网格与画幅遮罩已移到 CameraPreviewContainer 内部用 CALayer 绘制：
// 它们标注的是「有效画幅」，而画幅在旋转转场中是静止的，必须与预览画面
// 同处一个坐标系并一起反向旋转，否则会随屏幕正转而与画面错位。

@MainActor
final class LevelSensor: ObservableObject {
    @Published var isLevel = false
    @Published var interfaceOrientation: UIInterfaceOrientation = .portrait
    private let motion = CMMotionManager()

    func start() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 0.1
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self = self, let data = data else { return }
            let g = data.gravity
            Task { @MainActor in
                let landscape = self.interfaceOrientation.isLandscape
                let offAxis = landscape ? g.y : g.x
                let mainAxis = landscape ? g.x : g.y
                self.isLevel = abs(offAxis) < 0.035 && abs(mainAxis) > 0.5
            }
        }
    }

    func syncOrientation() {
        let o = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first?.interfaceOrientation ?? .portrait
        interfaceOrientation = o
    }

    func stop() { motion.stopDeviceMotionUpdates() }
}

// MARK: - 主界面（取景为主，参数按需）

struct ContentView: View {
    @Binding var deepLinkPresetID: String?
    @StateObject private var camera = CameraService()
    @StateObject private var level = LevelSensor()
    private let rotationBridge = RotationBridge.shared

    @State private var store: PresetStore?
    @State private var loadError: String?
    @State private var selectedID = "sunny_outdoor_landscape"
    @State private var showOptional = false
    @State private var showGrid = true
    @State private var evDelta: Double = 0.0
    @State private var hasLastRecord = false
    @State private var lastRating: Int?
    @State private var shotCount = 0
    @State private var showScenePicker = false
    @State private var showOptions = false
    @State private var showParameters = false
    @State private var showAspectPicker = false
    @State private var pinchBaseZoom: CGFloat = 1.0
    @State private var zoomHUD: CGFloat?
    @State private var zoomHideItem: DispatchWorkItem?
    @State private var toastText: String?
    @State private var toastItem: DispatchWorkItem?

    private var presets: [Preset] {
        guard let store = store else { return [] }
        return showOptional ? store.allPresets : store.corePresets
    }

    private var selectedPreset: Preset? { store?.preset(id: selectedID) }

    var body: some View {
        GeometryReader { geo in
            // 横竖屏、传感器形状、刘海侧全部来自相机服务同一帧发布的 OrientationState，
            // 不再用 GeometryReader 宽高在中途翻转，避免与 videoRotationAngle 错帧甩动
            let isLandscape = camera.orientation.isLandscape
            let viewSize = geo.size
            let geom = CameraGeometry(viewSize: viewSize,
                                      aspect: camera.aspectRatio,
                                      isLandscape: isLandscape,
                                      sensorIsPortrait: camera.orientation.sensorIsPortrait)
            let notchOnRight = camera.orientation.notchOnRight
            ZStack {
                // 透明锚点：等 SwiftUI 上窗后把旋转探测 VC 挂到窗口
                RotationProbeInstaller()
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)

                PreviewView(layer: camera.previewLayer, geometry: geom, showsGrid: showGrid,
                            onWindowAttach: { camera.attachRotationObserver() })
                    .ignoresSafeArea()

                GestureHostView(
                    previewLayer: camera.previewLayer,
                    onTap: { norm, device in
                        zoomHUD = nil
                        if camera.focusLockState == .locked {
                            camera.unlockExposureAndFocus(evDelta: evDelta)
                        }
                        camera.focus(at: device, indicatorAt: norm, evDelta: evDelta)
                    },
                    onDoubleTap: {
                        camera.quickToggleZoom()
                        flashZoomHUD()
                    },
                    onLongPress: { norm, device in
                        zoomHUD = nil
                        camera.lockExposureAndFocus(at: device, indicatorAt: norm)
                    },
                    onPinchBegin: { pinchBaseZoom = camera.displayZoom },
                    onPinchChange: { scale in
                        camera.setDisplayZoom(pinchBaseZoom * scale)
                        zoomHUD = camera.displayZoom
                    },
                    onPinchEnd: { flashZoomHUD() }
                )
                .ignoresSafeArea()

                // 渐变只压右侧控件区，便于横握拇指操作
                if isLandscape {
                    HStack(spacing: 0) {
                        Spacer()
                        LinearGradient(colors: [.clear, .black.opacity(0.62)],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: 160)
                    }
                    .allowsHitTesting(false)
                    .ignoresSafeArea()
                } else {
                    LinearGradient(colors: [.clear, .black.opacity(0.72)],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 220)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .allowsHitTesting(false)
                        .ignoresSafeArea()
                }

                // 网格与画幅遮罩都在预览容器内部绘制（见 CameraPreviewContainer），
                // 它们标注的是「静止的画面」，必须与画面同处一个坐标系，
                // 否则转场时会随屏幕正转而与画面错位，正是「打开」感的一半来源。

                // 对焦框 + 旁边调亮滑条：按有效画幅动态约束，横竖屏都不越界
                if let pt = camera.focusIndicator {
                    GeometryReader { _ in
                        let w = viewSize.width
                        let h = viewSize.height
                        let c = geom.cropRect
                        let x = pt.x * w
                        let y = pt.y * h

                        Rectangle()
                            .stroke(Color.yellow, lineWidth: 1.6)
                            .frame(width: 64, height: 64)
                            .position(x: x, y: y)
                            .allowsHitTesting(false)

                        let sliderW: CGFloat = 48
                        let sliderH: CGFloat = 152
                        let loY = c.minY + sliderH / 2 + 6
                        let hiY = c.maxY - sliderH / 2 - 6
                        let clampedY = loY <= hiY ? min(max(y, loY), hiY) : c.midY
                        let preferRight = x < c.midX
                        let rawX = x + (preferRight ? 64 : -64)
                        let clampedX = min(max(rawX, c.minX + sliderW / 2 + 6),
                                           c.maxX - sliderW / 2 - 6)

                        VerticalEVSlider(value: $evDelta, onInteract: { camera.keepFocusIndicatorVisible() })
                            .position(x: clampedX, y: clampedY)
                            .onChange(of: evDelta) { new in
                                if let p = selectedPreset { camera.setLiveEV(new, preset: p) }
                            }
                    }
                    .ignoresSafeArea()
                }

                // 水平仪：仅横平时短暂出现，居中于有效画幅
                if level.isLevel {
                    Rectangle()
                        .fill(Color.white.opacity(0.8))
                        .frame(width: geom.cropRect.width * 0.62, height: 1.5)
                        .position(x: geom.cropRect.midX, y: geom.cropRect.midY)
                        .allowsHitTesting(false)
                }

                if let z = zoomHUD {
                    Text(String(format: "%.1fx", z))
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .shadow(radius: 5)
                        .allowsHitTesting(false)
                }

                if let c = camera.countdown {
                    Text("\(c)")
                        .font(.system(size: 84, weight: .light, design: .rounded))
                        .foregroundStyle(.white)
                        .shadow(radius: 8)
                        .allowsHitTesting(false)
                }

                if let toast = toastText {
                    Text(toast)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.75), in: Capsule())
                        .allowsHitTesting(false)
                }

                if isLandscape {
                    landscapeControls(notchOnRight: notchOnRight)
                } else {
                    portraitControls
                }
            }
            .onAppear {
                level.syncOrientation()
                rotationBridge.camera = camera
            }
        }
        .ignoresSafeArea()
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // 仅水平仪使用；预览角在 iOS 17+ 只由 RotationCoordinator 同步写入
            level.syncOrientation()
        }
        .sheet(isPresented: $showScenePicker) { scenePicker }
        .sheet(isPresented: $showOptions) { optionsSheet }
        .sheet(isPresented: $showParameters) { parametersSheet }
        .confirmationDialog("照片比例", isPresented: $showAspectPicker, titleVisibility: .visible) {
            Button("4:3（原生画幅）") { camera.aspectRatio = .fourThree }
            Button("16:9（宽屏）") { camera.aspectRatio = .sixteenNine }
            Button("1:1（方形）") { camera.aspectRatio = .square }
            Button("取消", role: .cancel) {}
        }
        .task {
            do {
                let s = try PresetStore()
                store = s
                await camera.prepare()
                if let first = s.corePresets.first {
                    selectedID = first.id
                    camera.applyPreset(first, evDelta: evDelta)
                }
                level.start()
            } catch {
                loadError = error.localizedDescription
            }
        }
        .onDisappear { level.stop() }
        .onReceive(camera.$lastCapturedRecord) { rec in
            guard let rec = rec else { return }
            CalibrationLog.shared.append(rec)
            hasLastRecord = true
            lastRating = nil
            shotCount += 1
        }
        .onReceive(camera.$statusText) { text in
            if text.contains("失败") || text.contains("不可用") || text.contains("不支持")
                || text.contains("权限") || text.contains("降级") || text.contains("避免鬼影") {
                flashToast(text)
            }
        }
        .onReceive(level.$isLevel) { isLevel in
            if isLevel { flashToast("水平") }
        }
        .onChange(of: deepLinkPresetID) { newID in
            guard let id = newID, let p = store?.preset(id: id) else { return }
            applyScene(p)
            deepLinkPresetID = nil
        }
    }

    // MARK: - 横竖屏共用控件

    private var settingsButton: some View {
        Button { showOptions = true } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(.black.opacity(0.4), in: Circle())
        }
        .accessibilityLabel("设置与标定")
    }

    private var infoButton: some View {
        Button { showParameters = true } label: {
            Image(systemName: camera.lastWarnings.isEmpty ? "info.circle" : "exclamationmark.triangle.fill")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(camera.lastWarnings.isEmpty ? .white : .yellow)
                .frame(width: 36, height: 36)
                .background(.black.opacity(0.4), in: Circle())
        }
        .accessibilityLabel("参数与人像调节")
    }

    private func lensButton(_ key: LensKey) -> some View {
        Button { selectLens(key) } label: {
            Text(shortLensLabel(key))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(camera.activeLens == key ? .yellow : .white)
                .frame(width: 44, height: 44)
                .background(camera.activeLens == key ? .black.opacity(0.6) : .black.opacity(0.32),
                            in: Circle())
        }
        .accessibilityLabel(key.label)
    }

    private var thumbnailButton: some View {
        Button { openPhotos() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color.white.opacity(0.18))
                    .frame(width: 50, height: 50)
                if let img = camera.lastCapturedImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 48, height: 48)
                        .clipped()
                        .cornerRadius(8)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 20))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: 54, height: 50)
        .accessibilityLabel("打开相册")
    }

    private var sceneGridButton: some View {
        Button { showScenePicker = true } label: {
            Image(systemName: "square.grid.2x2.fill")
                .font(.system(size: 19))
                .foregroundStyle(.white)
                .frame(width: 50, height: 50)
                .background(.black.opacity(0.4), in: Circle())
        }
        .accessibilityLabel("场景列表")
    }

    private var shutterButton: some View { sizedShutterButton(84) }

    // MARK: - 竖屏布局（顶部完全留给取景，控件全部收到底部并避让 home 指示条）

    private var portraitControls: some View {
        GeometryReader { g in
            let bottomInset = max(g.safeAreaInsets.bottom, 16)
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    toolButton(title: flashTitle(), system: flashIcon(), active: camera.flashMode != .off) {
                        cycleFlash()
                    }
                    toolButton(title: timerTitle(), system: "timer", active: camera.timerSeconds > 0) {
                        cycleTimer()
                    }
                    toolButton(title: camera.aspectRatio.rawValue, system: "crop",
                               active: camera.aspectRatio != .fourThree) {
                        showAspectPicker = true
                    }
                    settingsButton
                    infoButton
                }
                HStack(spacing: 14) {
                    ForEach(LensKey.allCases) { lensButton($0) }
                }
                HStack {
                    thumbnailButton
                        .frame(width: 76, alignment: .leading)
                    Spacer()
                    shutterButton
                    Spacer()
                    sceneGridButton
                        .frame(width: 76, alignment: .trailing)
                }
                .padding(.horizontal, 22)
            }
            .padding(.bottom, bottomInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    // MARK: - 横屏布局（功能键统一放右侧，醒目易按；刘海在右时上下避让）

    private func landscapeControls(notchOnRight: Bool) -> some View {
        GeometryReader { g in
            let topInset = max(g.safeAreaInsets.top, 10)
            let bottomInset = max(g.safeAreaInsets.bottom, 10)
            let sideInset = max(g.safeAreaInsets.trailing, 14)
            VStack(spacing: 0) {
                if notchOnRight {
                    // 刘海/灵动岛在右边中央：右侧上下两段排布，中段留空
                    VStack(spacing: 6) {
                        HStack(spacing: 6) {
                            settingsButton
                            infoButton
                            sceneGridButton
                        }
                        VStack(spacing: 6) {
                            ForEach(LensKey.allCases) { compactLensButton($0, size: 34) }
                        }
                    }
                    Spacer(minLength: 56)
                    VStack(spacing: 6) {
                        sizedShutterButton(76)
                        landscapeToolRow
                        thumbnailButton
                    }
                } else {
                    VStack(spacing: 6) {
                        HStack(spacing: 6) {
                            settingsButton
                            infoButton
                            sceneGridButton
                        }
                        Spacer(minLength: 4)
                        VStack(spacing: 6) {
                            ForEach(LensKey.allCases) { compactLensButton($0, size: 40) }
                        }
                        Spacer(minLength: 4)
                        sizedShutterButton(84)
                        Spacer(minLength: 4)
                        landscapeToolRow
                        Spacer(minLength: 4)
                        thumbnailButton
                    }
                }
            }
            .padding(.top, topInset)
            .padding(.bottom, bottomInset)
            .padding(.trailing, sideInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
    }

    private func sizedShutterButton(_ size: CGFloat) -> some View {
        ShutterButton(
            onTap: { camera.capture(evDelta: evDelta) },
            onBurstStart: { camera.startBurst(evDelta: evDelta) },
            onBurstEnd: { camera.stopBurst() }
        )
        .frame(width: size, height: size)
        .accessibilityLabel("一键拍照，长按连拍")
    }

    private func compactLensButton(_ key: LensKey, size: CGFloat) -> some View {
        let active = camera.activeLens == key
        return Button { selectLens(key) } label: {
            Text(shortLensLabel(key))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(active ? .yellow : .white)
                .frame(width: size, height: size)
                .background(active ? Color.black.opacity(0.68) : Color.black.opacity(0.48), in: Circle())
                .overlay(Circle().stroke(active ? Color.yellow.opacity(0.85) : Color.white.opacity(0.2),
                                         lineWidth: active ? 1.4 : 0.8))
        }
        .accessibilityLabel(key.label)
    }

    private var landscapeToolRow: some View {
        HStack(spacing: 6) {
            Button { cycleFlash() } label: {
                Image(systemName: flashIcon())
                    .font(.caption)
                    .foregroundStyle(camera.flashMode != .off ? .yellow : .white)
                    .frame(width: 32, height: 28)
                    .background(.black.opacity(0.45), in: Capsule())
            }
            .accessibilityLabel("闪光灯")
            Button { cycleTimer() } label: {
                Image(systemName: "timer")
                    .font(.caption)
                    .foregroundStyle(camera.timerSeconds > 0 ? .yellow : .white)
                    .frame(width: 32, height: 28)
                    .background(.black.opacity(0.45), in: Capsule())
            }
            .accessibilityLabel("定时")
            Button { showAspectPicker = true } label: {
                Text(camera.aspectRatio.rawValue)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(camera.aspectRatio != .fourThree ? .yellow : .white)
                    .frame(width: 42, height: 28)
                    .background(.black.opacity(0.45), in: Capsule())
            }
            .accessibilityLabel("照片比例")
        }
    }

    // MARK: - 提示与小工具

    private func flashToast(_ text: String) {
        toastText = text
        toastItem?.cancel()
        let item = DispatchWorkItem { toastText = nil }
        toastItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: item)
    }

    private func flashZoomHUD() {
        zoomHideItem?.cancel()
        let item = DispatchWorkItem { zoomHUD = nil }
        zoomHideItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: item)
    }

    private func toolButton(title: String, system: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: system).font(.caption)
                Text(title).font(.caption2.weight(.medium))
            }
            .foregroundStyle(active ? .yellow : .white)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.black.opacity(0.4), in: Capsule())
        }
    }

    private func flashTitle() -> String {
        switch camera.flashMode {
        case .off: return "闪光关"
        case .on: return "闪光开"
        case .auto: return "闪光自动"
        @unknown default: return "闪光"
        }
    }

    private func flashIcon() -> String {
        switch camera.flashMode {
        case .off: return "bolt.slash"
        case .on: return "bolt.fill"
        case .auto: return "bolt.badge.automatic"
        @unknown default: return "bolt"
        }
    }

    private func cycleFlash() {
        switch camera.flashMode {
        case .off: camera.flashMode = .on
        case .on: camera.flashMode = .auto
        default: camera.flashMode = .off
        }
    }

    private func timerTitle() -> String { camera.timerSeconds == 0 ? "定时" : "\(camera.timerSeconds)s" }

    private func cycleTimer() {
        if camera.countdown != nil { camera.cancelTimer(); return }
        switch camera.timerSeconds {
        case 0: camera.timerSeconds = 3
        case 3: camera.timerSeconds = 10
        default: camera.timerSeconds = 0
        }
    }

    private func openPhotos() {
        guard let url = URL(string: "photos-redirect://") else { return }
        UIApplication.shared.open(url)
    }

    private func shortLensLabel(_ key: LensKey) -> String {
        switch key {
        case .ultrawide: return ".5"
        case .wide:      return "1x"
        case .telephoto: return "3"
        }
    }

    private func applyScene(_ preset: Preset) {
        selectedID = preset.id
        evDelta = 0
        camera.applyPreset(preset, evDelta: 0, respectPresetLens: true)
        showScenePicker = false
        flashToast(preset.name)
    }

    private func selectLens(_ key: LensKey) {
        let target: CGFloat = key == .ultrawide ? 0.5 : (key == .telephoto ? 3.0 : 1.0)
        camera.setDisplayZoom(target)
        flashZoomHUD()
    }

    // MARK: - 场景选择面板

    private var scenePicker: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(presets) { p in
                        Button { applyScene(p) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(p.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(String(format: "EV %+.1f · %@", p.evBias,
                                                p.usesSpeedQuality ? "速度优先" : ((p.nightStackFrames ?? 1) > 1 ? "\(p.nightStackFrames ?? 1)帧降噪" : "高质量单帧")))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if selectedID == p.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("点选场景即生效，随后按底部中间快门拍照")
                }

                Section {
                    Toggle("显示演唱会 / 舞台（可选场景）", isOn: $showOptional)
                }
            }
            .navigationTitle("拍摄场景")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showScenePicker = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - 参数 / 人像调节面板（按需打开）

    private var parametersSheet: some View {
        NavigationStack {
            List {
                Section("当前生效参数") {
                    paramRow("场景", selectedPreset?.name ?? "-")
                    paramRow("镜头 / 等效焦段", "\(camera.activeLens.label) · \(String(format: "%.1fx", camera.displayZoom))")
                    if let a = camera.lastApplied {
                        paramRow("ISO", String(format: "%.0f", a.iso))
                        paramRow("快门", String(format: "1/%.0fs", 1.0 / max(a.shutterSeconds, 0.0001)))
                        paramRow("白平衡", a.wbKelvin > 0 ? String(format: "%.0fK", a.wbKelvin) : "AWB")
                        paramRow("曝光补偿", String(format: "%+.1f EV", a.evBias + evDelta))
                        paramRow("画质优先", a.quality)
                    }
                    paramRow("画幅", camera.aspectRatio.rawValue)
                    paramRow("深度图采集", camera.supportsDepthData ? "支持" : "不支持")
                }

                if selectedID == "portrait_bokeh_beauty" || camera.lastPortraitSource != nil {
                    Section("人像景深与美颜") {
                        Picker("背景虚化", selection: $camera.portraitBlur) {
                            ForEach(PortraitBlurLevel.allCases) { Text($0.rawValue).tag($0) }
                        }
                        HStack {
                            Text("轻度美颜")
                            Spacer()
                            Text("\(Int(camera.beautyStrength * 100))%")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $camera.beautyStrength, in: 0...1, step: 0.1)
                        if camera.lastPortraitSource != nil {
                            Button(camera.isPortraitRendering ? "处理中…" : "按当前设置另存为新照片") {
                                camera.reRenderAndSavePortrait()
                            }
                            .disabled(camera.isPortraitRendering)
                            Text("虚化与美颜只在 App 内模拟，无法复刻系统人像光效；重新调节仅本次打开内有效。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("选「人像 · 虚化美颜」拍一张后，可在此重新调节景深并另存。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !camera.lastWarnings.isEmpty {
                    Section("降级与提示") {
                        ForEach(camera.lastWarnings, id: \.self) { w in
                            Text("• \(w)").font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            }
            .navigationTitle("参数与人像")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showParameters = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func paramRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.subheadline.monospacedDigit())
        }
    }

    // MARK: - 设置与标定面板

    private var optionsSheet: some View {
        NavigationStack {
            List {
                Section("曝光微调") {
                    HStack {
                        Text("EV 偏移（点按锁定后可直接在画面调亮）")
                        Spacer()
                        Text(String(format: "%+.1f EV", evDelta))
                            .font(.subheadline.monospacedDigit())
                    }
                    Button("归零 EV") { evDelta = 0.0 }
                        .font(.caption)
                }

                Section("原生相机手感") {
                    Toggle("九宫格构图线", isOn: $showGrid)
                    Toggle("显示演唱会场景", isOn: $showOptional)
                    Toggle("音量键快门", isOn: $camera.volumeKeyShutter)
                    Text("音量键快门通过系统音量变化触发，静音模式或接入耳机时可能不响应。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("暗光降噪叠加") {
                    Picker("叠加帧数", selection: $camera.nightStackOverride) {
                        Text("跟随场景").tag(Optional<Int>.none)
                        Text("单帧").tag(Optional(1))
                        Text("3 帧平均").tag(Optional(3))
                        Text("5 帧平均").tag(Optional(5))
                    }
                    Text("仅对静止静物有效并带帧差检测，检测到移动自动退回最清晰单帧；含人物场景、运动抓拍、ProRAW 与长按连拍固定单帧。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if hasLastRecord {
                    Section("上一张标定（已拍 \(shotCount) 张）") {
                        HStack(spacing: 10) {
                            ForEach(1...5, id: \.self) { star in
                                Button {
                                    lastRating = star
                                    CalibrationLog.shared.markLast(rating: star)
                                } label: {
                                    Image(systemName: star <= (lastRating ?? 0) ? "star.fill" : "star")
                                        .font(.title3)
                                        .foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                            Button("标为废片") {
                                CalibrationLog.shared.markLast(deleted: true)
                            }
                            .font(.caption)
                            .foregroundStyle(.red)
                        }
                        Text("记录自动写入 Documents/calibration_13pm.csv（含 zoom_factor）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("设置与标定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showOptions = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
