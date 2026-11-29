import AppIntents
import KosaCore

// T-060: one App Intents layer for Shortcuts and Spotlight. Every intent
// reads from the app's database (fast; nothing scans to answer). Opening the
// review never confirms it, and starting a scan asks first. No intent removes
// anything: there is no intent that confirms or executes a cleanup (a source
// test holds this file to that).

/// Answers for the intents, from the app's own services (pure, so testable).
enum IntentAnswers {
    static func freeSpace(_ s: Services) async throws -> VolumeInfo { try await s.volumes.primary() }

    static func largest(_ s: Services, count: Int) throws -> [Target] {
        guard let scan = try Scanner.latestSucceeded(s.db) else { return [] }
        // Largest first (Scanner.targets orders by size); protected items are never candidates.
        return Array(try Scanner.targets(s.db, scanId: scan.id).filter { $0.classification != .protected }.prefix(max(1, min(count, 25))))
    }
}

/// The app's model, for intents that act in the open app. Set once at launch.
@MainActor enum IntentContext {
    static weak var model: AppModel?
    static var services: Services? { model?.services }
}

struct TargetEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Cleanup candidate")
    static let defaultQuery = TargetQuery()
    let id: String
    let name: String
    let path: String
    let bytes: Int64
    let tier: String
    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(Bytes.format(bytes)) · \(tier) · \(path)")
    }
    init(_ t: Target) { id = t.id; name = t.shortName; path = t.displayPath; bytes = t.sizeBytes; tier = t.classification.rawValue }
}

struct TargetQuery: EntityQuery {
    @MainActor func entities(for identifiers: [String]) async throws -> [TargetEntity] {
        guard let s = IntentContext.services, let scan = try Scanner.latestSucceeded(s.db) else { return [] }
        return try Scanner.targets(s.db, scanId: scan.id).filter { identifiers.contains($0.id) }.map(TargetEntity.init)
    }
    @MainActor func suggestedEntities() async throws -> [TargetEntity] {
        guard let s = IntentContext.services else { return [] }
        return try IntentAnswers.largest(s, count: 10).map(TargetEntity.init)
    }
}

struct FreeSpaceIntent: AppIntent {
    static let title: LocalizedStringResource = "Free Space"
    static let description = IntentDescription("Space free now on the startup disk, as Kośarakṣaka measures it.")
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let s = IntentContext.services else { throw KosaError("not_ready", "Open Kośarakṣaka once first.") }
        let v = try await IntentAnswers.freeSpace(s)
        let text = "\(Bytes.format(v.free)) free of \(Bytes.format(v.total)) on \(v.name)"
        return .result(value: text, dialog: "\(text)")
    }
}

struct LargestItemsIntent: AppIntent {
    static let title: LocalizedStringResource = "Largest Cleanup Candidates"
    static let description = IntentDescription("The largest items the last scan found, with their tier. Nothing is removed.")
    @Parameter(title: "How many", default: 5, inclusiveRange: (1, 25)) var count: Int
    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<[TargetEntity]> {
        guard let s = IntentContext.services else { throw KosaError("not_ready", "Open Kośarakṣaka once first.") }
        return .result(value: try IntentAnswers.largest(s, count: count).map(TargetEntity.init))
    }
}

struct OpenReviewIntent: AppIntent {
    static let title: LocalizedStringResource = "Review Selected Cleanup"
    static let description = IntentDescription("Opens Kośarakṣaka on the review of what is selected. You confirm there; this never does.")
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult {
        guard let m = IntentContext.model else { return .result() }
        m.section = .watershed
        if !m.selectedTargets.isEmpty { m.review() }
        return .result()
    }
}

struct StartScanIntent: AppIntent {
    static let title: LocalizedStringResource = "Scan for Cleanup Candidates"
    static let description = IntentDescription("Opens Kośarakṣaka and scans the chosen locations. It only reads.")
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult {
        try await requestConfirmation(actionName: .go, dialog: "Scan the locations Kośarakṣaka looks at? It only reads.")
        IntentContext.model?.section = .watershed
        IntentContext.model?.startScan()
        return .result()
    }
}

struct KosaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: FreeSpaceIntent(), phrases: ["How much space is free in \(.applicationName)", "Free space in \(.applicationName)"],
                    shortTitle: "Free Space", systemImageName: "internaldrive")
        AppShortcut(intent: LargestItemsIntent(), phrases: ["Largest cleanup candidates in \(.applicationName)"],
                    shortTitle: "Largest Items", systemImageName: "list.number")
        AppShortcut(intent: StartScanIntent(), phrases: ["Scan with \(.applicationName)"],
                    shortTitle: "Scan", systemImageName: "magnifyingglass")
        AppShortcut(intent: OpenReviewIntent(), phrases: ["Review cleanup in \(.applicationName)"],
                    shortTitle: "Review", systemImageName: "checklist")
    }
}
