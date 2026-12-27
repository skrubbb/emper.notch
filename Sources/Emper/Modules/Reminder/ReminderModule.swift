import SwiftUI
import AppKit
import EventKit
import EmperCore

// MARK: - Store & EventKit Service (Event-driven, zero polling)

struct ReminderListOption: Identifiable, Equatable {
    let id: String
    let title: String
    let colorHex: UInt32
    let isDefault: Bool
}

enum ReminderError: Error { case denied, other(String) }

/// Event-driven Apple Reminders store. Only observes `.EKEventStoreChanged` while a Reminder
/// view is actually visible (`retain()` / `release()`), keeping idle CPU at 0%. Never triggers
/// a permission prompt at launch — access is only requested when the user clicks "Allow Reminders".
@MainActor
final class ReminderStore: ObservableObject {
    static let shared = ReminderStore()

    enum AuthState: Equatable { case notDetermined, authorized, denied }

    @Published private(set) var auth: AuthState
    @Published private(set) var items: [ReminderRecord] = []
    @Published private(set) var lists: [ReminderListOption] = []
    @Published private(set) var pendingDone: Set<String> = []
    @Published private(set) var loading = false

    private let store = EKEventStore()
    private var refs = 0
    private var observer: NSObjectProtocol?
    private var undoWork: [String: DispatchWorkItem] = [:]
    private var fetchGeneration = 0
    private var previewMode = false

    private init() {
        auth = Self.currentAuth()
    }

    static func currentAuth() -> AuthState {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: return .authorized
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    func retain() {
        refs += 1
        guard !previewMode else { return }
        let latest = Self.currentAuth()
        if latest != auth { auth = latest }
        guard refs == 1 else {
            if auth == .authorized && items.isEmpty && !loading { reload() }
            return
        }
        observer = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: store, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        if auth == .authorized { reload() }
    }

    func release() {
        refs = max(refs - 1, 0)
        guard refs == 0 else { return }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        flushPending()
    }

    /// Preview helper used only by `--render reminder` (never touches real EventKit data).
    func loadPreview(items: [ReminderRecord], lists: [ReminderListOption], pendingID: String? = nil) {
        previewMode = true
        auth = .authorized
        self.lists = lists
        self.items = items
        self.pendingDone = pendingID.map { [$0] } ?? []
        self.loading = false
    }

    func requestAccess() {
        let current = Self.currentAuth()
        if current == .denied {
            ReminderService.openPrivacySettings()
            return
        }
        if current == .authorized {
            auth = .authorized
            reload()
            return
        }
        Task { @MainActor in
            let ok = (try? await store.requestFullAccessToReminders()) ?? false
            auth = ok ? .authorized : Self.currentAuth()
            if ok { reload() }
        }
    }

    func reload() {
        guard Self.currentAuth() == .authorized else {
            auth = Self.currentAuth()
            items = []
            return
        }
        if auth != .authorized { auth = .authorized }
        refreshLists()
        fetchGeneration += 1
        let gen = fetchGeneration
        loading = items.isEmpty
        let pred = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        store.fetchReminders(matching: pred) { [weak self] fetched in
            let now = Date()
            let cal = Calendar.current
            let records: [ReminderRecord] = (fetched ?? []).compactMap { r in
                guard !r.isCompleted else { return nil }
                let title = (r.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { return nil }
                let comps = r.dueDateComponents
                let due = comps.flatMap { cal.date(from: $0) }
                let hasTime = comps?.hour != nil
                let list = r.calendar
                return ReminderRecord(
                    id: r.calendarItemIdentifier,
                    title: title,
                    notes: r.notes ?? "",
                    dueDate: due,
                    hasTime: hasTime,
                    listID: list?.calendarIdentifier ?? "",
                    listName: list?.title ?? "Reminders",
                    colorHex: Self.hex(from: list?.cgColor),
                    isRepeating: !(r.recurrenceRules?.isEmpty ?? true)
                )
            }
            let sorted = ReminderPresentation.sort(records, now: now, calendar: cal)
            DispatchQueue.main.async {
                guard let self, self.fetchGeneration == gen else { return }
                self.items = sorted
                self.loading = false
            }
        }
    }

    /// Things 3-style check-off: marks pending with 2s Undo grace before committing to EventKit.
    func toggleComplete(_ id: String) {
        if pendingDone.contains(id) {
            undoWork[id]?.cancel()
            undoWork[id] = nil
            withAnimation(Animation.easeOut(duration: 0.16).fps60) {
                _ = pendingDone.remove(id)
            }
            return
        }
        withAnimation(Animation.spring(response: 0.22, dampingFraction: 0.78).fps60) {
            _ = pendingDone.insert(id)
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.commitComplete(id) }
        }
        undoWork[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    func flushPending() {
        let ids = Array(pendingDone)
        for id in ids {
            undoWork[id]?.cancel()
            undoWork[id] = nil
            commitComplete(id)
        }
    }

    private func commitComplete(_ id: String) {
        undoWork[id] = nil
        if let r = store.calendarItem(withIdentifier: id) as? EKReminder {
            r.isCompleted = true
            try? store.save(r, commit: true)
        }
        withAnimation(Animation.easeOut(duration: 0.18).fps60) {
            _ = pendingDone.remove(id)
            items.removeAll { $0.id == id }
        }
    }

    func delete(_ id: String) {
        undoWork[id]?.cancel()
        undoWork[id] = nil
        if let r = store.calendarItem(withIdentifier: id) as? EKReminder {
            try? store.remove(r, commit: true)
        }
        withAnimation(Animation.easeOut(duration: 0.18).fps60) {
            _ = pendingDone.remove(id)
            items.removeAll { $0.id == id }
        }
    }

    func listOption(for id: String?) -> ReminderListOption? {
        if let id, let match = lists.first(where: { $0.id == id }) { return match }
        return lists.first(where: \.isDefault) ?? lists.first
    }

    private func refreshLists() {
        let defID = store.defaultCalendarForNewReminders()?.calendarIdentifier
        lists = store.calendars(for: .reminder)
            .filter(\.allowsContentModifications)
            .map {
                ReminderListOption(
                    id: $0.calendarIdentifier,
                    title: $0.title,
                    colorHex: Self.hex(from: $0.cgColor),
                    isDefault: $0.calendarIdentifier == defID
                )
            }
    }

    func add(title: String, notes: String, day: Date, time: Int?,
             repeats: ReminderDraft.Repeat, listID: String?) async -> Result<String, ReminderError> {
        let ok: Bool
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .fullAccess: ok = true
        case .notDetermined: ok = (try? await store.requestFullAccessToReminders()) ?? false
        default: ok = false
        }
        auth = ok ? .authorized : Self.currentAuth()
        guard ok else { return .failure(.denied) }

        let targetList: EKCalendar? = {
            if let listID, let found = store.calendars(for: .reminder).first(where: { $0.calendarIdentifier == listID }) {
                return found
            }
            return store.defaultCalendarForNewReminders()
        }()
        guard let list = targetList else {
            return .failure(.other("No Reminders list found."))
        }

        let r = EKReminder(eventStore: store)
        r.calendar = list
        r.title = title
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty { r.notes = trimmedNotes }

        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: day)
        if let t = time {
            comps.hour = t / 60
            comps.minute = t % 60
            if let due = cal.date(from: comps) {
                r.addAlarm(EKAlarm(absoluteDate: due))
            }
        }
        r.dueDateComponents = comps
        if let rule = ReminderService.rule(repeats) { r.addRecurrenceRule(rule) }

        do {
            try store.save(r, commit: true)
        } catch {
            return .failure(.other("Reminders refused it: \(error.localizedDescription)"))
        }

        let id = r.calendarItemIdentifier
        for attempt in 0..<4 {
            let check = EKEventStore()
            if let back = check.calendarItem(withIdentifier: id) as? EKReminder, back.title == title {
                reload()
                return .success(back.calendar?.title ?? list.title)
            }
            try? await Task.sleep(nanoseconds: UInt64(150_000_000 * (attempt + 1)))
        }
        reload()
        return .failure(.other("Saved, but Reminders didn't confirm it."))
    }

    nonisolated private static func hex(from cg: CGColor?) -> UInt32 {
        guard let cg, let ns = NSColor(cgColor: cg)?.usingColorSpace(.sRGB) else { return 0x0A84FF }
        let r = UInt32((min(max(ns.redComponent, 0), 1) * 255).rounded())
        let g = UInt32((min(max(ns.greenComponent, 0), 1) * 255).rounded())
        let b = UInt32((min(max(ns.blueComponent, 0), 1) * 255).rounded())
        return (r << 16) | (g << 8) | b
    }
}

@MainActor
enum ReminderService {
    static func rule(_ r: ReminderDraft.Repeat) -> EKRecurrenceRule? {
        switch r {
        case .never: return nil
        case .daily: return EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)
        case .weekly: return EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: nil)
        case .monthly: return EKRecurrenceRule(recurrenceWith: .monthly, interval: 1, end: nil)
        case .yearly: return EKRecurrenceRule(recurrenceWith: .yearly, interval: 1, end: nil)
        case .weekdays:
            let days: [EKRecurrenceDayOfWeek] = [.monday, .tuesday, .wednesday, .thursday, .friday].map { EKRecurrenceDayOfWeek($0) }
            return EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, daysOfTheWeek: days, daysOfTheMonth: nil,
                                    monthsOfTheYear: nil, weeksOfTheYear: nil, daysOfTheYear: nil, setPositions: nil, end: nil)
        }
    }

    static func openReminders() {
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.reminders") {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    static func openPrivacySettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders") {
            NSWorkspace.shared.open(u)
        }
    }
}

// MARK: - Quick Add Draft

@MainActor
final class ReminderDraft: ObservableObject {
    static let shared = ReminderDraft()

    enum Repeat: String, CaseIterable, Identifiable {
        case never = "None", daily = "Daily", weekdays = "Weekdays", weekly = "Weekly", monthly = "Monthly", yearly = "Yearly"
        var id: String { rawValue }
    }

    static let defaultTime = 9 * 60

    enum Status: Equatable {
        case idle, saving
        case failed(String)
        case denied
    }

    @Published var title = "" { didSet { touched() } }
    @Published var notes = "" { didSet { touched() } }
    @Published var day = Calendar.current.startOfDay(for: Date()) { didSet { touched() } }
    @Published var time = ReminderDraft.defaultTime { didSet { touched() } }
    @Published var hasTime = true { didSet { touched() } }
    @Published var repeats: Repeat = .never { didSet { touched() } }
    @Published var listID: String? = nil { didSet { touched() } }
    @Published var showNote = false
    @Published var status: Status = .idle

    private var quiet = false
    private func touched() {
        guard !quiet else { return }
        if case .failed = status { status = .idle }
    }

    func reset() {
        quiet = true
        TextOverlay.shared.end()
        TimeEntry.shared.end()
        title = ""
        notes = ""
        day = Calendar.current.startOfDay(for: Date())
        time = Self.defaultTime
        hasTime = true
        repeats = .never
        showNote = false
        status = .idle
        quiet = false
    }

    static func digits(_ s: String) -> String { String(s.filter(\.isNumber).prefix(2)) }

    var isToday: Bool { Calendar.current.isDateInToday(day) }
    var isTomorrow: Bool { Calendar.current.isDateInTomorrow(day) }

    var dayLabel: String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "Today" }
        if cal.isDateInTomorrow(day) { return "Tomorrow" }
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(cal.isDate(day, equalTo: Date(), toGranularity: .year) ? "EEE d MMM" : "d MMM yyyy")
        return f.string(from: day)
    }

    func setDayOffset(_ offset: Int) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        day = cal.date(byAdding: .day, value: offset, to: today) ?? today
    }

    // MARK: Time typed on keyboard

    static var uses12h: Bool {
        (DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? "").contains("a")
    }
    var isPM: Bool { time >= 720 }
    var hourText: String {
        let h = time / 60
        return String(format: "%02d", Self.uses12h ? (h % 12 == 0 ? 12 : h % 12) : h)
    }
    var minuteText: String { String(format: "%02d", time % 60) }

    @discardableResult func typeHour(_ s: String) -> Bool {
        guard let v = Int(s) else { return false }
        let twelve = Self.uses12h
        let h: Int
        if twelve {
            let h12 = min(max(v, 0), 12) == 0 ? 12 : min(v, 12)
            h = h12 % 12 + (isPM ? 12 : 0)
        } else {
            h = min(v, 23)
        }
        time = h * 60 + time % 60
        return s.count >= 2 || (twelve ? v >= 2 : v >= 3)
    }

    @discardableResult func typeMinute(_ s: String) -> Bool {
        guard let v = Int(s) else { return false }
        time = time / 60 * 60 + min(v, 59)
        return s.count >= 2 || v >= 6
    }

    func nudge(hour: Bool, by n: Int) { time = ((time + (hour ? 60 : 1) * n) % 1440 + 1440) % 1440 }
    func togglePM() { time = (time + 720) % 1440 }

    func apply(onSuccess: @escaping () -> Void) {
        guard status != .saving else { return }
        TextOverlay.shared.end()
        TimeEntry.shared.end()
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { status = .failed("Type a title first."); return }
        status = .saving
        Task { @MainActor in
            let res = await ReminderStore.shared.add(
                title: t,
                notes: showNote ? notes : "",
                day: day,
                time: hasTime ? time : nil,
                repeats: repeats,
                listID: listID
            )
            switch res {
            case .success:
                reset()
                onSuccess()
            case .failure(.denied):
                status = .denied
            case .failure(.other(let msg)):
                status = .failed(msg)
            }
        }
    }
}

// MARK: - Direct Keyboard Time Entry

@MainActor
final class TimeEntry: ObservableObject {
    static let shared = TimeEntry()
    enum Part { case hour, minute }
    @Published private(set) var part: Part?
    @Published private(set) var typed = ""

    func begin(_ p: Part) {
        TextOverlay.shared.end()
        if part != p { part = p }
        typed = ""
        KeyCatcher.shared.takeFree()
    }

    func end() {
        guard part != nil else { return }
        part = nil
        typed = ""
        KeyCatcher.shared.releaseFree()
    }

    func handle(_ e: NSEvent) -> Bool {
        guard let p = part else { return false }
        if e.modifierFlags.contains(.command) { end(); return false }
        let d = ReminderDraft.shared
        switch e.keyCode {
        case 36, 76, 53: end(); return true
        case 48: if p == .hour { begin(.minute) } else { end() }; return true
        case 123: if p == .minute { begin(.hour) }; return true
        case 124: if p == .hour { begin(.minute) }; return true
        case 126: d.nudge(hour: p == .hour, by: 1); typed = ""; return true
        case 125: d.nudge(hour: p == .hour, by: -1); typed = ""; return true
        case 51, 117: typed = String(typed.dropLast()); return true
        default: break
        }
        let ch = e.charactersIgnoringModifiers ?? ""
        if ch == ":" || ch == "." { if p == .hour { begin(.minute) }; return true }
        guard ch.count == 1, let c = ch.first, c.isASCII, c.isNumber else { return true }
        typed += String(c)
        if p == .hour {
            if d.typeHour(typed) { part = .minute; typed = "" }
        } else if d.typeMinute(typed) {
            end()
        }
        return true
    }
}

// MARK: - Module Registration

@MainActor
final class ReminderModule: IslandModule {
    func makeView() -> AnyView { AnyView(ReminderView(compact: false)) }
    func makeCompactView() -> AnyView? { AnyView(ReminderView(compact: true)) }
    func stop() { ReminderStore.shared.flushPending() }
}

final class ReminderBoxIDs: ObservableObject {
    static var renderAdding = false
    let base = "reminder-" + UUID().uuidString
    @Published var adding = ReminderBoxIDs.renderAdding
}

// MARK: - Helpers

private extension Color {
    static func hexColor(_ hex: UInt32) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

private struct TimeBox: View {
    let part: TimeEntry.Part
    let text: String
    @ObservedObject private var entry = TimeEntry.shared

    var body: some View {
        let on = entry.part == part
        let shown = on && !entry.typed.isEmpty ? entry.typed : text
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Text(shown)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .frame(width: 24, height: 20)
            .background(shape.fill(on ? EditPalette.accent.opacity(0.28) : Color.primary.opacity(0.1)))
            .overlay(shape.strokeBorder(EditPalette.accent.opacity(on ? 0.9 : 0), lineWidth: 1))
            .contentShape(shape)
            .onTapGesture { entry.begin(part) }
            .transaction { $0.animation = nil }
    }
}

// MARK: - Main & Adaptive Compact Reminder View

struct ReminderView: View {
    let compact: Bool
    @ObservedObject private var store = ReminderStore.shared
    @ObservedObject private var draft = ReminderDraft.shared
    @StateObject private var ids = ReminderBoxIDs()
    @Environment(\.colorScheme) private var scheme

    private var iconInk: Color { scheme == .dark ? .white : .black }
    private var titleBoxID: String { ids.base + "-title" }
    private var noteBoxID: String { ids.base + "-note" }

    enum SizeClass {
        case wide       // Top/Bottom main slot (~384 x 110)
        case vertical   // Left/Right main or tall side card (width >= 200, height >= 140)
        case side2x     // Horizontal 2x side card (~226 x 94)
        case side15x    // Horizontal 1.5x side card (~163 x 94)
        case side1x     // Horizontal 1x side card (~99 x 94)
    }

    private func layoutKind(_ size: CGSize) -> SizeClass {
        if size.height >= 140 { return .vertical }
        if size.width >= 300 { return .wide }
        if size.width >= 200 { return .side2x }
        if size.width >= 140 { return .side15x }
        return .side1x
    }

    var body: some View {
        GeometryReader { g in
            let kind = layoutKind(g.size)
            Group {
                if store.auth != .authorized {
                    permissionGate(kind: kind)
                } else if ids.adding {
                    quickAddView(kind: kind)
                } else {
                    upcomingView(kind: kind)
                }
            }
            .padding(compact ? 0 : 4)
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
            .dropdownHost()
            .animation(Animation.easeOut(duration: 0.16).fps60, value: ids.adding)
            .animation(Animation.easeOut(duration: 0.16).fps60, value: store.auth)
        }
        .foregroundStyle(Color.primary)
        .onAppear {
            store.retain()
            if ReminderBoxIDs.renderAdding != ids.adding { ids.adding = ReminderBoxIDs.renderAdding }
        }
        .onDisappear {
            if ids.adding {
                TextOverlay.shared.end()
                TimeEntry.shared.end()
            }
            store.release()
        }
    }

    // MARK: State A — Permission Gate

    private func permissionGate(kind: SizeClass) -> some View {
        let tight = kind == .side1x || kind == .side15x
        return VStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "checklist")
                    .renderingMode(.template)
                    .font(.system(size: tight ? 11 : 12, weight: .semibold))
                    .foregroundStyle(iconInk.opacity(0.85))
                Text(tight ? "Reminders" : "Reminders Access")
                    .font(.system(size: tight ? 11 : 12, weight: .semibold))
                    .lineLimit(1)
            }
            if !tight {
                Text(store.auth == .denied
                     ? "Enable Reminders access for Emper in System Settings."
                     : "See upcoming reminders and add new ones right here.")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.primary.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            Button { store.requestAccess() } label: {
                Text(store.auth == .denied ? "Open Settings" : (tight ? "Allow" : "Allow Reminders"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.islandFill)
                    .padding(.horizontal, 12)
                    .frame(height: 24)
                    .background(PrimaryPill())
                    .contentShape(Capsule())
            }
            .buttonStyle(PressScaleStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: State B — Upcoming List

    @ViewBuilder
    private func upcomingView(kind: SizeClass) -> some View {
        if kind == .side1x {
            side1xGlance
        } else {
            let dense = kind == .side15x || kind == .side2x
            let showOpen = kind == .wide || kind == .vertical
            let showBadge = kind != .side15x
            VStack(alignment: .leading, spacing: 4) {
                listHeader(dense: dense, showOpen: showOpen, showBadge: showBadge)
                if store.loading && store.items.isEmpty {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if store.items.isEmpty {
                    emptyState(dense: dense)
                } else {
                    HintedScroll {
                        VStack(spacing: 0) {
                            ForEach(store.items) { item in
                                ReminderRowView(
                                    item: item,
                                    isPending: store.pendingDone.contains(item.id),
                                    dense: dense,
                                    hideTime: kind == .side15x,
                                    onToggle: { store.toggleComplete(item.id) },
                                    onDelete: { store.delete(item.id) }
                                )
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    /// Things 3-inspired 1× glance card: next due item + corner "+" + "+N more" count.
    private var side1xGlance: some View {
        let now = Date()
        let first = store.items.first
        let extra = max(store.items.count - 1, 0)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                if let first {
                    let bucket = ReminderPresentation.bucket(for: first, now: now)
                    let label = ReminderPresentation.dueLabel(for: first, now: now, compact: true)
                    Text(label.isEmpty ? "NEXT" : label)
                        .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(bucket == .overdue ? Color(nsColor: .systemRed) : Color.primary.opacity(0.55))
                        .lineLimit(1)
                } else {
                    Text("REMIND")
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(Color.primary.opacity(0.5))
                }
                Spacer(minLength: 0)
                plusButton(size: 20)
            }

            if let first {
                let pending = store.pendingDone.contains(first.id)
                let bucket = ReminderPresentation.bucket(for: first, now: now)
                let ring = bucket == .overdue && !pending ? Color(nsColor: .systemRed) : Color.hexColor(first.colorHex)
                Button { store.toggleComplete(first.id) } label: {
                    HStack(alignment: .top, spacing: 4) {
                        CheckCircle(color: ring, checked: pending, size: 14)
                            .padding(.top, 1)
                        Text(first.title)
                            .font(.system(size: 11, weight: .medium))
                            .strikethrough(pending)
                            .opacity(pending ? 0.5 : 1)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Spacer(minLength: 0)
                Text("All clear")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.5))
            }

            Spacer(minLength: 0)

            Text(first.flatMap { store.pendingDone.contains($0.id) ? "Tap to undo" : nil }
                 ?? (extra > 0 ? "+\(extra) more" : (first?.listName ?? "0 upcoming")))
                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                .foregroundStyle(Color.primary.opacity(0.45))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func listHeader(dense: Bool, showOpen: Bool, showBadge: Bool) -> some View {
        let activeItems = store.items.filter { !store.pendingDone.contains($0.id) }
        let summary = ReminderPresentation.summaryBadge(for: activeItems)
        let btnSize: CGFloat = 20
        return HStack(spacing: 8) {
            Text("REMINDERS")
                .font(.system(size: 9.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(Color.primary.opacity(0.5))
                .lineLimit(1)

            if showBadge, let summary {
                HStack(spacing: 4) {
                    if summary.urgent {
                        Circle()
                            .fill(Color(nsColor: .systemRed))
                            .frame(width: 5, height: 5)
                    }
                    Text(summary.text)
                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(summary.urgent ? Color(nsColor: .systemRed) : Color.primary.opacity(0.6))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(height: 16)
                .background(
                    Capsule(style: .continuous).fill(
                        summary.urgent
                            ? Color(nsColor: .systemRed).opacity(0.16)
                            : Color.primary.opacity(0.08)
                    )
                )
            }

            Spacer(minLength: 4)

            if showOpen {
                Button { ReminderService.openReminders() } label: {
                    Image(systemName: "arrow.up.forward")
                        .symbolRenderingMode(.monochrome)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(iconInk.opacity(0.75))
                        .frame(width: btnSize, height: btnSize)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(PressScaleStyle())
                .help("Open Apple Reminders")
            }

            plusButton(size: btnSize)
        }
        .frame(height: btnSize)
    }

    private func plusButton(size: CGFloat) -> some View {
        Button { beginAdd() } label: {
            Image(systemName: "plus")
                .symbolRenderingMode(.monochrome)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.islandFill)
                .frame(width: size, height: size)
                .background(PrimaryPill())
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle())
        .help("New reminder")
    }

    private func emptyState(dense: Bool) -> some View {
        VStack(spacing: 8) {
            Text(dense ? "All clear" : "All clear — no upcoming reminders")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.5))
                .lineLimit(1)
            Button { beginAdd() } label: {
                Text("+ Add reminder")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 12)
                    .frame(height: 24)
                    .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.1)))
                    .contentShape(Capsule())
            }
            .buttonStyle(PressScaleStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: State C — Quick Add (+)

    private func beginAdd() {
        draft.reset()
        ids.adding = true
        TextOverlay.shared.focus(titleBoxID)
    }

    private func endAdd() {
        TextOverlay.shared.end()
        TimeEntry.shared.end()
        ids.adding = false
    }

    @ViewBuilder
    private func quickAddView(kind: SizeClass) -> some View {
        switch kind {
        case .side1x:
            quickAddTiny
        case .side15x, .side2x:
            quickAddCompact(is2x: kind == .side2x)
        case .vertical:
            quickAddVertical
        case .wide:
            quickAddWide
        }
    }

    /// Top/Bottom main slot (384 × 110pt): 3 balanced rows on a strict 4pt/8pt grid.
    private var quickAddWide: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Row 1: Auto-focused title (+ optional inline note) + close
            HStack(spacing: 8) {
                titleField(height: 28, placeholder: "Remind me to…")
                if draft.showNote {
                    OverlayTextBox(id: noteBoxID, text: $draft.notes, placeholder: "Note…", fontSize: 11, multiline: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(width: 120, height: 28)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.08)))
                        .transition(.opacity)
                }
                closeButton(size: 24)
            }

            // Row 2: One-tap date chips + Calendar + Time toggle/entry + Repeat + Note toggle
            HStack(spacing: 4) {
                dateChip("Today", active: draft.isToday) { draft.setDayOffset(0) }
                dateChip("Tmrw", active: draft.isTomorrow) { draft.setDayOffset(1) }
                calendarChip(label: (!draft.isToday && !draft.isTomorrow) ? draft.dayLabel : "Date", landscape: true)

                Rectangle()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 1, height: 12)
                    .padding(.horizontal, 4)

                timeSection
                Spacer(minLength: 4)
                repeatChip
                noteToggleChip
            }

            // Row 3: List picker + status error (if any) + Cancel / Add
            HStack(spacing: 8) {
                listPickerChip
                if case .failed(let msg) = draft.status {
                    Text(msg)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button { endAdd() } label: {
                    Text("Cancel")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.6))
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                addSubmitButton(height: 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Left/Right vertical slot (260 × 170pt or side card): comfortable stacked agenda composer.
    private var quickAddVertical: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("NEW REMINDER")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(Color.primary.opacity(0.5))
                Spacer(minLength: 0)
                closeButton(size: 20)
            }

            titleField(height: 28, placeholder: "Remind me to…")

            if draft.showNote {
                OverlayTextBox(id: noteBoxID, text: $draft.notes, placeholder: "Note…", fontSize: 11, multiline: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.08)))
            }

            HStack(spacing: 4) {
                dateChip("Today", active: draft.isToday) { draft.setDayOffset(0) }
                dateChip("Tmrw", active: draft.isTomorrow) { draft.setDayOffset(1) }
                calendarChip(label: (!draft.isToday && !draft.isTomorrow) ? draft.dayLabel : "Pick")
                Spacer(minLength: 0)
                noteToggleChip
            }

            HStack(spacing: 4) {
                timeSection
                Spacer(minLength: 0)
                repeatChip
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                listPickerChip
                Spacer(minLength: 0)
                addSubmitButton(height: 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Horizontal 1.5× / 2× side cards (~163–226 × 94pt).
    private func quickAddCompact(is2x: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                titleField(height: 24, placeholder: "New reminder…")
                closeButton(size: 20)
            }

            HStack(spacing: 4) {
                dateChip("Today", active: draft.isToday) { draft.setDayOffset(0) }
                dateChip("Tmrw", active: draft.isTomorrow) { draft.setDayOffset(1) }
                if is2x {
                    Button { draft.hasTime.toggle() } label: {
                        Text(draft.hasTime ? "\(draft.hourText):\(draft.minuteText)" : "All day")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(Color.primary.opacity(draft.hasTime ? 0.9 : 0.5))
                            .padding(.horizontal, 8)
                            .frame(height: 20)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.08)))
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(PressScaleStyle())
                }
                Spacer(minLength: 0)
            }

            Spacer(minLength: 0)

            HStack(spacing: 4) {
                if is2x { listPickerChip }
                Spacer(minLength: 0)
                addSubmitButton(height: 20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Ultra-compact 1× quick capture (~99 × 94pt): title + Today/Tmrw + Cancel/Add.
    private var quickAddTiny: some View {
        VStack(alignment: .leading, spacing: 8) {
            titleField(height: 24, placeholder: "Remind…")
            HStack(spacing: 4) {
                dateChip("Today", active: draft.isToday) { draft.setDayOffset(0) }
                dateChip("Tmrw", active: draft.isTomorrow) { draft.setDayOffset(1) }
            }
            Spacer(minLength: 0)
            HStack(spacing: 4) {
                closeButton(size: 20)
                Spacer(minLength: 0)
                addSubmitButton(height: 20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Quick Add Controls

    private func titleField(height: CGFloat, placeholder: String) -> some View {
        OverlayTextBox(id: titleBoxID, text: $draft.title, placeholder: placeholder, fontSize: 11, multiline: false,
                       onReturn: { draft.apply { endAdd() } })
            .padding(.horizontal, 8)
            .padding(.vertical, height >= 28 ? 6 : 4)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.08)))
    }

    private func closeButton(size: CGFloat) -> some View {
        Button { endAdd() } label: {
            Image(systemName: "xmark")
                .symbolRenderingMode(.monochrome)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(iconInk.opacity(0.75))
                .frame(width: size, height: size)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle())
        .help("Cancel")
    }

    private func dateChip(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? Color.islandFill : Color.primary.opacity(0.8))
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(active ? Color.primary : Color.primary.opacity(0.08))
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(PressScaleStyle())
    }

    private func calendarChip(label: String, landscape: Bool = false) -> some View {
        let custom = !draft.isToday && !draft.isTomorrow
        return EmperDropdown(
            id: ids.base + "-day",
            options: [],
            selected: nil,
            pick: { _ in },
            popSize: landscape ? EmperCalendar.landscapeSize : EmperCalendar.size,
            popover: { close in
                AnyView(EmperCalendar(selected: ReminderDraft.shared.day, landscape: landscape) { picked in
                    ReminderDraft.shared.day = picked
                    close()
                })
            }
        ) {
            Text(label)
                .font(.system(size: 10, weight: custom ? .semibold : .medium))
                .lineLimit(1)
        }
        .help("Pick a date")
    }

    private var timeSection: some View {
        HStack(spacing: 4) {
            Button {
                TimeEntry.shared.end()
                draft.hasTime.toggle()
            } label: {
                Image(systemName: "clock")
                    .resizable().scaledToFit().fontWeight(.semibold)
                    .frame(width: 10, height: 10)
                    .foregroundStyle(iconInk.opacity(draft.hasTime ? 0.85 : 0.45))
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.primary.opacity(draft.hasTime ? 0.12 : 0.06)))
                    .contentShape(Circle())
            }
            .buttonStyle(PressScaleStyle())
            .help(draft.hasTime ? "Switch to all-day" : "Add a time")

            if draft.hasTime {
                HStack(spacing: 2) {
                    TimeBox(part: .hour, text: draft.hourText).help("Type the hour")
                    Text(":")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.primary.opacity(0.55))
                        .fixedSize()
                    TimeBox(part: .minute, text: draft.minuteText).help("Type the minutes")
                    if ReminderDraft.uses12h {
                        Button { TimeEntry.shared.end(); draft.togglePM() } label: {
                            Text(draft.isPM ? "PM" : "AM")
                                .font(.system(size: 9.5, weight: .semibold))
                                .frame(width: 24, height: 20)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.1)))
                                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(PressScaleStyle())
                    }
                }
            } else {
                Text("All day")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.5))
            }
        }
    }

    private var repeatChip: some View {
        EmperDropdown(
            id: ids.base + "-repeat",
            options: ReminderDraft.Repeat.allCases.map { DropdownOption(id: $0.rawValue, label: $0.rawValue) },
            selected: draft.repeats.rawValue
        ) { picked in
            draft.repeats = ReminderDraft.Repeat(rawValue: picked) ?? .never
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "repeat")
                    .resizable().scaledToFit().fontWeight(.semibold)
                    .frame(width: 10, height: 10)
                    .foregroundStyle(iconInk.opacity(draft.repeats == .never ? 0.65 : 0.9))
                if draft.repeats != .never {
                    Text(draft.repeats.rawValue)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
        .help("Repeat: \(draft.repeats.rawValue)")
    }

    private var noteToggleChip: some View {
        Button {
            withAnimation(Animation.easeOut(duration: 0.14).fps60) {
                draft.showNote.toggle()
            }
            if draft.showNote { TextOverlay.shared.focus(noteBoxID) }
        } label: {
            Image(systemName: "note.text")
                .resizable().scaledToFit().fontWeight(.semibold)
                .frame(width: 10, height: 10)
                .foregroundStyle(draft.showNote ? Color.islandFill : iconInk.opacity(0.75))
                .frame(width: 20, height: 20)
                .background(
                    Circle().fill(draft.showNote ? Color.primary : Color.primary.opacity(0.08))
                )
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle())
        .help(draft.showNote ? "Hide note" : "Add note")
    }

    @ViewBuilder
    private var listPickerChip: some View {
        if let active = store.listOption(for: draft.listID) {
            if store.lists.count > 1 {
                EmperDropdown(
                    id: ids.base + "-list",
                    options: store.lists.map { DropdownOption(id: $0.id, label: $0.title, dot: Color.hexColor($0.colorHex)) },
                    selected: active.id
                ) { picked in
                    draft.listID = picked
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.hexColor(active.colorHex))
                            .frame(width: 6, height: 6)
                        Text(active.title)
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                    }
                }
                .help("Choose Reminders list")
            } else {
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color.hexColor(active.colorHex))
                        .frame(width: 6, height: 6)
                    Text(active.title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.6))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
            }
        }
    }

    private func addSubmitButton(height: CGFloat) -> some View {
        let ready = !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Button { draft.apply { endAdd() } } label: {
            HStack(spacing: 4) {
                if draft.status == .saving { ProgressView().controlSize(.mini) }
                Text("Add")
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.islandFill)
            .padding(.horizontal, 12)
            .frame(height: height)
            .background(PrimaryPill().opacity(ready ? 1 : 0.35))
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle())
        .disabled(!ready || draft.status == .saving)
        .help("Add reminder (Return)")
    }
}

// MARK: - Row & Circular Checkbox

private struct ReminderRowView: View {
    let item: ReminderRecord
    let isPending: Bool
    let dense: Bool
    let hideTime: Bool
    let onToggle: () -> Void
    let onDelete: () -> Void

    @StateObject private var hover = HoverFlag()

    var body: some View {
        let now = Date()
        let bucket = ReminderPresentation.bucket(for: item, now: now)
        let overdue = bucket == .overdue
        let ringColor = overdue && !isPending ? Color(nsColor: .systemRed) : Color.hexColor(item.colorHex)
        let dueText = hideTime ? "" : ReminderPresentation.dueLabel(for: item, now: now, compact: dense)

        HStack(spacing: 8) {
            Button(action: onToggle) {
                CheckCircle(color: ringColor, checked: isPending, size: 14)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(isPending ? "Undo completion" : "Mark completed")

            Text(item.title)
                .font(.system(size: 11, weight: .medium))
                .strikethrough(isPending)
                .foregroundStyle(Color.primary.opacity(isPending ? 0.45 : 0.95))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(item.notes.isEmpty ? item.listName : "\(item.listName) · \(item.notes)")

            if isPending {
                Button(action: onToggle) {
                    Text("Undo")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 8)
                        .frame(height: 18)
                        .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.14)))
                        .contentShape(Capsule())
                }
                .buttonStyle(PressScaleStyle())
                .transition(.opacity)
            } else if !dueText.isEmpty || item.isRepeating {
                HStack(spacing: 4) {
                    if item.isRepeating && !dense {
                        Image(systemName: "repeat")
                            .symbolRenderingMode(.monochrome)
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.primary.opacity(0.45))
                    }
                    if !dueText.isEmpty {
                        Text(dueText)
                            .font(.system(size: 9.5, weight: overdue ? .semibold : .medium).monospacedDigit())
                            .foregroundStyle(
                                overdue
                                    ? Color(nsColor: .systemRed)
                                    : (bucket == .today ? Color.primary.opacity(0.85) : Color.primary.opacity(0.5))
                            )
                            .padding(.horizontal, overdue ? 8 : 0)
                            .frame(height: 18)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(overdue ? Color(nsColor: .systemRed).opacity(0.16) : Color.clear)
                            )
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hover.on ? Color.primary.opacity(0.07) : Color.clear)
        )
        .onHover { hover.on = $0 }
        .animation(Animation.easeOut(duration: 0.12).fps60, value: hover.on)
        .contextMenu {
            Button(isPending ? "Undo Completion" : "Mark Completed") { onToggle() }
            Button("Open Apple Reminders") { ReminderService.openReminders() }
            Divider()
            Button("Delete Reminder", role: .destructive) { onDelete() }
        }
    }
}

private struct CheckCircle: View {
    let color: Color
    let checked: Bool
    let size: CGFloat

    var body: some View {
        ZStack {
            Circle()
                .fill(checked ? color : Color.clear)
                .overlay(Circle().strokeBorder(color, lineWidth: 1.5))
            if checked {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.55, weight: .bold))
                    .foregroundStyle(Color.black)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .frame(width: size, height: size)
        .animation(Animation.spring(response: 0.22, dampingFraction: 0.78).fps60, value: checked)
    }
}
