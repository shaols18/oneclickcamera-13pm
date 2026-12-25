import SwiftUI
import UIKit
import AVFoundation
import CoreMotion

// MARK: - 预览层容器

final class CameraPreviewContainer: UIView {
    private let previewLayer: AVCaptureVideoPreviewLayer

    init(previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        super.init(frame: .zero)
        backgroundColor = .black
        previewLayer.videoGravity = .resizeAspectFill
        layer.addSublayer(previewLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
    }
}

struct PreviewView: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer

    func makeUIView(context: Context) -> CameraPreviewContainer {
        CameraPreviewContainer(previewLayer: layer)
    }

    func updateUIView(_ uiView: CameraPreviewContainer, context: Context) {}
}

// MARK: - 全屏手势宿主（捏合 / 点按对焦 / 双击切焦段 / 长按锁 AE-AF）

final class GestureCoordinator {
    var pinchStart: CGFloat = 1.0
    var onTap: ((CGPoint, CGPoint) -> Void)?      // (预览归一化坐标, 设备坐标)
    var onDoubleTap: (() -> Void)?
    var onLongPress: ((CGPoint, CGPoint) -> Void)?
    var onPinchBegin: (() -> Void)?
    var onPinchChange: ((CGFloat) -> Void)?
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
        let device = previewLayer?.captureDevicePointConverted(fromLayerPoint: loc) ?? norm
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

    func makeUIView(context: Context) -> GestureHost {
        let v = GestureHost(previewLayer: previewLayer)
        sync(v, context: context)
        return v
    }

    func updateUIView(_ uiView: GestureHost, context: Context) {
        sync(uiView, context: context)
    }

    private func sync(_ v: GestureHost, context: Context) {
        v.coord.onTap = onTap
        v.coord.onDoubleTap = onDoubleTap
        v.coord.onLongPress = onLongPress
        v.coord.onPinchBegin = onPinchBegin
        v.coord.onPinchChange = onPinchChange
    }
}

// MARK: - 快门按钮（单击即拍，长按连拍）

final class ShutterCoordinator {
    var onTap: (() -> Void)?
    var onBurstStart: (() -> Void)?
    var onBurstEnd: (() -> Void)?
    var holdTimer: Timer?
    var isBursting = false
}

final class ShutterControl: UIView {
    let coord = ShutterCoordinator()

    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        let outer = CAShapeLayer()
        outer.strokeColor = UIColor.white.withAlphaComponent(0.92).cgColor
        outer.lineWidth = 3
        outer.fillColor = UIColor.clear.cgColor
        let inner = CAShapeLayer()
        inner.fillColor = UIColor.white.cgColor
        layer.addSublayer(outer)
        layer.addSublayer(inner)

        let press = UILongPressGestureRecognizer(target: self, action: #selector(handlePress(_:)))
        press.minimumPressDuration = 0.16
        addGestureRecognizer(press)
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

    @objc private func handlePress(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            coord.isBursting = false
            coord.holdTimer?.invalidate()
            coord.holdTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                self.coord.isBursting = true
                self.coord.onBurstStart?()
            }
        case .ended, .cancelled:
            coord.holdTimer?.invalidate()
            coord.holdTimer = nil
            if coord.isBursting {
                coord.isBursting = false
                coord.onBurstEnd?()
            } else {
                coord.onTap?()
            }
        default:
            break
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

// MARK: - 九宫格 / 画幅遮罩 / 水平仪

struct GridOverlay: View {
    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let h = g.size.height
            Path { p in
                for i in 1..<3 {
                    let x = w * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0))
                    p.addLine(to: CGPoint(x: x, y: h))
                    let y = h * CGFloat(i) / 3
                    p.move(to: CGPoint(x: 0, y: y))
                    p.addLine(to: CGPoint(x: w, y: y))
                }
            }
            .stroke(Color.white.opacity(0.26), lineWidth: 0.7)
        }
    }
}

struct AspectMask: View {
    let ratio: CGFloat
    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let h = g.size.height
            let boxW = min(w, h * ratio)
            let boxH = boxW / ratio
            let x = max((w - boxW) / 2, 0)
            let y = max((h - boxH) / 2, 0)
            let shade = Color.black.opacity(0.55)
            VStack(spacing: 0) {
                shade.frame(height: y)
                HStack(spacing: 0) {
                    shade.frame(width: x)
                    Color.clear.frame(width: boxW, height: boxH)
                    shade.frame(width: x)
                }
                shade.frame(height: max(h - y - boxH, 0))
            }
        }
        .allowsHitTesting(false)
    }
}

@MainActor
final class LevelSensor: ObservableObject {
    @Published private(set) var isLevel = false
    private let motion = CMMotionManager()

    func start() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 0.1
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self = self, let data = data else { return }
            let roll = data.attitude.roll * 180 / .pi
            Task { @MainActor in
                self.isLevel = abs(roll) < 2.0
            }
        }
    }

    func stop() {
        motion.stopDeviceMotionUpdates()
    }
}

// MARK: - 主界面

struct ContentView: View {
    @Binding var deepLinkPresetID: String?
    @StateObject private var camera = CameraService()
    @StateObject private var level = LevelSensor()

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
    @State private var pinchBaseZoom: CGFloat = 1.0
    @State private var zoomSlider: CGFloat = 1.0

    private var presets: [Preset] {
        guard let store = store else { return [] }
        return showOptional ? store.allPresets : store.corePresets
    }

    private var selectedPreset: Preset? {
        store?.preset(id: selectedID)
    }

    var body: some View {
        ZStack {
            PreviewView(layer: camera.previewLayer)
                .ignoresSafeArea()

            // 全屏手势（位于取景层之上、控件之下）
            GestureHostView(
                previewLayer: camera.previewLayer,
                onTap: { norm, device in
                    if camera.focusLockState == .locked {
                        camera.unlockExposureAndFocus(evDelta: evDelta)
                    }
                    camera.focus(at: device, indicatorAt: norm, evDelta: evDelta)
                },
                onDoubleTap: { camera.quickToggleZoom() },
                onLongPress: { norm, device in
                    camera.lockExposureAndFocus(at: device, indicatorAt: norm)
                },
                onPinchBegin: { pinchBaseZoom = camera.displayZoom },
                onPinchChange: { scale in
                    camera.setDisplayZoom(pinchBaseZoom * scale)
                }
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.6), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 150)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.78)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 260)
            }
            .allowsHitTesting(false)
            .ignoresSafeArea()

            if showGrid { GridOverlay().allowsHitTesting(false) }
            if camera.aspectRatio != .fourThree {
                AspectMask(ratio: camera.aspectRatio.ratio)
            }

            // 黄色对焦框
            if let pt = camera.focusIndicator {
                GeometryReader { g in
                    Rectangle()
                        .stroke(Color.yellow, lineWidth: 1.6)
                        .frame(width: 66, height: 66)
                        .position(x: pt.x * g.size.width, y: pt.y * g.size.height)
                }
                .allowsHitTesting(false)
            }

            // 水平仪
            if level.isLevel {
                VStack(spacing: 4) {
                    Rectangle().fill(Color.white.opacity(0.85)).frame(height: 1.5)
                    Text("水平").font(.caption2).foregroundStyle(.white.opacity(0.85))
                }
                .padding(.horizontal, 60)
                .allowsHitTesting(false)
            }

            // 倒计时
            if let c = camera.countdown {
                Text("\(c)")
                    .font(.system(size: 84, weight: .light, design: .rounded))
                    .foregroundStyle(.white)
                    .shadow(radius: 8)
                    .allowsHitTesting(false)
            }

            // 顶部：场景 + 快捷工具 + 参数状态
            VStack(spacing: 7) {
                HStack {
                    Button { showOptions = true } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .accessibilityLabel("设置与标定")

                    Spacer()

                    Button { showScenePicker = true } label: {
                        HStack(spacing: 6) {
                            Text(selectedPreset?.name ?? "选择场景")
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(.black.opacity(0.55), in: Capsule())
                    }
                    .accessibilityLabel("选择拍摄场景")

                    Spacer()

                    Button { showOptions = true } label: {
                        Image(systemName: camera.lastWarnings.isEmpty ? "info.circle" : "exclamationmark.triangle.fill")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(camera.lastWarnings.isEmpty ? .white : .yellow)
                            .frame(width: 36, height: 36)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .accessibilityLabel("参数与提示")
                }
                .padding(.horizontal, 14)

                // 原生风格快捷工具行：闪光灯 / 定时 / 画幅
                HStack(spacing: 10) {
                    toolButton(title: flashTitle(), system: flashIcon(), active: camera.flashMode != .off) {
                        cycleFlash()
                    }
                    toolButton(title: timerTitle(), system: "timer", active: camera.timerSeconds > 0) {
                        cycleTimer()
                    }
                    toolButton(title: camera.aspectRatio.rawValue, system: "crop", active: camera.aspectRatio != .fourThree) {
                        cycleAspect()
                    }
                }

                if camera.focusLockState == .locked {
                    Text("曝光/自动锁定")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Color.yellow, in: Capsule())
                }

                if let a = camera.lastApplied {
                    Text(String(format: "%.1fx · ISO %.0f · 1/%.0fs · %.0fK · EV %+.1f · %@",
                                camera.displayZoom, a.iso, 1.0 / max(a.shutterSeconds, 0.0001),
                                a.wbKelvin, a.evBias, a.quality))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.42), in: Capsule())
                }

                Text(camera.statusText)
                    .font(.caption2)
                    .foregroundStyle(camera.isRunning ? .white.opacity(0.8) : .yellow)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.35), in: Capsule())

                if let loadError = loadError {
                    Text(loadError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.6), in: Capsule())
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)

            // 底部：变焦滑条 + EV 滑条 + 原生快门行
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "sun.max")
                        .font(.caption)
                        .foregroundStyle(.white)
                    Slider(value: $evDelta, in: -2.0...2.0, step: 0.3)
                        .onChange(of: evDelta) { new in
                            if let p = selectedPreset { camera.setLiveEV(new, preset: p) }
                        }
                    Text(String(format: "%+.1f", evDelta))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(width: 38)
                    Button("归零") { evDelta = 0 }
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.85))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(.black.opacity(0.42), in: Capsule())

                VStack(spacing: 8) {
                    HStack(spacing: 14) {
                        ForEach(LensKey.allCases) { key in
                            Button { selectLens(key) } label: {
                                Text(shortLensLabel(key))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(camera.activeLens == key ? .yellow : .white)
                                    .frame(width: 44, height: 44)
                                    .background(camera.activeLens == key ? .black.opacity(0.65) : .black.opacity(0.35),
                                                in: Circle())
                            }
                            .accessibilityLabel(key.label)
                        }
                    }

                    HStack(spacing: 8) {
                        Text("0.5x")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.8))
                        Slider(value: $zoomSlider, in: 0.5...6.0, step: 0.1)
                            .onChange(of: camera.displayZoom) { new in zoomSlider = new }
                            .onChange(of: zoomSlider) { new in
                                if abs(new - camera.displayZoom) > 0.02 {
                                    camera.setDisplayZoom(new)
                                }
                            }
                        Text("6x")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .padding(.horizontal, 10)
                }

                HStack {
                    // 左下：最近一张缩略图，点击跳转系统相册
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
                            if shotCount > 0 {
                                Text("\(shotCount)")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(4)
                                    .background(Color.red, in: Circle())
                                    .offset(x: 18, y: -18)
                            }
                        }
                    }
                    .frame(width: 76, alignment: .leading)
                    .accessibilityLabel("打开相册")

                    Spacer()

                    ShutterButton(
                        onTap: { camera.capture(evDelta: evDelta) },
                        onBurstStart: { camera.startBurst(evDelta: evDelta) },
                        onBurstEnd: { camera.stopBurst() }
                    )
                    .frame(width: 84, height: 84)
                    .accessibilityLabel("一键拍照，长按连拍")

                    Spacer()

                    Button { showScenePicker = true } label: {
                        Image(systemName: "square.grid.2x2.fill")
                            .font(.system(size: 19))
                            .foregroundStyle(.white)
                            .frame(width: 50, height: 50)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .accessibilityLabel("场景列表")
                    .frame(width: 76, alignment: .trailing)
                }
                .padding(.horizontal, 22)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 18)
        }
        .sheet(isPresented: $showScenePicker) { scenePicker }
        .sheet(isPresented: $showOptions) { optionsSheet }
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
        .onChange(of: deepLinkPresetID) { newID in
            guard let id = newID, let p = store?.preset(id: id) else { return }
            applyScene(p)
            deepLinkPresetID = nil
        }
    }

    // MARK: - 小工具

    private func toolButton(title: String, system: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: system).font(.caption)
                Text(title).font(.caption2.weight(.medium))
            }
            .foregroundStyle(active ? .yellow : .white)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.black.opacity(0.45), in: Capsule())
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

    private func timerTitle() -> String {
        camera.timerSeconds == 0 ? "定时" : "\(camera.timerSeconds)s"
    }

    private func cycleTimer() {
        if camera.countdown != nil { camera.cancelTimer(); return }
        switch camera.timerSeconds {
        case 0: camera.timerSeconds = 3
        case 3: camera.timerSeconds = 10
        default: camera.timerSeconds = 0
        }
    }

    private func cycleAspect() {
        let all = PhotoAspect.allCases
        guard let i = all.firstIndex(of: camera.aspectRatio) else { return }
        camera.aspectRatio = all[(i + 1) % all.count]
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
        camera.applyPreset(preset, evDelta: evDelta, respectPresetLens: true)
        showScenePicker = false
    }

    private func selectLens(_ key: LensKey) {
        let target: CGFloat = key == .ultrawide ? 0.5 : (key == .telephoto ? 3.0 : 1.0)
        camera.setDisplayZoom(target)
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

    // MARK: - 设置与标定面板

    private var optionsSheet: some View {
        NavigationStack {
            List {
                Section("曝光微调") {
                    HStack {
                        Text("EV 偏移")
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
                    Text("仅对静止主体有效；运动抓拍、ProRAW 与长按连拍固定单帧。")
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

                if !camera.lastWarnings.isEmpty {
                    Section("降级与提示") {
                        ForEach(camera.lastWarnings, id: \.self) { w in
                            Text("• \(w)")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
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
