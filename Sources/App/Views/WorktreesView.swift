import SwiftUI
import KosaCore

/// Worktrees: every git worktree in the project folders, grouped by repository,
/// with removable ones first. Only a clean worktree whose commits are all on the
/// integration branch can be removed, and branches are never deleted.
struct WorktreesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motion) private var motion
    @State private var confirming: WorktreeAudit?
    @State private var typed = ""

    var body: some View {
        let repos = Dictionary(grouping: model.audits, by: \.repoPath).sorted { $0.key < $1.key }
        let removable = model.audits.filter(\.isRemovable)

        let auditing = model.busy == "Auditing worktrees"
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .bottom) {
                SectionHeading(title: "Worktrees", subtitle: "Only a clean worktree whose commits are all on \(model.settings.integrationRef) can be removed. Branches are never deleted.")
                Spacer()
                if auditing { LoadingIndicator() }
                Button { model.auditWorktrees() } label: {
                    Label(auditing ? "Auditing…" : (model.audits.isEmpty ? "Audit Repositories" : "Audit Again"), systemImage: "arrow.triangle.branch")
                        .activitySymbol(.auditing, isActive: auditing)
                }
                .buttonStyle(.glass).disabled(model.busy != nil).activityProbe(auditing).accessibilityIdentifier("audit-worktrees")
            }
            if !model.audits.isEmpty {
                Text("\(model.audits.count) worktree\(model.audits.count == 1 ? "" : "s") in \(repos.count) repositor\(repos.count == 1 ? "y" : "ies"). "
                     + (removable.isEmpty ? "None can be removed yet." : "\(removable.count) can be removed, freeing \(Bytes.format(removable.reduce(0) { $0 + $1.sizeBytes })).")
                )
                .rollingNumbers(countsDown: true)
                .foregroundStyle(.secondary).accessibilityIdentifier("worktree-summary")
                .motion(.standard, value: model.audits)
            }

            Group {
            if model.settings.projectRoots.isEmpty {
                ContentUnavailableView {
                    Label("No project folders", systemImage: "folder.badge.plus")
                } description: {
                    Text("Add the folders where you keep code, and Kośarakṣaka will find their git worktrees.")
                } actions: {
                    SettingsLink { Text("Open Settings…") }
                }
                .transition(motion.transition(.fade))
            } else if model.audits.isEmpty {
                ContentUnavailableView("No audit yet", systemImage: "arrow.triangle.branch",
                                       description: Text("Audit to see every worktree in \(model.settings.projectRoots.joined(separator: ", ")) and whether any can be safely removed."))
                    .transition(motion.transition(.fade))
            } else {
                Form {
                    ForEach(repos, id: \.key) { repo, audits in
                        SwiftUI.Section {
                            ForEach(audits.sorted { ($0.isRemovable ? 0 : 1, $0.branch ?? "") < ($1.isRemovable ? 0 : 1, $1.branch ?? "") }) { row($0, repo: repo) }
                        } header: {
                            HStack(spacing: 6) {
                                Text((repo as NSString).lastPathComponent)
                                Text(repo.replacingOccurrences(of: model.services?.config.home ?? "~", with: "~"))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                // A removal re-sorts the rows; the table moves them rather than cutting.
                .motion(.standard, value: model.audits)
            }
            }
            .motion(.standard, value: model.settings.projectRoots.isEmpty ? 0 : (model.audits.isEmpty ? 1 : 2))
        }
        .padding(.horizontal, 40).padding(.top, 84).padding(.bottom, 24)
        .frame(maxWidth: 820, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $confirming) { a in confirmSheet(a) }
    }

    private func row(_ a: WorktreeAudit, repo: String) -> some View {
        let removable = a.verdict == "removable"
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: removable ? "checkmark.circle.fill" : "lock.fill")
                .statusSymbolChange()
                .foregroundStyle(removable ? Color.green : .secondary).frame(width: 20).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(a.branch ?? "Detached at \(a.headSha?.prefix(7) ?? "?")").fontWeight(.medium)
                    .accessibilityIdentifier("wt-\(a.branch ?? "detached")")
                Text(relative(a.worktreePath, to: repo)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                ForEach(a.reasons, id: \.self) { r in
                    Text(r.text).font(.caption).foregroundStyle(removable ? Color.secondary : Color.primary.opacity(0.75))
                }
                if a.status != "audited" {
                    if a.status == "removed" {
                        Label("Folder removed · branch kept", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Label(a.status.replacingOccurrences(of: "_", with: " ").capitalized, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 6) {
                Text(Bytes.format(a.sizeBytes)).monospacedDigit().foregroundStyle(.secondary)
                if a.isRemovable {
                    Button("Remove…") { typed = ""; confirming = a }.accessibilityIdentifier("remove-\(a.branch ?? "")")
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func relative(_ path: String, to repo: String) -> String {
        let home = model.services?.config.home ?? "~"
        if path == repo { return "Main worktree" }
        return path.replacingOccurrences(of: home, with: "~")
    }

    private func confirmSheet(_ a: WorktreeAudit) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Remove this worktree folder?", systemImage: "trash").font(.title3.weight(.semibold))
            Text("This removes one folder. The branch \(a.branch ?? "") and all its commits stay.").foregroundStyle(.secondary)
            Form {
                LabeledContent("Folder") { Text(a.worktreePath.replacingOccurrences(of: model.services?.config.home ?? "~", with: "~")).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                LabeledContent("Branch", value: a.branch ?? "")
                LabeledContent("Head") { Text(a.headSha?.prefix(12) ?? "").font(.body.monospaced()) }
                LabeledContent("Size", value: Bytes.format(a.sizeBytes))
                LabeledContent("Checks", value: "Clean, nothing ahead of \(a.integrationRef), merged")
            }
            .formStyle(.grouped).scrollDisabled(true).frame(height: 230)
            Text("The checks run again just before removal. If anything changed, the folder is left alone. Git removes it without --force.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Type the branch name to confirm", text: $typed).textFieldStyle(.roundedBorder).accessibilityIdentifier("confirm-branch")
            HStack {
                Button("Cancel", role: .cancel) { confirming = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Remove Folder", role: .destructive) { model.removeWorktree(a, typed: typed); confirming = nil }
                    .buttonStyle(.borderedProminent).disabled(typed != a.branch).accessibilityIdentifier("confirm-remove")
            }
        }
        .padding(24).frame(width: 560)
        .preferredColorScheme(.dark)
    }
}
