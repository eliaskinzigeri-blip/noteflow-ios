import SwiftUI
import WidgetKit

/// Widget Batterie (écran d'accueil et écran verrouillé) : pourcentage, heure d'extinction prévue, état de la prise.
struct BatteryEntry: TimelineEntry {
    let date: Date
    let snap: BatterySnapshot?
}

struct BatteryProvider: TimelineProvider {
    func placeholder(in context: Context) -> BatteryEntry {
        BatteryEntry(date: Date(), snap: BatterySnapshot(level: 67, end: Date().addingTimeInterval(5.6 * 3600), charging: false, lowPower: false,
                                                         plugOn: false, plan: "Charge prévue à 5h10 pour avoir 80 % à 7h", boost: nil, hot: nil, at: Date()))
    }

    func getSnapshot(in context: Context, completion: @escaping (BatteryEntry) -> Void) {
        completion(BatteryShared.load().map { BatteryEntry(date: Date(), snap: $0) } ?? placeholder(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BatteryEntry>) -> Void) {
        // L'app recharge le widget à chaque changement ; sinon nouvelle lecture dans 15 minutes
        let entry = BatteryEntry(date: Date(), snap: BatteryShared.load())
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(900))))
    }
}

struct BatteryWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: BatteryShared.widgetKind, provider: BatteryProvider()) { entry in
            BatteryWidgetView(entry: entry)
                .containerBackground(for: .widget) { Color(red: 0.11, green: 0.11, blue: 0.13) }
        }
        .configurationDisplayName("Batterie")
        .description("Ton pourcentage, l’heure où l’iPhone s’éteint et la recharge intelligente.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

private func clock(_ d: Date) -> String {
    let c = Calendar.current.dateComponents([.hour, .minute], from: d)
    return String(format: "%dh%02d", c.hour ?? 0, c.minute ?? 0)
}

struct BatteryWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: BatteryEntry

    private var color: Color {
        guard let s = entry.snap else { return .white }
        return s.charging ? .green : s.level <= 20 ? .red : s.level <= 35 ? .orange : (s.lowPower ? .yellow : .white)
    }

    /// « jusqu'à 23h10 », « en charge », « charge rapide → 80 % »
    private var status: String {
        guard let s = entry.snap else { return "Ouvre NoteFlow" }
        if let b = s.boost { return "charge rapide → \(b) %" }
        if s.charging { return "en charge" }
        if let e = s.end, e > entry.date { return "jusqu’à \(clock(e))" }
        return "\(s.level) %"
    }

    var body: some View {
        let s = entry.snap
        switch family {
        case .accessoryInline:
            Text(s.map { "\($0.level) % · \(status)" } ?? "Batterie")
        case .accessoryCircular:
            Gauge(value: Double(s?.level ?? 0), in: 0...100) {
                Image(systemName: s?.charging == true ? "bolt.fill" : "battery.50percent")
            } currentValueLabel: {
                Text("\(s?.level ?? 0)")
            }
            .gaugeStyle(.accessoryCircular)
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 1) {
                Label("\(s?.level ?? 0) %", systemImage: s?.charging == true ? "battery.100percent.bolt" : "battery.75percent")
                    .font(.headline)
                if let e = s?.end, s?.charging == false, e > entry.date {
                    (Text("encore ") + Text(e, style: .relative)).font(.caption).lineLimit(1)
                }
                Text(status).font(.caption).lineLimit(1)
            }
        default:
            box
        }
    }

    private var box: some View {
        let s = entry.snap
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: s?.charging == true ? "battery.100percent.bolt" : "battery.75percent").foregroundStyle(color)
                Text("\(s?.level ?? 0) %").font(.system(size: 30, weight: .bold)).monospacedDigit()
                if s?.lowPower == true { Image(systemName: "leaf.fill").font(.caption).foregroundStyle(.yellow) }
            }
            ProgressView(value: Double(s?.level ?? 0), total: 100).tint(color)
            if let e = s?.end, s?.charging == false, e > entry.date {
                Text("S’éteint vers \(clock(e))").font(.caption.weight(.semibold))
                (Text("encore ") + Text(e, style: .relative)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            } else {
                Text(status).font(.caption.weight(.semibold))
            }
            Spacer(minLength: 0)
            if let s, s.hot == true {
                Label("Trop chaud : pause", systemImage: "thermometer.high").font(.caption2).foregroundStyle(.orange).lineLimit(1)
            } else if let plan = s?.plan, family == .systemMedium || s?.plugOn != nil {
                Label(family == .systemMedium ? plan : (s?.plugOn == true ? "Prise allumée" : "Prise coupée"), systemImage: "powerplug.fill")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
