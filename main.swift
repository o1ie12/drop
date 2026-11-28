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

// MARK: - Colors: native label colors for text, a warm off-white window, one accent

func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
    func ns(_ h: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1)
    }
    return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ns(dark) : ns(light) })
}

enum Palette {
    static let window = dyn(0xF6F4EF, 0x1C1C1E)     // warm off-white, not beige
    static let surface = dyn(0xFFFFFF, 0x2A2A2D)    // cards
    static let tertiary = Color(nsColor: .tertiaryLabelColor)
    static let fill = Color.primary.opacity(0.045)  // inset blocks and the secondary button
    static let hairline = Color.primary.opacity(0.07)
    static let onAccent = dyn(0xFFFFFF, 0x10181B)

    /// Strong enough for white text in light mode; lighter (with dark text) in dark mode
    static func accent(_ name: String) -> Color {
        switch name {
        case "sage": return dyn(0x4F7449, 0x9CC294)
        case "lavender": return dyn(0x6A55A3, 0xB9A8E6)
        case "peach": return dyn(0xB0583A, 0xF2AA8A)
        default: return dyn(0x357A92, 0x8CC8DC)
        }
    }
}

/// A white card with a soft neutral shadow and a hairline edge
struct CardBackground: ViewModifier {
    var radius: CGFloat = 16
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Palette.surface)
                .shadow(color: .black.opacity(0.05), radius: 1, y: 1)
                .shadow(color: .black.opacity(0.05), radius: 16, y: 6))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))
    }
}
extension View { func card(_ radius: CGFloat = 16) -> some View { modifier(CardBackground(radius: radius)) } }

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

/// Today's card: kind and card number, the word, its meaning, an example block and a tip
struct Entry: View {
    @ObservedObject var store = Store.shared
    @AppStorage("accent") var accent = "blue"
    var big = false

    var body: some View {
        let acc = Palette.accent(accent)
        VStack(alignment: .leading, spacing: 0) {
            if let item = store.todayItem, let entry = store.todayEntry {
                HStack(spacing: 6) {
                    Text(entry.review ? "Review · \(item.kind == .word ? "Word" : "Math")" : (item.kind == .word ? "Word" : "Math"))
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(acc)
                    Spacer()
                    Text(number(item)).font(.system(size: 12)).monospacedDigit().foregroundStyle(Palette.tertiary)
                }
                Text(item.title)
                    .font(.system(size: big ? 44 : 30, weight: .semibold)).tracking(big ? -1.1 : -0.6)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, big ? 8 : 4)
                if !item.main.isEmpty {
                    Text(item.main).font(.system(size: big ? 17 : 15)).foregroundStyle(.primary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, big ? 8 : 4)
                }
                if !item.example.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Example").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.tertiary)
                        Text(item.example).font(.system(size: big ? 15 : 13)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.fill))
                    .padding(.top, big ? 20 : 16)
                }
                if !item.tip.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "lightbulb").font(.system(size: 12)).foregroundStyle(Palette.tertiary)
                        Text(item.tip).font(.system(size: big ? 14 : 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 12).padding(.horizontal, 4)
                }
                answer(entry, acc).padding(.top, big ? 24 : 20)
            } else {
                Text(store.fileProblem == nil ? "Out of drops" : "Can't find the drops file")
                    .font(.system(size: 20, weight: .semibold))
                Text(store.fileProblem ?? "Every drop has been used. Ask Claude to add more to drops.md")
                    .font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 6)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func number(_ item: DropItem) -> String {
        "No. \((store.items.firstIndex(of: item) ?? 0) + 1) of \(store.items.count)"
    }

    @ViewBuilder func answer(_ entry: DayEntry, _ acc: Color) -> some View {
        if let result = entry.result {
            let knew = result == "knew"
            HStack(spacing: 10) {
                Image(systemName: knew ? "checkmark.circle.fill" : "arrow.uturn.backward.circle.fill")
                    .font(.system(size: 20)).foregroundStyle(acc)
                VStack(alignment: .leading, spacing: 1) {
                    Text(knew ? "Knew it" : "Coming back").font(.system(size: 13, weight: .semibold))
                    Text(knew ? "Next drop tomorrow" : "Back on \(prettyDay(addDays(dayKey(), 3), "EEEE, MMM d"))")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Undo") { store.undoAnswer() }.buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).frame(height: big ? 52 : 48)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.fill))
        } else {
            HStack(spacing: 8) {
                Button { store.answer(knew: true) } label: {
                    Label("Knew it", systemImage: "checkmark")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.onAccent)
                        .frame(maxWidth: .infinity, minHeight: big ? 38 : 34)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(acc))
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.return, modifiers: [])
                Button { store.answer(knew: false) } label: {
                    Label("Didn't know", systemImage: "xmark")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: big ? 38 : 34)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.fill))
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.delete, modifiers: [])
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
            .opacity(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The menu bar popover keeps the native frosted background
struct PanelView: View {
    @ObservedObject var store = Store.shared
    @AppStorage("accent") var accent = "blue"
    var openWindow: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Entry().padding(20)
            Rectangle().fill(Palette.hairline).frame(height: 1)
            HStack(spacing: 6) {
                // Orange flame while the streak is alive, grey outline at zero
                Image(systemName: store.streak > 0 ? "flame.fill" : "flame").font(.system(size: 11))
                    .foregroundStyle(store.streak > 0 ? Color(nsColor: .systemOrange) : Palette.tertiary)
                Text("\(store.streak)-day streak").foregroundStyle(.secondary)
                if store.newLeft < 7 && !store.items.isEmpty {
                    Text("· \(store.newLeft) left").foregroundStyle(Palette.accent(accent))
                        .help("Running low. Ask Claude to add more drops")
                }
                Spacer()
                Button(action: openWindow) {
                    HStack(spacing: 4) { Text("Stats and review"); Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold)) }
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 20).frame(height: 40)
        }
        .frame(width: 340)
    }
}

struct WindowView: View {
    @ObservedObject var store = Store.shared
    @AppStorage("accent") var accent = "blue"
    @State var openReview: String?

    var body: some View {
        let acc = Palette.accent(accent)
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center) {
                    Text(prettyDay(dayKey(), "EEEE, MMMM d")).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                    Spacer()
                    Button { (NSApp.delegate as? AppDelegate)?.showSettings() } label: {
                        Image(systemName: "gearshape").font(.system(size: 14)).foregroundStyle(.secondary)
                            .frame(width: 28, height: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("Settings")
                }

                Entry(big: true).padding(28).card().padding(.top, 12)

                activity(acc).padding(20).card().padding(.top, 16)

                review.padding(.top, 32)
            }
            .padding(.horizontal, 28)
            .padding(.top, 12)
            .padding(.bottom, 28)
            .frame(maxWidth: 600, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Palette.window)
    }

    // One card: the four figures, then the last 30 days
    func activity(_ acc: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                figure("\(store.streak)", "Day streak")
                Rectangle().fill(Palette.hairline).frame(width: 1, height: 36)
                figure("\(store.best)", "Best").padding(.leading, 16)
                Rectangle().fill(Palette.hairline).frame(width: 1, height: 36)
                figure(store.knewRate(.word).map { "\($0)%" } ?? "–", "Words known").padding(.leading, 16)
                Rectangle().fill(Palette.hairline).frame(width: 1, height: 36)
                figure(store.knewRate(.math).map { "\($0)%" } ?? "–", "Math known").padding(.leading, 16)
            }
            Rectangle().fill(Palette.hairline).frame(height: 1).padding(.vertical, 16)
            HStack {
                Text("Last 30 days").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 12) { key(acc, "Knew"); key(acc.opacity(0.3), "Missed") }
            }
            let today = dayKey()
            HStack(spacing: 4) {
                ForEach((0..<30).reversed().map { addDays(today, -$0) }, id: \.self) { k in
                    let r = store.state.days[k]?.result
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(r == "knew" ? acc : r == "missed" ? acc.opacity(0.3) : Palette.fill)
                        .aspectRatio(1, contentMode: .fit)
                        .help(prettyDay(k, "EEE, MMM d") + (r.map { ": \($0)" } ?? ""))
                }
            }
            .padding(.top, 12)
        }
    }

    func figure(_ value: String, _ name: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 22, weight: .semibold)).monospacedDigit()
            Text(name).font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func key(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    var review: some View { VStack(alignment: .leading, spacing: 0) { reviewContent } }

    @ViewBuilder var reviewContent: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Review").font(.system(size: 15, weight: .semibold))
            if !store.reviewList.isEmpty {
                Text("\(store.reviewList.count)").font(.system(size: 13)).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        if store.reviewList.isEmpty {
            Text("Drops you miss come back after 3 days. They wait here until then.")
                .font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 6)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(spacing: 0) {
                ForEach(Array(store.reviewList.enumerated()), id: \.element.0.id) { i, pair in
                    let (item, due) = pair
                    if i > 0 { Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 16) }
                    VStack(alignment: .leading, spacing: 4) {
                        Button { openReview = openReview == item.id ? nil : item.id } label: {
                            HStack(spacing: 8) {
                                Text(item.title).font(.system(size: 14, weight: .medium))
                                Text(item.kind == .word ? "Word" : "Math").font(.system(size: 12)).foregroundStyle(Palette.tertiary)
                                Spacer()
                                Text("Back " + prettyDay(due, "MMM d")).font(.system(size: 12)).foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.tertiary)
                                    .rotationEffect(.degrees(openReview == item.id ? 90 : 0))
                            }
                            .frame(height: 40).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if openReview == item.id {
                            Text(item.main).font(.system(size: 13))
                            if !item.example.isEmpty { Text(item.example).font(.system(size: 12)).foregroundStyle(.secondary) }
                            Spacer().frame(height: 10)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            .card(12).padding(.top, 10)
        }
    }
}

/// Settings in their own window, in the native grouped style (like System Settings)
struct SettingsView: View {
    @ObservedObject var store = Store.shared
    @AppStorage("accent") var accent = "blue"
    @AppStorage("mix") var mix = "alternate"
    @AppStorage("appearance") var appearance = "light"
    @AppStorage("remind") var remind = false
    @AppStorage("remindMinutes") var remindMinutes = 8 * 60
    @State var loginOn = SMAppService.mainApp.status == .enabled

    var body: some View {
        let acc = Palette.accent(accent)
        Form {
            Section {
                Picker("Mix", selection: $mix) {
                    Text("Alternate").tag("alternate"); Text("Words").tag("words"); Text("Math").tag("math")
                }
                Picker("Appearance", selection: $appearance) {
                    Text("Light").tag("light"); Text("Dark").tag("dark"); Text("System").tag("system")
                }
                LabeledContent("Accent") {
                    HStack(spacing: 10) {
                        ForEach(["blue", "sage", "lavender", "peach"], id: \.self) { name in
                            Button { accent = name } label: {
                                Circle().fill(Palette.accent(name)).frame(width: 16, height: 16)
                                    .overlay(Circle().strokeBorder(.white.opacity(accent == name ? 0.9 : 0), lineWidth: 2))
                                    .overlay(Circle().stroke(Palette.accent(name).opacity(accent == name ? 1 : 0), lineWidth: 1.5).padding(-1.5))
                            }.buttonStyle(.plain).help(name.capitalized)
                        }
                    }
                }
            }
            Section {
                Toggle("Daily reminder", isOn: $remind)
                if remind { DatePicker("Time", selection: remindTime, displayedComponents: .hourAndMinute) }
                Toggle("Open at login", isOn: $loginOn)
            }
            Section {
                LabeledContent("File") {
                    Text(dropsURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .lineLimit(1).truncationMode(.head)
                }
                LabeledContent("Cards") { Text("\(store.items.count) total, \(store.newLeft) new left").monospacedDigit() }
                Button("Reload drops") { store.reloadIfChanged(force: true); store.ensureToday() }
            } footer: {
                Text("When it gets low, ask Claude to add more to drops.md").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .tint(acc)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: mix) { _, _ in store.ensureToday() }
        .onChange(of: appearance) { _, v in NSApp.appearance = AppDelegate.appearance(for: v) }
        .onChange(of: remind) { _, on in Reminder.update(on: on, minutes: remindMinutes) }
        .onChange(of: remindMinutes) { _, m in Reminder.update(on: remind, minutes: m) }
        .onChange(of: loginOn) { _, on in
            do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { loginOn = SMAppService.mainApp.status == .enabled }
        }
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
    var settingsWindow: NSWindow?
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        applyAppearance()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.action = #selector(clicked)
        statusItem.button?.target = self
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        popover.behavior = .transient
        popover.delegate = self
        // Size the popover from the SwiftUI content up front, so it opens below the menu bar at its final size
        let host = NSHostingController(rootView: PanelView(openWindow: { [weak self] in self?.showWindow() }))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.animates = false

        refresh()
        // open /Applications/Drop.app --args --window (or --settings) opens that window at launch
        if CommandLine.arguments.contains("--window") { showWindow() }
        if CommandLine.arguments.contains("--settings") { showSettings() }
        if CommandLine.arguments.contains("--popover") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.clicked() } }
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
        // The popover follows Drop's appearance setting, not the menu bar's
        popover.appearance = AppDelegate.appearance(for: UserDefaults.standard.string(forKey: "appearance") ?? "light")
        if let view = popover.contentViewController?.view {
            view.layoutSubtreeIfNeeded()
            popover.contentSize = view.fittingSize
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        paintPopover()
        popover.contentViewController?.view.window?.makeKey()
        Store.shared.markOpened()
        updateIcon()
    }

    // A solid warm background instead of the see-through material (which turns grey over dark windows).
    // Painting the popover's frame view also colors the little arrow.
    var popoverFill: NSView?
    func paintPopover() {
        guard let frame = popover.contentViewController?.view.window?.contentView?.superview else { return }
        if popoverFill?.superview !== frame {
            let v = NSView(frame: frame.bounds)
            v.autoresizingMask = [.width, .height]
            v.wantsLayer = true
            frame.addSubview(v, positioned: .below, relativeTo: frame.subviews.first)
            popoverFill = v
        }
        popover.appearance?.performAsCurrentDrawingAppearance {
            popoverFill?.layer?.backgroundColor = NSColor(name: nil) {
                $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? NSColor(srgbRed: 0x26/255, green: 0x26/255, blue: 0x28/255, alpha: 1)
                    : NSColor(srgbRed: 0xFB/255, green: 0xF9/255, blue: 0xF4/255, alpha: 1)
            }.cgColor
        }
        if popover.appearance == nil {
            let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            popoverFill?.layer?.backgroundColor = (dark ? NSColor(srgbRed: 0x26/255, green: 0x26/255, blue: 0x28/255, alpha: 1)
                                                        : NSColor(srgbRed: 0xFB/255, green: 0xF9/255, blue: 0xF4/255, alpha: 1)).cgColor
        }
    }

    func showMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Stats and Review", action: #selector(showWindow), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Drop", action: #selector(NSApp.terminate), keyEquivalent: "q")
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc func showWindow() {
        popover.performClose(nil)
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 780),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Drop"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.titleVisibility = .hidden
            w.minSize = NSSize(width: 480, height: 520)
            w.contentViewController = NSHostingController(rootView: WindowView())
            w.setContentSize(NSSize(width: 600, height: 780))
            w.setFrameAutosaveName("DropWindow2")
            if !w.setFrameUsingName("DropWindow2") { w.center() }
            window = w
        }
        refresh()
        Store.shared.markOpened()
        updateIcon()
        // Menu bar only: the app never shows in the Dock, even with a window open
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func showSettings() {
        popover.performClose(nil)
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "Drop Settings"
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: SettingsView())
            w.center()
            settingsWindow = w
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // Back to menu bar only when the window closes
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow(); return true
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)

    // Edit and window menus so ⌘Q, ⌘W and copy work in the window
    let mainMenu = NSMenu(), appItem = NSMenuItem(), editItem = NSMenuItem()
    mainMenu.addItem(appItem); mainMenu.addItem(editItem)
    let appMenu = NSMenu(); appItem.submenu = appMenu
    appMenu.addItem(withTitle: "Settings…", action: #selector(AppDelegate.showSettings), keyEquivalent: ",")
    appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    appMenu.addItem(withTitle: "Quit Drop", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let edit = NSMenu(title: "Edit"); editItem.submenu = edit
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    app.mainMenu = mainMenu
    withExtendedLifetime(delegate) { app.run() }
}
