import Charts
import AppKit
@testable import FablemeterCore
import SwiftUI


/// The colour half of the verdict; the words live in the core so the server
/// and the wire can say them too.
extension Verdict {
    static func color(headroom: Double?) -> Color {
        guard let headroom else { return .secondary }
        if headroom <= 10 { return .red }
        if headroom <= 25 { return .orange }
        return .secondary
    }

    static func color(usedPercent: Double) -> Color {
        color(headroom: 100 - usedPercent)
    }
}

// MARK: - Small components

struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The footer's reload control, sitting immediately left of `⋯` and drawn at the
/// same weight so the two read as a pair. While a user-initiated refresh is in
/// flight it becomes a spinner in the *same* 16pt box — the footer cannot change
/// height between the two states — and stops taking clicks, so a second press
/// cannot stack a second pass behind the first.
struct ReloadButton: View {
    let isRefreshing: Bool
    let action: () -> Void

    /// The `⋯` next to it is pinned to this too. Both states are laid out inside
    /// it rather than sizing it, which is what keeps the footer still.
    private static let side: CGFloat = 16

    var body: some View {
        Button(action: action) {
            ZStack {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .frame(width: Self.side, height: Self.side)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .focusable(false)
        // Not `.disabled`: that dims the spinner to the point of looking broken.
        // Clicks are refused instead, and `manualRefresh` refuses a second pass
        // on its own anyway, so a double-click cannot stack one either way.
        .allowsHitTesting(!isRefreshing)
        .help("Refresh")
        .accessibilityLabel(isRefreshing ? "Refreshing" : "Refresh")
    }
}

/// Usage meter — filled means consumed, the inverse of the menu bar gauge, and
/// carrying the same two-state track: painted while the reading is live, hollow
/// once it isn't. An empty painted track is a real zero; an empty hollow track
/// is no data at all.
struct UsageMeter: View {
    let percent: Double
    let tint: Color
    /// The newest fetch failed. What is drawn is the last thing that arrived.
    let isUnreachable: Bool

    private var fraction: Double { max(0, min(1, percent / 100)) }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                if isUnreachable {
                    Capsule().strokeBorder(Color.primary.opacity(0.35), lineWidth: 1)
                } else {
                    Capsule().fill(Color.primary.opacity(0.10))
                }
                if fraction > 0 {
                    Capsule()
                        // Held back while stale so the outline stays the thing
                        // the eye lands on.
                        .fill(tint.opacity(isUnreachable ? 0.45 : 1))
                        .frame(width: fraction * geo.size.width)
                }
            }
        }
        .frame(height: 5)
    }
}

/// What a metric row prints, and the two cases it must never merge.
///
/// A bucket the server reported as zero prints `0%` — it has genuinely used
/// nothing — with a dash for its reset, because a window that has not started
/// has nothing to reset. A bucket the server did not report prints a dash in
/// *both* columns: printing `0%` there would be the row asserting "you have used
/// nothing" while the verdict above it says "No data", and only one of those can
/// be true. The dash is the same mark the reset column already uses for the same
/// meaning.
enum MetricDisplay {
    static func percentText(_ bucket: UsageBucket?) -> String {
        guard let percent = bucket?.percent else { return "—" }
        return "\(Int(percent.rounded()))%"
    }

    static func resetText(
        _ bucket: UsageBucket?,
        from now: Date = Date(),
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        Format.resetStamp(bucket?.resetsAt, from: now, locale: locale, timeZone: timeZone)
    }
}

enum UsageColumns {
    static let percent: CGFloat = 44
    static let reset: CGFloat = 66
}

struct MetricRow: View {
    let title: String
    let bucket: UsageBucket?
    let now: Date
    /// Passed down from the account: the whole row is as live as its fetch was.
    let isUnreachable: Bool
    var tintOverride: Color? = nil

    /// Share column widths with the budget row so every percentage and reset
    /// lines up, including a budget percentage above 100%.
    private static let percentWidth: CGFloat = UsageColumns.percent
    private static let resetWidth: CGFloat = UsageColumns.reset

    private var percent: Double { bucket?.percent ?? 0 }
    private var tint: Color { tintOverride ?? Verdict.color(usedPercent: percent) }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)

            UsageMeter(
                percent: percent,
                tint: tint == .secondary ? Color.primary.opacity(0.55) : tint,
                isUnreachable: isUnreachable
            )

            Text(MetricDisplay.percentText(bucket))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: Self.percentWidth, alignment: .trailing)

            Text(MetricDisplay.resetText(bucket, from: now))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: Self.resetWidth, alignment: .trailing)
        }
    }
}

/// The single-character token. Click it to edit in place.
struct LabelToken: View {
    let character: String
    @Binding var draft: String
    @Binding var isEditing: Bool
    var focus: FocusState<AccountRow.Field?>.Binding
    let commit: () -> Void

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.secondary.opacity(0.15))
            if isEditing {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .focused(focus, equals: .label)
                    .onSubmit(commit)
                    .onChange(of: draft) { _, new in
                        let clipped = String(new.uppercased().prefix(1))
                        if clipped != new { draft = clipped }
                    }
            } else {
                Text(character)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
            }
        }
        .frame(width: 20, height: 20)
        .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

// MARK: - Account

/// The self-imposed 5-hour budget, drawn in the metric rows' own grammar: the
/// meter and percentage show the share of the cap spent; the last column
/// says when the window ends.
struct BudgetRow: View {
    let entry: BudgetEntry
    let now: Date
    let isUnreachable: Bool

    private var tint: Color {
        if entry.capped { return .red }
        if entry.fractionOfCap >= 80 { return .orange }
        return .secondary
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("5h")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)
            UsageMeter(
                percent: entry.fractionOfCap,
                tint: tint == .secondary ? Color.primary.opacity(0.55) : tint,
                isUnreachable: isUnreachable || entry.usedPercent == nil
            )
            Text(entry.text)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: UsageColumns.percent, alignment: .trailing)
            Text(entry.active ? Format.resetStamp(entry.windowEnd, from: now) : "idle")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(width: UsageColumns.reset, alignment: .trailing)
        }
    }
}

struct AccountRow: View {
    enum Field: Hashable { case label, name }

    let row: DisplayRow
    var isFleetActive = false
    var isMacLoginMismatch = false
    let history: UsageHistory
    let now: Date
    /// The account's 5-hour budget, when the CLI reports one.
    var budget: BudgetEntry? = nil
    var resetWindow: (() -> Void)? = nil
    var selectAccount: (() -> Void)? = nil
    var canSelectAccount = false
    /// The verdict word is the gauge's reading put into words, so it follows
    /// the same policy the gauge does — the metric rows underneath do not: the
    /// Fable row keeps printing whatever the server said either way.
    let fableFirst: Bool
    var showsFableBars = true
    /// Bumped when something outside the row is clicked — the cue to commit any
    /// in-place edit and give up focus.
    let dismissToken: Int
    /// The ends of the list disable rather than hide their move item, so the
    /// menu keeps the same shape wherever the account sits.
    let canMoveUp: Bool
    let canMoveDown: Bool
    let setLabel: (String) -> Void
    let setNickname: (String) -> Void
    let moveUp: () -> Void
    let moveDown: () -> Void
    /// A sign-in is already in the air. Only one can be, so the item says so by
    /// dimming rather than by accepting a click it would silently drop.
    let isSigningIn: Bool
    let signIn: () -> Void
    let signOut: () -> Void
    /// The CLI's saved login for this account (what the cascade switches
    /// with), which is not the credential this app polls with.
    var savedLogin: SavedLoginHealth? = nil
    var reconnect: ReconnectProgress? = nil
    var reconnectSavedLogin: () -> Void = {}
    var canReconnect = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.historyViewport) private var historyViewport
    @StateObject private var expansion = HistoryExpansion()
    @State private var editingLabel = false
    @State private var editingName = false
    @State private var labelDraft = ""
    @State private var nameDraft = ""
    @FocusState private var focus: Field?

    private var state: AccountState? { row.state }
    /// A row the server measured: nothing on it acts on an account this Mac
    /// does not hold.
    private var isReadOnly: Bool { row.local == nil }
    private var headroom: Double? { state?.snapshot?.headroom(fableFirst: fableFirst) }
    private var isUnreachable: Bool { state?.isUnreachable == true }
    private var needsSignIn: Bool { state?.needsSignIn == true }
    /// A rejected credential with nothing behind it has no numbers to show —
    /// three rows of `0%  —` would only be noise around the one thing to do.
    private var showsMetrics: Bool { !(needsSignIn && state?.snapshot == nil) }

    /// The failure replaces the verdict word rather than the numbers: the row
    /// still shows the last reading that arrived, and this says why it may be
    /// old. That is the whole message — no sentence underneath it. A dead
    /// credential takes the same slot, as the action itself rather than a word.
    private var isSavedLoginOut: Bool { !isReadOnly && savedLogin?.isSignedOut == true }
    private var isReconnecting: Bool { if case .running = reconnect { return true }; return false }

    private var verdict: (text: String, color: Color) {
        if case .done? = reconnect { return ("Reconnected", .secondary) }
        if isSavedLoginOut {
            if case .failed(let why)? = reconnect { return (why, .orange) }
            return ("Signed out", .red)
        }
        if let error = state?.error { return (error, .orange) }
        guard state?.snapshot != nil else { return ("—", .secondary) }
        if budget?.capped == true { return ("Capped", .red) }
        return (Verdict.word(headroom: headroom), Verdict.color(headroom: headroom))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            accountBlock
                .background(LayoutFrameProbe(id: "account-\(row.id)"))
            historyGraph
                .padding(.leading, 44)
                .padding(.trailing, 14)
                .padding(.top, 10)
                .frame(height: 130, alignment: .top)
                .opacity(expansion.opacity)
                .frame(height: expansion.height, alignment: .top)
                .clipped()
                .background(LayoutFrameProbe(id: "graph-\(row.id)"))
                .allowsHitTesting(expansion.expanded)
                .accessibilityHidden(!expansion.expanded)
        }
        .onAppear {
            expansion.viewport = historyViewport
            if ExpansionCheck.enabled { ExpansionCheck.expansions["\(row.id)"] = expansion }
        }
    }

    private var accountBlock: some View {
        HStack(alignment: .top, spacing: 10) {
            LabelToken(
                character: row.label,
                draft: $labelDraft,
                isEditing: $editingLabel,
                focus: $focus,
                commit: commitLabel
            )
            .onTapGesture { if !isReadOnly { beginLabelEdit() } }

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    HStack(alignment: .center, spacing: 4) {
                    if editingName {
                        TextField("", text: $nameDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, weight: .semibold))
                            .focused($focus, equals: .name)
                            .onSubmit(commitName)
                    } else {
                        Text(row.nickname)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .onTapGesture(count: 2) { if !isReadOnly { beginNameEdit() } }
                    }
                    if isFleetActive {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Fleet account")
                    } else if isMacLoginMismatch {
                        Circle()
                            .strokeBorder(Color.orange, lineWidth: 1)
                            .frame(width: 7, height: 7)
                            .accessibilityLabel("Mac login")
                    }
                    }
                    Spacer(minLength: 6)
                    if needsSignIn && !isReadOnly {
                        Button("Reconnect", action: signIn)
                            .buttonStyle(PressableButtonStyle())
                            .font(.system(size: 11))
                            .foregroundStyle(Color.accentColor)
                            .focusable(false)
                            .disabled(isSigningIn)
                    } else if case .running(let step)? = reconnect, isSavedLoginOut {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text(step)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        Text(verdict.text)
                            .font(.system(size: 11))
                            .foregroundStyle(verdict.color)
                            .lineLimit(1)
                            .help(verdict.text)
                    }
                }

                if row.email != nil || (isSavedLoginOut && !isReconnecting) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if let email = row.email {
                            Text(email)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 6)
                        if isSavedLoginOut && !isReconnecting && !needsSignIn {
                            Button("Reconnect", action: reconnectSavedLogin)
                                .disabled(!canReconnect)
                                .buttonStyle(PressableButtonStyle())
                                .font(.system(size: 11))
                                .foregroundStyle(Color.accentColor)
                                .focusable(false)
                        }
                    }
                }

                if showsMetrics {
                    VStack(alignment: .leading, spacing: 3) {
                        if let budget {
                            BudgetRow(entry: budget, now: now, isUnreachable: isUnreachable)
                        } else {
                            MetricRow(title: "5h", bucket: state?.snapshot?.fiveHour, now: now, isUnreachable: isUnreachable)
                        }
                        MetricRow(
                            title: "Weekly", bucket: state?.snapshot?.weekly,
                            now: now, isUnreachable: isUnreachable
                        )
                        if showsFableBars {
                            MetricRow(
                                title: "Fable", bucket: state?.snapshot?.fable,
                                now: now, isUnreachable: isUnreachable
                            )
                        }
                    }
                    .padding(.top, 5)
                }
            }
        }
        .padding(.horizontal, 14)
        // Asymmetric on purpose: the block starts with cap-height text and ends
        // with a descender's worth of slack, so equal padding would leave every
        // divider hugging the metrics above it. A row with no metrics under it
        // already ends on a text baseline, so it takes the balanced pair.
        .padding(.top, 16)
        .padding(.bottom, showsMetrics ? 19 : 17)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !editingLabel && !editingName else { return }
            expansion.toggle(reduceMotion: reduceMotion)
        }
        .contextMenu {
            if let selectAccount {
                Button("Use This Account", action: selectAccount).disabled(!canSelectAccount)
                Divider()
            }
            // The budget is this Mac's own, so even a server row can reset it.
            if let resetWindow, budget != nil {
                Button("Reset 5-Hour Window", action: resetWindow)
                if !isReadOnly { Divider() }
            }
            // A server row belongs to the server, so the only thing to do to it
            // here is place it: the order is this Mac's own preference.
            if !isReadOnly {
                Button("Reconnect Account…", action: signIn).disabled(isSigningIn)
                Divider()
                Button("Set Label…", action: beginLabelEdit)
                Button("Rename…", action: beginNameEdit)
                Divider()
            }
            Button("Move Up", action: moveUp).disabled(!canMoveUp)
            Button("Move Down", action: moveDown).disabled(!canMoveDown)
            if !isReadOnly {
                Divider()
                Button("Sign Out", action: signOut)
            }
        }
        .onChange(of: focus) { old, _ in
            if old == .label { commitLabel() }
            if old == .name { commitName() }
        }
        .onChange(of: dismissToken) { _, _ in
            commitLabel()
            commitName()
            focus = nil
        }
        // The popover can go away mid-edit (Escape, a click on another app);
        // the character typed still counts.
        .onDisappear {
            commitLabel()
            commitName()
            expansion.finish()
        }
    }

    private var historyGraph: some View {
        HistoryGraph(history: history, accountID: row.local?.id,
                     metric: state?.snapshot?.fiveHour?.percent == nil ? .weekly : .fiveHour, now: now)
    }

    private func beginLabelEdit() {
        labelDraft = row.label
        editingLabel = true
        focus = .label
    }

    private func commitLabel() {
        guard editingLabel else { return }
        editingLabel = false
        setLabel(labelDraft)
        if focus == .label { focus = nil }
    }

    private func beginNameEdit() {
        nameDraft = row.nickname
        editingName = true
        focus = .name
    }

    private func commitName() {
        guard editingName else { return }
        editingName = false
        setNickname(nameDraft)
        if focus == .name { focus = nil }
    }
}

// MARK: - Reordering

/// The lifted row stays put and recedes; the thing under the cursor is the
/// drag preview. Scale settles from 1, never from 0.
struct LiftEffect: ViewModifier {
    let isLifted: Bool

    func body(content: Content) -> some View {
        content
            .scaleEffect(isLifted ? 0.98 : 1)
            .opacity(isLifted ? 0.35 : 1)
            .animation(.easeOut(duration: 0.12), value: isLifted)
    }
}

extension View {
    /// A lone account has nowhere to go, and an always-on `.onDrag` would still
    /// lift it out of the list.
    @ViewBuilder
    func onDrag(if enabled: Bool, _ provider: @escaping () -> NSItemProvider) -> some View {
        if enabled { onDrag(provider) } else { self }
    }
}

extension View {
    /// Lifts, drags and accepts drops for one item in the popover's list, an
    /// account row or the Codex row alike.
    func reorderable(key: String, enabled: Bool, state: AppState, draggingID: Binding<String?>) -> some View {
        self
            .modifier(LiftEffect(isLifted: draggingID.wrappedValue == key))
            .onDrag(if: enabled) {
                draggingID.wrappedValue = key
                return NSItemProvider(object: key as NSString)
            }
            .onDrop(of: [.text], delegate: AccountDropDelegate(targetKey: key, state: state, draggingID: draggingID))
    }
}

/// Catches the drop that lands in the popover but not on a row — the footer,
/// the padding, a divider — so the lifted row settles back instead of staying
/// dimmed.
struct LiftReleaseDelegate: DropDelegate {
    @Binding var draggingID: String?

    func validateDrop(info: DropInfo) -> Bool { draggingID != nil }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        withAnimation(.easeOut(duration: 0.12)) { draggingID = nil }
        return true
    }
}

/// Reorders as the drag crosses a row rather than on drop, so the rows part
/// under the cursor and the menu bar cluster rearranges live. The account list
/// is the model, so there is nothing to commit afterwards — the drop only ends
/// the lift.
struct AccountDropDelegate: DropDelegate {
    let targetKey: String
    let state: AppState
    @Binding var draggingID: String?

    func validateDrop(info: DropInfo) -> Bool { draggingID != nil }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func dropEntered(info: DropInfo) {
        MainActor.assumeIsolated {
            guard let draggingID, draggingID != targetKey else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                state.moveItem(draggingID, onto: targetKey)
            }
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        MainActor.assumeIsolated {
            let landed = draggingID != nil
            withAnimation(.easeOut(duration: 0.12)) { draggingID = nil }
            return landed
        }
    }
}

struct HistoryGraph: View {
    let history: UsageHistory
    let accountID: UUID?
    let now: Date
    @State private var metric: HistoryMetric
    @State private var historyWindow: HistoryWindow = .fiveHours

    init(history: UsageHistory, accountID: UUID?, metric: HistoryMetric, now: Date) {
        self.history = history; self.accountID = accountID; self.now = now
        _metric = State(initialValue: metric)
    }

    var body: some View {
        let points = accountID.map { history.slice(accountID: $0, window: historyWindow, now: now, metric: metric) } ?? []
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Usage metric", selection: $metric) {
                    Text("5-hour").tag(HistoryMetric.fiveHour)
                    Text("Weekly").tag(HistoryMetric.weekly)
                }
                .labelsHidden()
                .frame(width: 105)
                Spacer()
                Picker("History window", selection: $historyWindow) {
                    ForEach(HistoryWindow.allCases, id: \.self) { window in
                        Text(window.rawValue).tag(window)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 120)
            }
            if points.isEmpty {
                Text(accountID == nil ? "History unavailable for server accounts" : "No history yet")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 70)
            } else {
                Chart(points.indices, id: \.self) { index in
                    let point = points[index]
                    LineMark(x: .value("Time", point.date), y: .value("Used", point.percent))
                    PointMark(x: .value("Time", point.date), y: .value("Used", point.percent))
                        .symbolSize(points.count == 1 ? 20 : 0)
                }
                .chartXScale(domain: now.addingTimeInterval(-historyWindow.duration)...now)
                .chartYScale(domain: 0...100)
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, 50, 100]) { value in
                        AxisGridLine()
                        AxisValueLabel { if let number = value.as(Int.self) { Text("\(number)%").font(.system(size: 9)) } }
                    }
                }
                .frame(height: 70)
                Text("History since " + points[0].date.formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
    }

 }

// MARK: - Popover

struct CodexRow: View {
    let reading: CodexReading?
    let stale: Bool
    let now: Date
    let history: UsageHistory
    @State private var expanded = false

    private var color: Color {
        guard let percent = reading?.weekly.percent else { return .secondary }
        if percent >= 95 { return .red }
        if percent >= 90 { return .orange }
        return .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
        HStack(alignment: .top, spacing: 10) {
            Text(String(BarRenderer.codexCharacter))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .frame(width: 20, height: 20)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.secondary.opacity(0.15)))
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Codex").font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 6)
                    Text(stale ? (reading == nil ? "No data" : "Stale") : (reading?.verdict ?? "—"))
                        .font(.system(size: 11)).foregroundStyle(stale ? Color.orange : color)
                }
                if let credits = reading?.resetCredits {
                    Text("\(credits) reset credit\(credits == 1 ? "" : "s")")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                // Codex's plan may carry no five-hour window at all; an empty
                // row for a limit that does not exist is noise, so it only
                // appears when the server reports one.
                if let fiveHour = reading?.fiveHour {
                    MetricRow(title: "5-hour", bucket: fiveHour, now: now, isUnreachable: stale)
                        .padding(.top, 5)
                }
                MetricRow(title: "Weekly", bucket: reading?.weekly, now: now, isUnreachable: stale, tintOverride: color)
                    .padding(.top, 5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation { expanded.toggle() } }
        if expanded {
            HistoryGraph(history: history, accountID: UsageHistory.codexID,
                         metric: reading?.fiveHour?.percent == nil ? .weekly : .fiveHour, now: now)
                .padding(.leading, 30).padding(.top, 10)
        }
        }
        .padding(.horizontal, 14)
        .padding(.top, 16)
        .padding(.bottom, 19)
    }
}

struct PopoverView: View {
    @ObservedObject var state: AppState
    /// Incremented on every click in the popover; rows watch it to commit and
    /// drop focus.
    @State private var dismissToken = 0
    @State private var clickMonitor: Any?
    /// The account currently lifted out of the list, if any.
    @State private var draggingID: String?

    /// Works on a follower too: the order is this Mac's own display preference.
    /// Codex counts as an item, so even a lone account can be ordered against it.
    private func canReorder(_ items: [PopoverItem]) -> Bool { items.count > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Fablemeter")
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 14)
                .padding(.top, 11)
                .padding(.bottom, 9)
            Divider()

            TimelineView(.periodic(from: .now, by: 30)) { context in
                let items = state.popoverItems(now: context.date)
                let rows = items.compactMap { item -> DisplayRow? in
                    if case .account(let row) = item { return row }
                    return nil
                }
                let fleet = state.fleetRow(in: rows)
                let mac = fleet == nil ? nil : state.macLoginRow(in: rows)
                let mismatch = mac?.id != nil && mac?.id != fleet?.id
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.key) { index, item in
                        if index > 0 { Divider() }
                        switch item {
                        case .account(let row):
                            rowView(
                                row, now: context.date, reorderable: canReorder(items),
                                isFleetActive: fleet?.id == row.id, isMacLoginMismatch: mismatch && mac?.id == row.id
                            )
                        case .codex:
                            CodexRow(reading: state.codex, stale: state.codexStale, now: context.date, history: state.history)
                                .reorderable(key: DisplayOrder.codexKey, enabled: canReorder(items), state: state, draggingID: $draggingID)
                        }
                    }
                    if let mac, let fleet, mismatch {
                        fleetStatusLine("Mac: \(mac.nickname) / Fleet box: \(fleet.nickname)", color: .orange)
                    } else if fleet == nil {
                        fleetStatusLine("Fleet account unknown", color: .secondary)
                    }
                }
            }

            if let error = state.signInError {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            Divider()
            footer
        }
        .frame(width: 300)
        // A drag released outside the popover reports nothing back, so the lift
        // is cleared on the way in and out rather than trusted to the drop.
        .onDrop(of: [.text], delegate: LiftReleaseDelegate(draggingID: $draggingID))
        .onAppear {
            draggingID = nil
            state.refreshIfStale()
            Task { await state.refreshBudget(force: true) }
            installClickMonitor()
        }
        .onDisappear {
            draggingID = nil
            removeClickMonitor()
        }
    }

    @ViewBuilder
    private func rowView(
        _ row: DisplayRow, now: Date, reorderable: Bool, isFleetActive: Bool, isMacLoginMismatch: Bool
    ) -> some View {
        let base = AccountRow(
            row: row,
            isFleetActive: isFleetActive,
            isMacLoginMismatch: isMacLoginMismatch,
            history: state.history,
            now: now,
            budget: state.budget(for: row.label),
            resetWindow: { state.resetBudgetWindow(label: row.label) },
            selectAccount: { state.selectAccount(row) },
            canSelectAccount: state.canSelectAccount,
            fableFirst: state.isFableFirst,
            showsFableBars: state.showsFableBars,
            dismissToken: dismissToken,
            canMoveUp: state.canMoveItem(row.orderKey, by: -1),
            canMoveDown: state.canMoveItem(row.orderKey, by: 1),
            setLabel: { value in if let account = row.local { state.setLabel(value, for: account) } },
            setNickname: { value in if let account = row.local { state.setNickname(value, for: account) } },
            moveUp: { withAnimation(.easeInOut(duration: 0.18)) { state.moveItem(row.orderKey, by: -1) } },
            moveDown: { withAnimation(.easeInOut(duration: 0.18)) { state.moveItem(row.orderKey, by: 1) } },
            isSigningIn: state.isSigningIn || state.isPromoting,
            signIn: { if let account = row.local { state.signInAgain(account) } },
            signOut: { if let account = row.local { state.remove(account) } },
            savedLogin: state.savedLoginKey(for: row).flatMap { state.savedLogins[$0] },
            reconnect: state.savedLoginKey(for: row).flatMap { state.reconnects[$0] },
            reconnectSavedLogin: { state.reconnect(row) },
            canReconnect: state.canReconnect
        )
        base.reorderable(key: row.orderKey, enabled: reorderable, state: state, draggingID: $draggingID)
    }

    private func fleetStatusLine(_ message: String, color: Color) -> some View {
        Text(message)
            .font(.system(size: 11))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
    }

    /// A transparent hit target behind the rows never sees these clicks — the
    /// rows' own content shape and context menu swallow them first. Watching the
    /// window's mouse-*down* instead catches every click, and because a
    /// `TapGesture` only fires on mouse-*up* it can't race the label token:
    /// clicking the token commits whatever was open, then starts its edit.
    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { event in
            dismissToken &+= 1
            return event
        }
    }

    private func removeClickMonitor() {
        if let monitor = clickMonitor { NSEvent.removeMonitor(monitor) }
        clickMonitor = nil
    }

    private var footer: some View {
        ZStack {
            // With no accounts the popover is nothing but this footer, so the
            // one thing to do here has to be visible rather than hidden in ⋯.
            if state.accounts.isEmpty {
                Button("Add Account…") { state.addAccount() }
                    .buttonStyle(PressableButtonStyle())
                    .font(.system(size: 11))
                    .focusable(false)
                    .disabled(!state.canAddAccount)
            }

            HStack(spacing: 10) {
                if !state.accounts.isEmpty || state.isFollowingServer {
                    Text(state.footerText(now: Date()))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                // Two controls of the same weight sitting together, so the pair
                // reads as one cluster rather than as a button bolted onto a
                // menu.
                HStack(spacing: 8) {
                    ReloadButton(
                        isRefreshing: state.isManualRefreshing,
                        action: { state.manualRefresh() }
                    )

                    Menu {
                        Menu("Switch Account") {
                            ForEach(state.displayRows(now: Date()), id: \.id) { row in
                                Button { state.selectAccount(row) } label: {
                                    if state.isActiveAccount(row) { Label(row.nickname, systemImage: "checkmark") }
                                    else { Text(row.nickname) }
                                }
                            }
                        }
                        .disabled(!state.canSelectAccount)
                        Button("Add Account…") { state.addAccount() }
                            .disabled(!state.canAddAccount)
                        Button("Connect to Fablemeter Web…") { state.connectWeb() }
                            .disabled(state.isDemo || state.isConnectingWeb)
                        Menu("Server") { ServerMenuContent(state: state) }
                        Divider()
                        if LoginItem.isAvailable {
                            Toggle("Start on Login", isOn: Binding(
                                get: { LoginItem.isEnabled },
                                set: { LoginItem.set($0) }
                            ))
                        }
                        Toggle("Show Fable Usage Bars", isOn: $state.showsFableBars)
                        Toggle("Fable-first", isOn: $state.isFableFirst)
                        Toggle("Show Codex in Menu Bar", isOn: $state.showsCodexInMenuBar)
                        if !state.budget.isEmpty {
                            Menu("Reset 5-Hour Window") {
                                Button("All Accounts") { state.resetBudgetWindow(label: nil) }
                                Divider()
                                ForEach(state.displayRows(now: Date())) { row in
                                    if let entry = state.budget(for: row.label) {
                                        Button("\(row.nickname)  \(entry.text)") {
                                            state.resetBudgetWindow(label: row.label)
                                        }
                                    }
                                }
                            }
                        }
                        Menu("Warnings") {
                            Toggle("Warn at 75%", isOn: $state.warnAt75)
                            Toggle("Warn at 90%", isOn: $state.warnAt90)
                            Toggle("Warn at 95%", isOn: $state.warnAt95)
                            Divider()
                            Toggle("Warn on fast burn", isOn: $state.warnFastBurn)
                        }
                        Divider()
                        Button("Quit") { NSApplication.shared.terminate(nil) }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .focusable(false)
                    .frame(width: 16)
                }
            }
        }
        .controlSize(.small)
        .focusEffectDisabled()
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}


/// The Server submenu, drawn from what the background poll already cached —
/// opening it never touches the network. One item can be clicked, and only
/// ever for this Mac; every other machine is listed for reference.
struct ServerMenuContent: View {
    @ObservedObject var state: AppState

    var body: some View {
        ForEach(Array(state.serverMenuItems.enumerated()), id: \.offset) { _, item in
            switch item {
            case .caption(let text):
                Button(text) {}.disabled(true)
            case .machine(let title, let isServer):
                Toggle(title, isOn: .constant(isServer)).disabled(true)
            case .divider:
                Divider()
            case .makeThisMacServer(let enabled):
                Button("Make This Mac the Server") { state.promoteThisMac() }.disabled(!enabled)
            case .connect:
                Button("Connect to Fablemeter Web…") { state.connectWeb() }
                    .disabled(state.isDemo || state.isConnectingWeb)
            case .cancelPromotion:
                Button("Cancel Promotion") { state.cancelPromotion() }
            }
        }
    }
}
