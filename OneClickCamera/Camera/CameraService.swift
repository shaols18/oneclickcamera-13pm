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
    let zoomFactor: Float
    // v0.11.16 一次性诊断字段：人像出片实际走的路径与点按位置。
    // 只写本地 Documents/calibration_13pm.csv，不联网。
    var renderPath: String = "-"        // person/object/person-all/... / matte / depth / none / -
    var renderFocusMeters: Float = 0    // 本次实际使用的焦点距离（米）
    var tapNormX: Float = -1            // 点按位置（显示归一化，左上原点）；-1 = 未点按
    var tapNormY: Float = -1
    /// v0.11.17：画面里识别到几个主体；0 = 未识别/不适用
    var subjectCount: Int = 0
    /// v0.11.17：点按是否命中主体；false = 点在背景，本次未虚化
    var tappedSubject: Bool = true
    /// v0.11.21 诊断：保留区域占画面比例、点中实例占比、结果来源。
    /// 拍杯子那次 path=person 却糊不干净，就是靠这三个值定位到"人像分割误检"。
    var segCoverage: Float = -1
    var segTapCoverage: Float = -1
    var segSource: String = "-"
    /// v0.11.23 诊断：软件色温校正是否真的执行了。
    /// 只写 `target > 1000` 不代表生效——若 current 读不到会退回 5500K 参考，
    /// 实际偏移量与预期不同。记下两端值才能判断校色是否按设计工作。
    var wbTargetKelvin: Float = -1
    var wbCurrentKelvin: Float = -1
    /// v0.12.0：「标准化摄影」的核心指标。
    /// 1 = 本次拍摄 ISO/快门按预设真正锁死（参数可复现）；
    /// 0 = 该镜头不支持手动曝光或参数越界，退回了自动（不可复现）。
    /// 没有这一列，就无法证明"同场景两次拍摄参数一致"。
    var exposureLocked: Int = -1
}

// MARK: - 画幅

enum PhotoAspect: String, CaseIterable, Identifiable {
    case fourThree = "4:3"
    case square = "1:1"
    case sixteenNine = "16:9"
    var id: String { rawValue }
    var ratio: CGFloat {
        switch self {
        case .fourThree: return 4.0 / 3.0
        case .square: return 1.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }
}

// MARK: - 对焦/曝光锁定状态

enum FocusLockState: String {
    case auto = "自动"
    case focused = "点按对焦"
    case locked = "曝光/自动锁定"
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
        var datas: [Data] = []
        var grayThumbs: [[UInt8]] = []
        var flashMode: AVCaptureDevice.FlashMode = .off
    }
    private var pendingSettings: [Int64: PendingShot] = [:]

    let previewLayer = AVCaptureVideoPreviewLayer()
    /// 画幅外压暗背景：与主预览共享同一 session，铺满整屏后压暗，
    /// 让 4:3 非成片区的上下（横屏左右）黑条显示「被压暗的真实画面」而非死黑。
    let backdropLayer = AVCaptureVideoPreviewLayer()

    @Published private(set) var isRunning = false
    @Published private(set) var activeLens: LensKey = .wide
    /// v0.11.23：当前是否在用双摄虚拟设备（能拿深度图）。
    /// false 表示回退到单颗广角，此时虚化靠纯语义分割、色温由硬件精确指定。
    @Published private(set) var isUsingDualCamera = false
    /// v0.12.0：本次拍摄的曝光是否真的被锁死（ISO/快门按预设固定，而非自动）。
    /// 「标准化摄影」的核心指标：true = 参数可复现，false = 该场景退回了自动。
    @Published private(set) var lastExposureLocked = false
    /// 双摄虚拟设备上 videoZoomFactor = 1.0 对应的实际等效倍率。
    /// builtInDualCamera 为 1.0；builtInDualWideCamera 为 0.5（最宽组件是超广角）。
    private var dualBaseZoom: CGFloat = 1.0
    @Published private(set) var activePreset: Preset?
    @Published private(set) var statusText = "准备中…"
    @Published private(set) var lastWarnings: [String] = []
    @Published private(set) var lastApplied: AppliedExposure?
    @Published private(set) var lastCapturedRecord: CaptureRecord?
    @Published private(set) var lastCapturedImage: UIImage?
    /// 本次成片在系统相册里的 `PHAsset.localIdentifier`（v0.12.1）。
    /// 用户要求「不需要的可以删除」，而删除相册照片只能靠这个标识，
    /// 它只能在保存那一刻从 `placeholderForCreatedAsset` 取到，事后反查不可靠。
    @Published private(set) var lastCapturedAssetID: String?
    /// 本次成片的原始 JPEG 字节（v0.12.1）。不发布给 UI，只用于「再保存一次」时
    /// 避免把已解码的 UIImage 重新编码 —— 那样会掉一次画质，而用户做的是标准化摄影，
    /// 画质是不该被顺手折损的东西。
    private var lastCapturedData: Data?

    // 原生相机手感状态
    @Published private(set) var displayZoom: CGFloat = 1.0     // 等效倍率：0.5 / 1 / 3 起
    @Published private(set) var focusLockState: FocusLockState = .auto
    @Published private(set) var focusIndicator: CGPoint?        // 取景层归一化坐标 (0..1)
    @Published private(set) var countdown: Int?
    @Published private(set) var isBursting = false
    @Published var flashMode: AVCaptureDevice.FlashMode = .off
    @Published var timerSeconds = 0                             // 0 / 3 / 10
    @Published var aspectRatio: PhotoAspect = .fourThree
    /// 方向状态的唯一真相源：角度、横竖屏、传感器形状、刘海侧在同一帧一次发布
    struct OrientationState: Equatable {
        let previewAngle: CGFloat
        let captureAngle: CGFloat
        let isLandscape: Bool
        let sensorIsPortrait: Bool
        let notchOnRight: Bool

        static let portrait = OrientationState(previewAngle: 90, captureAngle: 90,
                                               isLandscape: false, sensorIsPortrait: true,
                                               notchOnRight: false)
    }

    @Published private(set) var orientation = OrientationState.portrait
    var isLandscape: Bool { orientation.isLandscape }
    var previewIsPortrait: Bool { orientation.sensorIsPortrait }
    var videoRotationAngle: CGFloat { orientation.previewAngle }
    var captureRotationAngle: CGFloat { orientation.captureAngle }
    @Published var volumeKeyShutter = false
    @Published var nightStackOverride: Int? = nil   // nil = 跟随场景；1/3/5 = 手动指定降噪帧数

    // 人像景深与美颜
    @Published var portraitBlur: PortraitBlurLevel = .medium
    @Published var beautyStrength: Double = 0.3
    @Published private(set) var lastPortraitSource: PortraitSource?
    @Published private(set) var isPortraitRendering = false

    private var hasManualFocusPoint = false
    /// v0.11.16：用户最近一次点按的对焦位置（显示归一化坐标，左上原点）。
    /// 人像虚化据此定焦——「我点的地方清晰」必须来自这个点，而不是画面正中或人脸框。
    private var tappedFocusPoint: CGPoint?
    private var lastEVDelta: Double = 0
    private var volumeObservation: NSKeyValueObservation?
    private var lastVolume: Float = 0
    private var lastVolumeShutterTime: Date = .distantPast
    private var burstRemaining = 0
    private var timerWorkItem: DispatchWorkItem?
    private var focusIndicatorResetWorkItem: DispatchWorkItem?
    private var presetWarnings: [String] = []
    private var restoreAutoExposureAfterCapture = false

    struct AppliedExposure {
        let iso: Double
        let shutterSeconds: Double
        let wbKelvin: Double
        let evBias: Double
        let quality: String
    }

    private static func normalizeAngle(_ a: CGFloat) -> CGFloat {
        let r = ((a.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        switch r {
        case 45..<135:  return 90
        case 135..<225: return 180
        case 225..<315: return 270
        default:        return 0
        }
    }

    private func videoOrientation(for angle: CGFloat) -> AVCaptureVideoOrientation {
        switch angle {
        case 0:   return .landscapeRight
        case 180: return .landscapeLeft
        case 270: return .portraitUpsideDown
        default:  return .portrait
        }
    }

    private func setConnectionAngle(_ conn: AVCaptureConnection?, angle: CGFloat) {
        guard let conn else { return }
        if #available(iOS 17.0, *), conn.isVideoRotationAngleSupported(angle) {
            conn.videoRotationAngle = angle
        } else {
            conn.videoOrientation = videoOrientation(for: angle)
        }
    }

    /// v0.11.3：窗口锁定竖屏，预览连接角恒为 90°、全程零切换；
    /// 连续旋转由预览容器 transform = -phi 完成，彻底消除切片抖动。
    /// 启动、切换镜头、上窗后都要重设（连接会重建）。
    func configureRotation() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setConnectionAngle(previewLayer.connection, angle: 90)
        setConnectionAngle(backdropLayer.connection, angle: 90)
        applyCaptureRotation(captureRotationAngle)
        CATransaction.commit()
    }

    /// 竖屏锁定窗口的预览连接角必须恒为 90°（WWDC23 10106）。
    /// iOS 在机身转向时可能把它重置为 RotationCoordinator 的姿态角（0/90/180/270），
    /// 与窗口合成二次叠加后横持景物会歪 90°；逐帧核对并即时拉回，
    /// 已是 90° 时只读不写，不影响逐帧性能。
    func enforcePreviewAngle() {
        var needsCommit = false
        for conn in [previewLayer.connection, backdropLayer.connection].compactMap({ $0 }) {
            if #available(iOS 17.0, *) {
                guard conn.isVideoRotationAngleSupported(90) else { continue }
                if conn.videoRotationAngle != 90 {
                    if !needsCommit {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        needsCommit = true
                    }
                    conn.videoRotationAngle = 90
                }
            } else if conn.isVideoOrientationSupported, conn.videoOrientation != .portrait {
                if !needsCommit {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    needsCommit = true
                }
                conn.videoOrientation = .portrait
            }
        }
        if needsCommit { CATransaction.commit() }
    }

    /// 拍照角由 CoreMotion 的物理方向独立驱动（预览角保持 90° 不变）。
    /// 只在 90° 象限吸附时调用，因此不会逐帧触发 SwiftUI 重绘。
    func setPhysicalCaptureAngle(_ angle: CGFloat, isLandscape: Bool) {
        let c = Self.normalizeAngle(angle)
        let state = OrientationState(
            previewAngle: 90,
            captureAngle: c,
            isLandscape: isLandscape,
            sensorIsPortrait: true,
            notchOnRight: false
        )
        guard orientation != state else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyCaptureRotation(c)
        orientation = state
        CATransaction.commit()
    }

    private func applyCaptureRotation(_ angle: CGFloat) {
        setConnectionAngle(photoOutput.connection(with: .video), angle: Self.normalizeAngle(angle))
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
            backdropLayer.session = session
            backdropLayer.videoGravity = .resizeAspectFill
            await startRunning()
            configureRotation()
            setupVolumeKeyShutter()
            statusText = "就绪"
        } catch {
            statusText = "相机初始化失败：\(error.localizedDescription)"
        }
    }

    private func configureSession() throws {
        session.beginConfiguration()
        session.sessionPreset = .photo

        // v0.12.0：主摄回到单颗实体广角，彻底放弃虚拟多摄。
        //
        // 为什么撤掉 0.11.23/0.11.24 的双摄方案：
        //
        // 双摄虚拟设备（builtInDualCamera / builtInDualWideCamera）唯一的好处是
        // 能采深度图，用来做背景虚化。但虚化已决定不做——iPhone 原生的计算摄影
        // 追不上，用户用原生相机更省事。既然不要深度，双摄就只剩坏处：
        //
        //  · 虚拟设备不支持 .custom 曝光模式（能力探测实测），
        //    而"标准化摄影"的核心就是锁死 ISO 与快门。用双摄就锁不住，自相矛盾。
        //  · 虚拟设备不支持自定义白平衡增益（customWB=false），
        //    而场景预设需要精确色温（如钨丝灯 3200K）。
        //  · 双摄的 videoZoomFactor 是数码变焦，与"切换实体镜头"是两套模型。
        //    两套并存会让按钮高亮（依赖 activeLens）、倍率读数、画幅几何
        //    互相打架——0.11.23/0.11.24 两版变焦"点了没反应"就是这么来的。
        //  · 双摄还会改变画幅基准，进一步搅乱取景与成片的一致性。
        //
        // 所以回到 LensKey.avDeviceType 原本的设计（它的注释早就写明"绝不可使用"
        // 虚拟设备）：三颗实体镜头各司其职，变焦 = 真换镜头，曝光与白平衡可锁。
        let device: AVCaptureDevice
        if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) {
            device = wide
        } else {
            session.commitConfiguration()
            throw NSError(domain: "CameraService", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "找不到可用的后置摄像头"])
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw NSError(domain: "CameraService", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "无法添加视频输入"])
        }
        session.addInput(input)
        videoInput = input
        activeLens = .wide
        displayZoom = 1.0

        guard session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            throw NSError(domain: "CameraService", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "无法添加照片输出"])
        }
        session.addOutput(photoOutput)

        syncPortraitDelivery()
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
        configureRotation()  // 连接通常要等 startRunning 后才可用
    }

    func stopRunning() {
        DispatchQueue.global(qos: .utility).async {
            if self.session.isRunning { self.session.stopRunning() }
        }
        isRunning = false
    }

    // MARK: 镜头切换（只用实体镜头）

    /// 换镜头或会话重建后同步深度与人像效果 matte 的交付能力。
    /// 两者都只在支持该格式的实体镜头上启用，避免静默丢失深度图。
    private func syncPortraitDelivery() {
        let depthOK = photoOutput.isDepthDataDeliverySupported
        photoOutput.isDepthDataDeliveryEnabled = depthOK
        photoOutput.isPortraitEffectsMatteDeliveryEnabled =
            depthOK && photoOutput.isPortraitEffectsMatteDeliverySupported
    }

    func switchLens(_ key: LensKey, targetZoom: CGFloat = 1.0) -> Bool {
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
                if let old = videoInput { session.addInput(old) }
                statusText = "\(key.label) 无法接入会话"
                return false
            }
            session.addInput(input)
            videoInput = input
            activeLens = key
            setZoomInternal(targetZoom, device: device)
            syncPortraitDelivery()  // 新镜头的深度/matte 支持可能不同
            configureRotation()  // 换镜头后连接重建，需重设固定连接角
            return true
        } catch {
            if let old = videoInput { session.addInput(old) }
            statusText = "\(key.label) 切换失败：\(error.localizedDescription)"
            return false
        }
    }

    // MARK: 连续变焦（同镜头 videoZoomFactor + 跨档切实体镜头）

    /// 每颗实体镜头内部允许的变焦区间（相对该镜头，避免无限数码变焦）
    private func internalZoomLimit(for key: LensKey, device: AVCaptureDevice) -> CGFloat {
        let hwMax = CGFloat(device.maxAvailableVideoZoomFactor)
        let hwMin = CGFloat(device.minAvailableVideoZoomFactor)
        // v0.11.24：双摄上限必须按「等效倍率反算成 factor」，不能直接乘基准。
        //
        // 这里的返回值是 videoZoomFactor 的上限，而 setZoomInternal 传进来的是
        // 已经除过基准的 rawFactor，两端必须用同一套单位。
        // 想要等效 3x：
        //   DualWide（基准 0.5）→ 3.0 / 0.5 = 6.0
        //   Dual    （基准 1.0）→ 3.0 / 1.0 = 3.0
        // 上一版写成 `3.0 * dualBaseZoom`（DualWide 得 1.5），会把 3x 预设
        // 静默夹成 0.75x —— 那正是「变焦点了没反应」的另一个来源。
        if isUsingDualCamera {
            return min(max(3.0 / max(dualBaseZoom, 0.01), hwMin), hwMax)
        }
        let softMax: CGFloat
        switch key {
        case .ultrawide: softMax = 2.0   // 0.5x -> 1.0x 等效
        case .wide:      softMax = 2.0   // 1x -> 2x 等效
        case .telephoto: softMax = 2.0   // 3x -> 6x 等效（硬上限）
        }
        return min(max(softMax, hwMin), hwMax)
    }

    private func setZoomInternal(_ factor: CGFloat, device: AVCaptureDevice) {
        // v0.11.24：双摄的下限按 dualBaseZoom 归一，而不是直接用
        // minAvailableVideoZoomFactor。
        //
        // 实测：builtInDualWideCamera 的 minAvailableVideoZoomFactor 报 1.0，
        // 但它的 factor 1.0 实际就是超广角 0.5x。若照抄 1.0 当下限，
        // 请求 0.5x（factor 1.0）本身没问题，但只要有人传更小的值就会被夹住，
        // 且上下限单位不一致容易产生 off-by-2x 的错误。这里统一用基准归一：
        //   DualWide 合法因子区间 = [1.0, 6.0]（0.5x ~ 3x）
        //   Dual     合法因子区间 = [1.0, 3.0]（1x ~ 3x）
        let hwLo = CGFloat(device.minAvailableVideoZoomFactor)
        let lo = isUsingDualCamera ? max(hwLo, 1.0) : hwLo
        let hi = internalZoomLimit(for: activeLens, device: device)
        let clamped = min(max(factor, lo), max(lo, hi))
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = clamped
            device.unlockForConfiguration()
        } catch {
            statusText = "变焦设置失败：\(error.localizedDescription)"
        }
        zoomFactorDidChange(clamped, device: device)
    }

    /// 期望的「等效倍率」换算成该设备可直接赋值的 videoZoomFactor。
    ///
    /// 单摄时因子 1.0 = 该镜头原生档，换算由调用方按 0.5/1/3 基准处理；
    /// 双摄时因子 1.0 = 最宽组件（DualWide 是超广角，Dual 是广角），
    /// 所以等效倍率必须除以 dualBaseZoom。
    private func deviceFactor(forDisplayZoom z: CGFloat) -> CGFloat {
        if isUsingDualCamera { return z / max(dualBaseZoom, 0.01) }
        return z
    }

    private func zoomFactorDidChange(_ rawFactor: CGFloat, device: AVCaptureDevice) {
        // v0.11.23：双摄虚拟设备的 videoZoomFactor 需乘 dualBaseZoom 才等于等效倍率
        // （builtInDualCamera 基准 1.0，builtInDualWideCamera 基准 0.5）。
        // 若不区分，退回 dualWide 时 0.5x 会显示成 0.25x，读数全错。
        if isUsingDualCamera {
            displayZoom = rawFactor * dualBaseZoom
            return
        }
        let base: CGFloat
        switch activeLens {
        case .ultrawide: base = 0.5
        case .wide:      base = 1.0
        case .telephoto: base = 3.0
        }
        displayZoom = base * rawFactor
    }

    /// 双摄虚拟设备当前**实际**在用的组成镜头（等效倍率意义上的描述）。
    ///
    /// 为什么需要：走双摄时 `activeLens` 恒为 `.wide`（我们不再 switchLens），
    /// 但用户看到的视野可能是超广角、广角或数码裁切。CSV 的 lens 列若照抄
    /// activeLens 会一律写 wide，事后无法判断「拍虚化那次到底是不是 1x 广角」——
    /// 而深度精度强依赖这一点。这里按等效倍率与各组成镜头原生档的比值判断。
    var effectiveLensDescription: String {
        guard isUsingDualCamera else { return activeLens.rawValue }
        let z = displayZoom
        if z < 0.95 { return "ultrawide" }
        if z < 2.2 { return "wide" }
        return "wide-digital"   // 超过 2x 由系统在广角上做数码裁切
    }

    /// 按"等效倍率"设置变焦；跨档时才拆装实体镜头，同镜头内只改 videoZoomFactor。
    func setDisplayZoom(_ target: CGFloat) {
        guard let device = videoInput?.device else { return }
        let t = min(max(target, 0.5), 6.0)

        // v0.11.23：用双摄时**绝不能再调 switchLens**。
        //
        // switchLens 会把设备换成单颗实体镜头（超广角/广角/长焦），
        // 一换就失去深度采集能力，虚化立刻退回纯语义分割——等于变焦一下
        // 就把刚修好的纵深虚化弄没了。双摄虚拟设备本身支持 0.5x~2x 连续变焦
        // （实测 videoMaxZoom = 123.75，minZoom = 1.0），
        // 所以在双摄会话内统一用 videoZoomFactor 完成全部倍率切换。
        //
        // 双摄的 videoZoomFactor 语义：元件基准见 dualBaseZoom。
        // 显示倍率 t 换算成 factor 要除以基准（t=1.0 → factor 1.0 或 2.0）。
        if isUsingDualCamera {
            setZoomInternal(deviceFactor(forDisplayZoom: t), device: device)
            // 显示实际镜头而不只是"双摄"，否则用户无法判断 1x 是否真的落在广角上
            // （深度精度依赖这一点）。数码裁切档单独标注，避免误以为还是光学。
            statusText = String(format: "%.1fx（%@·深度）", displayZoom, effectiveLensDescription)
            return
        }

        let wantedLens: LensKey
        let raw: CGFloat
        if t < 0.95 {
            wantedLens = .ultrawide
            raw = min(max(t / 0.5, 1.0), 2.0)
        } else if t < 2.2 {
            wantedLens = .wide
            raw = min(max(t, 1.0), 2.0)
        } else {
            wantedLens = .telephoto
            raw = min(max(t / 3.0, 1.0), 2.0)
        }

        if wantedLens != activeLens {
            if switchLens(wantedLens, targetZoom: raw), let p = activePreset {
                // 手动变焦后沿用当前场景参数，但不再被预设默认镜头拉回
                applyPreset(p, evDelta: lastEVDelta, respectPresetLens: false)
                statusText = String(format: "%.1fx（%@）", displayZoom, activeLens.label)
            }
        } else {
            setZoomInternal(raw, device: device)
        }
    }

    /// 双击快速切换：0.5x ↔ 1x（与原生相机一致）；当前在 1x 以上则回到 1x。
    func quickToggleZoom() {
        if displayZoom < 0.95 {
            setDisplayZoom(1.0)
        } else {
            setDisplayZoom(0.5)
        }
    }

    // MARK: 点按对焦 / 长按锁定 AE-AF

    /// devicePoint 由 AVCaptureVideoPreviewLayer.captureDevicePointConverted(fromLayerPoint:) 转换得到；
    /// indicatorAt 为整屏归一化坐标 (0..1)，只用于画黄色对焦框；
    /// subjectAt 为**取景框**归一化坐标 (0..1)，与成片像素一一对应，交给分割器判定主角。
    /// v0.11.17：这两个坐标以前共用一个值，导致分割器把整屏坐标当取景框坐标用而错位
    /// （取景框中心在屏幕上算出 0.464 而非 0.5），必须分开。
    func focus(at devicePoint: CGPoint, indicatorAt: CGPoint? = nil,
               subjectAt: CGPoint? = nil, evDelta: Double) {
        guard let device = videoInput?.device else { return }
        let p = CGPoint(x: min(max(devicePoint.x, 0.0), 1.0), y: min(max(devicePoint.y, 0.0), 1.0))
        do {
            try device.lockForConfiguration()
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = p
                if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = p
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
            }
            device.unlockForConfiguration()
        } catch {
            statusText = "对焦失败：\(error.localizedDescription)"
        }
        hasManualFocusPoint = true
        if let subject = subjectAt ?? indicatorAt {
            tappedFocusPoint = subject
        }
        focusLockState = .focused
        showFocusIndicator(indicatorAt ?? p)
        if let preset = activePreset {
            setLiveEV(evDelta, preset: preset)
        }
    }

    /// 长按锁定曝光与对焦；松手后保持，直到点按屏幕或切换场景。
    func lockExposureAndFocus(at devicePoint: CGPoint?, indicatorAt: CGPoint? = nil,
                              subjectAt: CGPoint? = nil) {
        guard let device = videoInput?.device else { return }
        do {
            try device.lockForConfiguration()
            if let point = devicePoint {
                let p = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = p }
                if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = p }
                hasManualFocusPoint = true
            }
            if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
            if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
            if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
            device.unlockForConfiguration()
        } catch {
            statusText = "锁定曝光失败：\(error.localizedDescription)"
        }
        if let subject = subjectAt ?? indicatorAt {
            tappedFocusPoint = subject
        }
        focusLockState = .locked
        if indicatorAt != nil || devicePoint != nil {
            showFocusIndicator(indicatorAt ?? devicePoint!)
        }
        statusText = "曝光/自动锁定（点按画面解除）"
    }

    func unlockExposureAndFocus(evDelta: Double) {
        guard let device = videoInput?.device else { return }
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            if let p = activePreset, p.wbKelvin.mode == "manual", let k = p.wbKelvin.value,
               device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                applyWhiteBalance(kelvin: Float(k), device: device)
            } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            device.unlockForConfiguration()
        } catch {}
        hasManualFocusPoint = false
        tappedFocusPoint = nil
        focusLockState = .auto
        focusIndicator = nil
        if let p = activePreset { setLiveEV(evDelta, preset: p) }
    }

    private func showFocusIndicator(_ point: CGPoint) {
        focusIndicator = point
        focusIndicatorResetWorkItem?.cancel()
        guard focusLockState != .locked else { return }
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.focusIndicator = nil }
        }
        focusIndicatorResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
    }

    /// 拖动对焦框旁的调亮滑条时刷新自动隐藏计时
    func keepFocusIndicatorVisible() {
        guard let pt = focusIndicator else { return }
        showFocusIndicator(pt)
    }

    /// 取景页 EV 快速微调：只改曝光补偿，不重设 exposureMode，避免打断 AE 收敛。
    func setLiveEV(_ delta: Double, preset: Preset) {
        lastEVDelta = delta
        guard let device = videoInput?.device else { return }
        let bias = Float(preset.evBias + delta)
        do {
            try device.lockForConfiguration()
            if !setExposureBiasIfSupported(bias, device: device) {
                lastWarnings = ["当前镜头不支持曝光补偿"]
            }
            device.unlockForConfiguration()
        } catch {}
    }

    // MARK: 能力读取

    var supportsDepthData: Bool { photoOutput.isDepthDataDeliverySupported }
    var supportsPortraitMatte: Bool {
        photoOutput.isDepthDataDeliveryEnabled &&
        photoOutput.isPortraitEffectsMatteDeliveryEnabled &&
        photoOutput.isPortraitEffectsMatteDeliverySupported
    }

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

    @discardableResult
    func applyPreset(_ preset: Preset, evDelta: Double = 0.0, respectPresetLens: Bool = true) -> [String] {
        activePreset = preset
        lastEVDelta = evDelta
        var warnings: [String] = []

        let wantedLens = respectPresetLens ? preset.defaultLens : activeLens
        if respectPresetLens {
            // 切换场景时恢复该镜头原生 1x 焦段；手动变焦则不覆盖
            displayZoom = wantedLens == .ultrawide ? 0.5 : (wantedLens == .telephoto ? 3.0 : 1.0)
            hasManualFocusPoint = false
            tappedFocusPoint = nil
            focusLockState = .auto
        }
        // v0.11.23：双摄模式下绝不 switchLens。
        // 换预设时只把倍率换算成双摄内部的 videoZoomFactor——
        // 一旦换成单颗实体镜头就失去深度图，纵深虚化当场失效。
        if isUsingDualCamera {
            if respectPresetLens, let device = videoInput?.device {
                // 预设要求的等效倍率（0.5 / 1 / 3）换算成双摄内部 videoZoomFactor
                // 时同样要除以基准倍率，统一走 deviceFactor，避免各处各写一套。
                setZoomInternal(deviceFactor(forDisplayZoom: displayZoom), device: device)
            }
        } else if activeLens != wantedLens {
            if !switchLens(wantedLens, targetZoom: 1.0) {
                warnings.append("\(wantedLens.label) 不可用，已沿用 \(activeLens.label)")
            }
        }
        guard let device = videoInput?.device, let caps = capabilities() else {
            lastWarnings = ["相机未就绪"]
            statusText = "相机未就绪"
            return lastWarnings
        }
        warnings.append(contentsOf: PresetValidation.issues(for: preset, caps: caps))
        // v0.11.18：删掉「不支持深度图采集，人像虚化将退化为原图」这条警告。
        // 虚化已改用语义分割，不再需要深度图；这条提示会在本机（单颗广角、
        // 无深度采集）永久误报「会退化」，让用户以为功能坏了。

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            let bias = Float(preset.evBias + evDelta)
            if preset.usesCustomExposure {
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                if !setExposureBiasIfSupported(bias, device: device) {
                    warnings.append("当前镜头不支持曝光补偿，已忽略 EV \(bias)")
                }
                let sampledISO = Self.clamp(device.iso, caps.isoMin, caps.isoMax)
                let targetISO = clampISO(sampledISO, preset: preset, caps: caps)
                let targetShutter = clampShutter(preset.shutter.seconds ?? (1.0 / 200.0), caps: caps)

                // v0.12.2：此处**必须**走 applyCustomExposureLocked，不能直接调
                // setExposureModeCustom。切场景时参数越界同样是 objc 异常 + abort，
                // 0.12.0 只守住了快门那一帧，这里是漏掉的第二个入口。
                // 传 applyCustomExposureLocked 而不是 setCustomExposureSafely：
                // 外层已经 lockForConfiguration，再锁一次会死锁（不可重入）。
                if let failure = applyCustomExposureLocked(iso: Double(targetISO),
                                                           seconds: targetShutter,
                                                           device: device) {
                    warnings.append(failure)
                    // 锁不成时回报设备真实状态，不写假数据
                    lastApplied = AppliedExposure(
                        iso: Double(device.iso),
                        shutterSeconds: CMTimeGetSeconds(device.exposureDuration),
                        wbKelvin: preset.wbKelvin.value ?? 5500,
                        evBias: Double(bias),
                        quality: preset.usesSpeedQuality ? "speed" : "balanced"
                    )
                } else {
                    lastApplied = AppliedExposure(
                        iso: Double(targetISO),
                        shutterSeconds: targetShutter,
                        wbKelvin: preset.wbKelvin.value ?? 5500,
                        evBias: Double(bias),
                        quality: preset.usesSpeedQuality ? "speed" : "balanced"
                    )
                    warnings.append("曝光：自动测光采样 ISO \(Int(targetISO)) + 锁快门 \(preset.shutter.label ?? String(format: "1/%.0fs", 1/targetShutter))")
                }
            } else {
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
                // 取景保持连续 AE；拍照瞬间由 finalizeCaptureExposure 按场景 ISO/快门边界限幅
            }

            if preset.wbKelvin.mode == "manual",
               let kelvin = preset.wbKelvin.value,
               device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                applyWhiteBalance(kelvin: Float(kelvin), device: device)
            } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                // 双摄虚拟设备不支持自定义增益（实测 customWB=false），
                // 这里只能保持自动。真正的色温校正在出片阶段由
                // PortraitRenderer.applySoftwareWhiteBalance 做——它需要读到
                // **拍摄瞬间**稳定的白平衡增益，否则 currentKelvin 一直在漂，
                // 校色等于没做。所以拍照前会临时锁一次增益，见 lockWhiteBalanceForCapture。
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }

            if device.isFocusPointOfInterestSupported,
               device.isFocusModeSupported(.continuousAutoFocus) {
                if !hasManualFocusPoint { device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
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

        presetWarnings = warnings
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
        g.redGain = min(max(g.redGain / m, 1.0), maxGain)
        g.greenGain = min(max(g.greenGain / m, 1.0), maxGain)
        g.blueGain = min(max(g.blueGain / m, 1.0), maxGain)
        device.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
    }

    private static func clamp(_ x: Float, _ lo: Float, _ hi: Float) -> Float {
        min(max(x, lo), hi)
    }

    private func setExposureBiasIfSupported(_ bias: Float, device: AVCaptureDevice) -> Bool {
        let lo = device.minExposureTargetBias
        let hi = device.maxExposureTargetBias
        guard lo < hi else { return false }
        device.setExposureTargetBias(Self.clamp(bias, lo, hi), completionHandler: nil)
        return true
    }

    private func clampISO(_ value: Float, preset: Preset, caps: DeviceCapabilities) -> Float {
        var lo = caps.isoMin
        var hi = caps.isoMax
        if let mn = preset.iso.minValue { lo = max(lo, Float(mn)) }
        if let mx = preset.iso.maxValue { hi = min(hi, Float(mx)) }
        if lo > hi { return Self.clamp(value, caps.isoMin, caps.isoMax) }
        return Self.clamp(value, lo, hi)
    }

    private func clampShutter(_ seconds: Double, caps: DeviceCapabilities) -> Double {
        min(max(seconds, caps.shutterMinSeconds), caps.shutterMaxSeconds)
    }

    private func cmTime(seconds: Double) -> CMTime {
        CMTimeMakeWithSeconds(seconds, preferredTimescale: 1_000_000)
    }

    /// 安全地写入自定义曝光，自己负责加锁（拍照那一帧、以及任何未持锁的调用点用这个）。
    ///
    /// 为什么必须包一层：`setExposureModeCustom(duration:iso:)` 对越界参数**不返回错误，
    /// 而是抛 Objective-C 异常**，Swift 的 try/catch 根本接不住，进程当场 abort。
    /// 真机崩溃栈已确认这一点（0.11.25 及更早，一按快门就退出）：
    ///
    ///   objc_exception_throw
    ///   -[AVCaptureFigVideoDevice _setExposureModeCustomWithLensAperture:duration:ISO:...]
    ///   → Abort trap: 6
    ///
    /// 之前只判断了「预设想不想锁」，没判断「这台设备能不能锁」、也没检查
    /// 「锁进去的值是否真的在设备允许范围内」。虚拟多摄设备完全不支持 .custom，
    /// 于是每按一次快门必崩。现在三道闸全在 `customExposureGuard` 里。
    @discardableResult
    private func setCustomExposureSafely(iso: Double, seconds: Double,
                                         device: AVCaptureDevice) -> String? {
        guard let failure = customExposureGuard(iso: iso, seconds: seconds, device: device) else {
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                return applyCustomExposureLocked(iso: iso, seconds: seconds, device: device)
            } catch {
                return "锁定曝光失败：\(error.localizedDescription)"
            }
        }
        return failure
    }

    /// 三道闸：只做校验，不碰锁。返回失败原因；nil 表示参数可用。
    ///
    /// 为什么要跟加锁拆开：`applyPreset` 是在 `device.lockForConfiguration()` 的
    /// do 块里执行的，而 `lockForConfiguration` **不可重入**——在里面再调一次
    /// 会自己加锁的包装就会直接卡死。所以校验/写入必须能在「已持锁」状态下完成。
    private func customExposureGuard(iso: Double, seconds: Double,
                                     device: AVCaptureDevice) -> String? {
        guard device.isExposureModeSupported(.custom) else {
            return "该镜头不支持手动曝光，已用自动"
        }
        let fmt = device.activeFormat
        let isoLo = Double(fmt.minISO), isoHi = Double(fmt.maxISO)
        let shLo = CMTimeGetSeconds(fmt.minExposureDuration)
        let shHi = CMTimeGetSeconds(fmt.maxExposureDuration)
        guard isoLo.isFinite, isoHi.isFinite, isoLo > 0, isoHi >= isoLo,
              shLo.isFinite, shHi.isFinite, shLo > 0, shHi >= shLo else {
            return "该镜头曝光范围读数异常，已用自动"
        }
        guard seconds.isFinite, seconds > 0 else {
            return "目标快门无效，已用自动"
        }
        return nil
    }

    /// 在**已持有** `lockForConfiguration` 的前提下安全写入自定义曝光。
    /// 返回失败原因；nil 表示已按钳制后的值成功写入。调用方不得再次加锁。
    @discardableResult
    private func applyCustomExposureLocked(iso: Double, seconds: Double,
                                           device: AVCaptureDevice) -> String? {
        if let failure = customExposureGuard(iso: iso, seconds: seconds, device: device) {
            return failure
        }
        let fmt = device.activeFormat
        let safeISO = Float(min(max(Float(iso), Float(fmt.minISO)), Float(fmt.maxISO)))
        let shLo = CMTimeGetSeconds(fmt.minExposureDuration)
        let shHi = CMTimeGetSeconds(fmt.maxExposureDuration)
        let safeSeconds = min(max(seconds, shLo), shHi)
        device.setExposureModeCustom(duration: cmTime(seconds: safeSeconds),
                                     iso: safeISO, completionHandler: nil)
        return nil
    }

    // MARK: 拍摄

    /// 先设 EV，等 AE 收敛后再采样并按需限幅，完成后回调执行拍照。
    private func prepareCaptureExposure(_ preset: Preset, evDelta: Double, completion: @escaping () -> Void) {
        guard let device = videoInput?.device, let caps = capabilities() else {
            lastWarnings = ["相机未就绪"]
            completion()
            return
        }
        let bias = Float(preset.evBias + evDelta)
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if !setExposureBiasIfSupported(bias, device: device) {
                lastWarnings = ["当前镜头不支持曝光补偿，已忽略 EV \(bias)"]
            }
            if device.exposureMode != .continuousAutoExposure,
               device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
        } catch {
            lastWarnings = ["拍摄曝光配置失败：\(error.localizedDescription)"]
            completion()
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self = self else { completion(); return }
            self.finalizeCaptureExposure(preset, evDelta: evDelta, caps: caps, completion: completion)
        }
    }

    /// 收敛后采样：custom 场景锁目标快门；hybrid/auto 场景仅越界时限幅（防糊优先、保亮度）。
    private func finalizeCaptureExposure(_ preset: Preset, evDelta: Double,
                                         caps: DeviceCapabilities, completion: () -> Void) {
        guard let device = videoInput?.device else { completion(); return }
        let bias = Float(preset.evBias + evDelta)
        let sampledISO = Self.clamp(device.iso, caps.isoMin, caps.isoMax)
        let sampledShutter = min(max(CMTimeGetSeconds(device.exposureDuration),
                                     caps.shutterMinSeconds), caps.shutterMaxSeconds)
        var targetISO = sampledISO
        var targetShutter = sampledShutter
        var lock = false
        var lockApplied = false
        var note: String? = nil

        if preset.usesCustomExposure {
            targetISO = clampISO(sampledISO, preset: preset, caps: caps)
            targetShutter = clampShutter(preset.shutter.seconds ?? (1.0 / 200.0), caps: caps)
            lock = true
            note = "曝光：采样 ISO \(Int(targetISO)) + 锁快门 \(preset.shutter.label ?? String(format: "1/%.0fs", 1 / targetShutter))"
        } else if preset.hasBoundedExposure {
            let bounded = Self.boundedExposure(sampledISO: sampledISO, sampledShutter: sampledShutter,
                                               preset: preset, caps: caps)
            targetISO = bounded.iso
            targetShutter = bounded.shutter
            lock = bounded.locked
            note = bounded.reason
        }

        if lock {
            // v0.12.0：不再直接调 setExposureModeCustom——越界会抛 ObjC 异常闪退。
            // 统一走安全封装：不能锁就退回自动，绝不能崩。
            if let failure = setCustomExposureSafely(iso: Double(targetISO), seconds: targetShutter,
                                                     device: device) {
                // 没锁成功：把回报值改成设备当下的真实状态，避免 CSV 记假数据
                targetISO = device.iso
                targetShutter = CMTimeGetSeconds(device.exposureDuration)
                lock = false
                note = (note.map { $0 + "；" } ?? "") + failure
            } else {
                restoreAutoExposureAfterCapture = preset.hasBoundedExposure
                lockApplied = true
            }
        } else {
            restoreAutoExposureAfterCapture = false
        }

        lastApplied = AppliedExposure(
            iso: Double(targetISO),
            shutterSeconds: targetShutter,
            wbKelvin: preset.wbKelvin.value ?? 0,
            evBias: Double(bias),
            quality: preset.usesSpeedQuality ? "speed" : "quality"
        )
        lastWarnings = presetWarnings + (note.map { [$0] } ?? [])
        lastExposureLocked = lockApplied
        completion()
    }

    /// 把 AE 采样结果约束到预设的 [ISO, 快门] 盒子内：优先守住快门上限防糊，保亮度，必要时适度放宽 ISO。
    private static func boundedExposure(sampledISO: Float, sampledShutter: Double,
                                        preset: Preset, caps: DeviceCapabilities)
        -> (iso: Float, shutter: Double, locked: Bool, reason: String?) {
        let sFloor = preset.shutter.minSeconds.map { min(max($0, caps.shutterMinSeconds), caps.shutterMaxSeconds) }
            ?? caps.shutterMinSeconds
        let sCap = preset.shutter.maxSeconds.map { min(max($0, caps.shutterMinSeconds), caps.shutterMaxSeconds) }
            ?? caps.shutterMaxSeconds
        let iLo = preset.iso.minValue.map { clamp(Float($0), caps.isoMin, caps.isoMax) } ?? caps.isoMin
        let iHi = preset.iso.maxValue.map { clamp(Float($0), caps.isoMin, caps.isoMax) } ?? caps.isoMax
        guard sFloor <= sCap, iLo <= iHi else {
            return (sampledISO, sampledShutter, false, nil)
        }
        let tooSlow = sampledShutter > sCap * 1.02
        let tooFast = sampledShutter < sFloor * 0.98
        let isoOut = sampledISO > iHi * 1.02 || sampledISO < iLo * 0.98
        guard tooSlow || tooFast || isoOut else {
            return (sampledISO, sampledShutter, false, nil)
        }

        let exposure = Double(sampledISO) * sampledShutter
        func solve(_ isoMax: Float) -> (Float, Double) {
            let s1 = min(max(sampledShutter, sFloor), sCap)
            let i1 = clamp(Float(exposure / max(s1, 0.000001)), iLo, isoMax)
            let s2 = min(max(exposure / Double(max(i1, 1)), sFloor), sCap)
            return (i1, s2)
        }
        var (iso, shutter) = solve(iHi)
        var reason = tooSlow ? "AE 快门过慢，已按场景限幅防糊"
                   : (tooFast ? "AE 快门过快，已按场景限幅" : "AE ISO 越界，已按场景限幅")
        let achieved = Double(iso) * shutter
        if exposure > achieved * 1.4 {
            let rescueHi = min(max(iHi * 4, iHi), caps.isoMax, 12800)
            let (rISO, rShutter) = solve(rescueHi)
            if Double(rISO) * rShutter > achieved {
                iso = rISO
                shutter = rShutter
                reason += "（ISO 适度放宽补亮）"
            }
        }
        return (iso, shutter, true,
                "\(reason)：1/\(Int(round(1.0 / max(shutter, 0.0001))))s · ISO \(Int(iso))")
    }

    /// 统一入口：处理定时与长按连拍
    func capture(evDelta: Double) {
        if countdown != nil { cancelTimer(); return }
        if timerSeconds > 0 {
            startTimer(seconds: timerSeconds, evDelta: evDelta)
            return
        }
        captureOnce(evDelta: evDelta)
    }

    func startBurst(evDelta: Double) {
        guard countdown == nil else { return }
        isBursting = true
        burstRemaining = 9  // 长按最多再补 9 张
        captureOnce(evDelta: evDelta, burst: true)
    }

    func stopBurst() {
        isBursting = false
        burstRemaining = 0
    }

    private func startTimer(seconds: Int, evDelta: Double) {
        cancelTimer()
        countdown = seconds
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                if self.countdown == 1 {
                    self.countdown = nil
                    self.timerWorkItem = nil
                    self.captureOnce(evDelta: evDelta)
                } else if let c = self.countdown {
                    self.countdown = c - 1
                    self.scheduleNextTimerTick(evDelta: evDelta)
                }
            }
        }
        timerWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }

    private func scheduleNextTimerTick(evDelta: Double) {
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self = self else { return }
                if self.countdown == 1 {
                    self.countdown = nil
                    self.timerWorkItem = nil
                    self.captureOnce(evDelta: evDelta)
                } else if let c = self.countdown {
                    self.countdown = c - 1
                    self.scheduleNextTimerTick(evDelta: evDelta)
                }
            }
        }
        timerWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }

    func cancelTimer() {
        timerWorkItem?.cancel()
        timerWorkItem = nil
        countdown = nil
        statusText = "已取消定时"
    }

    private func captureOnce(evDelta: Double, burst: Bool = false) {
        guard let preset = activePreset else {
            statusText = "请先选择一个场景预设"
            stopBurst()
            return
        }
        prepareCaptureExposure(preset, evDelta: evDelta) { [weak self] in
            guard let self = self else { return }
            self.performCapture(preset: preset, evDelta: evDelta, burst: burst)
        }
    }

    private func performCapture(preset: Preset, evDelta: Double, burst: Bool) {
        // 含人物场景一律单帧：无配准叠帧会产生双影；连拍/运动/人像/ProRAW 同样单帧
        let isPortrait = preset.id == "portrait_bokeh_beauty"
        let hasPeople = isPortrait || preset.id == "daylight_portrait" ||
                        preset.id == "backlit_portrait" || preset.id == "indoor_tungsten_portrait" ||
                        preset.id == "night_portrait_handheld"
        let frames = burst || isPortrait || hasPeople || preset.usesSpeedQuality || preset.wantsProRAW
            ? 1
            : max(1, min(5, nightStackOverride ?? preset.nightStackFrames ?? 1))
        let rawWanted = preset.wantsProRAW && !isPortrait
        var useProRAW = rawWanted && frames == 1 && aspectRatio == .fourThree
        var captureNotes: [String] = []
        if rawWanted && !useProRAW {
            if frames > 1 {
                captureNotes.append("多帧降噪时自动降级 HEIF（ProRAW 仅单帧）")
            } else if aspectRatio != .fourThree {
                captureNotes.append("\(aspectRatio.rawValue) 画幅自动降级 HEIF（ProRAW 仅 4:3）")
            } else {
                captureNotes.append("当前镜头不支持 ProRAW，已用 HEIF")
            }
        }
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
            useProRAW = false
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        }
        let flash: AVCaptureDevice.FlashMode = frames > 1 || burst ? .off : flashMode
        settings.flashMode = flash
        settings.photoQualityPrioritization = preset.usesSpeedQuality ? .speed : .quality
        if isPortrait && photoOutput.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
            // 系统人像效果 matte（神经网络前景分割）须与深度图同时请求
            if photoOutput.isPortraitEffectsMatteDeliveryEnabled,
               photoOutput.isPortraitEffectsMatteDeliverySupported {
                settings.isPortraitEffectsMatteDeliveryEnabled = true
            }
        }

        var notes = lastWarnings
        notes.append(contentsOf: captureNotes)
        lastWarnings = notes
        let record = CaptureRecord(
            timestamp: ISO8601DateFormatter().string(from: Date()),
            presetID: preset.id,
            presetName: preset.name,
            deviceModel: UIDevice.current.model,
            iosVersion: UIDevice.current.systemVersion,
            lens: effectiveLensDescription,
            actualISO: lastApplied?.iso ?? Double(videoInput?.device.iso ?? 0),
            actualShutterSeconds: lastApplied?.shutterSeconds ?? 0,
            actualWBKelvin: lastApplied?.wbKelvin ?? 0,
            evBias: lastApplied?.evBias ?? preset.evBias,
            userEVDelta: evDelta,
            qualityPrioritization: preset.usesSpeedQuality ? "speed" : "quality",
            proRAW: useProRAW && settings.rawPhotoPixelFormatType != 0,
            fallbackReason: notes.joined(separator: " | "),
            zoomFactor: Float(displayZoom)
        )
        pendingSettings[settings.uniqueID] = PendingShot(record: record, totalFrames: frames, flashMode: flash)
        statusText = frames > 1 ? "连拍降噪 1/\(frames)…" : (burst ? "连拍中…" : "拍摄中…")
        applyCaptureRotation(captureRotationAngle)  // 确保 EXIF 方向与当前界面一致
        lockWhiteBalanceForCapture()
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    /// 拍照瞬间锁一次白平衡增益，让软件色温校正拿到稳定参考（v0.11.23）。
    ///
    /// 背景：双摄虚拟设备 isLockingWhiteBalanceWithCustomDeviceGainsSupported = false，
    /// 无法指定精确色温，只能走 continuousAutoWhiteBalance。而软件层校色需要知道
    /// 「这张照片是在什么色温下拍的」——增益一直在自动漂，读到的值就是随机的。
    ///
    /// 这里不改变色温，只是把当时系统已经调好的增益**冻住一拍**：
    ///  · 只锁 .locked 模式，不改增益值，所以画面颜色不变；
    ///  · 拍完立刻恢复自动，取景不会变味。
    /// 这样 currentKelvin 就与传感器实际状态严格对应，校色才成立。
    private func lockWhiteBalanceForCapture() {
        guard let device = videoInput?.device,
              device.isWhiteBalanceModeSupported(.locked),
              device.whiteBalanceMode != .locked else { return }
        do {
            try device.lockForConfiguration()
            device.whiteBalanceMode = .locked
            device.unlockForConfiguration()
        } catch {
            // 锁不上不影响拍照，只是色温校正精度略降，不必打断用户
        }
    }

    /// 拍完把白平衡交还自动，否则取景会一直停在拍照瞬间的色温上。
    private func unlockWhiteBalanceAfterCapture() {
        guard let device = videoInput?.device,
              device.whiteBalanceMode == .locked,
              device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) else { return }
        do {
            try device.lockForConfiguration()
            device.whiteBalanceMode = .continuousAutoWhiteBalance
            device.unlockForConfiguration()
        } catch {
        }
    }

    /// 递推等权平均：alpha = 1/(i+1)，仅在帧差检测判定静止后调用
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

    /// 64×64 灰度缩略图，用于帧差运动检测与清晰度评分
    private static func thumbnailGray(_ image: UIImage, size: Int = 64) -> [UInt8]? {
        guard let cg = image.cgImage else { return nil }
        let cs = CGColorSpaceCreateDeviceGray()
        var bytes = [UInt8](repeating: 0, count: size * size)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: size, height: size,
                                      bitsPerComponent: 8, bytesPerRow: size, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        return ok ? bytes : nil
    }

    private static func meanAbsDiff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .greatestFiniteMagnitude }
        var sum = 0.0
        for i in 0..<a.count { sum += Double(abs(Int(a[i]) - Int(b[i]))) }
        return sum / Double(a.count)
    }

    private static func sharpnessScore(_ gray: [UInt8], size: Int = 64) -> Double {
        guard gray.count >= size * size else { return 0 }
        var sum = 0.0
        for y in 1..<(size - 1) {
            for x in 1..<(size - 1) {
                let i = y * size + x
                let lap = Double(gray[i]) * 4 - Double(gray[i - 1]) - Double(gray[i + 1])
                        - Double(gray[i - size]) - Double(gray[i + size])
                sum += lap * lap
            }
        }
        return sum / Double((size - 2) * (size - 2))
    }

    /// 多帧合成：帧差过大视为有运动，退回最清晰单帧，彻底避免无配准鬼影。
    private static func resolveStack(_ shot: PendingShot) -> (data: Data, note: String?) {
        if shot.datas.count <= 1 {
            return (shot.datas.last ?? Data(), nil)
        }
        let thumbs = shot.grayThumbs
        var hasMotion = thumbs.count < shot.datas.count
        if !hasMotion {
            for i in 1..<thumbs.count {
                if meanAbsDiff(thumbs[i - 1], thumbs[i]) > 12.0 {
                    hasMotion = true
                    break
                }
            }
        }
        if hasMotion {
            var best = 0
            var bestScore = -1.0
            for (i, g) in thumbs.enumerated() {
                let s = sharpnessScore(g)
                if s > bestScore { bestScore = s; best = i }
            }
            return (shot.datas[min(best, shot.datas.count - 1)], "检测到画面移动，已选最清晰单帧（避免鬼影）")
        }
        let averaged = averageImageData(shot.images) ?? shot.datas.last ?? Data()
        return (averaged, "已保存（\(shot.datas.count) 帧静止平均降噪）")
    }

    /// 按 CameraGeometry 同一比例中心裁剪；4:3 完整传感器直接返回原图，不裁不重编码
    static func cropImage(_ image: UIImage, aspect: PhotoAspect, isLandscape: Bool) -> UIImage {
        let geo = CameraGeometry(viewSize: CGSize(width: 1000, height: 1000),
                                 aspect: aspect, isLandscape: isLandscape)
        let rect = geo.cropRect(inImageSize: image.size)
        let w = image.size.width
        let h = image.size.height
        guard rect.width < w - 0.5 || rect.height < h - 0.5 else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in
            image.draw(at: CGPoint(x: -rect.origin.x, y: -rect.origin.y))
        }
    }

    private func applyAspect(_ data: Data, isRaw: Bool) -> Data {
        guard aspectRatio != .fourThree, !isRaw,
              let image = UIImage(data: data) else { return data }
        return Self.cropImage(image, aspect: aspectRatio,
                              isLandscape: isLandscape).jpegData(compressionQuality: 0.96) ?? data
    }

    /// 有界曝光只在拍照那一帧锁 ISO/快门，拍完立刻交还连续 AE，保住取景手感。
    private func restoreAutoExposureIfNeeded() {
        guard restoreAutoExposureAfterCapture else { return }
        restoreAutoExposureAfterCapture = false
        guard let device = videoInput?.device,
              device.isExposureModeSupported(.continuousAutoExposure) else { return }
        do {
            try device.lockForConfiguration()
            device.exposureMode = .continuousAutoExposure
            device.unlockForConfiguration()
        } catch {}
    }

    // MARK: AVCapturePhotoCaptureDelegate

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput,
                                 didFinishProcessingPhoto photo: AVCapturePhoto,
                                 error: Error?) {
        Task { @MainActor in
            let requestID = photo.resolvedSettings.uniqueID
            guard var pending = self.pendingSettings[requestID] else { return }
            // v0.11.23：拍照瞬间把白平衡增益冻结了一拍（见 lockWhiteBalanceForCapture）。
            // 在这里立刻读出对应色温，然后马上解锁恢复自动——不要拖到渲染结束，
            // 否则取景会在整个「虚化处理中…」期间卡在拍照瞬间的色温上，观感像白平衡坏了。
            // 读数必须在解锁之前，锁定期内的增益才与这张照片严格对应。
            let captureKelvin: Float = {
                guard let dev = self.videoInput?.device else { return 0 }
                return PortraitRenderer.currentKelvin(from: dev)
            }()
            self.unlockWhiteBalanceAfterCapture()
            if let error = error {
                self.pendingSettings.removeValue(forKey: requestID)
                self.restoreAutoExposureIfNeeded()
                self.statusText = "拍摄失败：\(error.localizedDescription)"
                self.stopBurst()
                return
            }
            guard let data = photo.fileDataRepresentation(),
                  let image = UIImage(data: data) else {
                self.pendingSettings.removeValue(forKey: requestID)
                self.restoreAutoExposureIfNeeded()
                self.statusText = "照片数据为空"
                self.stopBurst()
                return
            }
            let isProxy = photo.isRawPhoto
            pending.images.append(image)
            pending.datas.append(data)
            if let thumb = Self.thumbnailGray(image) { pending.grayThumbs.append(thumb) }

            if pending.images.count < pending.totalFrames {
                self.pendingSettings.removeValue(forKey: requestID)
                let step = pending.images.count + 1
                self.statusText = "连拍降噪 \(step)/\(pending.totalFrames)…"
                let next = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                next.flashMode = .off
                next.photoQualityPrioritization = .quality
                self.pendingSettings[next.uniqueID] = pending
                self.photoOutput.capturePhoto(with: next, delegate: self)
                return
            }

            self.pendingSettings.removeValue(forKey: requestID)
            self.restoreAutoExposureIfNeeded()
            let resolved = Self.resolveStack(pending)
            let rawImage = pending.images.last ?? image
            let finalData = resolved.data

            // 虚化与美颜：v0.11.18 起**不再绑定场景**。
            //
            // 连踩两次坑，都是同一个毛病——把功能挂在错误的门槛上：
            // 1) v0.11.16 及以前写死 `let depth = photo.depthData`，而 1x 单颗广角拿不到
            //    深度图（Apple 要求深度必须用 dual/triple 虚拟设备）→ 分支从不执行；
            // 2) v0.11.17 修了深度门槛，却仍要求 presetID == "portrait_bokeh_beauty"，
            //    而那个预设的名字是「人像 · 虚化美颜」——拍咖啡杯、静物、美食时
            //    用户选的是「室内窗边美食 / 静物」等预设，于是条件为假，
            //    **虚化代码一行都不会执行**。用户拍物体永远得不到虚化。
            //
            // 现在只按用户的选择决定：景深档位不是「关」就虚化，美颜>0 就美颜。
            // 面板里的「背景虚化：关/轻/中/强」成为唯一开关，对所有场景一视同仁。
            let wantsBlur = self.portraitBlur != .off
            let wantsBeauty = self.beautyStrength > 0.01
            // v0.11.23：色温校正也是独立诉求，不能挂在虚化/美颜之下。
            // 双摄设备硬件层锁不了色温（customWB=false），若用户关掉虚化和美颜
            // 就完全拿不到预设色温——那是功能缺失，不是优化。
            let wantsWB: Bool = {
                guard let p = self.activePreset, p.wbKelvin.mode == "manual",
                      let v = p.wbKelvin.value else { return false }
                return v > 1000
            }()
            if wantsBlur || wantsBeauty || wantsWB {
                self.isPortraitRendering = true
                self.statusText = wantsBlur ? "虚化处理中…"
                    : (wantsBeauty ? "美颜处理中…" : "色温校正中…")
                let blur = self.portraitBlur
                let beauty = self.beautyStrength
                let aspect = self.aspectRatio
                let isLandscape = self.isLandscape
                let depth = photo.depthData
                let matte = photo.portraitEffectsMatte
                // v0.11.16：把用户点按的位置带进成片渲染（此前完全没传，
                // 所以「我点的地方清晰」在出片上不可能成立）。
                let tapPoint = self.tappedFocusPoint
                // v0.11.23：软件层色温校正。双摄虚拟设备硬件层不支持指定色温
                // （实测 isLockingWhiteBalanceWithCustomDeviceGainsSupported = false），
                // 但色温是通道增益的数学运算，可以放到出片阶段补上。
                // 目标色温来自预设的 wb_kelvin；当前色温从设备实时读，
                // 让校正量自动跟随自动白平衡的漂移。
                let targetK: Float = {
                    guard let preset = self.activePreset,
                          preset.wbKelvin.mode == "manual",
                          let v = preset.wbKelvin.value else { return 0 }
                    return Float(v)
                }()
                let currentK = captureKelvin
                DispatchQueue.global(qos: .userInitiated).async {
                    // 有深度图才估距离；没有就记 0，渲染侧会按 1.5m 兜底（仅影响旧回退路径）
                    let focus = depth.map {
                        PortraitRenderer.estimateFocusDistance($0, source: rawImage,
                                                               focusPoint: tapPoint)
                    } ?? 0
                    let outcome = PortraitRenderer.renderDetailed(source: rawImage, depthData: depth,
                                                                  portraitMatte: matte,
                                                                  focusDistance: focus,
                                                                  focusPoint: tapPoint,
                                                                  blur: blur, beautyStrength: beauty,
                                                                  targetKelvin: targetK,
                                                                  currentKelvin: currentK)
                    let cropped = CameraService.cropImage(outcome.image, aspect: aspect,
                                                          isLandscape: isLandscape)
                    let out = cropped.jpegData(compressionQuality: 0.96) ?? data
                    DispatchQueue.main.async {
                        Task { @MainActor in
                            self.finishPortraitSave(data: out, rawImage: rawImage, depth: depth,
                                                    matte: matte,
                                                    outcome: outcome,
                                                    record: pending.record, isProxy: isProxy)
                        }
                    }
                }
                return
            }

            let outData = self.applyAspect(finalData, isRaw: isProxy)
            self.saveToPhotos(data: outData) { [weak self] success, assetID in
                Task { @MainActor in
                    guard let self = self else { return }
                    if success {
                        if let note = resolved.note {
                            self.statusText = "已保存（\(note)）"
                        } else if isProxy {
                            self.statusText = "已保存 ProRAW"
                        } else {
                            self.statusText = "已保存到相册"
                        }
                        var rec = pending.record
                        rec.proRAW = isProxy
                        // 没走虚化/色温处理的路径同样要记锁定状态，
                        // 否则 CSV 里 exposure_locked 会是 -1，无法判断标准化有没有生效
                        rec.exposureLocked = self.lastExposureLocked ? 1 : 0
                        self.lastCapturedRecord = rec
                        // v0.13.1：这里必须解码 outData（**已按比例裁剪**的那份），
                        // 不能再用 finalData（未裁的完整 4:3 帧）。
                        // 存进相册的是 outData，预览却显示 finalData，
                        // 于是用户选 16:9 / 1:1 时，App 内看到的是完整画幅、
                        // 相册里却是裁好的构图 —— 正是「看到的不等于拍到的」。
                        // 预览的唯一职责是如实呈现成片，这里没有第二种选择。
                        self.lastCapturedImage = UIImage(data: outData) ?? pending.images.last
                        self.lastCapturedAssetID = assetID
                        self.lastCapturedData = outData
                    } else {
                        self.statusText = "写入相册失败，请检查「添加到照片」权限"
                    }
                    if self.isBursting {
                        if self.burstRemaining > 0 {
                            self.burstRemaining -= 1
                            self.captureOnce(evDelta: pending.record.userEVDelta, burst: true)
                        } else {
                            self.stopBurst()
                        }
                    }
                }
            }
        }
    }

    private func finishPortraitSave(data: Data, rawImage: UIImage, depth: AVDepthData?,
                                    matte: AVPortraitEffectsMatte?,
                                    outcome: PortraitRenderOutcome,
                                    record: CaptureRecord, isProxy: Bool) {
        isPortraitRendering = false
        lastPortraitSource = PortraitSource(image: rawImage, depthData: depth,
                                            portraitMatte: matte,
                                            focusDistance: outcome.focusDistance,
                                            focusPoint: tappedFocusPoint ?? PortraitRenderer.preferredFocusPoint(in: rawImage))
        // v0.11.16：把本次实际渲染路径与点按位置写进标定 CSV，供事后复盘
        let tap = tappedFocusPoint
        saveToPhotos(data: data) { [weak self] success, assetID in
            Task { @MainActor in
                guard let self = self else { return }
                if success {
                    // v0.11.17：按实际渲染结果给反馈，不再一律说「已保存人像」。
                    // v0.11.18：增加 -auto（点空后自动保最大主体）分支。
                    if outcome.path == "miss" {
                        self.statusText = "未识别到主体，本次未虚化"
                    } else if outcome.path == "none" {
                        // path=none 有两种含义，必须区分，否则只开美颜时会误报「景深为关」
                        self.statusText = self.portraitBlur == .off
                            ? "已保存（仅美颜，未虚化）"
                            : "已保存（未虚化：未取到可用的分割结果）"
                    } else if outcome.path.hasSuffix("-auto") {
                        // 点在背景上，自动保了画面里最大的主体
                        let kind = outcome.path.hasPrefix("person") ? "人物" : "物体"
                        self.statusText = "已保存（点在空白处，自动保\(kind)清晰，其余虚化）"
                    } else if outcome.path.hasPrefix("person") || outcome.path.hasPrefix("object") {
                        self.statusText = "已保存（点中主体：\(outcome.path)，其余虚化）"
                    } else if outcome.path == "saliency" {
                        // 实例分割与全体人分割都没交结果，用显著性兜底出的 mask。
                        // 如实说明，避免用户以为精准分割成功。
                        self.statusText = "已保存（智能估计主体，其余虚化）"
                    } else if outcome.path == "depth+seg" {
                        // v0.11.23：双摄深度 + 语义分割边界修正，这是最理想的一条。
                        self.statusText = "已保存（真实景深虚化，主体边界已修正）"
                    } else if outcome.path == "depth" {
                        self.statusText = "已保存（真实景深虚化）"
                    } else {
                        self.statusText = "已保存（\(outcome.path)）"
                    }
                    var rec = record
                    rec.proRAW = isProxy
                    rec.renderPath = outcome.path
                    rec.renderFocusMeters = outcome.focusDistance
                    rec.tapNormX = Float(tap?.x ?? -1)
                    rec.tapNormY = Float(tap?.y ?? -1)
                    rec.subjectCount = outcome.subjectCount
                    rec.tappedSubject = outcome.tappedSubject
                    // v0.11.21：把分割诊断值落盘，用来确认仲裁是否真的挡掉了误检。
                    rec.segCoverage = Float(outcome.coverage)
                    rec.segTapCoverage = Float(outcome.tapCoverage)
                    rec.segSource = outcome.segmentSource.isEmpty ? "-" : outcome.segmentSource
                    // v0.11.23：记录色温校正实际生效的两端值。
                    rec.wbTargetKelvin = outcome.wbTargetKelvin
                    rec.wbCurrentKelvin = outcome.wbCurrentKelvin
                    rec.exposureLocked = self.lastExposureLocked ? 1 : 0
                    self.lastCapturedRecord = rec
                    self.lastCapturedImage = UIImage(data: data)
                    self.lastCapturedAssetID = assetID
                    self.lastCapturedData = data
                } else {
                    self.statusText = "写入相册失败，请检查「添加到照片」权限"
                }
                if self.isBursting {
                    if self.burstRemaining > 0 {
                        self.burstRemaining -= 1
                        self.captureOnce(evDelta: record.userEVDelta, burst: true)
                    } else {
                        self.stopBurst()
                    }
                }
            }
        }
    }

    /// 拍后按当前景深/美颜档位重新渲染并另存为新照片
    func reRenderAndSavePortrait() {
        guard let src = lastPortraitSource, !isPortraitRendering else { return }
        isPortraitRendering = true
        statusText = "重新渲染人像…"
        let blur = portraitBlur
        let beauty = beautyStrength
        let aspect = aspectRatio
        let isLandscape = self.isLandscape
        DispatchQueue.global(qos: .userInitiated).async {
            let rendered = PortraitRenderer.render(source: src.image, depthData: src.depthData,
                                                   portraitMatte: src.portraitMatte,
                                                   focusDistance: src.focusDistance,
                                                   focusPoint: src.focusPoint,
                                                   blur: blur, beautyStrength: beauty)
            let cropped = CameraService.cropImage(rendered, aspect: aspect,
                                                  isLandscape: isLandscape)
            let out = cropped.jpegData(compressionQuality: 0.96)
            DispatchQueue.main.async {
                Task { @MainActor in
                    self.isPortraitRendering = false
                    guard let data = out else {
                        self.statusText = "人像渲染失败"
                        return
                    }
                    self.saveToPhotos(data: data) { [weak self] ok, assetID in
                        Task { @MainActor in
                            guard let self = self else { return }
                            if ok {
                                self.statusText = "已另存人像（虚化 \(blur.rawValue) · 美颜 \(Int(beauty * 100))%）"
                                // 另存的是一张新照片，缩略图与删除目标都指向这张新的，
                                // 否则点缩略图看到的是旧图、删掉的也是旧图，会让人以为删除失效
                                self.lastCapturedImage = UIImage(data: data)
                                self.lastCapturedAssetID = assetID
                                self.lastCapturedData = data
                            } else {
                                self.statusText = "写入相册失败"
                            }
                        }
                    }
                }
            }
        }
    }

    /// 保存到系统相册，并回报新照片的 asset 标识（v0.12.1）。
    ///
    /// 为什么要 identifier：用户要求「不需要的可以删除」，而删除相册里的照片
    /// 必须用 `PHAsset.localIdentifier`。这个标识只能在创建时通过
    /// `placeholderForCreatedAsset` 取到，事后靠时间戳反查既不可靠也慢。
    /// 所以保存时顺手记下，删除时直接用。
    private func saveToPhotos(data: Data, completion: @escaping (Bool, String?) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                completion(false, nil)
                return
            }
            var newID: String?
            PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, data: data, options: nil)
                newID = req.placeholderForCreatedAsset?.localIdentifier
            } completionHandler: { ok, _ in
                completion(ok, newID)
            }
        }
    }

    /// 从系统相册删除指定照片（用户明确要求「不需要的可以删除」）。
    /// 删除需要读写权限，`.addOnly` 不够，所以要单独请求 `.readWrite`。
    func deleteFromPhotos(localIdentifier: String,
                          completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            guard status == .authorized || status == .limited else {
                completion(false)
                return
            }
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier],
                                                  options: nil).firstObject else {
                completion(false)
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets([asset] as NSArray)
            } completionHandler: { ok, _ in
                completion(ok)
            }
        }
    }

    // MARK: - 缩略图预览动作（v0.12.1）

    /// 丢弃当前这张：先删系统相册里对应的照片，再清空缩略图。
    ///
    /// 用户要的是「不需要的可以删除」。当前流程是拍完即写入相册，所以「删除」
    /// 必须连带删系统相册那份，否则 App 内看不到、相册里却留着，等于没删干净。
    /// 若拿不到 assetID（例如权限没给），仍然清空缩略图，只是如实告知相册那份删不掉。
    func discardLastCapture(completion: @escaping (Bool, String) -> Void) {
        let assetID = lastCapturedAssetID
        clearLastCapture()
        guard let id = assetID, !id.isEmpty else {
            completion(false, "已从预览中移除；相册里没有可删的记录")
            return
        }
        deleteFromPhotos(localIdentifier: id) { ok in
            completion(ok, ok ? "已删除（含系统相册）" : "预览已清空，但相册删除失败")
        }
    }

    /// 把当前这张补存到系统相册（用户要的「如果需要的话可以保存至手机相册」）。
    /// 沿用原始 JPEG 字节，避免重新编码掉画质。
    func saveLastCaptureToPhotos(completion: @escaping (Bool, String?) -> Void) {
        guard let data = lastCapturedData else {
            completion(false, nil)
            return
        }
        saveToPhotos(data: data) { [weak self] ok, assetID in
            if ok {
                Task { @MainActor in self?.lastCapturedAssetID = assetID }
            }
            completion(ok, assetID)
        }
    }

    /// 清空「上一张」的全部痕迹，让缩略图回到空态。
    func clearLastCapture() {
        lastCapturedImage = nil
        lastCapturedAssetID = nil
        lastCapturedData = nil
        lastCapturedRecord = nil
    }

    // MARK: 音量键快门（KVO 监听系统输出音量变化；静音/耳机下可能不触发）

    private func setupVolumeKeyShutter() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.ambient, options: [])
        try? session.setActive(true)
        lastVolume = session.outputVolume
        volumeObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let new = change.newValue else { return }
            Task { @MainActor in
                guard let self = self, self.volumeKeyShutter else { return }
                if abs(new - self.lastVolume) > 0.005 {
                    self.lastVolume = new
                    let now = Date()
                    if now.timeIntervalSince(self.lastVolumeShutterTime) > 0.35 {
                        self.lastVolumeShutterTime = now
                        self.capture(evDelta: self.lastEVDelta)
                    }
                }
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        volumeObservation?.invalidate()
        timerWorkItem?.cancel()
        focusIndicatorResetWorkItem?.cancel()
    }
}
