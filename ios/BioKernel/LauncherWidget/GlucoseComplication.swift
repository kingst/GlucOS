//
//  GlucoseComplication.swift
//  LauncherWidget
//
//  Glucose on the watch face: the reading the watch app's glucose page was
//  last showing, whether the watch read it from the sensor itself or the
//  phone sent it (dev/backlog/direct-g7-watch.md sections 4.6 and 9).
//
//  The watch app writes a snapshot into a keychain group it shares with this
//  extension and reloads this timeline on each new reading. Reloads from the
//  background are budgeted by watchOS, so the face can run a reading or two
//  behind the app; what it must never do is show an old number as current.
//  Each timeline therefore ends with an entry at the moment the reading goes
//  stale, which shows no number, and that entry is what stays on the face if
//  the app stops.
//

import WidgetKit
import SwiftUI

struct GlucoseEntry: TimelineEntry {
    let date: Date
    let snapshot: WatchComplicationSnapshot?

    /// nil when there is no reading, or the one there is has gone stale by
    /// this entry's date.
    var shown: WatchComplicationSnapshot? {
        guard let snapshot, !snapshot.isStale(at: date) else { return nil }
        return snapshot
    }

    static func sample(at date: Date) -> GlucoseEntry {
        let reading = StateGlucoseReadings(at: date.addingTimeInterval(-120), glucoseReadingInMgDl: 112, trend: "↘")
        return GlucoseEntry(date: date, snapshot: WatchComplicationSnapshot(reading: reading, source: .watch))
    }
}

struct GlucoseProvider: TimelineProvider {
    func placeholder(in context: Context) -> GlucoseEntry {
        return .sample(at: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (GlucoseEntry) -> Void) {
        let now = Date()
        completion(context.isPreview ? .sample(at: now) : GlucoseEntry(date: now, snapshot: WatchComplicationStore.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<GlucoseEntry>) -> Void) {
        let now = Date()
        let snapshot = WatchComplicationStore.load()
        let entries = WatchComplicationSnapshot.timelineDates(for: snapshot, now: now)
            .map { GlucoseEntry(date: $0, snapshot: snapshot) }
        // The watch app reloads this on every new reading. Left alone, the
        // last entry (no number) stands.
        completion(Timeline(entries: entries, policy: .never))
    }
}

struct GlucoseComplicationView: View {
    @Environment(\.widgetFamily) private var family
    let entry: GlucoseEntry

    /// Nothing recent enough to show.
    private static let noReading = "--"

    private var value: String {
        guard let shown = entry.shown else { return Self.noReading }
        return String(format: "%0.0f", shown.reading.glucoseReadingInMgDl)
    }

    private var trend: String {
        return entry.shown?.reading.trend ?? ""
    }

    /// The number with its trend arrow, and nothing else. No age beside it: a
    /// reading is only up while it is recent, so the number being there is
    /// what says it is current.
    private var glucose: String {
        return value + trend
    }

    var body: some View {
        switch family {
        case .accessoryInline:
            Text(glucose)
        case .accessoryRectangular:
            Text(glucose)
                .font(.system(size: 34, weight: .semibold, design: .rounded))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .accessoryCorner:
            // The corner itself fits about three digits, so the arrow rides
            // on the curve beside it.
            Text(value)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .widgetLabel {
                    Text(trend)
                }
        default:
            Text(glucose)
                .font(.system(size: 22, weight: .semibold, design: .rounded))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
        }
    }
}

struct GlucoseComplication: Widget {
    let kind: String = WatchComplicationStore.widgetKind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: GlucoseProvider()) { entry in
            GlucoseComplicationView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Glucose")
        .description("Your latest glucose reading, from the watch or the phone.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}

/// The extension's entry point: the launcher it always had, and glucose.
@main
struct BioKernelWidgets: WidgetBundle {
    var body: some Widget {
        LauncherWidget()
        GlucoseComplication()
    }
}

#Preview(as: .accessoryRectangular) {
    GlucoseComplication()
} timeline: {
    GlucoseEntry.sample(at: .now)
    GlucoseEntry(date: .now, snapshot: nil)
}
