import SwiftUI
import UIKit
import AVFoundation

/// 预览层容器：在 layoutSubviews 中同步 frame。
/// SwiftUI 首次 makeUIView 时 bounds 为 .zero，仅在此处赋值会导致预览层永远 0 尺寸（黑屏）。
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

struct ContentView: View {
    @Binding var deepLinkPresetID: String?
    @StateObject private var camera = CameraService()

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

    private var presets: [Preset] {
        guard let store = store else { return [] }
        return showOptional ? store.allPresets : store.corePresets
    }

    private var selectedPreset: Preset? {
        store?.preset(id: selectedID)
    }

    var body: some View {
        ZStack {
            // 全屏实时取景
            PreviewView(layer: camera.previewLayer)
                .ignoresSafeArea()

            // 上下渐变，让白色控件在亮画面下也看得清
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.6), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 150)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.78)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 250)
            }
            .allowsHitTesting(false)
            .ignoresSafeArea()

            if showGrid {
                GridOverlay()
                    .allowsHitTesting(false)
            }

            // 顶部：场景点开选择 + 实时参数
            VStack(spacing: 8) {
                HStack {
                    Button { showOptions = true } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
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
                            .frame(width: 38, height: 38)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .accessibilityLabel("参数与提示")
                }
                .padding(.horizontal, 14)

                if let a = camera.lastApplied {
                    Text(String(format: "ISO %.0f · 1/%.0fs · %.0fK · EV %+.1f · %@",
                                a.iso, 1.0 / max(a.shutterSeconds, 0.0001), a.wbKelvin, a.evBias, a.quality))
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

            // 底部：镜头选择 + 居中快门 + 场景/标定入口
            VStack(spacing: 16) {
                HStack(spacing: 14) {
                    ForEach(LensKey.allCases) { key in
                        Button { selectLens(key) } label: {
                            Text(shortLensLabel(key))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(camera.activeLens == key ? .yellow : .white)
                                .frame(width: 46, height: 46)
                                .background(camera.activeLens == key ? .black.opacity(0.65) : .black.opacity(0.35),
                                            in: Circle())
                        }
                        .accessibilityLabel(key.label)
                    }
                }

                HStack {
                    // 左下：最近一张 / 标定评分
                    Button { showOptions = true } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 9)
                                .fill(Color.white.opacity(0.16))
                                .frame(width: 50, height: 50)
                            Image(systemName: hasLastRecord ? "star.leadinghalf.filled" : "photo")
                                .font(.system(size: 20))
                                .foregroundStyle(.white)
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

                    Spacer()

                    // 正中：快门
                    Button { camera.capture(evDelta: evDelta) } label: {
                        ZStack {
                            Circle()
                                .stroke(Color.white.opacity(0.9), lineWidth: 3)
                                .frame(width: 84, height: 84)
                            Circle()
                                .fill(Color.white)
                                .frame(width: 72, height: 72)
                        }
                    }
                    .accessibilityLabel("一键拍照")

                    Spacer()

                    // 右下：场景列表（与顶部场景名同一入口）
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
            .padding(.bottom, 22)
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
            } catch {
                loadError = error.localizedDescription
            }
        }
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

    // MARK: - 操作

    private func shortLensLabel(_ key: LensKey) -> String {
        switch key {
        case .ultrawide: return ".5"
        case .wide:      return "1x"
        case .telephoto: return "3"
        }
    }

    private func applyScene(_ preset: Preset) {
        selectedID = preset.id
        camera.applyPreset(preset, evDelta: evDelta)
        showScenePicker = false
    }

    private func selectLens(_ key: LensKey) {
        if camera.switchLens(key), let p = selectedPreset {
            // 手动选镜头后固定沿用该实体镜头，不被预设默认镜头拉回
            camera.applyPreset(p, evDelta: evDelta, respectPresetLens: false)
        }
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
                        Text("EV 补偿")
                        Spacer()
                        Text(String(format: "%+.1f EV", evDelta))
                            .font(.subheadline.monospacedDigit())
                    }
                    Slider(value: $evDelta, in: -2.0...2.0, step: 0.3)
                        .onChange(of: evDelta) { _ in
                            if let p = selectedPreset {
                                camera.applyPreset(p, evDelta: evDelta, respectPresetLens: false)
                            }
                        }
                    Button("归零 EV") { evDelta = 0.0 }
                        .font(.caption)
                }

                Section("相机") {
                    Toggle("九宫格构图线", isOn: $showGrid)
                    Toggle("显示演唱会场景", isOn: $showOptional)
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
                        Text("记录自动写入 Documents/calibration_13pm.csv")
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
