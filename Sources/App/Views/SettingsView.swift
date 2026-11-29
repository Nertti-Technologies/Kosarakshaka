import SwiftUI
import TipKit
import UniformTypeIdentifiers
import KosaCore

/// The Settings window. Every change applies at once, as in any macOS Settings
/// window; a value the core refuses is shown beside its control and not kept.
struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            DiagnosticsView().tabItem { Label("Diagnostics", systemImage: "stethoscope") }
        }
        .frame(width: 600)
        .frame(minHeight: 700)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    @Environment(\.openWindow) private var openWindow
    @State private var branch = ""
    /// The lake threshold while stepper clicks are still arriving. Each write
    /// rebakes the map, so a run of clicks writes once, 300 ms after the last.
    @State private var lakeDraft: Double?
    @State private var lakeWrites: Debouncer<Double>?
    @State private var problem: (field: Field, text: String)?
    @State private var choosingFolders = false
    @FocusState private var branchFocused: Bool

    enum Field { case folders, branch, lake, explanations }

    var body: some View {
        let s = model.settings
        Form {
            SwiftUI.Section {
                Picker("Explanations", selection: binding(\.explanationLevel, .explanations)) {
                    Text("Plain").tag(ExplanationLevel.plain)
                    Text("Detailed").tag(ExplanationLevel.detailed)
                    Text("Raw").tag(ExplanationLevel.raw)
                }
                .pickerStyle(.segmented)
                LabeledContent("Single files become lakes from") {
                    HStack(spacing: 6) {
                        TextField("Size", value: lakeBinding, format: .number.precision(.fractionLength(0...1)))
                            .labelsHidden().multilineTextAlignment(.trailing).frame(width: 56)
                        Text("GB").foregroundStyle(.secondary)
                        Stepper("Size", value: lakeBinding, in: 0.5...500, step: 1).labelsHidden()
                            .accessibilityIdentifier("settings-lake-stepper")
                    }
                }
                // T-045: the menu-bar icon belongs to Kośarakṣaka Monitor, shown while monitoring is on.
                LabeledContent("Free space in the menu bar") {
                    Button(model.monitor.enabled ? "Shown by Kośarakṣaka Monitor" : "Turn On Monitoring…") {
                        model.section = .monitor
                        openWindow(id: "main")
                    }
                    .accessibilityIdentifier("settings-menubar")
                }
                .popoverTip(MenuBarTip(), arrowEdge: .trailing)
            } header: {
                Text("Map")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.explanationHelp(s.explanationLevel))
                        .contentTransition(.opacity).motion(.standard, value: s.explanationLevel)
                    Text("A single file at least this large is drawn as a lake; smaller files join a river.")
                    problemText(.explanations); problemText(.lake)
                }
            }

            SwiftUI.Section {
                if s.projectRoots.isEmpty {
                    Text("No project folders yet.").foregroundStyle(.secondary)
                }
                ForEach(s.projectRoots, id: \.self) { root in
                    FolderRow(display: root, path: expand(root)) { remove(root) }
                }
                Button("Add Folder…", systemImage: "plus") { choosingFolders = true }
                    .accessibilityIdentifier("settings-add-folder")
            } header: {
                Text("Project folders")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Kośarakṣaka looks in these folders, up to four levels deep, for build output and git worktrees. They must be inside your home folder.")
                    problemText(.folders)
                }
            }

            SwiftUI.Section {
                LabeledContent("Integration branch") {
                    TextField("Integration branch", text: $branch, prompt: Text("origin/main"))
                        .labelsHidden().multilineTextAlignment(.trailing).frame(width: 200)
                        .focused($branchFocused)
                        .onSubmit(commitBranch)
                }
            } header: {
                Text("Worktrees")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("A worktree counts as merged only when its branch is merged into the integration branch.")
                    problemText(.branch)
                }
            }
        }
        .formStyle(.grouped)
        .motion(.standard, value: s.projectRoots)
        .onAppear { branch = s.integrationRef }
        .onDisappear { lakeWrites?.flush() }
        .onChange(of: branchFocused) { _, focused in if !focused { commitBranch() } }
        // Picks folders only; nothing is read. COUPLING: the process never
        // materialises iCloud-only files (Services.boot), and Settings refuses
        // iCloud and cloud storage folders as project folders.
        .fileImporter(isPresented: $choosingFolders, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { add(urls) }
        }
    }

    // MARK: Changes

    private func binding<T>(_ kp: WritableKeyPath<AppSettings, T>, _ field: Field) -> Binding<T> {
        Binding(get: { model.settings[keyPath: kp] }, set: { v in
            var next = model.settings; next[keyPath: kp] = v; apply(next, field)
        })
    }

    private var lakeBinding: Binding<Double> {
        Binding(get: { lakeDraft ?? model.settings.lakeThresholdGB }, set: { v in
            lakeDraft = v
            if lakeWrites == nil {
                lakeWrites = Debouncer { v in
                    lakeDraft = nil
                    var next = model.settings; next.lakeThresholdGB = v; apply(next, .lake)
                }
            }
            lakeWrites?.send(v)
        })
    }

    /// Applies a change. A refusal appears beside its control with a fade and
    /// one bounce of its icon (through the motion seam); it never shakes.
    private func apply(_ next: AppSettings, _ field: Field, kept: String? = nil) {
        let reason = model.applySettings(next)
        motion.animate(.standard) {
            if let reason { problem = (field, kept.map { "Kept \($0): \(reason)" } ?? reason) }
            else if problem?.field == field { problem = nil }
        }
    }

    private func commitBranch() {
        let trimmed = branch.trimmingCharacters(in: .whitespaces)
        let current = model.settings.integrationRef
        guard trimmed != current else { return }
        // A refused branch is put back, and the message says what was restored.
        var next = model.settings; next.integrationRef = trimmed; apply(next, .branch, kept: current)
        if problem?.field == .branch { branch = model.settings.integrationRef }
    }

    /// The home folder the app works in: the user's, or the sandbox's in debug sandbox mode.
    private var home: String { model.services?.config.home ?? NSHomeDirectory() }

    private func add(_ urls: [URL]) {
        var next = model.settings, outside: [String] = []
        for url in urls {
            let path = url.standardizedFileURL.path
            let display: String
            if path == home { display = "~" }
            else if path.hasPrefix(home + "/") { display = "~" + path.dropFirst(home.count) }
            else { outside.append(path); continue }
            if !next.projectRoots.contains(display) { next.projectRoots.append(display) }
        }
        if next != model.settings { apply(next, .folders) }
        if !outside.isEmpty {
            motion.animate(.standard) {
                problem = (.folders, "Only folders inside your home folder can be added, so \(outside.joined(separator: ", ")) was left out.")
            }
        }
    }

    private func remove(_ root: String) {
        var next = model.settings; next.projectRoots.removeAll { $0 == root }; apply(next, .folders)
    }

    private func expand(_ root: String) -> String {
        root == "~" ? home : (home as NSString).appendingPathComponent(String(root.dropFirst(2)))
    }

    @ViewBuilder private func problemText(_ field: Field) -> some View {
        if let p = problem, p.field == field {
            Label { Text(p.text) } icon: { Image(systemName: "exclamationmark.triangle.fill").attentionOnce(value: p.text) }
                .foregroundStyle(.orange)
                .transition(motion.transition(.fade))
                .accessibilityIdentifier("settings-problem")
        }
    }

    static func explanationHelp(_ level: ExplanationLevel) -> String {
        switch level {
        case .plain: "Plain: what each item is and why it is safe or not."
        case .detailed: "Detailed: also the path, the tool that owns it and how sure the rule is."
        case .raw: "Raw: also the exact paths, commands and rule versions."
        }
    }
}

/// One project folder: its path, a warning if it no longer exists, and controls
/// to show it in Finder or remove it.
private struct FolderRow: View {
    let display: String, path: String
    let onRemove: () -> Void
    /// Read outside `body` (on appear, and when the Settings window becomes
    /// key), so redraws never touch the disk. Assumed present until checked.
    @State private var exists = true

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: exists ? "folder.fill" : "folder.badge.questionmark")
                .foregroundStyle(exists ? Color.accentColor : .orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(display).lineLimit(1).truncationMode(.middle)
                if !exists { Text("Not found").font(.caption).foregroundStyle(.orange) }
            }
            Spacer()
            Button("Show in Finder", systemImage: "magnifyingglass") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(!exists).help("Show in Finder")
            Button("Remove", systemImage: "minus.circle.fill") { onRemove() }
                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary).help("Remove \(display)")
        }
        .task(id: path) { check() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in check() }
    }

    private func check() {
        let now = FileManager.default.fileExists(atPath: path)
        if now != exists { exists = now }
    }
}

/// A 24-hour time stored as "HH:mm", edited with the system time control.
struct HourMinutePicker: View {
    let title: String
    @Binding var text: String

    var body: some View {
        // Stored and shown in UTC so "22:00" is 22:00 whatever this Mac's zone;
        // the time zone the hours apply in is a separate setting.
        DatePicker(title, selection: Binding(get: { Self.date(text) }, set: { text = Self.string($0) }), displayedComponents: .hourAndMinute)
            .environment(\.timeZone, TimeZone(identifier: "UTC")!)
    }

    private static var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
    static func date(_ s: String) -> Date {
        let parts = s.split(separator: ":").compactMap { Int($0) }
        return calendar.date(from: DateComponents(year: 2000, month: 1, day: 1, hour: parts.first ?? 0, minute: parts.count > 1 ? parts[1] : 0)) ?? .now
    }
    static func string(_ d: Date) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

/// Diagnostics: what Kośarakṣaka is running against and whether each part is
/// healthy. Each line is a check with a status, not raw text.
struct DiagnosticsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    /// Schema and tool facts, read when the window opens (and when the services
    /// change), never in `body`: the 2 s access loop must not cause database work.
    @State private var facts = Facts()
    struct Facts: Equatable { var applied: [String] = []; var pending: [String] = []; var git: String?; var simulatorXcode: String? }

    var body: some View {
        Form {
            if let s = model.services {
                let home = NSHomeDirectory()
                let applied = facts.applied, pending = facts.pending, git = facts.git, simulatorXcode = facts.simulatorXcode
                SwiftUI.Section("This Mac") {
                    Check(title: "Mode", value: s.config.mode == .sandbox ? "Sandbox (debug build)" : "Your home folder", ok: true)
                    Check(title: "Full Disk Access", value: accessSummary, ok: accessOK) {
                        if model.access.needsFullDiskAccess { Button("Open Settings…") { model.openFullDiskAccessSettings() } }
                    }
                    .motion(.standard, value: accessOK)
                    .accessibilityIdentifier("diagnostics-access")
                    if !model.accessResults.isEmpty {
                        DisclosureGroup("Locations checked (\(model.accessResults.count))") {
                            ForEach(model.accessResults, id: \.path) { r in
                                LabeledContent(PathSafety.display(r.path, home: s.config.home)) {
                                    Text(Self.describe(r.state)).foregroundStyle(r.state == .needsFullDiskAccess ? .orange : .secondary)
                                }
                                .font(.callout)
                            }
                        }
                    }
                    Check(title: "Last scan coverage", value: coverageSummary, ok: model.scan == nil ? nil : model.coverageGaps.isEmpty)
                    Check(title: "Background monitor", value: model.agentStatus, ok: nil)
                }
                SwiftUI.Section("Data") {
                    Check(title: "Database", value: PathSafety.display(s.config.databasePath, home: home), ok: true) {
                        Button("Show in Finder", systemImage: "magnifyingglass") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.config.databasePath)])
                        }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Show in Finder")
                    }
                    Check(title: "Schema", value: pending.isEmpty ? "Up to date (\(applied.count) migration\(applied.count == 1 ? "" : "s"))" : "\(pending.count) waiting to apply", ok: pending.isEmpty)
                }
                SwiftUI.Section("Tools") {
                    Check(title: "git", value: git.map { PathSafety.display($0, home: home) } ?? "Not found; worktrees cannot be checked", ok: git != nil)
                    if let simulatorXcode {
                        // The app bundle, not its Developer folder: …/Xcode.app/Contents/Developer.
                        let app = ((simulatorXcode as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
                        Check(title: "Simulator tools", value: "Using \(PathSafety.display(app, home: home)); this Mac’s developer tools are the Command Line Tools", ok: true)
                            .accessibilityIdentifier("diagnostics-simulator-xcode")
                    }
                }
            } else {
                SwiftUI.Section { Text("Kośarakṣaka is still starting.").foregroundStyle(.secondary) }
            }
            SwiftUI.Section {
                LabeledContent("Third-party software") {
                    Button("Show Licences…") { openWindow(id: "licences") }
                }
            } footer: {
                Text("Kośarakṣaka uses only Apple frameworks and the system SQLite library. The generated notices file ships inside the app.")
            }
        }
        .formStyle(.grouped)
        .task(id: model.services.map { ObjectIdentifier($0.db) }) {
            guard let s = model.services else { return }
            let read = Facts(applied: (try? Migrator().applied(s.db)) ?? [], pending: (try? Migrator().pending(s.db)) ?? [],
                             git: s.runner.which("git"), simulatorXcode: s.config.mode == .real ? DeveloperDirectory.forSimulatorTools() : nil)
            if read != facts { facts = read }
        }
        // A grant made in System Settings shows here within two seconds, without
        // switching apps. Only while this window is open; each check is a few opens.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                model.refreshAccess()
            }
        }
    }

    private var coverageSummary: String {
        guard model.scan != nil else { return "No scan yet" }
        let gaps = model.coverageGaps
        if gaps.isEmpty { return "Every location was read" }
        let none = gaps.filter { $0.state != .partial }.count, part = gaps.count - none
        return [none > 0 ? "\(none) not scanned" : nil, part > 0 ? "\(part) partly scanned" : nil].compactMap { $0 }.joined(separator: ", ")
    }

    private var accessSummary: String {
        switch model.access {
        case .granted: "Everything Kośarakṣaka scans can be read"
        case .notGranted(let l): "Needed for \(l.count) location\(l.count == 1 ? "" : "s")"
        case .unknown: "Unknown: nothing Kośarakṣaka scans needs it right now"
        }
    }
    private var accessOK: Bool? {
        switch model.access { case .granted: true; case .notGranted: false; case .unknown: nil }
    }
    static func describe(_ state: AccessState) -> String {
        switch state {
        case .readable: "Readable"
        case .needsFullDiskAccess: "Needs Full Disk Access"
        case .notPermitted: "Not readable (permissions)"
        case .missing: "Not present"
        case .error(let e): "Could not open (\(String(cString: strerror(e))))"
        }
    }
}

/// One diagnostic line: a status icon, the title, its value, and an optional action.
private struct Check<Action: View>: View {
    let title: String, value: String
    /// true: healthy, false: needs attention, nil: informational.
    let ok: Bool?
    @ViewBuilder var action: () -> Action

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                Text(value).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    .frame(maxWidth: 300, alignment: .trailing)
                action()
            }
        } label: {
            Label {
                Text(title)
            } icon: {
                // One image whose symbol changes, so a real change swaps rather than cuts.
                Image(systemName: ok == true ? "checkmark.circle.fill" : ok == false ? "exclamationmark.triangle.fill" : "info.circle")
                    .statusSymbolChange()
                    .foregroundStyle(ok == true ? Color.green : ok == false ? .orange : .secondary)
            }
        }
    }
}

extension Check where Action == EmptyView {
    init(title: String, value: String, ok: Bool?) { self.init(title: title, value: value, ok: ok) { EmptyView() } }
}
