import SwiftUI
import WidgetKit
import ActivityKit

private struct LyricsEntry: TimelineEntry {
    var date: Date
    var snapshot: HomeLyricsSnapshot
}

private struct LyricsProvider: TimelineProvider {
    func placeholder(in context: Context) -> LyricsEntry { LyricsEntry(date: Date(), snapshot: .empty()) }
    func getSnapshot(in context: Context, completion: @escaping (LyricsEntry) -> Void) {
        completion(LyricsEntry(date: Date(), snapshot: HomeLyricsSharedStore.load()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<LyricsEntry>) -> Void) {
        let now = Date()
        let snapshot = HomeLyricsSharedStore.load()
        let entries = snapshot.scheduledEntries(at: now).map { LyricsEntry(date: $0.date, snapshot: $0.snapshot) }
        completion(Timeline(entries: entries, policy: .never))
    }
}

private struct HomeLyricsView: View {
    @Environment(\.widgetFamily) private var family
    var entry: LyricsEntry

    private var live: Bool { entry.snapshot.isPlaying && entry.snapshot.isRecent(at: entry.date) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "text.quote")
                Text("Lyrics").font(.caption.weight(.semibold))
                Spacer(minLength: 0)
                if live { Image(systemName: "waveform").accessibilityLabel("Playing") }
            }
            .foregroundStyle(.secondary)
            if !entry.snapshot.enabled {
                Text("Home Screen lyrics are off").font(.headline)
                Text("Enable them in Medio Settings.").font(.caption).foregroundStyle(.secondary)
            } else if entry.snapshot.title.isEmpty {
                Text("Play a song in Medio").font(.headline)
                Text("Your current lyrics appear here.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text(live && !entry.snapshot.line.isEmpty ? entry.snapshot.line : entry.snapshot.title)
                    .font(family == .systemSmall ? .headline : .title3.weight(.bold))
                    .lineLimit(family == .systemSmall ? 3 : 2)
                    .minimumScaleFactor(0.85)
                if live, !entry.snapshot.nextLine.isEmpty, family != .systemSmall {
                    Text(entry.snapshot.nextLine).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Text(live && !entry.snapshot.line.isEmpty ? entry.snapshot.title : entry.snapshot.artist)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if !live { Text("Open lyrics").font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(URL(string: "medio://lyrics"))
        .lyricsWidgetBackground()
    }
}

private extension View {
    @ViewBuilder func lyricsWidgetBackground() -> some View {
        if #available(iOSApplicationExtension 17.0, *) {
            self.containerBackground(for: .widget) { Color(.secondarySystemBackground) }
        } else { self.padding().background(Color(.secondarySystemBackground)) }
    }
}

struct MedioHomeLyricsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: HomeLyricsSharedStore.widgetKind, provider: LyricsProvider()) { HomeLyricsView(entry: $0) }
            .configurationDisplayName("Medio Lyrics")
            .description("Lyrics from your current song. iOS controls refresh timing; tap to open live lyrics.")
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@available(iOSApplicationExtension 16.2, *)
struct MedioLiveLyricsWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MedioLyricsActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 7) {
                Label("Lyrics", systemImage: "text.quote").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(context.isStale ? context.state.title : context.state.line)
                    .font(.title3.weight(.bold)).lineLimit(3)
                if !context.isStale, !context.state.nextLine.isEmpty {
                    Text(context.state.nextLine).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Text([context.state.title, context.state.artist].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding()
            .activityBackgroundTint(Color(.secondarySystemBackground))
            .widgetURL(URL(string: "medio://lyrics"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Image(systemName: "text.quote").foregroundStyle(.secondary) }
                DynamicIslandExpandedRegion(.trailing) { Text("Medio").font(.caption).foregroundStyle(.secondary) }
                DynamicIslandExpandedRegion(.center) { Text(context.state.title).font(.caption.weight(.semibold)).lineLimit(1) }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(context.isStale ? context.state.title : context.state.line).font(.headline).lineLimit(2)
                        if !context.isStale { Text(context.state.nextLine).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: "text.quote")
            } compactTrailing: {
                Text(context.isStale ? "Medio" : String(context.state.line.prefix(25))).font(.caption2).lineLimit(1)
            } minimal: {
                Image(systemName: "text.quote")
            }
            .widgetURL(URL(string: "medio://lyrics"))
        }
    }
}

@main
struct MedioLyricsWidgetBundle: WidgetBundle {
    var body: some Widget {
        MedioHomeLyricsWidget()
        MedioLiveLyricsWidget()
    }
}
