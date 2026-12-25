# 一键拍照 13PM（v0.9：转场反向抵消，取景相对世界不动）

iPhone 13 Pro Max 单机型、纯端侧「一键套用场景预设并拍照」App。**不联网、不调云端模型、照片直接进相册**，全部参数来自随包内置的 `presets_13pm_v0.1.json`（当前内容 `v0.5_bounded_exposure_and_ghostfree`：11 个场景）。

> 状态：**v0.9 待真机覆盖重签与慢动作旋转回归**。由 Codemagic 免费云端编未签名 IPA，Windows 端 Sideloadly 覆盖安装；Bundle ID 固定 `com.oneclickcamera.app`，每 7 天同 Apple ID 覆盖重签不丢标定数据。

## v0.9（结构性换层：原生式连续反向抵消）

实机录屏证实 v0.6～v0.8 让 `AVCaptureConnection.videoRotationAngle` 去追系统旋转是错层：该属性只有 0/90/180/270 四个离散值，且不受 `UIViewControllerTransitionCoordinator` 事务管理，转手机时取景内容必然先跟着歪、过半再被硬拉回来。v0.9 改由系统转场驱动补偿：

- **转场桥接**：新增 `RotationBridge.swift`，用 `UIViewControllerRepresentable` 桥接 `viewWillTransition(to:with:)`，在 `coordinator.animate(alongsideTransition:)` 里给预览容器施加与 `targetTransform` 严格反向的旋转，与窗口旋转共用同一事务、同一条动画曲线，逐帧抵消，取景内容相对桌面/世界保持不动。
- **冻结连接角 + 无感归位**：转场期间冻结 `previewLayer.connection.videoRotationAngle`（拍照角继续独立跟随设备方向，成片方向不受影响）；转场结束在同一个禁动画 `CATransaction` 里把连接角切到目标角、容器 transform 归零，净角度为 0，画面不跳；横竖排控件与几何在此时一次性落定。
- **容器不露黑角**：预览容器扩大到屏幕对角线并裁剪到屏幕边界，中心基准坐标系保证可见画幅与 4:3 / 1:1 / 16:9 的 `CameraGeometry` 严格一致；点按对焦改用 `CALayer.convert(_:from:)` 换算，兼容中心基准坐标与转场变换。
- 11 场景参数、有界曝光、去鬼影和 4:3 单帧 / +0.7EV / AWB 白板基线全部未动。

## v0.8（修掉画面跟着手机动一下再被甩回来）

- **恢复预览层隐式旋转动画**：v0.7 为"避免二次甩动"在 `applyRotation` 与 `layoutSubviews` 里加了 `CATransaction.setDisableActions(true)`，反而关掉了 `AVCaptureVideoPreviewLayer` 通过 layer transform 做的旋转过渡；窗口连续转 45° 时预览补偿仍停在 0°，画面就跟着歪一下，过阈值后又硬跳 90° 甩回。v0.8 按 Apple AVCam 范例改为直接赋值 `videoRotationAngle`，让预览层旋转与 `previewLayer.frame` 走默认隐式动画、同曲线与系统窗口旋转抵消；仅在首帧落位时禁一次动画避免从 `.zero` 缩放进场。
- 其余方向单源同步、几何统一、拍照参数链路与白板基线全部保持 v0.7 原样。

## v0.7（消除竖转横甩动与抖动）

- **方向状态单一真相源**：`CameraService.OrientationState` 把预览角、拍照角、横竖屏、传感器形状与刘海侧在一次发布中提交，视图几何与控件不再从多个异步源各自推断。
- **协调器 KVO 同步处理**：iOS 17+ 只保留 `AVCaptureDevice.RotationCoordinator` 一个写源，回调在主队列同步落定（遵循 Apple AVCam 范例，保留快速旋转序列顺序），删除其余三路 `syncRotation()` 通知与 `Task` 异步派发；iOS 16 只用设备方向通知单一入口。
- **同事务落定**：连接旋转角与状态在同一个 `CATransaction` 中提交，不再被重复重排和回弹通知打断。（该版同时关闭了 `previewLayer.frame` 的隐式动画，经实机验证会破坏预览与窗口旋转的同步过渡，已在 v0.8 撤销。）
- **拍照参数链路与白板基线未动**：4:3 单帧、+0.7EV、AWB、有界曝光、去鬼影规则全部保持原样。

## v0.6（按 iPhone 规则同步旋转、去掉鸡肋顶栏、横屏按键镜像）

- **预览与照片方向彻底同步**：传感器物理朝向固定横置，v0.1～v0.5 从未设置 `videoRotationAngle`，导致竖屏启动后转横屏画面倒向一侧、横拍照片 EXIF 也错。v0.6 在 iOS 17+ 用 `AVCaptureDevice.RotationCoordinator` 的 KVO 分别把预览角和拍摄角写到 `previewLayer.connection` 与 `photoOutput.connection`（iOS 16 按 `UIWindowScene.interfaceOrientation` 映射 90/0/180/270°），换实体镜头后重建协调器并在每次拍照前复写拍摄角；`project.yml` 明确声明竖屏 + 左右横屏。
- **几何与水平仪按真实方向**：`CameraGeometry` 的传感器比例改由真实预览旋转角推导，不再靠 UI 宽高猜；`LevelSensor` 按当前界面方向取重力分量，横屏水平提示也生效。
- **取景页只留必要键**：删掉顶部常驻栏（原本同时与底部重复、且竖屏顶在灵动岛/状态栏下、横屏被刘海压住）；竖屏把闪光/定时/比例/设置/参数/场景全部收到底部，并避让 home 指示条；选场景后短暂浮出场景名提示。
- **横屏功能键统一在右侧**：快门、`.5/1x/3`、闪光/定时/比例、设置/参数/场景、缩略图集中排成右侧醒目竖列，贴合横握拇指；右横时占满右侧、左横（刘海在右）自动拆成上下两段避开中段刘海；渐变只压右侧，不遮挡有效画面。
- **拍照参数链路与白板基线未动**：4:3 单帧、+0.7EV、AWB、有界曝光、去鬼影规则全部保持 v0.4 原样。

## v0.5（预览与成片统一、横屏布局、人像方向）

- **全画幅所见即所得**：新增 `CameraGeometry.swift` 作为预览层、遮罩、九宫格、水平仪、点按对焦与成片裁切的单一几何源。4:3 显示完整传感器（不裁、不重编码）；1:1 与 16:9 的预览裁切比例与成片完全一致。九宫格与水平仪跟随有效画幅，不再画在全屏。
- **16:9 按设备方向解释**：横持为 16:9、竖持为 9:16，与原生相机一致；此前竖持裁成居中横条的问题已修正。
- **横屏原生手感**：横屏切右侧竖排控件——快门在右侧中部、`.5 / 1x / 3` 档位竖排其上方、缩略图与场景入口在左下、设置/场景/参数收在左上；顶部与底部渐变换成左右渐变，取景中部不再被控件压住。小太阳调亮滑条改为按有效画幅动态 clamp，横屏不再顶到工具条。
- **人像方向修复**：`PortraitRenderer` 的 `CIImage(image:)` 已按 EXIF 旋正，输出改为 `.up`，消除横拍二次旋转 90°；深度图 mask 先按同一 EXIF orientation 旋正再缩放对齐，修复竖拍虚化错位与横拍方向不对应。
- **拍照参数链路与白板基线未动**：4:3 单帧、+0.7EV、AWB、有界曝光、去鬼影规则全部保持 v0.4 原样。

## v0.4（参数真正落地、去鬼影、修调亮标记）

- **9 个 hybrid/auto 场景的 ISO/快门边界真正生效**：取景保持连续 AE + EV；拍照前等 120ms 测光收敛后采样，若 ISO/快门越界则按「防糊优先、保亮度、必要时 ISO 适度放宽（至多 4×/12800）」限幅锁定这一帧，拍完立即恢复连续 AE。未越界时不打断 AE 收敛。`document_scan` 的单帧、+0.7EV、AWB 基线保持不变。
- **彻底消除无配准叠帧鬼影**：所有含人物场景（白天人像、逆光、室内暖光、夜景人像、人像虚化）强制单帧；夜景人像快门上限收紧到 1/30s、远处暗光长焦收紧到 1/80s；仅「远处暗光 / 长焦静物」保留 3 帧平均，并加 64×64 灰度帧差运动检测（相邻帧差 >12 自动退回最清晰单帧）。
- **小太阳调亮滑条修复**：黄色圆点改为与轨道/填充统一底对齐坐标，中心始终贴合填充顶端、不再飞出轨道；对焦框旁滑条改全屏坐标系并约束在顶部工具行、底部快门栏与安全区之间。
- **ProRAW 降级提示**：非 4:3 画幅或叠帧时自动降级 HEIF 并在参数面板/短提示中写明原因；custom 场景拍照前同样等待 AE 收敛再采样 ISO。
- **不加任何来源标识**：照片不写 EXIF 机型/参数，保持与 iPhone 原生盲盒对比。

## v0.3（对齐原生相机，屏幕归取景）

- **取景页保持干净**：撤掉常驻参数条、状态条、EV 滑条、变焦滑条；顶部只留场景名与闪光/定时/比例，底部只留 `.5 / 1x / 3` 档位 + 快门 + 缩略图/场景入口。
- **按需出现**：点按对焦 / 长按锁定 AE/AF 时在黄色对焦框**旁边**弹出竖向「小太阳」调亮滑条，解除即收起；捏合变焦时倍率短暂浮出后淡出；参数详情在右上角「参数」页查看。
- **快门修复**：改用 `UIControl` 的 `beginTracking / endTracking`，单击零延迟即拍，长按 0.28s 转连拍；与全屏手势层隔离，解决 v0.2 缩放后快门失灵。
- **照片比例明确可选**：顶部比例按钮弹出 4:3 / **16:9** / 1:1 档位选择。
- **人像 · 虚化美颜（第 11 场景）**：同帧采集 `AVDepthData`，`PortraitRenderer.swift` 做深度感知背景虚化（关/弱/中/强）+ Vision 人脸轻度柔化提亮（默认 30%，可关）；**拍后可在右上角「参数/人像」中重调景深与美颜并另存新照片**（本次打开内有效）。自动关闭 ProRAW 与多帧叠加，暗光/无深度安全降级。

> 系统原生 Smart HDR、深度融合、夜景多帧、摄影风格、Live Photo、人像光效属第三方不可复刻能力。

## 文件树

```
OneClickCamera13PM/
├── project.yml                              # XcodeGen 规格（不提交 .xcodeproj）
├── .github/workflows/build-unsigned.yml     # macOS runner 编未签名 IPA
├── OneClickCamera/
│   ├── App/OneClickCameraApp.swift          # App 入口 + 深链 oneclickcamera://preset/<id>
│   ├── App/ContentView.swift                # 11 场景、横竖屏布局、原生手势与控件、一键快门/连拍、评分/废片标记
│   ├── App/CameraGeometry.swift             # 预览层/遮罩/九宫格/成片裁切的单一几何源
│   ├── Camera/CameraService.swift           # AVFoundation 会话、变焦/对焦/AE-AF 锁定、曝光/白平衡、定时/画幅/存相册
│   ├── Camera/PresetStore.swift             # 预设 JSON 解码 + 硬件能力校验
│   ├── Camera/CalibrationLog.swift          # 本地 CSV 标定日志（含 zoom_factor）
│   ├── Widget/OneClickWidget.swift          # 锁屏/主屏小组件（深链入口）
│   └── Resources/presets_13pm_v0.1.json     # 9 核心 + 1 可选演唱会（含远处暗光长焦）
├── codemagic.yaml                           # Codemagic 免费云端构建未签名 IPA
├── CALIBRATION.md                           # 真机标定记录表与判定规则
└── README.md
```

## 关键实现口径（与预设 JSON 的差异已如实说明）

1. **只用实体镜头**：`builtInWideAngleCamera` / `builtInUltraWideCamera` / `builtInTelephotoCamera`；禁用 `builtInTripleCamera` 等虚拟融合设备（官方不支持 `.custom` 曝光与自定义白平衡锁定）。
2. **AVFoundation 不支持「只锁 ISO、快门自动」或「只锁快门、ISO 自动」**：`setExposureModeCustom(duration:iso:)` 必须同时给两者。本实现按场景分级：
   - `hybrid` / `auto` 场景（1～6、8、10、11）→ 取景用 `.continuousAutoExposure` + `setExposureTargetBias(ev_bias + 微调)`；拍照瞬间按预设 ISO/快门区间做有界限幅（见 v0.4），未越界则不改曝光模式，不打断 AE。
   - `shutter_priority` / `stage_locked` 场景（7 运动、9 演唱会）→ 每次拍摄前先用自动测光采样 ISO，钳制到预设与 `activeFormat` 范围，再与预设快门一起 `.custom` 锁定，并强制 `photoQualityPrioritization = .speed`，防止暗光多帧融合覆盖手动值。
3. **白平衡 K 值**：AVFoundation 无直接写 K 的入口，按 `deviceWhiteBalanceGains(for: WhiteBalanceTemperatureAndTintValues(temperature: K, tint: 0))` 换算 → 每通道 clamp 到 `[1.0, maxWhiteBalanceGain]` → 按最小通道归一化 → `setWhiteBalanceModeLocked(with:)`。**K 值冷暖方向须按 `presets_13pm_v0.1.json` 的 `global_rules.white_balance_direction_check` 在真机用灰卡确认**，配置层不臆断。
4. **ProRAW**：查询 `photoOutput.isAppleProRAWSupported` 后启用，用 `availableRawPhotoPixelFormatTypes` 中的 Apple ProRAW 格式并同时输出 HEVC 处理图；运动与演唱会等 `.speed` 场景自动关闭 ProRAW。
5. **一键入口**：13 Pro Max 没有操作按钮与相机控制按钮，入口为 App 内大快门按钮、锁屏/主屏小组件、以及 `oneclickcamera://preset/<id>` 深链（小组件点击后打开并套参，再按快门，避免误拍）。
6. **演唱会风险提示**：启用 `concert_stage` 时界面显示激光直射传感器风险与 LED 频闪条纹不可根除的说明；3x 长焦 f/2.8 比主摄 f/1.5 少 1.80 档，若切不过去会提示沿用当前镜头。

## 编译前需填写的 4 处配置项

| 位置 | 字段 | 说明 |
|---|---|---|
| `project.yml` | `PRODUCT_BUNDLE_IDENTIFIER: com.oneclickcamera.app` | **冻结后不要再改**；Sideloadly 续签必须与首次一致，否则多图标且丢标定数据 |
| `project.yml` | `IPHONEOS_DEPLOYMENT_TARGET: "16.0"` | 13 Pro Max 可运行，WidgetKit 与 SwiftUI 兼容基线 |
| `project.yml` | `CFBundleDisplayName` / `CFBundleShortVersionString` | 桌面显示名与版本号 |
| GitHub 仓库 | 可见性设为 **Public** | 公开仓库的 macOS runner 免费且不限分钟；不放任何证书或密钥 |

## Windows 无 Mac 构建与安装（¥0 路线 A）

1. 把本目录推到 **公开** GitHub 仓库的 `main` 分支。
2. 打开仓库 `Actions` → `Build Unsigned IPA (no Mac needed)` → `Run workflow`，约 5～10 分钟后从 Artifacts 下载 `OneClickCamera-unsigned.ipa`。
3. Windows 装**官网版 iTunes + iCloud**（若装过微软商店版先卸载）→ 从 sideloadly.io 装 Sideloadly → 数据线连 iPhone，手机点「信任此电脑」。
4. Sideloadly 拖入 IPA，`Apple account` 填**邮箱形式**的免费 Apple ID（主密码 + 2FA 验证码，不用 App 专用密码）→ 展开 Advanced Options → **取消 `Use automatic bundle ID`** 并手填 `com.oneclickcamera.app` → 点 Start。
5. 手机端授权：**设置 → 通用 → VPN 与设备管理 → 信任你的 Apple ID**；iOS 16+ 再开 **设置 → 隐私与安全性 → 开发者模式 → 打开并重启**。
6. **每 7 天续签**：同 Apple ID、同 Bundle ID、同一 IPA 覆盖安装，数据保留；过期闪退不要删 App，直接覆盖重装。

详细图文与报错处理见同工作区的 `免费签名与侧载操作步骤_13PM.md`。

## 真机标定（上线前的必要步骤）

见 `CALIBRATION.md`。每场景 ≥5 张、共约 40 张；App 内会把 `preset_id、实际 ISO/快门/WB/EV、用户微调、评分、废片标记` 写入 `Documents/calibration_13pm.csv`。满意率 <80% 或糊片率 >10% 时按规则降级锁定策略，不靠堆 ISO 硬救。

## 最可能在真机上出问题的 3 个点

1. **白平衡 K 方向**：Apple 的 `temperature` 换算在不同机型/光源下与直觉可能相反，必须先用灰卡在 5500K / 6500K 各拍一张验证，再决定是否反转映射。
2. **有界曝光的 ISO 采样时机**：v0.4 已在 `prepareCaptureExposure` 中先设 EV、等待 120ms 再采样，避免锁到旧 ISO；若现场仍出现首帧偏差，可在真机 CSV 里看 `actual_iso / actual_shutter_s` 再调等待时长。
3. **Sideloadly / iOS 版本兼容**：若 13 Pro Max 已升级到较新 iOS 且 Sideloadly 报 `Invalid file`，改用 AltStore/AltServer 侧载，仍为免费 7 天一签。
