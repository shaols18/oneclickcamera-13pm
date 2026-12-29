import SwiftUI

@main
struct OneClickCameraApp: App {
    @State private var deepLinkPresetID: String?

    init() {
        // v0.11.22：一次性设备能力探测，结果写 Documents/device_caps.txt。
        // 用来确认「虚拟多摄能否同时拿到真深度图 + 固定色温」，
        // 把虚化改造的可行性从推测变成实测。
        DeviceCapabilityProbe.runOnceIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(deepLinkPresetID: $deepLinkPresetID)
                .onOpenURL { url in
                    // oneclickcamera://preset/<preset_id>
                    if url.host == "preset", let id = url.pathComponents.last {
                        deepLinkPresetID = id
                    }
                }
        }
    }
}
