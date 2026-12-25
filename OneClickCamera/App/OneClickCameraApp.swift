import SwiftUI

@main
struct OneClickCameraApp: App {
    @State private var deepLinkPresetID: String?

    var body: some Scene {
        WindowGroup {
            RotationHostView {
                ContentView(deepLinkPresetID: $deepLinkPresetID)
            }
            .onOpenURL { url in
                    // oneclickcamera://preset/<preset_id>
                    if url.host == "preset", let id = url.pathComponents.last {
                        deepLinkPresetID = id
                    }
                }
        }
    }
}
