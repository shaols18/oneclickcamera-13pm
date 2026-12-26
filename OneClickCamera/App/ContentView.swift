import SwiftUI
import UIKit
import AVFoundation
import CoreMotion

// MARK: - 预览层容器（v0.11：中心基准坐标 + 随系统窗口连续旋转）

/// 裁剪到屏幕边界的外壳，防止转场时放大的对角容器露出屏幕外。
/// 黑边与压暗提示放在 spinView 内（与 previewLayer 共享同一坐标系），
/// 随系统窗口连续旋转，与 iPhone 原生相机一致。
final class PreviewClippingView: UIView {
    let spinView: CameraPreviewContainer

    init(previewLayer: AVCaptureVideoPreviewLayer, backdropLayer: AVCaptureVideoPreviewLayer) {
        self.spinView = CameraPreviewContainer(previewLayer: previewLayer,
                                               backdropLayer: backdropLayer)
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
    private let backdropLayer: AVCaptureVideoPreviewLayer
    /// previewLayer 尺寸（= CameraGeometry.previewFillRect.size）
    private var targetSize: CGSize = .zero
    /// 成片尺寸（= CameraGeometry.cropRect.size）：驱动压暗内框与三分网格
    private var targetCrop: CGSize = .zero
    /// 画幅外压暗遮罩（v0.10.0）：盖在铺满屏的 backdropLayer 上、挖掉完整传感器预览区，
    /// 于是 4:3 的上下（横屏左右）非成片区是「压暗的真实画面」，不是死黑。
    private let barLayer = CAShapeLayer()
    /// 非成片区压暗（v0.9.7）：even-odd 挖掉成片区，4:3 时两者重合自动隐藏
    private let dimLayer = CAShapeLayer()
    /// 三分构图网格。必须与遮罩同处容器内：它标注的是「有效画幅」，
    /// 而画幅在转场中是静止的，若留在 SwiftUI 层就会随屏幕正转而错位。
    private let gridLayer = CAShapeLayer()
    private var normalSize: CGSize = .zero
    /// 转场进行中：冻结几何 + 两层预览铺满全屏、压暗/网格临时隐藏
    private var geometryFrozen = false
    private var transitionActive = false
    /// 是否显示构图网格（由 SwiftUI 侧注入）
    var showsGrid: Bool = true {
        didSet {
            guard showsGrid != oldValue else { return }
            // 转场期间保持隐藏，避免斜着扫过画面
            if !transitionActive { gridLayer.isHidden = !showsGrid }
            // 从隐藏切回显示时 path 可能已过期（隐藏期间没有重算），补一次
            if showsGrid && !transitionActive { updateLayerFrames() }
        }
    }
    var onWindowAttach: (() -> Void)?

    init(previewLayer: AVCaptureVideoPreviewLayer, backdropLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        self.backdropLayer = backdropLayer
        super.init(frame: .zero)
        backgroundColor = .black
        backdropLayer.videoGravity = .resizeAspectFill
        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(backdropLayer)

        // 所有压暗/网格与两层预览同处此容器（共享同一坐标系）：
        // 若留在 SwiftUI 层独立重排，转场时会与画面错帧，出现斜黑边扫过画面。
        barLayer.fillColor = UIColor.black.withAlphaComponent(0.58).cgColor
        barLayer.fillRule = .evenOdd
        layer.addSublayer(barLayer)

        layer.addSublayer(previewLayer)

        dimLayer.fillColor = UIColor.black.withAlphaComponent(0.42).cgColor
        dimLayer.fillRule = .evenOdd
        layer.addSublayer(dimLayer)

        gridLayer.fillColor = nil
        gridLayer.strokeColor = UIColor.white.withAlphaComponent(0.72).cgColor
        gridLayer.lineWidth = 0.8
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
        // 转场期间两层预览均全屏铺满、压暗/网格隐藏，不接受任何中间态几何
        guard !transitionActive else { return }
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

        // 与 CameraGeometry.previewFillRect 同尺寸，但在中心基准坐标下居中
        let f = CGRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height)
        if previewLayer.frame != f { previewLayer.frame = f }

        // 铺满屏幕的背景预览（中心基准坐标）：提供画幅外被压暗的真实画面
        let screenSize = (normalSize.width > 1 && normalSize.height > 1) ? normalSize : s
        let scr = CGRect(x: -screenSize.width / 2, y: -screenSize.height / 2,
                         width: screenSize.width, height: screenSize.height)
        if backdropLayer.frame != scr { backdropLayer.frame = scr }

        // 画幅外压暗：整个对角正方形挖掉传感器预览区。
        // 覆盖到可见区之外，转到任意角度都不会漏出背景色。
        //
        // 关键：容器 bounds 以中心为原点（origin = -half），所以 CAShapeLayer 必须
        // 用 bounds + position = .zero 建立「局部坐标 == 容器中心坐标」；
        // 绝不能写 layer.frame = big——frame 会把 bounds.origin 留在 (0,0)、
        // position 设为 big 中心 (0,0)，导致路径整体被偏移 (-half,-half)，
        // v0.9.7 的左上角纯黑象限就是这么来的（同时把网格推到了屏幕外）。
        let big = CGRect(x: -half, y: -half, width: half * 2, height: half * 2)
        func alignCenterOrigin(_ l: CAShapeLayer) {
            l.bounds = big
            l.position = .zero
        }
        let barPath = UIBezierPath(rect: big)
        barPath.append(UIBezierPath(rect: f))
        alignCenterOrigin(barLayer)
        barLayer.path = barPath.cgPath

        // 预览区内、成片区外的压暗（16:9 / 1:1 生效；4:3 两者重合不画）
        let cr = CGRect(x: -c.width / 2, y: -c.height / 2, width: c.width, height: c.height)
        if c.width < s.width - 1 || c.height < s.height - 1 {
            let dp = UIBezierPath(rect: f)
            dp.append(UIBezierPath(roundedRect: cr, cornerRadius: 12))
            alignCenterOrigin(dimLayer)
            dimLayer.path = dp.cgPath
            dimLayer.isHidden = false
        } else {
            dimLayer.path = nil
            dimLayer.isHidden = true
        }

        // 三分构图网格标注成片区（最终照片），与压暗内框一致
        if !gridLayer.isHidden {
            let gw = c.width / 2, gh = c.height / 2
            let p = UIBezierPath()
            for i in 1..<3 {
                let x = -gw + c.width * CGFloat(i) / 3
                p.move(to: CGPoint(x: x, y: -gh))
                p.addLine(to: CGPoint(x: x, y: gh))
                let y = -gh + c.height * CGFloat(i) / 3
                p.move(to: CGPoint(x: -gw, y: y))
                p.addLine(to: CGPoint(x: gw, y: y))
            }
            gridLayer.path = p.cgPath
            alignCenterOrigin(gridLayer)
        }

        CATransaction.commit()
    }

    /// 转场开始：两层预览同时铺满整个容器并隐藏压暗/九宫格。
    ///
    /// 这是消除「转场切片」的关键：过去 previewLayer 只有 428×571 的传感器区，
    /// 其余部分被 barLayer 压暗，转场时这块亮竖条连同斜黑边扫过屏幕。
    /// 两层预览同源、同连接角、同 resizeAspectFill，铺满后完全重合，
    /// 于是整个转场过程中是一整幅连续画面，相对世界稳定不动。
    func beginCounterRotation() {
        geometryFrozen = true
        transitionActive = true
        let s = (normalSize.width > 1 && normalSize.height > 1)
            ? normalSize
            : CGSize(width: targetSize.width, height: targetSize.height)
        // 两层同 frame 完全重合：整幅画面与 backdropLayer 原本的全屏铺满比例一致，
        // 且随窗口 transform 旋转时始终盖满插值中的窗口，不漏底、无斜黑边。
        let full = CGRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = full
        backdropLayer.frame = full
        barLayer.isHidden = true
        dimLayer.isHidden = true
        gridLayer.isHidden = true
        CATransaction.commit()
    }

    /// 转场落定：恢复画幅压暗与九宫格，几何转置与连接角切换在同一帧同一事务完成，
    /// 与系统窗口 transform 归零严格抵消（窗口旋转 -delta + 连接角变化 +delta = 0），
    /// 画面不跳。
    ///
    /// 尺寸可以直接转置：竖屏 4:3 为 428×570.67、横屏为 570.67×428，互为转置，
    /// resizeAspectFill 的缩放系数保持 1，只有裁切窗口换了朝向。
    /// - Parameter quarterTurn: 是否发生了 90°/270° 转动（180° 与取消转场均不转置）
    func finishCounterRotation(quarterTurn: Bool) {
        if let s = superview?.bounds.size, s.width > 1, s.height > 1 { normalSize = s }
        geometryFrozen = false
        transitionActive = false

        if quarterTurn, targetSize.width > 1, targetSize.height > 1 {
            targetSize = CGSize(width: targetSize.height, height: targetSize.width)
            targetCrop = CGSize(width: targetCrop.height, height: targetCrop.width)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        barLayer.isHidden = false
        gridLayer.isHidden = !showsGrid
        // 容器全程不施加 transform，随系统窗口一起连续旋转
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
    let backdropLayer: AVCaptureVideoPreviewLayer
    let geometry: CameraGeometry
    var showsGrid: Bool = true
    var onWindowAttach: (() -> Void)?

    func makeUIView(context: Context) -> PreviewClippingView {
        let v = PreviewClippingView(previewLayer: layer, backdropLayer: backdropLayer)
        v.spinView.onWindowAttach = onWindowAttach
        v.spinView.showsGrid = showsGrid
        v.spinView.update(size: geometry.previewFillRect.size, crop: geometry.cropRect.size)
        RotationBridge.shared.previewContainer = v.spinView
        return v
    }

    func updateUIView(_ uiView: PreviewClippingView, context: Context) {
        uiView.spinView.onWindowAttach = onWindowAttach
        uiView.spinView.showsGrid = showsGrid
        uiView.spinView.update(size: geometry.previewFillRect.size, crop: geometry.cropRect.size)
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
    /// 可点按的成片区（视图坐标）。nil = 整屏可点。
    /// 非 4:3 时四周是「白拍」的压暗区，点在那里对焦没有意义，
    /// 原生相机同样只允许在成片区域内点按/长按对焦。
    var hitArea: CGRect?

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

    /// 点是否落在成片区内。nil 视为不限。
    private func isInsideHitArea(_ g: UIGestureRecognizer) -> Bool {
        guard let area = hitArea else { return true }
        return area.contains(g.location(in: self))
    }

    @objc private func handleSingleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, isInsideHitArea(g) else { return }
        let (norm, device) = points(for: g)
        coord.onTap?(norm, device)
    }

    @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        coord.onDoubleTap?()
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, isInsideHitArea(g) else { return }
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
    /// 可点按的成片区（视图坐标）。nil = 整屏可点。
    var hitArea: CGRect?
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
        v.hitArea = hitArea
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
    /// 相对水平的倾斜角（弧度）。0 = 完全水平。
    /// 正负表示朝哪边翘，显示时只用绝对值决定偏移量、用符号决定方向。
    @Published var roll: Double = 0
    /// 设备是否大致举起（贴桌面时重力主要在 z 轴，此时角度无意义）
    @Published var isActive = false
    /// 已配平：|roll| 小于阈值
    @Published var isLevel = false
    @Published var interfaceOrientation: UIInterfaceOrientation = .portrait
    private let motion = CMMotionManager()

    /// 配平阈值：0.6° 内算水平。iPhone 大约也是这个量级，
    /// 太小会永远不亮，太大则明显歪着也显示水平。
    private static let levelTolerance = 0.0105

    func start() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 0.05
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self = self, let data = data else { return }
            let g = data.gravity
            Task { @MainActor in
                // 贴桌面时 |g.z| 接近 1、平面分量很小，此时角度不可信
                let planar = (g.x * g.x + g.y * g.y).squareRoot()
                self.isActive = planar > 0.25
                guard self.isActive else {
                    self.roll = 0
                    self.isLevel = false
                    return
                }
                // 竖持：水平线是屏幕的横轴 → 倾斜由 g.x 相对 g.y 决定
                // 横持：屏幕横轴变成机身的纵轴 → 用 g.y 相对 g.x
                let landscape = self.interfaceOrientation.isLandscape
                let cross = landscape ? g.y : g.x
                let along = landscape ? g.x : g.y
                // atan2(横向分量, 纵向分量)：纵向为 0 时是 90° 竖拍，不会误判
                let r = atan2(Double(cross), Double(abs(along)))
                self.roll = r
                self.isLevel = abs(r) < Self.levelTolerance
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
    @ObservedObject private var rotationBridge = RotationBridge.shared

    /// 控件层永远使用机身竖屏逻辑坐标（与方向无关，转场中绝不 resize）
    private static let portraitLayout: CGSize = {
        let b = UIScreen.main.bounds
        return CGSize(width: min(b.width, b.height), height: max(b.width, b.height))
    }()
    /// iPhone 13 Pro 竖屏安全区（59pt 状态栏 / 34pt Home Indicator），固定值避免转场中跳动
    private static let portraitSafeTop: CGFloat = 59
    private static let portraitSafeBottom: CGFloat = 34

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
    @State private var showTimerPicker = false
    @State private var pinchBaseZoom: CGFloat = 1.0
    @State private var zoomHUD: CGFloat?
    @State private var zoomHideItem: DispatchWorkItem?
    /// 拍完自动打开相册（默认关：连拍/多张连拍时跳转会被打断）
    @State private var autoOpenPhotos = false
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
            ZStack {
                // 透明锚点：等 SwiftUI 上窗后把旋转探测 VC 挂到窗口
                RotationProbeInstaller()
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)

                PreviewView(layer: camera.previewLayer, backdropLayer: camera.backdropLayer,
                            geometry: geom, showsGrid: showGrid,
                            onWindowAttach: { camera.attachRotationObserver() })
                    .ignoresSafeArea()

                GestureHostView(
                    previewLayer: camera.previewLayer,
                    // 只在成片区内响应点按/长按：非 4:3 时四周压暗区点了也没有对应成片像素
                    hitArea: geom.cropHintRect,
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

                // 网格与画幅遮罩都在预览容器内部绘制（见 CameraPreviewContainer），
                // 它们标注的是「静止的画面」，必须与画面同处一个坐标系，
                // 否则转场时会随屏幕正转而与画面错位，正是「打开」感的一半来源。

                // 对焦框 + 旁边调亮滑条：按有效画幅动态约束，横竖屏都不越界
                if let pt = camera.focusIndicator {
                    GeometryReader { _ in
                        let w = viewSize.width
                        let h = viewSize.height
                        // 对焦只允许在成片区内，滑条也约束在成片区内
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

                // 水平仪（对标 iPhone / 安卓）：一对对比线。
                //  · 固定的虚线基准线：始终水平、粗细不变，表示「水平在哪里」；
                //  · 随手机倾斜摆动的实线：|roll| 决定偏移量、符号决定方向；
                //  · 两者重合时线变黄并加长，表示已配平 —— 比单独一条线好用，
                //    用户不用猜「现在歪多少」，一眼能看到两条线的夹角在收小。
                if level.isActive {
                    let cy = viewSize.height / 2

                    // 基准虚线（不动）
                    HStack(spacing: 6) {
                        ForEach(0..<9, id: \.self) { _ in
                            Rectangle()
                                .fill(Color.white.opacity(0.35))
                                .frame(width: 14, height: 1)
                        }
                    }
                    .position(x: viewSize.width / 2, y: cy)
                    .allowsHitTesting(false)

                    // 倾斜指示线：绕中心旋转 roll，长度按配平状态变化
                    let deg = level.roll * 180 / .pi
                    Rectangle()
                        .fill(level.isLevel ? Color.yellow : Color.white.opacity(0.92))
                        .frame(width: level.isLevel ? geom.cropRect.width * 0.5 : geom.cropRect.width * 0.34,
                               height: level.isLevel ? 2.5 : 1.6)
                        .rotationEffect(.degrees(deg))
                        .position(x: viewSize.width / 2, y: cy)
                        .shadow(color: .black.opacity(0.35), radius: 1.5)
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

                // v0.11.0：控件层与预览共用同一条系统转场曲线，各自方向不同。
                //  · 预览 / 压暗 / 九宫格：随系统窗口连续转 90°，连接角同帧补偿 → 相对世界稳定；
                //  · 控件层：永远按机身竖屏逻辑坐标 (428×926) 布局，逐帧取反窗口的实时旋转角，
                //    于是按钮留在机身原地、字体跟机身转 90°，与原生相机横屏一致。
                // 两者都取自同一系统窗口动画，不再有第二条独立曲线。
                controlLayer(viewSize: viewSize)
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
        .confirmationDialog("定时拍摄", isPresented: $showTimerPicker, titleVisibility: .visible) {
            Button("关闭") { camera.timerSeconds = 0 }
            Button("3 秒") { camera.timerSeconds = 3 }
            Button("10 秒") { camera.timerSeconds = 10 }
            Button("取消", role: .cancel) {}
        }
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
            // 照片已写入系统相册（见 CameraService.saveToPhotos）。
            // 这里只在用户开启时自动跳过去，且连拍期间不跳——否则每张都打断连拍。
            if autoOpenPhotos && !camera.isBursting {
                openPhotos()
            }
        }
        .onReceive(camera.$statusText) { text in
            if text.contains("失败") || text.contains("不可用") || text.contains("不支持")
                || text.contains("权限") || text.contains("降级") || text.contains("避免鬼影") {
                flashToast(text)
            }
        }
        // 水平提示只画那条白线（见 body 中的 isLevel 分支）。
        // 白线本身已经把「已配平」说清楚了，再弹一个「水平」文字是多余的，
        // 且文字会在转屏后横过来 —— 按用户要求，能不显示文字就不显示。
        .onChange(of: deepLinkPresetID) { newID in
            guard let id = newID, let p = store?.preset(id: id) else { return }
            applyScene(p)
            deepLinkPresetID = nil
        }
    }

    // MARK: - 横竖屏共用控件

    private func thumbnailButton(size: CGFloat) -> some View {
        Button { openPhotos() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.18)
                    .fill(Color.white.opacity(0.18))
                    .frame(width: size, height: size)
                if let img = camera.lastCapturedImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size - 4, height: size - 4)
                        .clipped()
                        .cornerRadius(size * 0.16)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: size * 0.42))
                        .foregroundStyle(.white)
                }
            }
        }
        .accessibilityLabel("打开相册")
    }

    /// 已停用（v0.11.2）：与底部场景切换胶囊功能重复，保留实现备将来扩展用。
    private func sceneGridButton(size: CGFloat) -> some View {
        // 对标原生相机右侧「更多」圆纽：黄圈 + 六个白点，不用文字解释
        Button { showScenePicker = true } label: {
            ZStack {
                Circle()
                    .stroke(Color.yellow, lineWidth: 1.8)
                    .frame(width: size, height: size)
                VStack(spacing: size * 0.10) {
                    ForEach(0..<2, id: \.self) { _ in
                        HStack(spacing: size * 0.12) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle()
                                    .fill(Color.white)
                                    .frame(width: size * 0.10, height: size * 0.10)
                            }
                        }
                    }
                }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .accessibilityLabel("场景列表")
    }

    private var shutterButton: some View { sizedShutterButton(84) }

    // MARK: - 控件（横竖屏共用两套锚边，随窗口一起原地旋转）

    /// 外层 `.ignoresSafeArea()` 会让内部 GeometryReader 的 safeAreaInsets 归零，
    /// 所以状态栏/ Home 指示器的避让必须从真实窗口读取，否则顶部按钮会压在状态栏时钟上。
    private func windowSafeArea() -> UIEdgeInsets {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }?.safeAreaInsets
                ?? UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        }
    }

    /// 控件层容器：固定竖屏逻辑坐标 + 抵消系统 transform 的旋转。
    /// 转场中只旋转、不 resize，因此按键相对机身严格原地，字体随机身转 90°。
    private func controlLayer(viewSize: CGSize) -> some View {
        let p = Self.portraitLayout
        return ZStack {
            topControlBar
            bottomControlBar
        }
        .frame(width: p.width, height: p.height)
        .rotationEffect(.radians(rotationBridge.controlAngle))
        .position(x: viewSize.width / 2, y: viewSize.height / 2)
        // 落定帧的补偿角必须与窗口 transform 归零同帧生效，禁掉 SwiftUI 隐式动画
        .transaction { $0.animation = nil }
    }

    /// 顶部黑边：低频设置项（闪光、比例、定时、设置）。
    /// 坐标固定在机身竖屏系内，横屏时随控件层一起转到机身一侧。
    private var topControlBar: some View {
        let p = Self.portraitLayout
        return VStack {
            HStack {
                Spacer(minLength: 0)
                // 参考 iPhone 原生：顶部居中四个纯图标，中心 y≈96pt
                HStack(spacing: 8) {
                    iconButton(system: flashIcon(), size: 48,
                               active: camera.flashMode != .off) { cycleFlash() }
                    aspectButton(size: 48)
                    iconButton(system: "timer", size: 48,
                               active: camera.timerSeconds > 0) { showTimerPicker = true }
                    iconButton(system: "gearshape", size: 48, active: false) { showOptions = true }
                }
                Spacer(minLength: 0)
            }
            .padding(.top, Self.portraitSafeTop + 12)
            Spacer(minLength: 0)
        }
        .frame(width: p.width, height: p.height)
    }

    /// 对标 iPhone 原生相机三行布局（位置逐项量测自参考图，428×926pt）：
    ///  · 变焦档位 `.5 / 1x / 3`：距机身底边 249pt（参考图中心 y≈677pt）；
    ///  · 快门 84pt 白圆：距机身底边 154pt（参考图中心 y≈772pt）；
    ///    右侧同排放黄圈六点场景入口（参考图中心 x≈368pt）；
    ///  · 最底行：左相册圆、中间场景切换胶囊、右实时参数圆（参考图中心 y≈869pt）。
    /// 坐标全部固定在竖屏逻辑系，横屏整体随机身转 90°，绝不按横屏尺寸重排或消失。
    private var bottomControlBar: some View {
        let p = Self.portraitLayout
        let w = p.width
        let h = p.height
        let safeBottom = Self.portraitSafeBottom

        return ZStack {
            HStack(spacing: 22) {
                ForEach(LensKey.allCases) { compactLensButton($0, size: 46) }
            }
            .position(x: w / 2, y: h - 249)

            sizedShutterButton(84)
                .position(x: w / 2, y: h - 154)

            thumbnailButton(size: 46)
                .position(x: 61, y: h - safeBottom - 23)

            sceneCapsule
                .position(x: w / 2, y: h - safeBottom - 23)

            iconButton(system: camera.lastWarnings.isEmpty
                        ? "info.circle" : "exclamationmark.triangle.fill",
                       size: 46, active: !camera.lastWarnings.isEmpty) { showParameters = true }
                .position(x: w - 61, y: h - safeBottom - 23)
        }
        .frame(width: w, height: h)
    }

    /// 底部模式胶囊：对标 iPhone「视频 | 照片 | 人像」的位置与形态，
    /// 中间显示当前场景，左右箭头一键切换场景，点中间打开完整场景列表。
    private var sceneCapsule: some View {
        HStack(spacing: 0) {
            Button { stepScene(-1) } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 46)
                    .contentShape(Rectangle())
            }
            Button { showScenePicker = true } label: {
                Text(selectedPreset?.name ?? "场景")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.yellow)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: 134, height: 36)
                    .background(Color.white.opacity(0.12), in: Capsule())
                    .contentShape(Capsule())
            }
            Button { stepScene(1) } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 46)
                    .contentShape(Rectangle())
            }
        }
        .frame(width: 222, height: 46)
        .background(Color.black.opacity(0.62), in: Capsule())
    }

    private func stepScene(_ delta: Int) {
        let list = presets
        guard !list.isEmpty else { return }
        let idx = list.firstIndex { $0.id == selectedID } ?? 0
        let next = (idx + delta + list.count) % list.count
        applyScene(list[next])
    }

    /// 纯图标圆纽：只有图标会转（跟随窗口），没有文字需要「额外反向旋转」
    private func iconButton(system: String, size: CGFloat, active: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: size * 0.48, weight: .medium))
                .foregroundStyle(active ? Color.yellow : Color.white)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .accessibilityLabel(system)
    }

    private func aspectButton(size: CGFloat) -> some View {
        // 形态：一个按当前比例画出来的小外框，框内写当选值。
        // 这样一眼同时得到两件事——「形状对不对」和「数字多少」，
        // 又不需要在按钮旁边再挂一行解释文字。
        // 框本身随比例变形（4:3 偏方、16:9 偏宽、1:1 正方），
        // 不是默认 4:3 时描边与文字变黄，表示已改动。
        let ratio: CGFloat = {
            switch camera.aspectRatio {
            case .fourThree:   return 4.0 / 3.0
            case .sixteenNine: return 16.0 / 9.0
            case .square:      return 1.0
            }
        }()
        let active = camera.aspectRatio != .fourThree
        let tint = active ? Color.yellow : Color.white
        // 外框最大边占按钮的 62%，另一边按比例收缩
        let maxEdge = size * 0.62
        let boxW = ratio >= 1 ? maxEdge : maxEdge * ratio
        let boxH = ratio >= 1 ? maxEdge / ratio : maxEdge

        return Button { showAspectPicker = true } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .stroke(tint.opacity(active ? 0.95 : 0.75), lineWidth: 1.6)
                    .frame(width: boxW, height: boxH)
                Text(camera.aspectRatio.rawValue)
                    .font(.system(size: size * 0.30, weight: .semibold, design: .rounded))
                    .foregroundStyle(tint)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .accessibilityLabel("照片比例 \(camera.aspectRatio.rawValue)")
    }

    private func compactLensButton(_ key: LensKey, size: CGFloat) -> some View {
        let active = camera.activeLens == key
        return Button { selectLens(key) } label: {
            Text(shortLensLabel(key))
                .font(.system(size: size * 0.45, weight: .semibold))
                .foregroundStyle(active ? Color.yellow : Color.white)
                .frame(width: size, height: size)
                .background(active ? Color.black.opacity(0.55) : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel(key.label)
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

    private var appVersionText: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }

    private var optionsSheet: some View {
        NavigationStack {
            List {
                Section("版本") {
                    HStack {
                        Text("App 版本")
                        Spacer()
                        Text(appVersionText)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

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
                    Toggle("拍完自动打开相册", isOn: $autoOpenPhotos)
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
