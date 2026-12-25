import Foundation
import AVFoundation

// MARK: - 预设数据模型（与 presets_13pm_v0.1.json 对齐；未知字段自动忽略）

enum LensKey: String, CaseIterable, Identifiable {
    case ultrawide = "ultrawide"
    case wide = "wide"
    case telephoto = "telephoto"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .ultrawide: return "0.5x 超广角"
        case .wide:      return "1x 主摄"
        case .telephoto: return "3x 长焦"
        }
    }

    /// 只允许实体镜头：builtInTripleCamera / builtInDualCamera 等虚拟融合设备
    /// 官方不支持 .custom 曝光与自定义白平衡锁定，绝不可使用。
    var avDeviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultrawide: return .builtInUltraWideCamera
        case .wide:      return .builtInWideAngleCamera
        case .telephoto: return .builtInTelephotoCamera
        }
    }
}

struct PresetFile: Codable {
    let schemaVersion: String
    let name: String
    let status: String
    let generated: String?
    let presets: [Preset]
    let globalRules: GlobalRules?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case name, status, generated, presets
        case globalRules = "global_rules"
    }
}

struct GlobalRules: Codable {
    let exposureCompensation: String?
    let whiteBalanceDirectionCheck: String?
    let qualityPrioritizationRule: String?
    let wbAPI: String?

    enum CodingKeys: String, CodingKey {
        case exposureCompensation = "exposure_compensation"
        case whiteBalanceDirectionCheck = "white_balance_direction_check"
        case qualityPrioritizationRule = "quality_prioritization_rule"
        case wbAPI = "wb_api"
    }
}

struct Preset: Codable, Identifiable {
    let id: String
    let name: String
    let priority: Int
    let optional: Bool?
    let lockStrategy: String
    let qualityPrioritization: String
    let lens: String
    let locked: [String]
    let auto: [String]
    let iso: ISOConfig
    let shutter: ShutterConfig
    let wbKelvin: WBConfig
    let focus: String?
    let format: String?
    let evBias: Double
    let nightStackFrames: Int?
    let evDeltaFromF178: Double?
    let tuning: String?
    let note: String?
    let warning: String?
    let deviceNote: String?
    let supportRequired: String?
    let disabled: [String]?
    let videoProfile: VideoProfile?

    enum CodingKeys: String, CodingKey {
        case id, name, priority, optional, lens, locked, auto, iso, shutter, focus, format
        case tuning, note, warning, disabled
        case lockStrategy = "lock_strategy"
        case qualityPrioritization = "quality_prioritization"
        case wbKelvin = "wb_kelvin"
        case evBias = "ev_bias"
        case nightStackFrames = "night_stack_frames"
        case evDeltaFromF178 = "ev_delta_from_f1_78"
        case deviceNote = "device_note"
        case supportRequired = "support_required"
        case videoProfile = "video_profile"
    }

    var isOptional: Bool { optional ?? false }

    /// 预设声明的默认实体镜头；wide_or_telephoto 一律从主摄 1x 起步，避免暗光回退不确定。
    var defaultLens: LensKey {
        if lens.contains("ultrawide") { return .ultrawide }
        if lens == "telephoto" { return .telephoto }
        return .wide
    }

    /// 是否走真手动曝光（.custom）：需要真锁快门的场景。
    /// 说明：AVFoundation 的 setExposureModeCustom 会同时锁 ISO 与快门，
    /// 不支持「只锁快门、ISO 自动」。实现见 CameraService.applyPreset 的采样锁策略。
    var usesCustomExposure: Bool {
        shutter.mode == "manual" || lockStrategy == "shutter_priority" || lockStrategy == "stage_locked"
    }

    /// hybrid/auto 场景声明了 ISO 与快门边界：取景时保持连续 AE，
    /// 拍照瞬间按收敛后的测光值做「有界曝光」限幅（保亮度、优先防糊）。
    var hasBoundedExposure: Bool {
        !usesCustomExposure && (iso.minValue != nil || iso.maxValue != nil ||
                                shutter.minSeconds != nil || shutter.maxSeconds != nil)
    }

    var usesSpeedQuality: Bool {
        qualityPrioritization == "speed"
    }

    var wantsProRAW: Bool {
        (format ?? "").contains("ProRAW")
    }
}

struct ISOConfig: Codable {
    let mode: String
    let value: Double?
    let allowed: [Double]?
    let minValue: Double?
    let maxValue: Double?
    let fallback: String?
    let note: String?

    enum CodingKeys: String, CodingKey {
        case mode, value, allowed, fallback, note
        case minValue = "min_value"
        case maxValue = "max_value"
    }
}

struct ShutterConfig: Codable {
    let mode: String
    let minSeconds: Double?
    let maxSeconds: Double?
    let seconds: Double?
    let label: String?
    let allowed: [Double]?
    let note: String?

    enum CodingKeys: String, CodingKey {
        case mode, seconds, label, allowed, note
        case minSeconds = "min_seconds"
        case maxSeconds = "max_seconds"
    }
}

struct WBConfig: Codable {
    let mode: String
    let value: Double?
    let allowed: [Double]?
    let note: String?
}

struct VideoProfile: Codable {
    let resolution: String?
    let fps: Int?
    let autoLowLightFPS: Bool?
    let lockWhiteBalance: Bool?
    let evBias: Double?
    let hdrVideo: Bool?
    let stereoAudio: Bool?
    let enhancedStability: Bool?
    let note: String?

    enum CodingKeys: String, CodingKey {
        case resolution, fps, note
        case autoLowLightFPS = "auto_low_light_fps"
        case lockWhiteBalance = "lock_white_balance"
        case evBias = "ev_bias"
        case hdrVideo = "hdr_video"
        case stereoAudio = "stereo_audio"
        case enhancedStability = "enhanced_stability"
    }
}

// MARK: - 设备能力快照与校验

struct DeviceCapabilities {
    let model: String
    let iosVersion: String
    let lens: LensKey
    let isoMin: Float
    let isoMax: Float
    let shutterMinSeconds: Double
    let shutterMaxSeconds: Double
    let maxWhiteBalanceGain: Float
    let supportsCustomWBGains: Bool
    let supportsProRAW: Bool
}

enum PresetValidation {
    /// 返回不可满足的原因；空数组表示可应用。
    static func issues(for preset: Preset, caps: DeviceCapabilities) -> [String] {
        var out: [String] = []

        if preset.wbKelvin.mode == "manual" && !caps.supportsCustomWBGains {
            out.append("当前实体镜头不支持自定义白平衡增益锁定，已用自动白平衡")
        }
        if preset.wantsProRAW && !caps.supportsProRAW {
            out.append("当前镜头/格式不支持 ProRAW，已降级 HEIF")
        }
        if let targetISO = preset.iso.value, preset.iso.mode == "manual" {
            let v = Float(targetISO)
            if v < caps.isoMin - 0.01 || v > caps.isoMax + 0.01 {
                out.append(String(format: "目标 ISO %.0f 超出 activeFormat 区间 [%.0f, %.0f]", v, caps.isoMin, caps.isoMax))
            }
        }
        if let s = preset.shutter.seconds, preset.shutter.mode == "manual" {
            if s < caps.shutterMinSeconds * 0.999 || s > caps.shutterMaxSeconds * 1.001 {
                out.append(String(format: "目标快门 %.5fs 超出 activeFormat 区间 [%.5fs, %.5fs]",
                                  s, caps.shutterMinSeconds, caps.shutterMaxSeconds))
            }
        }
        return out
    }
}

// MARK: - 预设库读取

final class PresetStore {
    let file: PresetFile
    let corePresets: [Preset]
    let optionalPresets: [Preset]
    let allPresets: [Preset]

    init() throws {
        guard let url = Bundle.main.url(forResource: "presets_13pm_v0.1", withExtension: "json")
                ?? Bundle.main.url(forResource: "presets_13pm_v0.1", withExtension: "json", subdirectory: "Resources") else {
            throw NSError(domain: "PresetStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "找不到 presets_13pm_v0.1.json，请确认它已加入 Resources 并进入 Copy Bundle Resources"])
        }
        let data = try Data(contentsOf: url)
        self.file = try JSONDecoder().decode(PresetFile.self, from: data)
        let sorted = file.presets.sorted { $0.priority < $1.priority }
        self.corePresets = sorted.filter { !$0.isOptional }
        self.optionalPresets = sorted.filter { $0.isOptional }
        self.allPresets = sorted
    }

    func preset(id: String) -> Preset? {
        allPresets.first { $0.id == id }
    }
}
