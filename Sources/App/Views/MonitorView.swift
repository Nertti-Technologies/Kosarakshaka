import SwiftUI
import KosaCore

/// Monitor: a background check that only reads. It scans on a schedule and
/// tells you when free space runs low; it never removes anything. Changes apply
/// as soon as a control changes.
struct MonitorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let m = model.monitor
        let checking = model.busy == "Checking now"
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .bottom) {
                SectionHeading(title: "Monitor", subtitle: "A background check that only reads. It tells you when space runs low and never removes anything.")
                Spacer()
                Button { model.checkNow() } label: {
                    Label("Check Now", systemImage: "arrow.clockwise").activitySymbol(.busy, isActive: checking)
                }
                    .buttonStyle(.glass).disabled(model.busy != nil).activityProbe(checking).accessibilityIdentifier("check-now")
            }

            Form {
                SwiftUI.Section {
                    Toggle(isOn: binding(\.enabled)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Check in the background")
                            Label { Text(model.agentStatus) } icon: { Image(systemName: agentIcon).statusSymbolChange() }
                                .font(.caption).foregroundStyle(agentColor)
                                .accessibilityIdentifier("agent-status")
                        }
                    }
                    .toggleStyle(.switch).accessibilityIdentifier("monitor-enabled")
                    Picker("How often", selection: binding(\.intervalMinutes)) {
                        Text("Every hour").tag(60); Text("Every 6 hours").tag(360); Text("Every 12 hours").tag(720)
                        Text("Daily").tag(1440); Text("Weekly").tag(10080)
                    }
                    .disabled(!m.enabled)
                    LabeledContent("Alert when free space is below") {
                        HStack(spacing: 6) {
                            TextField("GB", value: gbBinding, format: .number).labelsHidden().multilineTextAlignment(.trailing).frame(width: 64)
                            Text("GB").foregroundStyle(.secondary)
                            Stepper("GB", value: gbBinding, in: 1...2000, step: 5).labelsHidden()
                        }
                    }
                    .disabled(!m.enabled)
                } footer: {
                    Text("Checks run while you are logged in, even when Kośarakṣaka is closed.")
                }

                SwiftUI.Section {
                    LabeledContent("No alerts from") {
                        HStack(spacing: 8) {
                            HourMinutePicker(title: "From", text: binding(\.quietStart)).labelsHidden()
                            Text("to").foregroundStyle(.secondary)
                            HourMinutePicker(title: "Until", text: binding(\.quietEnd)).labelsHidden()
                        }
                    }
                    .disabled(!m.enabled)
                } header: {
                    Text("Quiet hours")
                } footer: {
                    Text("Checks still run during quiet hours; alerts wait until they end. Times follow this Mac's clock.")
                }

                SwiftUI.Section("Recent checks") {
                    if model.monitorRuns.isEmpty {
                        Text("No checks yet.").foregroundStyle(.secondary)
                    }
                    ForEach(model.monitorRuns) { r in
                        HStack(spacing: 10) {
                            Image(systemName: icon(r.status)).foregroundStyle(color(r.status)).frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(formatInstant(r.createdAt, tz: TimeZone.current.identifier))
                                if let e = r.errorMessage { Text(e).font(.caption).foregroundStyle(.orange).lineLimit(2) }
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(r.freeBytes.map { "\(Bytes.format($0)) free" } ?? statusText(r.status)).monospacedDigit()
                                if r.notifiedAt != nil { Text("Alert sent").font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                        .accessibilityElement(children: .combine).accessibilityAddTraits(.isStaticText).accessibilityIdentifier("monitor-run")
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            // Switching monitoring fades the dependent controls' state and swaps
            // the agent's icon; a new check inserts its row. The values inside
            // existing rows never animate (they are records, not events).
            .motion(.standard, value: m.enabled)
            .motion(.standard, value: model.agentStatus)
            .motion(.standard, value: model.monitorRuns.count)
        }
        .padding(.horizontal, 40).padding(.top, 84).padding(.bottom, 24)
        .frame(maxWidth: 820, maxHeight: .infinity, alignment: .topLeading)
    }

    private var gbBinding: Binding<Int> {
        Binding(get: { Int(model.monitor.lowSpaceBytes / 1_000_000_000) }, set: { v in
            var m = model.monitor; m.lowSpaceBytes = Int64(max(1, v)) * 1_000_000_000; model.saveMonitor(m)
        })
    }

    private func binding<T>(_ kp: WritableKeyPath<MonitorSettings, T>) -> Binding<T> {
        Binding(get: { model.monitor[keyPath: kp] }, set: { v in var m = model.monitor; m[keyPath: kp] = v; model.saveMonitor(m) })
    }

    private var agentIcon: String {
        model.agentStatus.hasPrefix("Installed") ? "checkmark.circle.fill" : (model.agentStatus.hasPrefix("Waiting") ? "exclamationmark.triangle.fill" : "circle")
    }
    private var agentColor: Color {
        model.agentStatus.hasPrefix("Installed") ? .green : (model.agentStatus.hasPrefix("Waiting") ? .orange : .secondary)
    }
    private func statusText(_ s: String) -> String {
        ["succeeded": "Completed", "failed": "Failed", "retrying": "Retrying", "skipped": "Skipped", "pending": "Waiting", "running": "Running"][s] ?? s.capitalized
    }
    private func icon(_ s: String) -> String {
        ["succeeded": "checkmark.circle.fill", "failed": "xmark.octagon.fill", "retrying": "arrow.clockwise", "skipped": "forward.fill"][s] ?? "circle"
    }
    private func color(_ s: String) -> Color { ["succeeded": .green, "failed": .red, "retrying": .orange][s] ?? .secondary }
}
