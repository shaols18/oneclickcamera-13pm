import SwiftUI
import UIKit
import AVFoundation

struct PreviewView: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer

    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: .zero)
        v.backgroundColor = .black
        layer.frame = v.bounds
        layer.videoGravity = .resizeAspectFill
        v.layer.addSublayer(layer)
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        layer.frame = uiView.bounds
    }
}

struct ContentView: View {
    @Binding var deepLinkPresetID: String?
    @StateObject private var camera = CameraService()

    @State private var store: PresetStore?
    @State private var loadError: String?
    @State private var selectedID = "sunny_outdoor_landscape"
    @State private var showOptional = false
    @State private var evDelta: Double = 0.0
    @State private var hasLastRecord = false
    @State private var lastRating: Int?
    @State private var shotCount = 0

    private var presets: [Preset] {
        guard let store = store else { return [] }
        return showOptional ? store.allPresets : store.corePresets
    }

    private var selectedPreset: Preset? {
        store?.preset(id: selectedID)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 取景预览
            ZStack(alignment: .topLeading) {
                PreviewView(layer: camera.previewLayer)
                    .frame(height: 300)
                    .clipped()

                VStack(alignment: .leading, spacing: 6) {
                    Text(camera.statusText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.6), in: Capsule())

                    if let a = camera.lastApplied {
                        Text(String(format: "ISO %.0f · 1/%.0fs · %.0fK · EV %+.1f · %@",
                                    a.iso, 1.0 / max(a.shutterSeconds, 0.0001), a.wbKelvin, a.evBias, a.quality))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.55), in: Capsule())
                    }
                }
                .padding(12)
            }

            // 镜头切换（只用实体镜头）
            HStack(spacing: 8) {
                ForEach(LensKey.allCases) { key in
                    Button(key.label) {
                        if camera.switchLens(key), let p = selectedPreset {
                            camera.applyPreset(p, evDelta: evDelta)
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(camera.activeLens == key ? Color.accentColor : Color.gray.opacity(0.2),
                                in: Capsule())
                    .foregroundStyle(camera.activeLens == key ? .white : .primary)
                }
                Spacer()
                Toggle("含演唱会", isOn: $showOptional)
                    .font(.caption)
                    .toggleStyle(.switch)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            // 场景预设网格
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(presets) { p in
                        Button {
                            selectedID = p.id
                            camera.applyPreset(p, evDelta: evDelta)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(p.name)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(2)
                                Text(String(format: "EV %+.1f · %@", p.evBias,
                                            p.usesSpeedQuality ? "速度优先" : "系统多帧"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(selectedID == p.id ? Color.accentColor.opacity(0.18) : Color.gray.opacity(0.1),
                                        in: RoundedRectangle(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(selectedID == p.id ? Color.accentColor : .clear, lineWidth: 1.5)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }
            .frame(maxHeight: 260)

            // EV 微调
            VStack(spacing: 4) {
                HStack {
                    Text("EV 微调").font(.caption)
                    Spacer()
                    Text(String(format: "%+.1f EV", evDelta))
                        .font(.caption.monospacedDigit())
                }
                Slider(value: $evDelta, in: -2.0...2.0, step: 0.3)
                    .onChange(of: evDelta) { _ in
                        if let p = selectedPreset { camera.applyPreset(p, evDelta: evDelta) }
                    }
            }
            .padding(.horizontal, 16)

            // 一键拍摄
            HStack(spacing: 16) {
                Button {
                    camera.capture(evDelta: evDelta)
                } label: {
                    ZStack {
                        Circle().fill(Color.accentColor).frame(width: 72, height: 72)
                        Circle().stroke(Color.white, lineWidth: 3).frame(width: 62, height: 62)
                    }
                }
                .accessibilityLabel("一键拍照")

                VStack(alignment: .leading, spacing: 6) {
                    Text(selectedPreset?.name ?? "未选场景")
                        .font(.headline)
                    Text("已拍 \(shotCount) 张 · 标定记录写入本机 CSV")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if hasLastRecord {
                        HStack(spacing: 6) {
                            ForEach(1...5, id: \.self) { star in
                                Button(action: {
                                    lastRating = star
                                    CalibrationLog.shared.markLast(rating: star)
                                }) {
                                    Image(systemName: star <= (lastRating ?? 0) ? "star.fill" : "star")
                                        .font(.caption)
                                }
                            }
                            Button("标为废片") {
                                CalibrationLog.shared.markLast(deleted: true)
                            }
                            .font(.caption2)
                            .foregroundStyle(.red)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            // 降级与风险提示
            if !camera.lastWarnings.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(camera.lastWarnings, id: \.self) { w in
                            Text("• \(w)").font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 80)
                .padding(.horizontal, 16)
            }

            if let loadError = loadError {
                Text(loadError).font(.caption).foregroundStyle(.red).padding()
            }
        }
        .task {
            do {
                let s = try PresetStore()
                store = s
                if let first = s.corePresets.first {
                    selectedID = first.id
                    camera.applyPreset(first, evDelta: evDelta)
                }
            } catch {
                loadError = error.localizedDescription
            }
            await camera.prepare()
            if let p = selectedPreset { camera.applyPreset(p, evDelta: evDelta) }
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
            selectedID = id
            camera.applyPreset(p, evDelta: evDelta)
            deepLinkPresetID = nil
        }
    }
}
