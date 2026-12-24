# 一键拍照 13PM（v0.1 首版工程）

iPhone 13 Pro Max 单机型、纯端侧「一键套用场景预设并拍照」App。**不联网、不调云端模型、照片直接进相册**，全部参数来自随包内置的 `presets_13pm_v0.1.json`。

> 状态：**v0.1 待真机标定**。本机为 Windows，无法编译 Swift；代码按 Apple 官方公开 API 逐项核对，首次编译以 GitHub Actions 结果为准。

## 文件树

```
OneClickCamera13PM/
├── project.yml                              # XcodeGen 规格（不提交 .xcodeproj）
├── .github/workflows/build-unsigned.yml     # macOS runner 编未签名 IPA
├── OneClickCamera/
│   ├── App/OneClickCameraApp.swift          # App 入口 + 深链 oneclickcamera://preset/<id>
│   ├── App/ContentView.swift                # 8+1 场景、一键快门、EV 微调、评分/废片标记
│   ├── Camera/CameraService.swift           # AVFoundation 会话、实体镜头、曝光/白平衡、拍照与存相册
│   ├── Camera/PresetStore.swift             # 预设 JSON 解码 + 硬件能力校验
│   ├── Camera/CalibrationLog.swift          # 本地 CSV 标定日志
│   ├── Widget/OneClickWidget.swift          # 锁屏/主屏小组件（深链入口）
│   └── Resources/presets_13pm_v0.1.json     # 8 核心 + 1 可选演唱会预设（原样纳入）
├── CALIBRATION.md                           # 真机标定记录表与判定规则
└── README.md
```

## 关键实现口径（与预设 JSON 的差异已如实说明）

1. **只用实体镜头**：`builtInWideAngleCamera` / `builtInUltraWideCamera` / `builtInTelephotoCamera`；禁用 `builtInTripleCamera` 等虚拟融合设备（官方不支持 `.custom` 曝光与自定义白平衡锁定）。
2. **AVFoundation 不支持「只锁 ISO、快门自动」或「只锁快门、ISO 自动」**：`setExposureModeCustom(duration:iso:)` 必须同时给两者。本实现按场景分级：
   - `hybrid` / `auto` 场景（1～6、8）→ `.continuousAutoExposure` + `setExposureTargetBias(ev_bias + 微调)`，锁 WB 与连续 AF，保留 `.balanced` 深度融合与夜景多帧；界面会提示「已降级为自动测光 + EV 补偿」。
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
2. **快门优先场景的 ISO 采样时机**：`.continuousAutoExposure` 期间 `device.iso` 可能尚未收敛就切到 `.custom`，导致首帧偏亮/偏暗；若出现，在 `CameraService.applyPreset` 采样前增加 100～200ms 稳定等待或用 KVO 观察 `device.iso`。
3. **Sideloadly / iOS 版本兼容**：若 13 Pro Max 已升级到较新 iOS 且 Sideloadly 报 `Invalid file`，改用 AltStore/AltServer 侧载，仍为免费 7 天一签。
