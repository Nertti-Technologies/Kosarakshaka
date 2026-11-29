import SwiftUI
import Security
import KosaCore

/// Optimise: startup items and backup/Spotlight exclusions. Every change here is
/// reversible and nothing is deleted.
///
/// The items you can switch off come first. Items installed for every user and
/// system daemons need administrator rights, so they are listed for reference,
/// collapsed, and never changed by this app.
struct OptimizeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    @State private var query = ""
    @State private var showAllUsers = false
    @State private var showDaemons = false
    @State private var showAllChanges = false

    var body: some View {
        let items = model.startupItems.filter(matches)
        let yours = items.filter(\.actionable)
        let allUsers = items.filter { !$0.actionable && $0.domain != "daemon" }
        let daemons = items.filter { !$0.actionable && $0.domain == "daemon" }
        let level = model.settings.explanationLevel
        let reading = model.busy == "Reading startup items"

        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .bottom) {
                SectionHeading(title: "Optimise", subtitle: "Reversible changes only. Nothing here deletes anything.")
                Spacer()
                Button { model.auditStartup() } label: {
                    Label(model.startupItems.isEmpty ? "Read Startup Items" : "Read Again", systemImage: "arrow.clockwise")
                        .activitySymbol(.busy, isActive: reading)
                }
                    .buttonStyle(.glass).disabled(model.busy != nil).activityProbe(reading).accessibilityIdentifier("audit-startup")
            }
            if !model.startupItems.isEmpty {
                HStack {
                    Text(summary).foregroundStyle(.secondary)
                    Spacer()
                    TextField("Filter", text: $query, prompt: Text("Filter by name"))
                        .textFieldStyle(.roundedBorder).frame(width: 220)
                }
            }

            Form {
                SwiftUI.Section {
                    if model.startupItems.isEmpty {
                        Text("Read startup items to see what launches when you log in.").foregroundStyle(.secondary)
                    } else if yours.isEmpty {
                        Text(query.isEmpty ? "None of your own login agents are installed." : "No matches.").foregroundStyle(.secondary)
                    }
                    ForEach(yours) { StartupRow(item: $0, level: level) }
                } header: {
                    Text("Starts when you log in")
                } footer: {
                    if !yours.isEmpty { Text("Switching one off stops it starting at login. It stays installed, and you can switch it back on here at any time.") }
                }

                if !allUsers.isEmpty {
                    SwiftUI.Section {
                        DisclosureGroup(isExpanded: animated($showAllUsers)) {
                            ForEach(allUsers) { StartupRow(item: $0, level: level) }
                        } label: {
                            Label("Installed for all users (\(allUsers.count))", systemImage: "person.2")
                        }
                    } footer: {
                        Text("These need administrator rights to change, so Kośarakṣaka only lists them.")
                    }
                }
                if !daemons.isEmpty {
                    SwiftUI.Section {
                        DisclosureGroup(isExpanded: animated($showDaemons)) {
                            ForEach(daemons) { StartupRow(item: $0, level: level) }
                        } label: {
                            Label("System services (\(daemons.count))", systemImage: "gearshape.2")
                        }
                    } footer: {
                        Text("Background services that run before anyone logs in. Listed for reference only.")
                    }
                }

                SwiftUI.Section {
                    let excluded = model.targets.filter { model.excluded.contains($0.canonicalPath) }
                    if excluded.isEmpty {
                        Text("No folders are excluded.").foregroundStyle(.secondary)
                    }
                    ForEach(excluded) { t in
                        LabeledContent {
                            Button("Include Again") { model.setExcluded(t, false) }
                        } label: {
                            Label { Text(t.displayPath).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "folder").foregroundStyle(.secondary) }
                        }
                    }
                } header: {
                    Text("Backups and Spotlight")
                } footer: {
                    Text("Right-click a regenerable folder in the Watershed list to keep it out of Time Machine backups and Spotlight. The folder itself is never changed.")
                }

                if !model.changes.isEmpty {
                    SwiftUI.Section("Recent changes") {
                        ForEach(showAllChanges ? model.changes : Array(model.changes.prefix(5))) { ChangeRow(change: $0) }
                        if model.changes.count > 5 {
                            Button { motion.animate(.standard) { showAllChanges.toggle() } } label: {
                                Text(showAllChanges ? "Show Fewer" : "Show All \(model.changes.count)").contentTransition(.opacity)
                            }
                                .buttonStyle(.borderless).accessibilityIdentifier("changes-show-all")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            // Rows that come and go after a change (Include Again, a new record)
            // move rather than cut. Typing in the filter is deliberately not
            // animated: nothing here is keyed on the query.
            .motion(.standard, value: model.excluded)
            .motion(.standard, value: model.changes.count)
        }
        .padding(.horizontal, 40).padding(.top, 84).padding(.bottom, 24)
        .frame(maxWidth: 820, alignment: .leading)
    }

    /// A disclosure binding whose changes run through the motion seam.
    private func animated(_ b: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { b.wrappedValue }, set: { v in motion.animate(.standard) { b.wrappedValue = v } })
    }

    private var summary: String {
        let all = model.startupItems.count, yours = model.startupItems.filter(\.actionable).count
        return "\(all) item\(all == 1 ? "" : "s") start with this Mac. \(yours) \(yours == 1 ? "is" : "are") yours to switch off."
    }

    private func matches(_ item: StartupItem) -> Bool {
        guard !query.isEmpty else { return true }
        let p = StartupPresentation.of(item)
        return [p.name, p.developer ?? "", item.label].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

/// One startup item: the app's icon and name, who made it, and either a switch
/// (your own login agents) or a note that it is not changed here.
private struct StartupRow: View {
    @Environment(AppModel.self) private var model
    let item: StartupItem
    let level: ExplanationLevel

    var body: some View {
        let p = StartupPresentation.of(item)
        HStack(spacing: 12) {
            Group {
                if let icon = p.icon { Image(nsImage: icon).resizable() }
                else { Image(systemName: "gearshape.fill").resizable().scaledToFit().padding(5).foregroundStyle(.secondary) }
            }
            .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name).fontWeight(.medium).lineLimit(1)
                Text(p.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .contentTransition(.opacity).motion(.standard, value: p.subtitle)
                    .accessibilityIdentifier("startup-subtitle-\(item.label)")
                if level != .plain {
                    Text(level == .raw ? "\(item.label) · \(item.plistPath ?? "")" : item.label)
                        .font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 12)
            if item.actionable {
                // Optimistic: show the asked-for state at once, so the switch never
                // snaps back while the change is applied. Cleared when the model
                // agrees, or when the work ends without agreeing (it failed, and
                // the banner says why).
                Toggle("Starts at login", isOn: Binding(get: { pending ?? !item.disabled }, set: { on in
                    pending = on
                    model.setStartup(item, disabled: !on)
                }))
                    .labelsHidden().toggleStyle(.switch)
                    .disabled(pending != nil)
                    .help(item.disabled ? "Switched off: it will not start at login." : "Starts at login.")
                    .accessibilityLabel("\(p.name) starts at login")
                    .accessibilityIdentifier("startup-\(item.label)")
            } else {
                Image(systemName: "lock.fill").foregroundStyle(.tertiary)
                    .help("Needs administrator rights, so Kośarakṣaka does not change it.")
                    .accessibilityLabel("Not changed by Kośarakṣaka")
            }
        }
        .padding(.vertical, 2)
        .onChange(of: item.disabled) { _, disabled in if pending == !disabled { pending = nil } }
        .onChange(of: model.busy == nil) { _, idle in if idle { pending = nil } }
        .onChange(of: item.id) { pending = nil }
    }

    @State private var pending: Bool?
}

private struct ChangeRow: View {
    @Environment(AppModel.self) private var model
    let change: OptimizationChange

    var body: some View {
        let failed = change.outcome == "failed"
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(failed ? .orange : .secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).lineLimit(1).truncationMode(.middle)
                Text(formatInstant(change.createdAt, tz: TimeZone.current.identifier) + (failed ? " · failed\(change.errorMessage.map { ": \($0)" } ?? "")" : ""))
                    .font(.caption).foregroundStyle(failed ? .orange : .secondary).lineLimit(2)
            }
        }
    }

    private var icon: String {
        if change.kind.contains("startup") { return "power" }
        if change.kind.hasPrefix("tm_") { return "clock.arrow.circlepath" }
        if change.kind.contains("spotlight") { return "magnifyingglass" }
        return "slider.horizontal.3"
    }

    private var title: String {
        let subject = change.subject.replacingOccurrences(of: model.services?.config.home ?? "~", with: "~")
        switch change.kind {
        case let k where k.contains("startup") && k.contains("enable"): return "Switched on at login: \(subject)"
        case let k where k.contains("startup"): return "Switched off at login: \(subject)"
        case "tm_exclude": return "Excluded from Time Machine: \(subject)"
        case "tm_include": return "Included in Time Machine: \(subject)"
        case let k where k.contains("spotlight") && k.contains("include"): return "Included in Spotlight: \(subject)"
        case let k where k.contains("spotlight"): return "Excluded from Spotlight: \(subject)"
        default: return "\(change.kind.replacingOccurrences(of: "_", with: " ")): \(subject)"
        }
    }
}

/// How a startup item is shown: the name and icon of the app it belongs to and
/// the developer who signed it, read locally from the app bundle and its code
/// signature (no network). Falls back to a readable form of the launchd label.
/// Cached per item, because the signature read is not free.
@MainActor
enum StartupPresentation {
    /// `icon` is the app's own icon, or nil when the item has no app on disk.
    struct Info { let name: String; let developer: String?; let subtitle: String; let icon: NSImage? }
    /// Only the expensive, stable parts (bundle and signature reads) are cached.
    /// The subtitle depends on the item's current state, so it is built per call.
    private struct Stable { let name: String; let developer: String?; let icon: NSImage? }
    private static var cache: [String: Stable] = [:]
    #if DEBUG || KOSA_TEST_HOOKS
    /// How many times the bundle and signature were read (UI tests check it).
    private(set) static var reads = 0
    #endif

    static func of(_ item: StartupItem) -> Info {
        let stable = stable(item)
        let kind = ["user_agent": "Your login agent", "global_agent": "For all users", "daemon": "System service", "login_item": "Login item"][item.domain] ?? item.domain
        var parts = [kind]
        if let developer = stable.developer { parts.append(developer) } else if item.signer == "unsigned" { parts.append("Not signed") }
        if item.actionable && item.disabled { parts.append("Switched off") }
        return Info(name: stable.name, developer: stable.developer, subtitle: parts.joined(separator: " · "), icon: stable.icon)
    }

    private static func stable(_ item: StartupItem) -> Stable {
        let key = item.label + "|" + (item.program ?? "")
        if let hit = cache[key] { return hit }
        #if DEBUG || KOSA_TEST_HOOKS
        reads += 1
        #endif
        let app = item.program.flatMap(appBundle(containing:)).flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        let bundle = app.flatMap(Bundle.init(path:))
        let appName = bundle.flatMap { ($0.object(forInfoDictionaryKey: "CFBundleDisplayName") ?? $0.object(forInfoDictionaryKey: "CFBundleName")) as? String }
        let developer = item.program.flatMap(developerName(of:)) ?? (item.signer == "apple" ? "Apple" : nil)
        let found = Stable(name: appName ?? readable(item.label), developer: developer, icon: app.map { NSWorkspace.shared.icon(forFile: $0) })
        cache[key] = found
        return found
    }

    /// The .app bundle a program lives in, if any (…/Foo.app/Contents/…).
    static func appBundle(containing path: String) -> String? {
        var url = URL(fileURLWithPath: path)
        while url.path != "/" {
            if url.pathExtension == "app" { return url.path }
            url.deleteLastPathComponent()
        }
        return nil
    }

    /// The organisation in the program's signing certificate, such as
    /// "JetBrains s.r.o." from "Developer ID Application: JetBrains s.r.o. (TEAMID)".
    static func developerName(of path: String) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any], let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certs.first, let summary = SecCertificateCopySubjectSummary(leaf) as String? else { return nil }
        if summary.hasPrefix("Apple") || summary.hasPrefix("Software Signing") { return "Apple" }
        var name = summary
        for prefix in ["Developer ID Application: ", "Apple Development: ", "Apple Distribution: ", "Mac Developer: "] where name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
        if let open = name.lastIndex(of: "("), name.hasSuffix(")") { name = String(name[..<open]).trimmingCharacters(in: .whitespaces) }
        return name.isEmpty ? nil : name
    }

    /// "com.jetbrains.toolbox" → "Toolbox", "at.obdev.littlesnitch.agent" → "Littlesnitch Agent".
    static func readable(_ label: String) -> String {
        let parts = label.split(separator: ".").map(String.init)
        let tail = parts.count > 2 ? Array(parts.dropFirst(2)) : parts
        return tail.joined(separator: " ")
            .replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
            .split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
