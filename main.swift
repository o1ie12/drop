// Drop: one SAT word or math concept a day, from the Mac menu bar.
//
// The drops live in a plain text file (default ~/Downloads/claude/drops.md) so they can be written and
// topped up outside the app. Each day gets one drop: a missed one that's due for review, otherwise the next
// new one (alternating words and math by default). The menu bar drop is filled until you've looked at it.
//
// Light by design: no polling loop. The file is re-read only when it changes (checked when you open the panel
// or the day rolls over), and one slow timer (30 min, with tolerance) catches the day changing.

import Cocoa
import SwiftUI
import ServiceManagement
import UserNotifications

// MARK: - Colors: a warm paper ramp, one accent (cream by default; dark when chosen)

func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
    func ns(_ h: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1)
    }
    return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ns(dark) : ns(light) })
}

enum Palette {
    static let paper = dyn(0xF1EDE4, 0x1E1F1B)      // window background
    static let card = dyn(0xFBF9F4, 0x282924)       // the index card and grouped settings
    static let ink = dyn(0x23241F, 0xECEBE4)        // primary text
    static let secondary = dyn(0x6B6C63, 0xA3A398)  // secondary text
    static let muted = dyn(0x96968B, 0x77786E)      // labels, meta
    static let hairline = dyn(0xE3DED2, 0x34352F)
    static let onAccent = dyn(0xFBF9F4, 0x1E1F1B)

    /// Accent dark enough for text and filled buttons on the light card (4.5:1), lighter in dark mode
    static func accent(_ name: String) -> Color {
        switch name {
        case "blue": return dyn(0x3E7F94, 0xB2D6E1)
        case "lavender": return dyn(0x6A55A3, 0xB4A2E0)
        case "peach": return dyn(0xB0583A, 0xF0A586)
        default: return dyn(0x4F7449, 0x93B88C)
        }
    }
}

extension Font {
    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight, design: .monospaced) }
}

// MARK: - Drops file

struct DropItem: Identifiable, Hashable {
    enum Kind: String { case word, math }
    let kind: Kind
    let title: String
    var main = ""      // meaning (word) or rule (math)
    var example = ""
    var tip = ""
    var id: String { kind.rawValue + ":" + title.lowercased() }
}

var dropsURL: URL {
    let path = UserDefaults.standard.string(forKey: "dropsPath") ?? "~/Downloads/claude/drops.md"
    return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
}

func parseDrops(_ text: String) -> [DropItem] {
    var items: [DropItem] = []
    for line in text.components(separatedBy: .newlines) {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("## ") {
            let head = t.dropFirst(3)
            guard let colon = head.firstIndex(of: ":"),
                  let kind = DropItem.Kind(rawValue: head[..<colon].trimmingCharacters(in: .whitespaces).lowercased())
            else { continue }
            let title = head[head.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !title.isEmpty { items.append(DropItem(kind: kind, title: title)) }
        } else if !items.isEmpty, let colon = t.firstIndex(of: ":") {
            let key = t[..<colon].lowercased(), value = t[t.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "meaning", "rule": items[items.count - 1].main = value
            case "example": items[items.count - 1].example = value
            case "tip": items[items.count - 1].tip = value
            default: break
            }
        }
    }
    // Ignore duplicates (same kind and title)
    var seen = Set<String>()
    return items.filter { seen.insert($0.id).inserted }
}

// MARK: - State

struct DayEntry: Codable {
    var id: String
    var opened = false
    var result: String?        // "knew" or "missed"
    var review = false         // this day's drop was a review of a missed one
}

struct ReviewItem: Codable { var id: String; var due: String }

struct SavedState: Codable {
    var days: [String: DayEntry] = [:]
    var review: [ReviewItem] = []
}

func dayKey(_ date: Date = Date()) -> String {
    // The day rolls over at 4 am, so late nights still count as the same day (same as Today)
    let shifted = date.addingTimeInterval(-4 * 3600)
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    return f.string(from: shifted)
}

func addDays(_ key: String, _ n: Int) -> String {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    guard let d = f.date(from: key), let r = Calendar(identifier: .gregorian).date(byAdding: .day, value: n, to: d) else { return key }
    return f.string(from: r)
}

func prettyDay(_ key: String, _ format: String) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    guard let d = f.date(from: key) else { return key }
    let out = DateFormatter()
    out.dateFormat = format
    return out.string(from: d)
}

@MainActor final class Store: ObservableObject {
    static let shared = Store()
    @Published private(set) var items: [DropItem] = []
    @Published private(set) var state = SavedState()
    @Published private(set) var fileProblem: String?
    private var fileDate: Date?

    private let url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drop", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("state.json")
    }()

    init() {
        if let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(SavedState.self, from: data) { state = s }
        reloadIfChanged()
        ensureToday()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: url, options: .atomic) }
    }

    func reloadIfChanged(force: Bool = false) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: dropsURL.path)
        let mod = attrs?[.modificationDate] as? Date
        if !force, mod != nil, mod == fileDate { return }
        guard let text = try? String(contentsOf: dropsURL, encoding: .utf8) else {
            fileProblem = "Can't read \(dropsURL.path). Check the file exists and Drop is allowed to open that folder."
            return
        }
        fileDate = mod
        items = parseDrops(text)
        fileProblem = items.isEmpty ? "No drops found in \(dropsURL.lastPathComponent)." : nil
    }

    func item(_ id: String) -> DropItem? { items.first { $0.id == id } }

    var mix: String { UserDefaults.standard.string(forKey: "mix") ?? "alternate" }

    /// Picks today's drop if there isn't one yet: a due review first, then the next new drop.
    func ensureToday() {
        let today = dayKey()
        if let e = state.days[today], item(e.id) != nil { return }
        let ids = Set(items.map(\.id))
        if let r = state.review.filter({ $0.due <= today && ids.contains($0.id) }).min(by: { $0.due < $1.due }) {
            state.days[today] = DayEntry(id: r.id, review: true)
            save(); return
        }
        let used = Set(state.days.values.map(\.id))
        let fresh = items.filter { !used.contains($0.id) }
        let wanted: DropItem.Kind
        switch mix {
        case "words": wanted = .word
        case "math": wanted = .math
        default:
            let last = state.days.keys.filter { $0 < today }.max().flatMap { state.days[$0] }.flatMap { item($0.id) }
            wanted = last?.kind == .word ? .math : .word
        }
        if let pick = fresh.first(where: { $0.kind == wanted }) ?? (mix == "alternate" ? fresh.first : nil) {
            state.days[today] = DayEntry(id: pick.id)
            save()
        } else {
            objectWillChange.send()
        }
    }

    var todayEntry: DayEntry? { state.days[dayKey()] }
    var todayItem: DropItem? { todayEntry.flatMap { item($0.id) } }
    var isNew: Bool { todayEntry.map { !$0.opened } ?? false }

    func markOpened() {
        let k = dayKey()
        guard var e = state.days[k], !e.opened else { return }
        e.opened = true
        state.days[k] = e
        save()
    }

    func answer(knew: Bool) {
        let k = dayKey()
        guard var e = state.days[k] else { return }
        e.opened = true
        e.result = knew ? "knew" : "missed"
        state.days[k] = e
        state.review.removeAll { $0.id == e.id }
        if !knew { state.review.append(ReviewItem(id: e.id, due: addDays(k, 3))) }
        save()
    }

    func undoAnswer() {
        let k = dayKey()
        guard var e = state.days[k] else { return }
        if e.result == "missed" { state.review.removeAll { $0.id == e.id } }
        e.result = nil
        state.days[k] = e
        save()
    }

    // MARK: Stats

    var streak: Int {
        var k = dayKey(), n = 0
        if state.days[k]?.result == nil { k = addDays(k, -1) }
        while state.days[k]?.result != nil { n += 1; k = addDays(k, -1) }
        return n
    }

    var best: Int {
        var best = 0, run = 0, prev: String?
        for k in state.days.keys.sorted() where state.days[k]?.result != nil {
            run = (prev.map { addDays($0, 1) == k } ?? false) ? run + 1 : 1
            best = max(best, run); prev = k
        }
        return best
    }

    func knewRate(_ kind: DropItem.Kind) -> Int? {
        let answered = state.days.values.filter { $0.result != nil && item($0.id)?.kind == kind }
        guard !answered.isEmpty else { return nil }
        return Int((Double(answered.filter { $0.result == "knew" }.count) / Double(answered.count) * 100).rounded())
    }

    var newLeft: Int {
        let used = Set(state.days.values.map(\.id))
        return items.filter { item in
            !used.contains(item.id) && (mix == "alternate" || (mix == "words") == (item.kind == .word))
        }.count
    }

    var reviewList: [(DropItem, String)] {
        state.review.sorted { $0.due < $1.due }.compactMap { r in item(r.id).map { ($0, r.due) } }
    }
}

// MARK: - Views

/// Today's drop, set like a dictionary entry on an index card. The accent rule under the title is the signature.
struct Entry: View {
    @ObservedObject var store = Store.shared
    @AppStorage("accent") var accent = "blue"
    var big = false

    var body: some View {
        let acc = Palette.accent(accent)
        VStack(alignment: .leading, spacing: 0) {
            if let item = store.todayItem, let entry = store.todayEntry {
                HStack(spacing: 8) {
                    Text(meta(item, entry)).foregroundStyle(entry.review ? acc : Palette.muted)
                    Spacer()
                    Text(prettyDay(dayKey(), "EEE, MMM d")).foregroundStyle(Palette.muted)
                }
                .font(.mono(11))
                Text(item.title)
                    .font(.ui(big ? 40 : 28, .medium)).tracking(big ? -0.6 : -0.3)
                    .foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
                Rectangle().fill(acc).frame(height: 1.5).padding(.top, 8)
                VStack(alignment: .leading, spacing: big ? 12 : 8) {
                    if !item.main.isEmpty {
                        Text(item.main).font(.ui(big ? 17 : 15)).foregroundStyle(Palette.ink)
                    }
                    if !item.example.isEmpty {
                        Text(item.example).font(.ui(big ? 15 : 13)).foregroundStyle(Palette.secondary)
                    }
                    if !item.tip.isEmpty {
                        (Text("Tip  ").font(.mono(big ? 12 : 11)).foregroundColor(Palette.muted)
                         + Text(item.tip).font(.ui(big ? 14 : 12)).foregroundColor(Palette.secondary))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, big ? 16 : 12)
                answer(entry, acc).padding(.top, big ? 24 : 16)
            } else {
                Text(store.fileProblem == nil ? "Out of drops" : "Can't find the drops file")
                    .font(.ui(20, .medium)).foregroundStyle(Palette.ink)
                Text(store.fileProblem ?? "Every drop has been used. Ask Claude to add more to drops.md")
                    .font(.ui(13)).foregroundStyle(Palette.secondary).padding(.top, 8)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func meta(_ item: DropItem, _ entry: DayEntry) -> String {
        let n = (store.items.firstIndex(of: item) ?? 0) + 1
        let number = String(format: "No. %02d of %d", n, store.items.count)
        return [item.kind.rawValue, number, entry.review ? "review" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder func answer(_ entry: DayEntry, _ acc: Color) -> some View {
        if let result = entry.result {
            HStack {
                Text(result == "knew" ? "Knew it · next drop tomorrow"
                                      : "Missed · back \(prettyDay(addDays(dayKey(), 3), "EEE, MMM d"))")
                    .font(.mono(12)).foregroundStyle(Palette.secondary)
                Spacer()
                Button("Undo") { store.undoAnswer() }
                    .buttonStyle(.plain).font(.ui(12)).foregroundStyle(Palette.muted)
            }
            .frame(height: 32)
        } else {
            HStack(spacing: 8) {
                Button { store.answer(knew: true) } label: {
                    Text("Knew it").font(.ui(13, .medium)).foregroundStyle(Palette.onAccent)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(RoundedRectangle(cornerRadius: 8).fill(acc))
                        .contentShape(Rectangle())
                }
                Button { store.answer(knew: false) } label: {
                    Text("Didn't know").font(.ui(13, .medium)).foregroundStyle(Palette.ink)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.hairline, lineWidth: 1))
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(PressStyle())
        }
    }
}

/// A press is a small scale down; nothing moves on hover
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct PanelView: View {
    @ObservedObject var store = Store.shared
    @AppStorage("accent") var accent = "blue"
    var openWindow: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Entry().padding(20)
            Rectangle().fill(Palette.hairline).frame(height: 1)
            HStack(spacing: 8) {
                Text("\(store.streak)-day streak").foregroundStyle(Palette.muted)
                if store.newLeft < 7 && !store.items.isEmpty {
                    Text("\(store.newLeft) new left").foregroundStyle(Palette.accent(accent))
                        .help("Running low. Ask Claude to add more drops")
                }
                Spacer()
                Button("Open Drop", action: openWindow).buttonStyle(.plain)
                    .font(.ui(12)).foregroundStyle(Palette.secondary)
            }
            .font(.mono(11))
            .padding(.horizontal, 20).frame(height: 40)
        }
        .frame(width: 340)
        .background(Palette.card)
    }
}

struct WindowView: View {
    @ObservedObject var store = Store.shared
    @AppStorage("accent") var accent = "blue"
    @AppStorage("mix") var mix = "alternate"
    @AppStorage("appearance") var appearance = "light"
    @AppStorage("remind") var remind = false
    @AppStorage("remindMinutes") var remindMinutes = 8 * 60
    @State var loginOn = SMAppService.mainApp.status == .enabled
    @State var openReview: String?

    var body: some View {
        let acc = Palette.accent(accent)
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                Entry(big: true)
                    .padding(28)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Palette.card))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.hairline, lineWidth: 1))

                // Figures: one quiet row, no boxes
                HStack(alignment: .firstTextBaseline, spacing: 40) {
                    figure("\(store.streak)", "day streak")
                    figure("\(store.best)", "best streak")
                    figure(store.knewRate(.word).map { "\($0)%" } ?? "–", "words known")
                    figure(store.knewRate(.math).map { "\($0)%" } ?? "–", "math known")
                }
                .padding(.top, 32)

                label("Last 30 days").padding(.top, 32)
                last30(acc).padding(.top, 12)

                label("Review").padding(.top, 32)
                review.padding(.top, 8)

                label("Settings").padding(.top, 32)
                settings(acc).padding(.top, 12)

                Text("\(store.items.count) drops in the file · \(store.newLeft) new left")
                    .font(.mono(11)).foregroundStyle(Palette.muted).padding(.top, 12)
            }
            .padding(.horizontal, 32)
            .padding(.top, 40)       // clears the window buttons
            .padding(.bottom, 32)
            .frame(maxWidth: 624, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.paper)
        .onChange(of: mix) { _, _ in store.ensureToday() }
        .onChange(of: appearance) { _, v in NSApp.appearance = AppDelegate.appearance(for: v) }
        .onChange(of: remind) { _, on in Reminder.update(on: on, minutes: remindMinutes) }
        .onChange(of: remindMinutes) { _, m in Reminder.update(on: remind, minutes: m) }
        .onChange(of: loginOn) { _, on in
            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { loginOn = SMAppService.mainApp.status == .enabled }
        }
    }

    func label(_ text: String) -> some View {
        Text(text).font(.ui(13, .medium)).foregroundStyle(Palette.secondary)
    }

    func figure(_ value: String, _ name: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.ui(22, .medium)).monospacedDigit().foregroundStyle(Palette.ink)
            Text(name).font(.ui(12)).foregroundStyle(Palette.muted)
        }
    }

    // Filled = knew, faint = missed, empty = no drop that day
    func last30(_ acc: Color) -> some View {
        let today = dayKey()
        let keys = (0..<30).reversed().map { addDays(today, -$0) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                ForEach(keys, id: \.self) { k in
                    let r = store.state.days[k]?.result
                    RoundedRectangle(cornerRadius: 2)
                        .fill(r == "knew" ? acc : r == "missed" ? acc.opacity(0.3) : Palette.hairline)
                        .frame(width: 12, height: 12)
                        .help(prettyDay(k, "MMM d") + (r.map { ": \($0)" } ?? ""))
                }
            }
            HStack(spacing: 16) {
                key(acc, "knew"); key(acc.opacity(0.3), "missed"); key(Palette.hairline, "no drop")
            }
        }
    }

    func key(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(text).font(.mono(11)).foregroundStyle(Palette.muted)
        }
    }

    @ViewBuilder var review: some View {
        if store.reviewList.isEmpty {
            Text("Nothing to review. Drops you miss come back 3 days later and wait here until then")
                .font(.ui(13)).foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(spacing: 0) {
                ForEach(store.reviewList, id: \.0.id) { item, due in
                    VStack(alignment: .leading, spacing: 4) {
                        Button { openReview = openReview == item.id ? nil : item.id } label: {
                            HStack(spacing: 8) {
                                Text(item.title).font(.ui(14)).foregroundStyle(Palette.ink)
                                Text(item.kind.rawValue).font(.mono(11)).foregroundStyle(Palette.muted)
                                Spacer()
                                Text("back " + prettyDay(due, "MMM d")).font(.mono(11)).foregroundStyle(Palette.muted)
                            }
                            .frame(height: 36).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if openReview == item.id {
                            Text(item.main).font(.ui(13)).foregroundStyle(Palette.ink)
                            if !item.example.isEmpty { Text(item.example).font(.ui(12)).foregroundStyle(Palette.secondary) }
                            Spacer().frame(height: 8)
                        }
                        Rectangle().fill(Palette.hairline).frame(height: 1)
                    }
                }
            }
        }
    }

    // A grouped list like System Settings: card surface, hairline dividers, native controls
    func settings(_ acc: Color) -> some View {
        VStack(spacing: 0) {
            row("Mix") {
                Picker("", selection: $mix) {
                    Text("Alternate").tag("alternate"); Text("Words").tag("words"); Text("Math").tag("math")
                }.pickerStyle(.segmented).labelsHidden().frame(width: 220)
            }
            divider
            row("Appearance") {
                Picker("", selection: $appearance) {
                    Text("Light").tag("light"); Text("Dark").tag("dark"); Text("System").tag("system")
                }.pickerStyle(.segmented).labelsHidden().frame(width: 220)
            }
            divider
            row("Accent") {
                HStack(spacing: 12) {
                    ForEach(["sage", "blue", "lavender", "peach"], id: \.self) { name in
                        Button { accent = name } label: {
                            Circle().fill(Palette.accent(name)).frame(width: 14, height: 14)
                                .overlay(Circle().stroke(Palette.ink.opacity(accent == name ? 0.6 : 0), lineWidth: 1).padding(-3))
                        }.buttonStyle(.plain).help(name.capitalized)
                    }
                }
            }
            divider
            row("Daily reminder") {
                HStack(spacing: 8) {
                    if remind {
                        DatePicker("", selection: remindTime, displayedComponents: .hourAndMinute).labelsHidden()
                    }
                    Toggle("", isOn: $remind).toggleStyle(.switch).controlSize(.small).labelsHidden().tint(acc)
                }
            }
            divider
            row("Open at login") {
                Toggle("", isOn: $loginOn).toggleStyle(.switch).controlSize(.small).labelsHidden().tint(acc)
            }
            divider
            row("Drops file") {
                HStack(spacing: 12) {
                    Text(dropsURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .font(.mono(11)).foregroundStyle(Palette.muted).lineLimit(1).truncationMode(.head)
                    Button("Reload") { store.reloadIfChanged(force: true); store.ensureToday() }
                        .buttonStyle(.plain).font(.ui(12, .medium)).foregroundStyle(acc)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(Palette.card))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Palette.hairline, lineWidth: 1))
    }

    var divider: some View { Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 16) }

    func row<V: View>(_ label: String, @ViewBuilder _ content: () -> V) -> some View {
        HStack {
            Text(label).font(.ui(13)).foregroundStyle(Palette.ink)
            Spacer()
            content()
        }
        .padding(.horizontal, 16).frame(height: 44)
    }

    var remindTime: Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: remindMinutes / 60, minute: remindMinutes % 60, second: 0, of: Date()) ?? Date()
        } set: { d in
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            remindMinutes = (c.hour ?? 8) * 60 + (c.minute ?? 0)
        }
    }
}

// MARK: - Daily reminder (a local notification; nothing leaves the Mac)

enum Reminder {
    static func update(on: Bool, minutes: Int) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["drop.daily"])
        guard on else { return }
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Today's drop is ready"
            content.body = "One word or one concept. Takes a minute."
            var when = DateComponents()
            when.hour = minutes / 60
            when.minute = minutes % 60
            center.add(UNNotificationRequest(identifier: "drop.daily", content: content,
                                             trigger: UNCalendarNotificationTrigger(dateMatching: when, repeats: true)))
        }
    }
}

// MARK: - App

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    var statusItem: NSStatusItem!
    let popover = NSPopover()
    var window: NSWindow?
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        applyAppearance()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.action = #selector(clicked)
        statusItem.button?.target = self
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: PanelView(openWindow: { [weak self] in self?.showWindow() }))

        refresh()
        // Catch the day changing without polling: one slow timer, plus wake and day-change notifications
        timer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { _ in Task { @MainActor in self.refresh() } }
        timer?.tolerance = 300
        for name in [NSNotification.Name.NSCalendarDayChanged] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in Task { @MainActor in self.refresh() } }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in self.refresh() }
        }
    }

    // Cream (light) by default, like Today; can follow the system or stay dark
    static func appearance(for value: String) -> NSAppearance? {
        switch value {
        case "dark": return NSAppearance(named: .darkAqua)
        case "system": return nil
        default: return NSAppearance(named: .aqua)
        }
    }
    func applyAppearance() {
        NSApp.appearance = AppDelegate.appearance(for: UserDefaults.standard.string(forKey: "appearance") ?? "light")
    }

    func refresh() {
        Store.shared.reloadIfChanged()
        Store.shared.ensureToday()
        updateIcon()
    }

    func updateIcon() {
        let name = Store.shared.isNew ? "drop.fill" : "drop"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Drop")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    @objc func clicked() {
        if NSApp.currentEvent?.type == .rightMouseUp { showMenu(); return }
        if popover.isShown { popover.performClose(nil); return }
        refresh()
        guard let button = statusItem.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        Store.shared.markOpened()
        updateIcon()
    }

    func showMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Drop", action: #selector(showWindow), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Drop", action: #selector(NSApp.terminate), keyEquivalent: "q")
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc func showWindow() {
        popover.performClose(nil)
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 760),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Drop"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 480, height: 500)
            w.contentViewController = NSHostingController(rootView: WindowView())
            w.setContentSize(NSSize(width: 640, height: 760))
            w.setFrameAutosaveName("DropWindow")
            if !w.setFrameUsingName("DropWindow") { w.center() }
            window = w
        }
        refresh()
        Store.shared.markOpened()
        updateIcon()
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // Back to menu bar only when the window closes
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow(); return true
    }
}

final class WindowCloseWatcher: NSObject {
    static func start() {
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { n in
            if (n.object as? NSWindow)?.title == "Drop" { NSApp.setActivationPolicy(.accessory) }
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    WindowCloseWatcher.start()

    // Edit and window menus so ⌘Q, ⌘W and copy work in the window
    let mainMenu = NSMenu(), appItem = NSMenuItem(), editItem = NSMenuItem()
    mainMenu.addItem(appItem); mainMenu.addItem(editItem)
    let appMenu = NSMenu(); appItem.submenu = appMenu
    appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    appMenu.addItem(withTitle: "Quit Drop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let edit = NSMenu(title: "Edit"); editItem.submenu = edit
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    app.mainMenu = mainMenu
    withExtendedLifetime(delegate) { app.run() }
}
