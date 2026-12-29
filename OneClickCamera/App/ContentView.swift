import SwiftUI
import UIKit
import AVFoundation
import CoreMotion

// MARK: - 预览层容器（v0.11.4：画面旋转层 + 固定构图覆盖层分离）

/// 裁剪到屏幕边界的外壳。
///  · spinView：对角线正方形，只含两层同源预览，由 RotationBridge 逐帧设
///    transform = -phi，让景物相对世界稳定不动，任意角度盖满屏幕；
///  · overlay：固定不旋转，绘制压暗与九宫格，始终轴对齐于屏幕
///    （对标 iPhone「九宫格不动」），转场中隐藏、落定后按成片几何显示。
final class PreviewClippingView: UIView {
    let spinView: CameraPreviewContainer
    private let overlay = FrameOverlayView()
    private var frameOffsetY: CGFloat = 0
    var onWindowAttach: (() -> Void)?
    var showsGrid: Bool = true {
        didSet { overlay.showsGrid = showsGrid }
    }

    init(previewLayer: AVCaptureVideoPreviewLayer, backdropLayer: AVCaptureVideoPreviewLayer) {
        self.spinView = CameraPreviewContainer(previewLayer: previewLayer,
                                               backdropLayer: backdropLayer)
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        addSubview(spinView)
        addSubview(overlay)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.size
        // v0.11.14：预览容器与覆盖层同向上移 frameOffsetY，
        // 保证九宫格、压黑边界与实际预览裁切 1:1 对齐。
        spinView.center = CGPoint(x: s.width / 2, y: s.height / 2 + frameOffsetY)
        spinView.setScreenSize(s)
        overlay.bounds = bounds
        overlay.center = CGPoint(x: s.width / 2, y: s.height / 2)
    }

    func updateGeometry(preview: CGSize, crop: CGSize, offsetY: CGFloat) {
        frameOffsetY = offsetY
        spinView.center = CGPoint(x: bounds.width / 2, y: bounds.height / 2 + offsetY)
        spinView.update(size: preview, crop: crop)
        overlay.setBaseSizes(preview: preview, crop: crop, offsetY: offsetY)
    }

    /// 由 RotationBridge 每帧直调。
    ///
    /// v0.11.11 定案（WWDC23 10106 竖屏锁定相机配方 + 横持真机像素量测）：
    /// 预览连接角恒定 90°，系统已把竖屏窗口按机身姿态合成到物理屏幕，
    /// 因此「世界相对重力正立」由连接角单独保证，spinView **绝不旋转**；
    /// 再给 spinView 施加 -phi 会造成二次旋转，横持时景物相对用户歪 90°。
    /// overlay 同样永不旋转：帧缓冲内竖屏的 crop，在用户横持视角里
    /// 自动成为横屏的 4:3 / 1:1 / 16:9 画幅，九宫格正好是 1/3、2/3。
    /// v0.11.14：压黑与九宫格固定锁住，旋转过程中不再淡出/淡入。
    func applyRotation(angle: CGFloat) {
        if spinView.transform != .identity {
            spinView.transform = .identity
        }
        overlay.alpha = 1
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onWindowAttach?() }
    }
}

/// 压暗与九宫格覆盖层：自身永不旋转，也不随转场淡出（固定锁住）。
/// 画幅按 iPhone 原生比例上移（顶 40.5% / 底 59.5% 分配压黑），
/// 九宫格仍是画幅 1/3、2/3，与 iPhone 原生相机一致。
private final class FrameOverlayView: UIView {
    private let barLayer = CAShapeLayer()
    private let dimLayer = CAShapeLayer()
    private let gridLayer = CAShapeLayer()
    private var basePreview: CGSize = .zero
    private var baseCrop: CGSize = .zero
    private var baseOffsetY: CGFloat = 0

    var showsGrid: Bool = true {
        didSet {
            gridLayer.isHidden = !showsGrid
            if showsGrid { redraw() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        barLayer.fillColor = UIColor.black.withAlphaComponent(0.58).cgColor
        barLayer.fillRule = .evenOdd
        dimLayer.fillColor = UIColor.black.withAlphaComponent(0.42).cgColor
        dimLayer.fillRule = .evenOdd
        gridLayer.fillColor = nil
        gridLayer.strokeColor = UIColor.white.withAlphaComponent(0.72).cgColor
        gridLayer.lineWidth = 0.8
        layer.addSublayer(barLayer)
        layer.addSublayer(dimLayer)
        layer.addSublayer(gridLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setBaseSizes(preview: CGSize, crop: CGSize, offsetY: CGFloat) {
        guard basePreview != preview || baseCrop != crop || baseOffsetY != offsetY else { return }
        basePreview = preview
        baseCrop = crop
        baseOffsetY = offsetY
        redraw()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        redraw()
    }

    private func redraw() {
        let bounds = self.bounds
        guard bounds.width > 1, bounds.height > 1,
              basePreview.width > 1, basePreview.height > 1 else { return }

        // v0.11.5：帧缓冲内成片区恒为居中矩形，不随象限转置
        let s = basePreview
        let c = (baseCrop.width > 1 && baseCrop.height > 1) ? baseCrop : basePreview

        let screenCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        // v0.11.14：预览与成片整体上移 baseOffsetY，压黑随之呈顶 40.5% / 底 59.5%；
        // big 仍以屏幕中心为中心，保证任意角度覆盖全屏。
        let center = CGPoint(x: screenCenter.x, y: screenCenter.y + baseOffsetY)
        let side = hypot(bounds.width, bounds.height) + 20
        let big = CGRect(x: screenCenter.x - side / 2, y: screenCenter.y - side / 2,
                         width: side, height: side)
        let f = CGRect(x: center.x - s.width / 2, y: center.y - s.height / 2,
                       width: s.width, height: s.height)
        let cr = CGRect(x: center.x - c.width / 2, y: center.y - c.height / 2,
                        width: c.width, height: c.height)

        // CALayer 坐标映射：锚点图层坐标 a = bounds.origin + anchorPoint × bounds.size，
        // 该点放到父层的 position 上，因此 子层点 p -> 父层 = position + (p - a)。
        // 让路径按视图坐标 p 绘制后 1:1 落在视图上，需满足 position = a。
        // v0.11.8 曾把 bounds.origin 归零却仍把 position 设成 big.origin，
        // 导致 a = (0,0) 而 position = big.origin，整张覆盖层被平移 (-306, -57)pt：
        // 九宫格横线由 y=368/558 移到 311/501，竖线整体移出屏幕左侧，仅剩 122pt 短横线。
        // v0.11.9：bounds = big（含负原点）+ anchorPoint=.zero => a = big.origin，
        // position = big.origin，三者配对；可见矩形完整覆盖 big，旋转时不裁黑边。
        func align(_ l: CAShapeLayer) {
            l.anchorPoint = .zero
            l.position = CGPoint(x: big.minX, y: big.minY)
            l.bounds = big
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let barPath = UIBezierPath(rect: big)
        barPath.append(UIBezierPath(rect: f))
        align(barLayer)
        barLayer.path = barPath.cgPath

        if c.width < s.width - 1 || c.height < s.height - 1 {
            let dp = UIBezierPath(rect: f)
            dp.append(UIBezierPath(roundedRect: cr, cornerRadius: 12))
            align(dimLayer)
            dimLayer.path = dp.cgPath
            dimLayer.isHidden = false
        } else {
            dimLayer.path = nil
            dimLayer.isHidden = true
        }

        if !gridLayer.isHidden {
            let p = UIBezierPath()
            for i in 1..<3 {
                let x = cr.minX + cr.width * CGFloat(i) / 3
                p.move(to: CGPoint(x: x, y: cr.minY))
                p.addLine(to: CGPoint(x: x, y: cr.maxY))
                let y = cr.minY + cr.height * CGFloat(i) / 3
                p.move(to: CGPoint(x: cr.minX, y: y))
                p.addLine(to: CGPoint(x: cr.maxX, y: y))
            }
            align(gridLayer)
            gridLayer.path = p.cgPath
        } else {
            gridLayer.path = nil
        }

        CATransaction.commit()
    }
}

/// 只含两层同源预览的旋转容器：对角线正方形，任意中间角盖满屏幕，无黑三角。
final class CameraPreviewContainer: UIView {
    private let previewLayer: AVCaptureVideoPreviewLayer
    private let backdropLayer: AVCaptureVideoPreviewLayer
    private var targetSize: CGSize = .zero
    private var targetCrop: CGSize = .zero
    private var normalSize: CGSize = .zero

    init(previewLayer: AVCaptureVideoPreviewLayer, backdropLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        self.backdropLayer = backdropLayer
        super.init(frame: .zero)
        backgroundColor = .black
        backdropLayer.videoGravity = .resizeAspectFill
        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(backdropLayer)
        layer.addSublayer(previewLayer)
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
        normalSize = size
        applyCenterBasedSize(boundsSize(for: size))
        updateLayerFrames()
    }

    /// 容器边长取屏幕对角线，做成正方形。
    /// 正方形绕中心旋转任意角度都盖满屏幕，全程不改 frame / bounds，无缩放呼吸。
    private func boundsSize(for screen: CGSize) -> CGSize {
        guard screen.width > 1, screen.height > 1 else { return screen }
        let d = hypot(screen.width, screen.height)
        return CGSize(width: d, height: d)
    }

    func update(size: CGSize, crop: CGSize) {
        guard targetSize != size || targetCrop != crop else { return }
        targetSize = size
        targetCrop = crop
        updateLayerFrames()
    }

    private func updateLayerFrames() {
        guard targetSize.width > 1, targetSize.height > 1 else { return }
        let s = targetSize
        let half = max(max(bounds.width, bounds.height) / 2,
                       hypot(s.width, s.height) / 2)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let f = CGRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height)
        if previewLayer.frame != f { previewLayer.frame = f }
        let big = CGRect(x: -half, y: -half, width: half * 2, height: half * 2)
        if backdropLayer.frame != big { backdropLayer.frame = big }
        CATransaction.commit()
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
        v.onWindowAttach = onWindowAttach
        v.showsGrid = showsGrid
        v.updateGeometry(preview: geometry.previewFillRect.size,
                         crop: geometry.cropRect.size,
                         offsetY: geometry.frameOffsetY)
        RotationBridge.shared.clippingView = v
        RotationBridge.shared.previewContainer = v.spinView
        return v
    }

    func updateUIView(_ uiView: PreviewClippingView, context: Context) {
        uiView.onWindowAttach = onWindowAttach
        uiView.showsGrid = showsGrid
        uiView.updateGeometry(preview: geometry.previewFillRect.size,
                              crop: geometry.cropRect.size,
                              offsetY: geometry.frameOffsetY)
        RotationBridge.shared.clippingView = uiView
        RotationBridge.shared.previewContainer = uiView.spinView
    }
}

/// 单个图标/变焦档的 UIKit 旋转宿主（v0.11.12 统一实现）。
/// 位置固定在机身竖屏原地，RotationBridge 每帧直设 UIView.transform = -phi，
/// 于是字面随机身转 90°、中心绝不位移、零 SwiftUI 重绘。
struct RotatingIconHost<Content: View>: UIViewRepresentable {
    let content: Content

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// v0.11.10：SwiftUI 只布局 anchor（transform 恒为 identity），
    /// 真正旋转/让位的 host 作为 anchor 子视图，由 RotationBridge 直设 transform。
    /// 之前把 host 直接暴露给 SwiftUI，.position/.frame 布局会反算 center/bounds，
    /// 抵消掉 transform 的平移分量 —— 横屏 68pt 让位完全失效，「3」被快门吞掉。
    func makeUIView(context: Context) -> UIView {
        let anchor = UIView(frame: .zero)
        anchor.backgroundColor = .clear
        let host = UIView(frame: .zero)
        host.backgroundColor = .clear
        let hc = UIHostingController(rootView: content)
        hc.view.backgroundColor = .clear
        hc.view.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(hc.view)
        NSLayoutConstraint.activate([
            hc.view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            hc.view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            hc.view.topAnchor.constraint(equalTo: host.topAnchor),
            hc.view.bottomAnchor.constraint(equalTo: host.bottomAnchor)
        ])
        anchor.addSubview(host)
        context.coordinator.hosting = hc
        context.coordinator.host = host
        RotationBridge.shared.registerRotatingHost(host)
        return anchor
    }

    func updateUIView(_ anchor: UIView, context: Context) {
        guard let host = context.coordinator.host else { return }
        // transform 非 identity 时不能用 frame（UIKit 会反算 center），
        // 直接设未变换的 bounds + 局部 center。
        host.bounds = anchor.bounds
        host.center = CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY)
        context.coordinator.hosting?.rootView = content
        RotationBridge.shared.registerRotatingHost(host)
    }

    static func dismantleUIView(_ anchor: UIView, coordinator: Coordinator) {
        if let host = coordinator.host {
            RotationBridge.shared.unregisterRotatingHost(host)
        }
    }

    final class Coordinator {
        var hosting: UIHostingController<Content>?
        weak var host: UIView?
    }
}

// MARK: - 全屏手势宿主（捏合 / 点按对焦 / 双击切焦段 / 长按锁 AE-AF）

final class GestureCoordinator {
    var pinchStart: CGFloat = 1.0
    /// (整屏归一化坐标=画对焦框用, 取景框归一化坐标=分割器定主角用, 设备坐标)
    /// v0.11.17：前两者必须分开。整屏归一化只适合「画框」，取景框中心在屏幕上
    /// 实测是 0.464 而不是 0.5；分割器要的是与成片像素严格对应的取景框基准坐标。
    var onTap: ((CGPoint, CGPoint, CGPoint) -> Void)?
    var onDoubleTap: (() -> Void)?
    var onLongPress: ((CGPoint, CGPoint, CGPoint) -> Void)?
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
    /// 完整传感器画面在视图里的位置（= CameraGeometry.previewFillRect）。
    /// 分割器跑在**未裁剪**的整幅传感器图上，裁剪发生在渲染之后，
    /// 所以给分割器的点按坐标必须归一化到这个矩形，而不是成片区。
    var sensorArea: CGRect?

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

    /// 返回三个坐标，各有各的用途，不可混用：
    /// - screen：整屏归一化 (0..1)，只用来画黄色对焦框；
    /// - subject：完整传感器画面归一化 (0..1)，分割器据此判定「点的是谁」；
    /// - device：AVCaptureDevice 的 focalPointOfInterest 坐标。
    private func points(for gesture: UIGestureRecognizer) -> (CGPoint, CGPoint, CGPoint) {
        let loc = gesture.location(in: self)
        let w = max(bounds.width, 1)
        let h = max(bounds.height, 1)
        let screen = CGPoint(x: loc.x / w, y: loc.y / h)
        // captureDevicePointConverted 需要 previewLayer 自身 bounds 坐标；
        // 直接用 CALayer.convert 从全屏手势宿主换算，兼容中心基准坐标系与转场容器变换。
        let layerPoint: CGPoint
        if let pl = previewLayer, let gl = gesture.view?.layer {
            layerPoint = pl.convert(loc, from: gl)
        } else {
            layerPoint = loc
        }
        let device = previewLayer?.captureDevicePointConverted(fromLayerPoint: layerPoint) ?? screen
        // v0.11.17：分割器跑在**未裁剪**的完整传感器图上（裁剪在渲染之后才做），
        // 所以喂给它的坐标必须归一化到「完整传感器画面」矩形 previewFillRect。
        // 旧代码用整屏归一化（取景框中心算出 0.464 而非 0.5），
        // 又误改成取景框基准（忽略四周压暗余量），两者都会让「点中的主体」错位。
        let sensor = sensorArea ?? hitArea ?? CGRect(origin: .zero, size: bounds.size)
        let subjectNorm = CGPoint(x: (loc.x - sensor.minX) / max(sensor.width, 1),
                                  y: (loc.y - sensor.minY) / max(sensor.height, 1))
        return (screen, subjectNorm, device)
    }

    /// 点是否落在成片区内。nil 视为不限。
    private func isInsideHitArea(_ g: UIGestureRecognizer) -> Bool {
        guard let area = hitArea else { return true }
        return area.contains(g.location(in: self))
    }

    @objc private func handleSingleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, isInsideHitArea(g) else { return }
        let (screen, crop, device) = points(for: g)
        coord.onTap?(screen, crop, device)
    }

    @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        coord.onDoubleTap?()
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, isInsideHitArea(g) else { return }
        let (screen, crop, device) = points(for: g)
        coord.onLongPress?(screen, crop, device)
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
    /// 完整传感器画面矩形（视图坐标），分割器坐标基准。
    var sensorArea: CGRect?
    var onTap: ((CGPoint, CGPoint, CGPoint) -> Void)?
    var onDoubleTap: (() -> Void)?
    var onLongPress: ((CGPoint, CGPoint, CGPoint) -> Void)?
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
        v.sensorArea = sensorArea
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
                // 倾角 = 当前重力角与已吸附机身方向（0/90/180/270°）之差
                let raw = atan2(Double(g.x), -Double(g.y))
                let target = RotationBridge.shared.snappedAngle
                var r = raw - target
                while r > .pi { r -= 2 * .pi }
                while r < -.pi { r += 2 * .pi }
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
    /// 拍完自动打开预览（v0.12.1：改为打开 App 内成片预览，不再跳出 App 去相册首页）
    @State private var autoOpenPhotos = false
    /// App 内成片预览（v0.12.1）。
    /// 用户点名要求：「每次拍完照，点击左下角照片进入相册而非本张照片」。
    /// iOS 没有公开接口能跳到相册里的某一张（`photos-redirect://` 只能开首页），
    /// 所以正确做法是根本不跳出去 —— 在 App 内直接看这张。
    @State private var showCapturePreview = false
    @State private var toastText: String?
    @State private var toastItem: DispatchWorkItem?

    private var presets: [Preset] {
        guard let store = store else { return [] }
        return showOptional ? store.allPresets : store.corePresets
    }

    private var selectedPreset: Preset? { store?.preset(id: selectedID) }

    var body: some View {
        GeometryReader { geo in
            // v0.11.3：窗口锁定竖屏、预览连接角恒 90°，因此取景几何永远固定为竖屏，
            // 连续旋转全部由预览容器 transform = -phi 承担，不产生任何 geometry 跳变。
            let viewSize = geo.size
            let geom = CameraGeometry(viewSize: viewSize,
                                      aspect: camera.aspectRatio,
                                      isLandscape: false,
                                      sensorIsPortrait: true)
            ZStack {
                PreviewView(layer: camera.previewLayer, backdropLayer: camera.backdropLayer,
                            geometry: geom, showsGrid: showGrid,
                            onWindowAttach: { camera.configureRotation() })
                    .ignoresSafeArea()

                GestureHostView(
                    previewLayer: camera.previewLayer,
                    // 只在成片区内响应点按/长按：非 4:3 时四周压暗区点了也没有对应成片像素
                    hitArea: geom.cropHintRect,
                    // 分割器坐标基准是完整传感器画面，不是成片区（裁剪在渲染之后）
                    sensorArea: geom.previewFillRect,
                    onTap: { screen, crop, device in
                        zoomHUD = nil
                        if camera.focusLockState == .locked {
                            camera.unlockExposureAndFocus(evDelta: evDelta)
                        }
                        // screen 只用于画框；crop 交给分割器定主角，两者不可混用
                        camera.focus(at: device, indicatorAt: screen,
                                     subjectAt: crop, evDelta: evDelta)
                    },
                    onDoubleTap: {
                        camera.quickToggleZoom()
                        flashZoomHUD()
                    },
                    onLongPress: { screen, crop, device in
                        zoomHUD = nil
                        camera.lockExposureAndFocus(at: device, indicatorAt: screen,
                                                    subjectAt: crop)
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

                        // v0.11.13：EV 滑块按吸附象限绕对焦框中心原地旋转，
                        // 与顶部图标 / 变焦三档同构 —— 横持时滑块在用户视角仍在框右侧、
                        // 滑杆与数字相对用户正立，而不是和竖屏一样横躺。
                        let sliderW: CGFloat = 48
                        let sliderH: CGFloat = 152
                        let phi = rotationBridge.snappedAngle
                        let rot = CGAffineTransform(rotationAngle: CGFloat(-phi))
                        let offset = CGPoint(x: x < c.midX ? 64 : -64, y: 0).applying(rot)
                        let rawX = x + offset.x
                        let rawY = y + offset.y
                        // 旋转后的外接半宽/半高，保证滑块任意象限都不越出成片区
                        let halfW = (sliderW * abs(CGFloat(cos(phi))) + sliderH * abs(CGFloat(sin(phi)))) / 2
                        let halfH = (sliderW * abs(CGFloat(sin(phi))) + sliderH * abs(CGFloat(cos(phi)))) / 2
                        let loY = c.minY + halfH + 6
                        let hiY = c.maxY - halfH - 6
                        let clampedY = loY <= hiY ? min(max(rawY, loY), hiY) : c.midY
                        let loX = c.minX + halfW + 6
                        let hiX = c.maxX - halfW - 6
                        let clampedX = loX <= hiX ? min(max(rawX, loX), hiX) : c.midX

                        RotatingIconHost(content:
                            VerticalEVSlider(value: $evDelta,
                                             onInteract: { camera.keepFocusIndicatorVisible() })
                        )
                        .frame(width: sliderW, height: sliderH)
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
                    // v0.11.12：水平仪整组由 UIKit 宿主按连续角 -phi 直驱，
                    // 实线只相对基准虚线摆 level.roll（roll 已是「重力角 - snappedAngle」），
                    // 绝不再叠加 snappedAngle —— 横持 90° 时会额外多转 90° 与虚线正交。
                    // 线长按当前象限的有效画幅宽等比（竖屏 428pt / 横屏 571pt）。
                    let levelSpan: CGFloat = abs(rotationBridge.targetQuarter) % 2 == 1
                        ? geom.cropRect.height : geom.cropRect.width
                    let levelScale = levelSpan / 428
                    RotatingIconHost(content:
                        ZStack {
                            // 基准虚线（世界水平）
                            HStack(spacing: 6 * levelScale) {
                                ForEach(0..<9, id: \.self) { _ in
                                    Rectangle()
                                        .fill(Color.white.opacity(0.35))
                                        .frame(width: 14 * levelScale, height: 1)
                                }
                            }

                            // 倾斜指示线：相对世界水平的真实倾角
                            let deg = level.roll * 180 / .pi
                            Rectangle()
                                .fill(level.isLevel ? Color.yellow : Color.white.opacity(0.92))
                                .frame(width: levelSpan * (level.isLevel ? 0.5 : 0.34),
                                       height: level.isLevel ? 2.5 : 1.6)
                                .rotationEffect(.degrees(deg))
                                .shadow(color: .black.opacity(0.35), radius: 1.5)
                        }
                        .frame(width: viewSize.width, height: viewSize.height)
                    )
                    .frame(width: viewSize.width, height: viewSize.height)
                    .position(x: viewSize.width / 2, y: viewSize.height / 2)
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

                controlLayer(viewSize: viewSize)

                // v0.12.1：App 内成片预览。盖在控件之上、独立于旋转链路，
                // 所以横竖拍都不受影响，也不会把相机停掉。
                if showCapturePreview {
                    capturePreviewLayer(viewSize: viewSize)
                        .transition(.opacity)
                        .zIndex(10)
                }
            }
            .animation(.easeOut(duration: 0.18), value: showCapturePreview)
            .onAppear {
                rotationBridge.camera = camera
                rotationBridge.start()
            }
        }
        .ignoresSafeArea()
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
        .onDisappear { level.stop(); rotationBridge.stop() }
        .onReceive(camera.$lastCapturedRecord) { rec in
            guard let rec = rec else { return }
            CalibrationLog.shared.append(rec)
            hasLastRecord = true
            lastRating = nil
            shotCount += 1
            // 照片已写入系统相册（见 CameraService.saveToPhotos）。
            // v0.12.1：改成打开 App 内预览，不再跳出 App（跳到相册只会停在首页，看不到这张）。
            // 连拍期间仍然不弹——否则每张都打断连拍。
            if autoOpenPhotos && !camera.isBursting {
                showCapturePreview = true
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
        Button { showCapturePreview = true } label: {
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
        // 没有成片时按钮不可用，避免点开一个空白页
        .disabled(camera.lastCapturedImage == nil)
        .accessibilityLabel("查看刚拍的照片")
    }

    // MARK: - 成片预览（v0.12.1）

    /// 全屏看刚拍的这一张。左上关闭，底部两个动作：
    /// 「保存到相册」与「删除」——对应你说的「需要的话可以保存至手机相册，不需要的可以删除」。
    private func capturePreviewLayer(viewSize: CGSize) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
                // 点空白处直接收起，和系统相机一致；按钮在更上层，不会误触
                .onTapGesture { showCapturePreview = false }

            if let img = camera.lastCapturedImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 72)
                    .frame(width: viewSize.width, height: viewSize.height)
            }

            VStack {
                HStack {
                    Button {
                        showCapturePreview = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.5), in: Circle())
                    }
                    .accessibilityLabel("关闭预览")

                    Spacer()

                    // 参数回显：这是「标准化摄影」的意义所在 ——
                    // 拍完能立刻确认这张是不是按预设锁死的 ISO/快门出的，
                    // 不用回头翻 CSV。
                    if let rec = camera.lastCapturedRecord {
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(rec.presetName)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                            Text(String(format: "ISO %.0f · 1/%.0fs · %.0fK",
                                        rec.actualISO,
                                        rec.actualShutterSeconds > 0 ? 1 / rec.actualShutterSeconds : 0,
                                        rec.actualWBKelvin))
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.75))
                            if rec.exposureLocked != 1 {
                                Text("参数未锁死（相机自动决定）")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)

                Spacer()

                HStack(spacing: 12) {
                    Button {
                        // 「需要的话可以保存至手机相册」：当前流程拍完已自动写入相册，
                        // 若相册那份被删掉或在保存时失败，这里可以补存。
                        camera.saveLastCaptureToPhotos { ok, _ in
                            Task { @MainActor in
                                flashToast(ok ? "已保存到系统相册" : "保存失败，请检查相册权限")
                            }
                        }
                    } label: {
                        Label("保存到相册", systemImage: "square.and.arrow.down")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(.white.opacity(0.18), in: Capsule())
                    }

                    Button(role: .destructive) {
                        // 「不需要的可以删除」：连系统相册那份一起删，
                        // 否则 App 内删掉了、相册里还留着，等于没删干净。
                        camera.discardLastCapture { _, msg in
                            Task { @MainActor in
                                showCapturePreview = false
                                flashToast(msg)
                            }
                        }
                    } label: {
                        Label("删除", systemImage: "trash")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(Color.red.opacity(0.82), in: Capsule())
                    }
                }
                .padding(.bottom, 26)
            }
        }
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

    /// 控件层：整体固定在机身竖屏逻辑坐标 (428×926)，两层分开驱动。
    /// 顶部图标自身旋转 -phi（原地转 90° 横躺）；底部控件 transform = 0（不动）。
    private func controlLayer(viewSize: CGSize) -> some View {
        let p = Self.portraitLayout
        return ZStack {
            topControlBar
            bottomControlBar
        }
        .frame(width: p.width, height: p.height)
        .position(x: viewSize.width / 2, y: viewSize.height / 2)
    }

    /// 顶部三个低频设置项（闪光、比例、定时），中心 y≈95pt。
    /// 每个图标各有 UIKit 旋转宿主，位置留在机身顶部原地，图标自身转 -phi。
    /// 中心距 72pt（48pt 图标净距 24pt），符合原生手感、不过挤也不散。
    /// 设置齿轮已移到底部右侧原六点按钮位置。
    private var topControlBar: some View {
        let p = Self.portraitLayout
        let y = Self.portraitSafeTop + 12 + 24
        return ZStack {
            RotatingIconHost(content: iconButton(system: flashIcon(), size: 48,
                                                 active: camera.flashMode != .off) { cycleFlash() })
                .frame(width: 48, height: 48)
                .position(x: p.width / 2 - 72, y: y)

            RotatingIconHost(content: aspectButton(size: 48))
                .frame(width: 48, height: 48)
                .position(x: p.width / 2, y: y)

            RotatingIconHost(content: iconButton(system: "timer", size: 48,
                                                 active: camera.timerSeconds > 0) { showTimerPicker = true })
                .frame(width: 48, height: 48)
                .position(x: p.width / 2 + 72, y: y)
        }
        .frame(width: p.width, height: p.height)
    }

    /// 底部控件（留在机身底部原地）：
    ///  · 变焦档位 `.5 / 1x / 3`：y = h - 249，三档各自独立旋转宿主（同顶部三图标），
    ///    中心距 68pt，只转字面 -phi、位置永不位移；
    ///  · 快门 84pt 白圆：y = h - 154，右侧 y = h - 150 是设置齿轮（原六点位置）；
    ///  · 最底行：左相册、中间场景切换胶囊、右实时参数。
    private var bottomControlBar: some View {
        let p = Self.portraitLayout
        let w = p.width
        let h = p.height
        let safeBottom = Self.portraitSafeBottom

        return ZStack {
            // v0.11.12：三档与顶部三图标同构 —— 各自独立 46×46 宿主钉在竖屏位置，
            // 只转字面 -phi、位置绝不随旋转位移，不需要任何让位平移。
            ForEach(Array(LensKey.allCases.indices), id: \.self) { idx in
                RotatingIconHost(content: compactLensButton(LensKey.allCases[idx], size: 46))
                    .frame(width: 46, height: 46)
                    .position(x: w / 2 + CGFloat(idx - 1) * 68, y: h - 249)
            }

            sizedShutterButton(84)
                .position(x: w / 2, y: h - 154)

            iconButton(system: "gearshape", size: 46, active: false) { showOptions = true }
                .position(x: w - 60, y: h - 150)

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
                    // v0.11.17：虚化不再依赖深度图，改用语义分割。这两行的旧文案
                    // （「不支持」）会让人误以为功能坏了，改成实际使用的引擎。
                    paramRow("虚化引擎", "语义分割（无需深度图）")
                    paramRow("深度图采集", camera.supportsDepthData ? "支持" : "不支持")
                }

                // v0.11.18：虚化/美颜面板不再只在人像场景显示。
                // 虚化已与场景解耦，任何预设下都能调；藏起来等于让人找不到开关。
                Section("景深与美颜") {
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
                    Text("虚化对任何场景生效：点一下屏幕，你点的那个主体保清晰，其余虚化。"
                         + "点在空白处会自动保画面中最大的主体。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if camera.lastPortraitSource != nil {
                    Section("上一张可再调") {
                        Button(camera.isPortraitRendering ? "处理中…" : "按当前设置另存为新照片") {
                            camera.reRenderAndSavePortrait()
                        }
                        .disabled(camera.isPortraitRendering)
                        Text(camera.lastPortraitSource?.portraitMatte != nil
                             ? "本次已用系统人像分割 matte 虚化；取景器不预览景深，不支持系统人像光效。"
                             : "本次用语义分割虚化（无需深度图）；取景器不预览景深，不支持系统人像光效。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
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
                    Toggle("拍完自动看片", isOn: $autoOpenPhotos)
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
