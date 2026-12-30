import Foundation

/// v0.18.0：本地曝光诊断（只追加，不联网）。
/// 记录 AE 收敛时的真实 ISO/快门，以及锁定后的 ISO/快门，
/// 用于验证「等亮度换算」是否让取景与成片在同一曝光值上。
enum ExposureProbe {
    static func record(phase: String, preset: String,
                       aeISO: Float, aeShutter: Double,
                       lockedISO: Float, lockedShutter: Double,
                       note: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let line = "\(fmt.string(from: Date())) | \(phase) | \(preset) | "
            + "aeISO=\(Int(aeISO)) aeShutter=\(String(format: "%.5f", aeShutter)) | "
            + "lockISO=\(Int(lockedISO)) lockShutter=\(String(format: "%.5f", lockedShutter)) | \(note)\n"
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("exposure_probe.txt")
        guard let data = line.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            h.seekToEndOfFile()
            h.write(data)
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
