import Foundation

/// 本地标定日志：每次拍摄追加一行 CSV，不联网、不上传。
/// 路径：Documents/calibration_13pm.csv（可通过 iOS 文件 App 在本机「我的 iPhone」中导出）
final class CalibrationLog {
    static let shared = CalibrationLog()

    private let fileName = "calibration_13pm.csv"
    /// zoom_factor 追加在末列，兼容上一版已生成的 16 列 CSV。
    private let header = "timestamp,preset_id,preset_name,device_model,ios_version,lens,actual_iso,actual_shutter_s,actual_wb_kelvin,ev_bias,user_ev_delta,quality,proraw,fallback_reason,user_rating,deleted,zoom_factor\n"

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent(fileName)
    }

    func append(_ r: CaptureRecord) {
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try? header.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        let line = [
            r.timestamp, r.presetID, r.presetName, r.deviceModel, r.iosVersion, r.lens,
            String(format: "%.0f", r.actualISO),
            String(format: "%.6f", r.actualShutterSeconds),
            String(format: "%.0f", r.actualWBKelvin),
            String(format: "%.2f", r.evBias),
            String(format: "%.2f", r.userEVDelta),
            r.qualityPrioritization,
            r.proRAW ? "1" : "0",
            r.fallbackReason,
            "", "",
            String(format: "%.2f", r.zoomFactor)
        ].map(Self.escape).joined(separator: ",") + "\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        }
    }

    /// 给最后一条记录补评分或删片标记（1~5 星；deleted=true 表示废片）
    func markLast(rating: Int? = nil, deleted: Bool? = nil) {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        var lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2 else { return }
        var cols = parseCSVLine(lines[lines.count - 1])
        guard cols.count >= 16 else { return }
        if let rating = rating { cols[14] = String(rating) }
        if let deleted = deleted { cols[15] = deleted ? "1" : "0" }
        lines[lines.count - 1] = cols.map(Self.escape).joined(separator: ",")
        try? lines.joined(separator: "\n").write(to: fileURL, atomically: true, encoding: .utf8)
    }

    /// 处理引号内的逗号与双引号转义，避免 fallback_reason 中的逗号把列打乱。
    private func parseCSVLine(_ line: String) -> [String] {
        var cols: [String] = []
        var cur = ""
        var inQuotes = false
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        cur.append("\"")
                        i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    cur.append(c)
                }
            } else {
                if c == "\"" {
                    inQuotes = true
                } else if c == "," {
                    cols.append(cur)
                    cur = ""
                } else {
                    cur.append(c)
                }
            }
            i += 1
        }
        cols.append(cur)
        return cols
    }

    private static func escape(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }
}
