import AVFoundation
import UIKit

/// v0.15.0 量测专用：只记录真实几何与变焦数值，绝不修改取景/拍摄行为。
/// 输出 Documents/geometry_probe.txt（打开 App 即写），并把同一份快照附到 CSV 末尾两列。
/// 定位「取景框与成片约 2 倍不一致」后，整个文件可一次性删除回退。
@MainActor
enum GeometryProbe {
    static var lastPreviewText: String = "-"
    private static var lastWriteTime: Date = .distantPast

    private static var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("geometry_probe.txt")
    }

    private static func n(_ v: CGFloat) -> String { String(format: "%.2f", v) }
    private static func rect(_ r: CGRect) -> String {
        "\(n(r.origin.x))/\(n(r.origin.y))/\(n(r.size.width))/\(n(r.size.height))"
    }
    private static func size(_ s: CGSize) -> String { "\(n(s.width))x\(n(s.height))" }
    private static func pt(_ p: CGPoint) -> String { "\(n(p.x))/\(n(p.y))" }

    static func record(clipping: PreviewClippingView, geom: CameraGeometry) {
        guard let camera = RotationBridge.shared.camera else { return }
        let pl = camera.previewLayer
        let bl = camera.backdropLayer
        let dev = camera.videoDeviceForProbe
        var parts: [String] = []

        let scr = UIScreen.main.bounds
        parts.append("screen=\(size(scr.size))@\(n(UIScreen.main.scale))")
        parts.append("clipping=\(size(clipping.bounds.size))")
        parts.append("spin_bounds=\(size(clipping.spinView.bounds.size)) spin_center=\(pt(clipping.spinView.center))")
        parts.append("pl_frame=\(rect(pl.frame)) pl_bounds=\(size(pl.bounds.size))")
        parts.append("pl_anchor=\(pt(pl.anchorPoint)) pl_pos=\(pt(pl.position))")
        parts.append("pl_gravity=\(pl.videoGravity.rawValue)")
        if let win = clipping.window {
            parts.append("pl_in_window=\(rect(pl.convert(pl.bounds, to: win.layer)))")
            parts.append("spin_in_window=\(rect(clipping.spinView.layer.convert(clipping.spinView.layer.bounds, to: win.layer)))")
        }
        if let conn = pl.connection {
            if #available(iOS 17.0, *) { parts.append("pl_rot=\(conn.videoRotationAngle)") }
            parts.append("pl_ori=\(conn.videoOrientation.rawValue)")
            parts.append("pl_active=\(conn.isActive)")
        }
        parts.append("bl_frame=\(rect(bl.frame))")
        if let win = clipping.window {
            parts.append("bl_in_window=\(rect(bl.convert(bl.bounds, to: win.layer)))")
        }
        parts.append("geom_crop=\(rect(geom.cropRect))")
        parts.append("geom_fill=\(rect(geom.previewFillRect))")
        parts.append("aspect=\(geom.aspect.rawValue) isLand=\(geom.isLandscape) sensorPort=\(geom.sensorIsPortrait)")
        parts.append("quarter=\(RotationBridge.shared.targetQuarter) capAngle=\(camera.captureRotationAngle)")
        if let dev {
            parts.append("zoom=\(n(dev.videoZoomFactor)) minZ=\(n(dev.minAvailableVideoZoomFactor)) maxZ=\(n(dev.maxAvailableVideoZoomFactor))")
            let d = dev.activeFormat.formatDescription.dimensions
            parts.append("activeFmt=\(d.width)x\(d.height)")
            parts.append("devType=\(dev.deviceType.rawValue)")
        }
        parts.append("ts=\(ISO8601DateFormatter().string(from: Date()))")

        let line = parts.joined(separator: " | ")
        lastPreviewText = line
        let now = Date()
        guard now.timeIntervalSince(lastWriteTime) > 1.0 else { return }
        lastWriteTime = now
        let text = line + "\n"
        if FileManager.default.fileExists(atPath: fileURL.path),
           let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
        } else {
            try? text.write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }

    static func photoText(photo: AVCapturePhoto, rawData: Data, outData: Data,
                          aspect: PhotoAspect, isLandscape: Bool) -> String {
        var parts: [String] = []
        let rawImage = UIImage(data: rawData)
        let outImage = UIImage(data: outData)
        if let im = rawImage {
            parts.append("raw_img=\(size(im.size))")
            let geo = CameraGeometry(viewSize: CGSize(width: 1000, height: 1000),
                                     aspect: aspect, isLandscape: isLandscape)
            parts.append("used_crop=\(rect(geo.cropRect(inImageSize: im.size)))")
        }
        if let im = outImage { parts.append("out_img=\(size(im.size))") }
        parts.append("orientation=\(photo.metadata["Orientation"] ?? "-")")
        parts.append("isRaw=\(photo.isRawPhoto)")
        parts.append("photoRot=\(photo.metadata["Orientation"] ?? "-")")
        return parts.joined(separator: " | ")
    }
}
