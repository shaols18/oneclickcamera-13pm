import AVFoundation
import Foundation
import UIKit

/// v0.11.22 一次性设备能力探测。
///
/// 目的：把「改用虚拟多摄能否同时保住专业参数」从推测变成确定答案。
///
/// 背景：当前主摄是 `.builtInWideAngleCamera`（单颗物理镜头）。
/// Apple 要求深度采集必须用 `.builtInDualCamera` / `.builtInTripleCamera`
/// 这类虚拟融合设备，因此单颗广角下 `photo.depthData` 恒为 nil，
/// 人像虚化只能靠语义分割"猜"，没有真实距离层次。
///
/// 关键疑问：虚拟多摄能否同时支持
///  · `isDepthDataDeliverySupported`（拿真深度图）
///  · `isLockingWhiteBalanceWithCustomDeviceGainsSupported`（锁定固定色温，我们的专业参数依赖它）
/// 这两件事此前只是根据文档推测，必须在真机上实测。
///
/// 探测结果写入 `Documents/device_caps.txt`，可用 `pymobiledevice3 apps pull` 取回。
/// 只在 DEBUG 或首次启动时执行，不影响正常拍照流程。
///
/// 注意：`probe()` 里会创建 AVCaptureSession 与 AVCaptureDeviceInput，
/// 这些类型在 Swift 6 并发模型下不是 Sendable，因此整段探测刻意串行地跑在
/// 单一后台队列里（从不跨队列共享实例），避免并发检查与真实竞争。
enum DeviceCapabilityProbe {

    private static let fileName = "device_caps.txt"
    private static let flagKey = "capsProbeVersion"

    /// 每个版本探测一次即可（结果不会变）。用 flag 避免每次启动都跑。
    ///
    /// 放到后台队列：要为 6 种设备各建一个 AVCaptureSession 并配 input/output，
    /// 在启动时同步跑会明显拖慢首帧，用户会看到黑屏。探测只写文件，不需要界面。
    static func runOnceIfNeeded() {
        let done = UserDefaults.standard.integer(forKey: flagKey)
        guard done < 1 else { return }
        UserDefaults.standard.set(1, forKey: flagKey)
        DispatchQueue.global(qos: .utility).async {
            let text = probe()
            write(text)
        }
    }

    static func probe() -> String {
        var out: [String] = []
        func line(_ s: String) { out.append(s) }

        line("=== DeviceCapabilityProbe v1 ===")
        line("date: \(ISO8601DateFormatter().string(from: Date()))")
        line("system: \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
        line("model: \(UIDevice.current.model)  name: \(UIDevice.current.name)")
        line("")

        // 要探测的全部设备类型：实体镜头 + 虚拟融合设备 + 双摄
        let types: [(String, AVCaptureDevice.DeviceType)] = [
            ("builtInWideAngleCamera", .builtInWideAngleCamera),
            ("builtInUltraWideCamera", .builtInUltraWideCamera),
            ("builtInTelephotoCamera", .builtInTelephotoCamera),
            ("builtInDualCamera", .builtInDualCamera),
            ("builtInDualWideCamera", .builtInDualWideCamera),
            ("builtInTripleCamera", .builtInTripleCamera)
        ]

        line("--- 可用设备 (back) ---")
        for (name, t) in types {
            let d = AVCaptureDevice.default(t, for: .video, position: .back)
            line("\(name): \(d == nil ? "不存在" : "存在")")
            guard let dev = d else { continue }

            let fmt = dev.activeFormat
            line("    activeFormat: \(fmt.formatDescription)")
            line("    dimensions: \(CMVideoFormatDescriptionGetDimensions(fmt.formatDescription))")
            line("    videoMaxZoom: \(dev.maxAvailableVideoZoomFactor)  videoMinZoom: \(dev.minAvailableVideoZoomFactor)")
            line("    minISO: \(fmt.minISO)  maxISO: \(fmt.maxISO)")
            line("    whiteBalanceModeSupported(.locked): \(dev.isWhiteBalanceModeSupported(.locked))")
            line("    isLockingWhiteBalanceWithCustomDeviceGainsSupported: \(dev.isLockingWhiteBalanceWithCustomDeviceGainsSupported)")
            line("    exposureModeSupported(.custom): \(dev.isExposureModeSupported(.custom))")
            line("    isFocusModeSupported(.locked): \(dev.isFocusModeSupported(.locked))")
            line("")
        }

        // 真正的决定性测试：为每种设备建一个探测会话，
        // 加上 AVCapturePhotoOutput 后直接问它支不支持深度投递。
        // 这比查文档可靠——同型号设备在不同 iOS 版本上行为也会变。
        line("--- 深度能力实测（建会话后询问 photoOutput）---")
        for (name, t) in types {
            guard let dev = AVCaptureDevice.default(t, for: .video, position: .back) else { continue }
            let session = AVCaptureSession()
            session.beginConfiguration()
            session.sessionPreset = .photo
            var depthSupported = false
            var matteSupported = false
            var errNote = ""
            do {
                let input = try AVCaptureDeviceInput(device: dev)
                if session.canAddInput(input) {
                    session.addInput(input)
                    let output = AVCapturePhotoOutput()
                    if session.canAddOutput(output) {
                        session.addOutput(output)
                        depthSupported = output.isDepthDataDeliverySupported
                        matteSupported = output.isPortraitEffectsMatteDeliverySupported
                    } else {
                        errNote = "无法添加 photoOutput"
                    }
                } else {
                    errNote = "无法添加 input"
                }
            } catch {
                errNote = "input 异常: \(error.localizedDescription)"
            }
            session.commitConfiguration()
            line("\(name): depth=\(depthSupported ? "支持" : "不支持")  matte=\(matteSupported ? "支持" : "不支持")  \(errNote)")
        }

        line("")
        line("--- 结论建议 ---")
        line("若 builtInDualWideCamera 的 depth=支持 且 customWB=支持，")
        line("则可以同时拿到真深度图与固定色温专业参数，虚化可接近原生。")
        line("若 customWB 为 false，则需按场景分流：虚化场景用虚拟多摄，控光场景用单颗广角。")

        return out.joined(separator: "\n")
    }

    private static func write(_ text: String) {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent(fileName)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}
