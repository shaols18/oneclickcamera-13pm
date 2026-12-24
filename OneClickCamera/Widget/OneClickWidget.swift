import SwiftUI
import WidgetKit

struct PresetEntry: TimelineEntry {
    let date: Date
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> PresetEntry {
        PresetEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (PresetEntry) -> Void) {
        completion(PresetEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PresetEntry>) -> Void) {
        completion(Timeline(entries: [PresetEntry(date: Date())], policy: .never))
    }
}

struct OneClickWidgetView: View {
    var entry: Provider.Entry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("一键拍照 13PM")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
            ForEach([
                ("晴天风景", "sunny_outdoor_landscape"),
                ("夜景人像", "night_portrait_handheld"),
                ("演唱会", "concert_stage")
            ], id: \.1) { title, id in
                Link(destination: URL(string: "oneclickcamera://preset/\(id)")!) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 3)
                }
            }
        }
        .padding(10)
    }
}

@main
struct OneClickWidgetBundle: WidgetBundle {
    var body: some Widget {
        OneClickWidget()
    }
}

struct OneClickWidget: Widget {
    let kind = "OneClickWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: Provider()) { entry in
            OneClickWidgetView(entry: entry)
        }
        .configurationDisplayName("一键拍照")
        .description("快速套用 iPhone 13 Pro Max 场景预设（打开后点快门拍摄）")
        .supportedFamilies([.systemSmall])
    }
}
