import AVFoundation
import Photos
import SwiftUI
import UIKit

// MARK: - 标定记录（供 CalibrationLog 写 CSV）

struct CaptureRecord: Codable {
    let timestamp: String
    let presetID: String
    let presetName: String
    let deviceModel: String
    let iosVersion: String
    let lens: String
    let actualISO: Double
    let actualShutterSeconds: Double
    let actualWBKelvin: Double
    let evBias: Double
    let userEVDelta: Double
    let qualityPrioritization: String
    var proRAW: Bool
    let fallbackReason: String
    var userRating: Int?
    var deleted: Bool?
}

// MARK: - 相机服务

@MainActor
final class CameraService: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    private let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private var videoInput: AVCaptureDeviceInput?
    private struct PendingShot {
        let record: CaptureRecord
        let totalFrames: Int
        var images: [UIImage] = []
    }
    private var pendingSettings: [Int64: PendingShot] = [:]

    let previewLayer = AVCaptureVideoPreviewLayer()

    @Published private(set) var isRunning = false
    @Published private(set) var activeLens: LensKey = .wide
    @Published private(set) var activePreset: Preset?
    @Published private(set) var statusText = "准备中…"
    @Published private(set) var lastWarnings: [String] = []
    @Published private(set) var lastApplied: AppliedExposure?
    @Published private(set) var lastCapturedRecord: CaptureRecord?

    struct AppliedExposure {
        let iso: Double
        let shutterSeconds: Double
        let wbKelvin: Double
        let evBias: Double
        let quality: String
    }

    // MARK: 生命周期

    func prepare() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard granted else {
                statusText = "未获得相机权限，请在「设置 → 隐私与安全性 → 相机」中允许"
                return
            }
        case .denied, .restricted:
            statusText = "相机权限被拒绝，请到系统设置开启"
            return
        default:
            break
        }

        do {
            try configureSession()
            previewLayer.session = session
            previewLayer.videoGravity = .resizeAspectFill
            await startRunning()
            statusText = "就绪"
        } catch {
            statusText = "相机初始化失败：\(error.localizedDescription)"
        }
    }

    private func configureSession() throws {
        session.beginConfiguration()
        session.sessionPreset = .photo

        guard let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            session.commitConfiguration()
            throw NSError(domain: "CameraService", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "找不到后置主摄（builtInWideAngleCamera）"])
        }
        let input = try AVCaptureDeviceInput(device: wide)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw NSError(domain: "CameraService", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "无法添加视频输入"])
        }
        session.addInput(input)
        videoInput = input
        activeLens = .wide

        guard session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            throw NSError(domain: "CameraService", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "无法添加照片输出"])
        }
        session.addOutput(photoOutput)

        // 必须在 startRunning() 之前设置；ProRAW 支持要在输出已连到有视频输入的 session 后查询。
        photoOutput.isAppleProRAWEnabled = photoOutput.isAppleProRAWSupported
        photoOutput.maxPhotoQualityPrioritization = .quality

        session.commitConfiguration()
    }

    private func startRunning() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                if !self.session.isRunning { self.session.startRunning() }
                cont.resume()
            }
        }
        isRunning = session.isRunning
    }

    func stopRunning() {
        DispatchQueue.global(qos: .utility).async {
            if self.session.isRunning { self.session.stopRunning() }
        }
        isRunning = false
    }

    // MARK: 镜头切换（只用实体镜头）

    func switchLens(_ key: LensKey) -> Bool {
        guard let device = AVCaptureDevice.default(key.avDeviceType, for: .video, position: .back) else {
            statusText = "\(key.label) 不可用"
            return false
        }
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if let old = videoInput {
            session.removeInput(old)
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                // 恢复原输入
                if let old = videoInput { session.addInput(old) }
                statusText = "\(key.label) 无法接入会话"
                return false
            }
            session.addInput(input)
            videoInput = input
            activeLens = key
            return true
        } catch {
            if let old = videoInput { session.addInput(old) }
            statusText = "\(key.label) 切换失败：\(error.localizedDescription)"
            return false
        }
    }

    // MARK: 能力读取

    func capabilities() -> DeviceCapabilities? {
        guard let device = videoInput?.device else { return nil }
        let fmt = device.activeFormat
        let minShutter = CMTimeGetSeconds(fmt.minExposureDuration)
        let maxShutter = CMTimeGetSeconds(fmt.maxExposureDuration)
        return DeviceCapabilities(
            model: UIDevice.current.model,
            iosVersion: UIDevice.current.systemVersion,
            lens: activeLens,
            isoMin: fmt.minISO,
            isoMax: fmt.maxISO,
            shutterMinSeconds: minShutter,
            shutterMaxSeconds: maxShutter,
            maxWhiteBalanceGain: device.maxWhiteBalanceGain,
            supportsCustomWBGains: device.isLockingWhiteBalanceWithCustomDeviceGainsSupported,
            supportsProRAW: photoOutput.isAppleProRAWSupported
        )
    }

    // MARK: 应用预设

    /// - Returns: 降级/提示信息（空数组表示完全按预设生效）
    @discardableResult
    func applyPreset(_ preset: Preset, evDelta: Double = 0.0, respectPresetLens: Bool = true) -> [String] {
        activePreset = preset
        var warnings: [String] = []

        let wantedLens = respectPresetLens ? preset.defaultLens : activeLens
        if activeLens != wantedLens {
            if !switchLens(wantedLens) {
                warnings.append("\(wantedLens.label) 不可用，已沿用 \(activeLens.label)")
            }
        }
        guard let device = videoInput?.device, let caps = capabilities() else {
            lastWarnings = ["相机未就绪"]
            statusText = "相机未就绪"
            return lastWarnings
        }
        warnings.append(contentsOf: PresetValidation.issues(for: preset, caps: caps))

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            // 先设曝光模式与目标 EV 补偿；再设白平衡与对焦。
            let bias = Float(preset.evBias + evDelta)
            if preset.usesCustomExposure {
                // AVFoundation 硬约束：setExposureModeCustom 会同时锁 ISO 与快门，
                // 无法「只锁快门、ISO 自动」。做法：先用自动测光 + EV 补偿采样当前 ISO，
                // 再以该 ISO + 预设快门锁定本帧曝光；每次拍摄重新采样，实现近似快门优先。
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if !setExposureBiasIfSupported(bias, device: device) {
                    warnings.append("当前镜头不支持曝光补偿，已忽略 EV \(bias)")
                }
                let sampledISO = clamp(device.iso, caps.isoMin, caps.isoMax)
                let targetISO = clampISO(sampledISO, preset: preset, caps: caps)
                let targetShutter = clampShutter(preset.shutter.seconds ?? (1.0 / 200.0), caps: caps)

                device.setExposureModeCustom(
                    duration: cmTime(seconds: targetShutter),
                    iso: targetISO,
                    completionHandler: nil
                )
                lastApplied = AppliedExposure(
                    iso: Double(targetISO),
                    shutterSeconds: targetShutter,
                    wbKelvin: preset.wbKelvin.value ?? 5500,
                    evBias: Double(bias),
                    quality: preset.usesSpeedQuality ? "speed" : "balanced"
                )
                warnings.append("曝光：自动测光采样 ISO \(Int(targetISO)) + 锁快门 \(preset.shutter.label ?? String(format: "1/%.0fs", 1/targetShutter))")
            } else {
                // hybrid / auto：交还系统连续自动测光，靠 EV 补偿体现场景风格。
                // 保留 .balanced 才能使用深度融合与夜景多帧；不要锁 ISO/快门。
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                } else {
                    warnings.append("当前镜头不支持连续自动曝光")
                }
                if !setExposureBiasIfSupported(bias, device: device) {
                    warnings.append("当前镜头不支持曝光补偿，已忽略 EV \(bias)")
                }
                lastApplied = AppliedExposure(
                    iso: Double(device.iso),
                    shutterSeconds: CMTimeGetSeconds(device.exposureDuration),
                    wbKelvin: preset.wbKelvin.value ?? 5500,
                    evBias: Double(bias),
                    quality: "balanced"
                )
                if preset.iso.mode == "manual" {
                    warnings.append("AVFoundation 不支持只锁 ISO 而快门自动，本场景已降级为「自动测光 + EV 补偿」")
                }
            }

            // 白平衡：K → RGB gains → clamp [1, maxWhiteBalanceGain] → 按最小通道归一化
            if preset.wbKelvin.mode == "manual",
               let kelvin = preset.wbKelvin.value,
               device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                applyWhiteBalance(kelvin: Float(kelvin), device: device)
            } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }

            // 对焦：尽量用连续 AF；静态场景可锁焦到画面中心
            if device.isFocusPointOfInterestSupported,
               device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                device.focusMode = .continuousAutoFocus
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }

            if let warning = preset.warning {
                warnings.append(warning)
            }
            if let note = preset.deviceNote, preset.lens.contains("explicit") {
                warnings.append(note)
            }
        } catch {
            warnings.append("设备配置失败：\(error.localizedDescription)")
        }

        lastWarnings = warnings
        statusText = warnings.isEmpty ? "\(preset.name) 已生效" : "\(preset.name) 生效（有降级提示）"
        return warnings
    }

    private func applyWhiteBalance(kelvin: Float, device: AVCaptureDevice) {
        guard device.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
        let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: kelvin, tint: 0)
        var g = device.deviceWhiteBalanceGains(for: tt)
        let maxGain = device.maxWhiteBalanceGain
        g.redGain = min(max(g.redGain, 1.0), maxGain)
        g.greenGain = min(max(g.greenGain, 1.0), maxGain)
        g.blueGain = min(max(g.blueGain, 1.0), maxGain)
        let m = min(g.redGain, g.greenGain, g.blueGain)
        // 按最小通道归一化以免改变整体亮度；归一化后再限幅一次，保证不越界抛异常。
        g.redGain = min(max(g.redGain / m, 1.0), maxGain)
        g.greenGain = min(max(g.greenGain / m, 1.0), maxGain)
        g.blueGain = min(max(g.blueGain / m, 1.0), maxGain)
        device.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
    }

    private func clamp(_ x: Float, _ lo: Float, _ hi: Float) -> Float {
        min(max(x, lo), hi)
    }

    /// AVCaptureDevice 没有 isExposureTargetBiasSupported；以支持区间判断能力并限幅。
    private func setExposureBiasIfSupported(_ bias: Float, device: AVCaptureDevice) -> Bool {
        let lo = device.minExposureTargetBias
        let hi = device.maxExposureTargetBias
        guard lo < hi else { return false }
        device.setExposureTargetBias(clamp(bias, lo, hi), completionHandler: nil)
        return true
    }

    private func clampISO(_ value: Float, preset: Preset, caps: DeviceCapabilities) -> Float {
        var lo = caps.isoMin
        var hi = caps.isoMax
        if let mn = preset.iso.minValue { lo = max(lo, Float(mn)) }
        if let mx = preset.iso.maxValue { hi = min(hi, Float(mx)) }
        if lo > hi { return clamp(value, caps.isoMin, caps.isoMax) }
        return clamp(value, lo, hi)
    }

    private func clampShutter(_ seconds: Double, caps: DeviceCapabilities) -> Double {
        min(max(seconds, caps.shutterMinSeconds), caps.shutterMaxSeconds)
    }

    private func cmTime(seconds: Double) -> CMTime {
        CMTimeMakeWithSeconds(seconds, preferredTimescale: 1_000_000)
    }

    // MARK: 拍摄

    /// 拍照前只更新 EV 补偿；不重复切换 exposureMode / 白平衡，避免 AE 未收敛就出片导致欠曝。
    /// 仅真手动快门场景需要每拍重新采样 ISO。
    private func prepareCaptureExposure(_ preset: Preset, evDelta: Double) {
        guard let device = videoInput?.device, let caps = capabilities() else {
            lastWarnings = ["相机未就绪"]
            return
        }
        let bias = Float(preset.evBias + evDelta)
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if !setExposureBiasIfSupported(bias, device: device) {
                lastWarnings = ["当前镜头不支持曝光补偿，已忽略 EV \(bias)"]
            }
            if preset.usesCustomExposure {
                if device.exposureMode != .continuousAutoExposure,
                   device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                let sampledISO = clamp(device.iso, caps.isoMin, caps.isoMax)
                let targetISO = clampISO(sampledISO, preset: preset, caps: caps)
                let targetShutter = clampShutter(preset.shutter.seconds ?? (1.0 / 200.0), caps: caps)
                device.setExposureModeCustom(
                    duration: cmTime(seconds: targetShutter),
                    iso: targetISO,
                    completionHandler: nil
                )
                lastApplied = AppliedExposure(
                    iso: Double(targetISO),
                    shutterSeconds: targetShutter,
                    wbKelvin: preset.wbKelvin.value ?? 0,
                    evBias: Double(bias),
                    quality: preset.usesSpeedQuality ? "speed" : "quality"
                )
            } else {
                lastApplied = AppliedExposure(
                    iso: Double(device.iso),
                    shutterSeconds: CMTimeGetSeconds(device.exposureDuration),
                    wbKelvin: preset.wbKelvin.value ?? 0,
                    evBias: Double(bias),
                    quality: preset.usesSpeedQuality ? "speed" : "quality"
                )
            }
        } catch {
            lastWarnings = ["拍摄曝光配置失败：\(error.localizedDescription)"]
        }
    }

    func capture(evDelta: Double) {
        guard let preset = activePreset else {
            statusText = "请先选择一个场景预设"
            return
        }
        // 不再调用完整 applyPreset，避免重设 exposureMode 打断自动测光收敛。
        prepareCaptureExposure(preset, evDelta: evDelta)

        let frames = preset.usesSpeedQuality || preset.wantsProRAW
            ? 1
            : max(1, min(5, preset.nightStackFrames ?? 1))
        let useProRAW = frames == 1 && preset.wantsProRAW
        let settings: AVCapturePhotoSettings
        if useProRAW,
           photoOutput.isAppleProRAWEnabled,
           let rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
               AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
           }) {
            settings = AVCapturePhotoSettings(
                rawPixelFormatType: rawFormat,
                processedFormat: [AVVideoCodecKey: AVVideoCodecType.hevc]
            )
        } else {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        }
        settings.flashMode = .off
        settings.photoQualityPrioritization = preset.usesSpeedQuality ? .speed : .quality

        let record = CaptureRecord(
            timestamp: ISO8601DateFormatter().string(from: Date()),
            presetID: preset.id,
            presetName: preset.name,
            deviceModel: UIDevice.current.model,
            iosVersion: UIDevice.current.systemVersion,
            lens: activeLens.rawValue,
            actualISO: lastApplied?.iso ?? Double(videoInput?.device.iso ?? 0),
            actualShutterSeconds: lastApplied?.shutterSeconds ?? 0,
            actualWBKelvin: lastApplied?.wbKelvin ?? 0,
            evBias: lastApplied?.evBias ?? preset.evBias,
            userEVDelta: evDelta,
            qualityPrioritization: preset.usesSpeedQuality ? "speed" : "quality",
            proRAW: settings.rawPhotoPixelFormatType != 0 && preset.wantsProRAW,
            fallbackReason: lastWarnings.joined(separator: " | ")
        )
        pendingSettings[settings.uniqueID] = PendingShot(record: record, totalFrames: frames)
        statusText = frames > 1 ? "连拍降噪 1/\(frames)…" : "拍摄中…"
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    /// 递推等权平均：alpha = 1/(i+1)，避免后帧权重偏高或透明底压黑。
    private static func averageImageData(_ images: [UIImage]) -> Data? {
        guard let first = images.first else { return nil }
        let size = first.size
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let merged = renderer.image { _ in
            for (idx, im) in images.enumerated() {
                im.draw(in: CGRect(origin: .zero, size: size),
                        blendMode: .normal,
                        alpha: 1.0 / CGFloat(idx + 1))
            }
        }
        return merged.jpegData(compressionQuality: 0.95)
    }

    // MARK: AVCapturePhotoCaptureDelegate

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput,
                                 didFinishProcessingPhoto photo: AVCapturePhoto,
                                 error: Error?) {
        Task { @MainActor in
            let requestID = photo.resolvedSettings.uniqueID
            guard var pending = self.pendingSettings[requestID] else { return }
            if let error = error {
                self.pendingSettings.removeValue(forKey: requestID)
                self.statusText = "拍摄失败：\(error.localizedDescription)"
                return
            }
            guard let data = photo.fileDataRepresentation(),
                  let image = UIImage(data: data) else {
                self.pendingSettings.removeValue(forKey: requestID)
                self.statusText = "照片数据为空"
                return
            }
            let isProxy = photo.isRawPhoto
            pending.images.append(image)

            if pending.images.count < pending.totalFrames {
                self.pendingSettings[requestID] = pending
                let step = pending.images.count + 1
                self.statusText = "连拍降噪 \(step)/\(pending.totalFrames)…"
                let next = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                next.flashMode = .off
                next.photoQualityPrioritization = .quality
                self.pendingSettings.removeValue(forKey: requestID)
                self.pendingSettings[next.uniqueID] = pending
                self.photoOutput.capturePhoto(with: next, delegate: self)
                return
            }

            self.pendingSettings.removeValue(forKey: requestID)
            let finalData = pending.images.count > 1
                ? (Self.averageImageData(pending.images) ?? data)
                : data
            self.saveToPhotos(data: finalData) { [weak self] success in
                Task { @MainActor in
                    guard let self = self else { return }
                    if success {
                        if pending.images.count > 1 {
                            self.statusText = "已保存（\(pending.images.count) 帧平均降噪）"
                        } else {
                            self.statusText = isProxy ? "已保存 ProRAW" : "已保存到相册"
                        }
                        var rec = pending.record
                        rec.proRAW = isProxy
                        self.lastCapturedRecord = rec
                    } else {
                        self.statusText = "写入相册失败，请检查「添加到照片」权限"
                    }
                }
            }
        }
    }

    private func saveToPhotos(data: Data, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion(false)
                return
            }
            PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, data: data, options: nil)
            } completionHandler: { ok, _ in
                completion(ok)
            }
        }
    }
}
