import SwiftUI
import KosaCore

/// Safety is never shown by colour alone: every badge has a symbol and a word.
struct SafetyBadge: View {
    let classification: Classification
    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .labelStyle(.titleAndIcon)
            .accessibilityLabel(text)
    }
    var text: String { switch classification { case .safe: "Safe"; case .review: "Review"; case .protected: "Protected" } }
    var symbol: String { switch classification { case .safe: "checkmark.circle"; case .review: "exclamationmark.triangle"; case .protected: "lock.fill" } }
    var color: Color { switch classification { case .safe: .teal; case .review: .orange; case .protected: .secondary } }
}

struct OutcomeBadge: View {
    let outcome: String
    var body: some View {
        Label(outcome.capitalized, systemImage: symbol).font(.caption.weight(.semibold)).foregroundStyle(color)
    }
    var symbol: String { switch outcome { case "removed": "checkmark.circle.fill"; case "held": "tray.and.arrow.down.fill"; case "failed": "xmark.octagon.fill"; case "skipped": "arrow.uturn.right.circle"; case "running": "hourglass"; default: "circle.dotted" } }
    var color: Color { switch outcome { case "removed": .teal; case "held": .indigo; case "failed": .red; case "skipped": .orange; default: .secondary } }
}

/// A banner for asynchronous results: dismissible, and spoken to VoiceOver when shown.
struct BannerView: View {
    let banner: Banner
    let dismiss: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint).attentionOnce(value: banner.id)
            Text(banner.text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Button("Dismiss", systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.plain)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .combine)
    }
    var symbol: String { switch banner.kind { case .info: "info.circle"; case .success: "checkmark.circle"; case .warning: "exclamationmark.triangle"; case .error: "xmark.octagon" } }
    var tint: Color { switch banner.kind { case .info: .blue; case .success: .teal; case .warning: .orange; case .error: .red } }
}

/// Dark scrim over the map for content-heavy sections. Content is text, not glass.
struct Scrim<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.62)).ignoresSafeArea()
            content
        }
    }
}

struct SectionHeading: View {
    let title: String, subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.largeTitle.weight(.bold))
            Text(subtitle).font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

extension Text {
    /// Paths are monospaced and can be selected and copied.
    static func path(_ s: String) -> some View { Text(s).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(2).truncationMode(.middle) }
}

/// Work in progress, shown only if it takes a while: nothing for the first
/// second, then a small unlabelled spinner beside whatever is working. No
/// skeletons, no shimmer (ADR-0002 §2.9).
struct LoadingIndicator: View {
    static let delay: Duration = .seconds(1)
    @State private var shown = false
    var body: some View {
        // An empty Group never appears, so its task would never run: hold the
        // spinner's place with an invisible frame until it shows.
        ZStack {
            if shown { ProgressView().controlSize(.small).accessibilityLabel("Working").accessibilityIdentifier("loading-indicator") }
            else { Color.clear.frame(width: 16, height: 16).accessibilityHidden(true) }
        }
        .task { try? await Task.sleep(for: Self.delay); shown = true }
    }
}

extension Target {
    /// The rule's promise in one line (T-015): "Comes back with the next build
    /// of the project · cost: a slower first build". Nil when the rule makes none.
    var comesBack: String? {
        guard let r = regeneratesOn else { return nil }
        return "Comes back with \(r)" + (costHint.map { " · cost: \($0)" } ?? "")
    }
}
