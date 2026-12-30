import Foundation

/// 本地标定日志：每次拍摄追加一行 CSV，不联网、不上传。
/// 路径：Documents/calibration_13pm.csv（可通过 iOS 文件 App 在本机「我的 iPhone」中导出）
final class CalibrationLog {
    static let shared = CalibrationLog()

    private let fileName = "calibration_13pm.csv"
    /// 逐列只追加在末尾，兼容已生成的旧 CSV（读端按列号取值，多出的列忽略即可）。
    /// v0.11.16 新增 render_path / focus_m / tap_x / tap_y；
    /// v0.11.17 新增 subject_count / tapped_subject（分主体识别了几个人/物、点按是否命中）；
    /// v0.11.21 新增 seg_coverage / seg_tap_coverage / seg_source
    /// （保留区占画面比例、点中实例占比、结果来源 —— 用于定位人像分割误检）；
    /// v0.11.23 新增 wb_target_kelvin / wb_current_kelvin
    /// （软件色温校正的目标值与拍摄瞬间实测值 —— 用于确认校色真的按设计生效）；
    /// v0.12.0 新增 exposure_locked
    /// （1=ISO/快门真被锁死可复现，0=退回自动 —— 标准化摄影的核心指标）。
    private let header = "timestamp,preset_id,preset_name,device_model,ios_version,lens,actual_iso,actual_shutter_s,actual_wb_kelvin,ev_bias,user_ev_delta,quality,proraw,fallback_reason,user_rating,deleted,zoom_factor,render_path,focus_m,tap_x,tap_y,subject_count,tapped_subject,seg_coverage,seg_tap_coverage,seg_source,wb_target_kelvin,wb_current_kelvin,exposure_locked,diag_preview,diag_photo\n"

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent(fileName)
    }

    func append(_ r: CaptureRecord) {
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try? header.write(to: fileURL, atomically: true, encoding: .utf8)
        } else {
            migrateIfNeeded()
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
            String(format: "%.2f", r.zoomFactor),
            r.renderPath,
            String(format: "%.2f", r.renderFocusMeters),
            String(format: "%.3f", r.tapNormX),
            String(format: "%.3f", r.tapNormY),
            String(r.subjectCount),
            r.tappedSubject ? "1" : "0",
            String(format: "%.3f", r.segCoverage),
            String(format: "%.3f", r.segTapCoverage),
            r.segSource,
            String(format: "%.0f", r.wbTargetKelvin),
            String(format: "%.0f", r.wbCurrentKelvin),
            String(r.exposureLocked),
            r.diagPreview,
            r.diagPhoto
        ].map(Self.escape).joined(separator: ",") + "\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        }
    }

    /// 旧版 CSV（17 列及更早）升级到当前列数：给每行尾部补齐默认值，并换上新的表头。
    /// 只在首次 append 时检查一次，避免每拍都读全文件。
    private var didMigrate = false
    private func migrateIfNeeded() {
        guard !didMigrate else { return }
        didMigrate = true
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let firstLine = lines.first, !firstLine.isEmpty else { return }
        let headerLine = header.trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = headerLine.split(separator: ",").count
        // v0.11.17：不能再用「包含 render_path」判断是否已迁移——0.11.16 的 CSV
        // 已经有这一列，但列数只有 21，而新行要写 23 列。必须按列数比对，
        // 否则新数据会写到旧表头之外，整张表错位。
        guard parseCSVLine(firstLine).count < expected else { return }
        var out: [String] = [headerLine]
        for (i, line) in lines.enumerated() where i > 0 {
            if line.isEmpty { continue }
            var cols = parseCSVLine(line)
            while cols.count < expected { cols.append("-") }
            out.append(cols.map(Self.escape).joined(separator: ","))
        }
        try? (out.joined(separator: "\n") + "\n").write(to: fileURL, atomically: true, encoding: .utf8)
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
