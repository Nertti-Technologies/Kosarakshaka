import Foundation

public enum Classification: String, Sendable, Codable, CaseIterable { case safe, review, protected }
public enum Confidence: String, Sendable, Codable, CaseIterable { case high, medium, low }

public enum TargetCategory: String, Sendable, Codable, CaseIterable, Identifiable {
    case buildArtifact = "build_artifact", packageCache = "package_cache", devTool = "dev_tool", singleFile = "single_file", protected
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .buildArtifact: "Build artifacts"
        case .packageCache: "Package caches"
        case .devTool: "Developer tools"
        case .singleFile: "Large single files"
        case .protected: "Protected"
        }
    }
    /// Categories the owner can choose to scan; protected locations are always listed for transparency.
    public static let scannable: [TargetCategory] = [.buildArtifact, .packageCache, .devTool, .singleFile]
}

public struct SafetyRule: Sendable, Equatable {
    public enum Match: Sendable, Equatable {
        case root                                   // the root folder itself is one target
        case children                               // each child folder is a target
        case files(glob: String)                    // each matching file in the root is a single-file target
        case tool(target: String)                   // a tool-managed store with no host path (e.g. Docker build cache)
        case sentinel(dir: String, sentinels: [String], sentinelPrefix: String?, requireAny: [String]) // project build output
    }
    public var id: String = ""
    public let key: String
    public let version: Int
    public let category: TargetCategory
    public let ownerTool: String
    public let rootTemplate: String
    public let match: Match
    public let classification: Classification
    public let confidence: Confidence
    public let cleanupArgv: [String]?
    public let explanation: String
    /// When the removed data comes back ("the next build of the project"); nil for protected rules.
    public var regeneratesOn: String? = nil
    /// What getting it back costs ("a re-download").
    public var costHint: String? = nil
    /// T-030: when `cleanupArgv` contains the token `{item}`, the anchored
    /// pattern an item name must match (see Rules.itemAllowed).
    public var itemPattern: String? = nil
}

/// Safety rules, version 1: the allow-list. Business rule 2: only an explicit
/// rule makes something "safe" or "review"; anything unknown, user-authored or
/// ambiguous is protected or not listed at all. A change ships as a new version;
/// the safety_rules_frozen trigger refuses edits to a rule a scan has used.
public enum Rules {
    private static func r(_ key: String, _ cat: TargetCategory, _ tool: String, _ root: String, _ match: SafetyRule.Match, _ cls: Classification, _ conf: Confidence, _ argv: [String]?, _ text: String,
                          version: Int = 1, regenerates: String? = nil, cost: String? = nil, item: String? = nil) -> SafetyRule {
        SafetyRule(key: key, version: version, category: cat, ownerTool: tool, rootTemplate: root, match: match, classification: cls, confidence: conf, cleanupArgv: argv, explanation: text,
                   regeneratesOn: regenerates, costHint: cost, itemPattern: item)
    }

    /// Rules whose files are commonly hard-linked or cloned from a shared store
    /// (pnpm links its store into node_modules; Bun installs node_modules as
    /// APFS clones). Only these measure clone sharing, which costs a call per file.
    public static let cloneAwareKeys: Set<String> = ["pnpm.store", "project.node-modules", "bun.cache"]

    /// Rules whose commands, flags or paths are not yet checked on this Mac
    /// (T-009, the owner-present session, D-11). They are built and tested
    /// against the sandbox, and offered on the real disk only once checked:
    /// remove a key here when its check is recorded (ADR-0001 §4.7, D-5).
    public static let awaitingVerification: Set<String> = [
        // Checked 2026-10-12 on macOS 27.0.1 and released: the simulator rules
        // (T-031, T-032; xcrun via DeveloperDirectory), ollama.model (T-034),
        // and the three NuGet rules (T-036).
        "docker.images-dangling", "docker.containers-stopped", "docker.images-unused", "docker.volumes-anonymous",  // T-033: flags checked; `system df` not yet seen
        "hf.xet-cache", "hf.cache-prune", "hf.repo",                                             // T-034: hf not installed
        "uv.cache", "conda.cache",                                                               // T-036: not installed
        "yarn.berry-mirror", "playwright.browsers", "bun.cache",                                // T-037
    ]

    /// Commands Kośarakṣaka never runs, whatever a rule says (T-031, T-033, T-036).
    public static let neverOffered: [[String]] = [
        ["xcrun", "simctl", "delete", "all"], ["xcrun", "simctl", "runtime", "delete", "all"],
        ["docker", "system", "prune"], ["docker", "system", "prune", "-a", "-f"], ["docker", "volume", "prune", "-a", "-f"],
        ["conda", "clean", "--all", "--yes", "-f"], ["conda", "clean", "--force-pkgs-dirs"], ["dotnet", "nuget", "locals", "all", "--clear"],
    ]

    /// The `hf` release that introduced `hf cache prune`: UNVERIFIED (T-052),
    /// so prune is not offered until it is known.
    public static let hfPruneMinimum: [Int]? = nil

    /// Rules offered only when the tool's version allows (T-034, T-037).
    public static let versionGates: [String: @Sendable (String) -> Bool] = [
        "hf.cache-prune": { v in guard let min = hfPruneMinimum else { return false }; return versionNumbers(v).lexicographicallyPrecedes(min) == false },
        "yarn.berry-mirror": { v in (versionNumbers(v).first ?? 0) >= 2 },
    ]

    /// "Yarn 4.1.0" → [4, 1, 0].
    public static func versionNumbers(_ s: String) -> [Int] {
        guard let r = s.range(of: #"\d+(\.\d+)*"#, options: .regularExpression) else { return [] }
        return s[r].split(separator: ".").compactMap { Int($0) }
    }

    /// COUPLED (frozen trigger, migration 0006): `regeneratesOn` and `costHint`
    /// are part of a rule's promise, and the database refuses to change them on
    /// a version a scan has used. Changing either text means a new version here.
    public static let v1: [SafetyRule] = [
        r("xcode.derived-data", .buildArtifact, "Xcode", "~/Library/Developer/Xcode/DerivedData", .children, .safe, .high, nil,
          "Build products and indexes. Xcode rebuilds them the next time you build the project.",
          version: 2, regenerates: "the next build of the project", cost: "a slower first build"),
        // v3 (T-031, D-5): older OS versions are safe; the newest per platform is
        // kept for the scan (Scanner.keepNewestDeviceSupport).
        r("xcode.device-support", .devTool, "Xcode", "~/Library/Developer/Xcode/iOS DeviceSupport", .children, .safe, .high, nil,
          "Debug symbols copied from an iPhone or iPad on an older iOS. Xcode copies them again if a device on that version connects.",
          version: 3, regenerates: "the next time a device on that iOS version connects", cost: "a long copy from the device"),
        r("xcode.device-support-watchos", .devTool, "Xcode", "~/Library/Developer/Xcode/watchOS DeviceSupport", .children, .safe, .high, nil,
          "Debug symbols copied from an Apple Watch on an older watchOS. Xcode copies them again if a watch on that version connects.",
          regenerates: "the next time a watch on that version connects", cost: "a long copy from the watch"),
        r("xcode.device-support-tvos", .devTool, "Xcode", "~/Library/Developer/Xcode/tvOS DeviceSupport", .children, .safe, .high, nil,
          "Debug symbols copied from an Apple TV on an older tvOS. Xcode copies them again if one on that version connects.",
          regenerates: "the next time an Apple TV on that version connects", cost: "a long copy from the device"),
        r("xcode.simulators-unavailable", .devTool, "Simulator", "tool:xcrun", .tool(target: "xcode.simulators-unavailable"), .safe, .high, ["xcrun", "simctl", "delete", "unavailable"],
          "Simulators whose runtime is no longer installed. They cannot start, so nothing that works is removed.",
          regenerates: "not needed: their runtime is gone", cost: "none"),
        r("xcode.simulator-runtime", .devTool, "Simulator", "tool:xcrun", .tool(target: "xcode.simulator-runtime"), .review, .medium, ["xcrun", "simctl", "runtime", "delete", "{item}"],
          "An older simulator runtime that no simulator uses. The newest per platform and any in use are kept.",
          regenerates: "downloading it again in Xcode › Settings › Components", cost: "a multi-gigabyte download",
          item: #"[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}|[A-Za-z]+(-[0-9]+)+"#),
        r("coresim.caches", .devTool, "Simulator", "~/Library/Developer/CoreSimulator/Caches", .root, .safe, .high, nil,
          "Simulator runtime caches. Rebuilt when a simulator boots.",
          version: 2, regenerates: "the next simulator boot", cost: "a slower first boot"),
        // v2 (2026-10-11): adds -s. Without it Homebrew keeps the download for every
        // installed package, so the cache never shrank although the rule says it is cleared.
        r("homebrew.cache", .packageCache, "Homebrew", "~/Library/Caches/Homebrew", .root, .safe, .high, ["brew", "cleanup", "--prune=all", "-s"],
          "Downloaded bottles and source archives. Homebrew downloads them again if a reinstall needs them.",
          version: 3, regenerates: "the next install that needs it", cost: "a re-download"),
        r("npm.cache", .packageCache, "npm", "~/.npm/_cacache", .root, .safe, .high, ["npm", "cache", "clean", "--force"],
          "npm’s content cache. Packages are fetched from the registry again on the next install.",
          version: 2, regenerates: "the next install", cost: "a re-download"),
        r("yarn.cache", .packageCache, "Yarn", "~/Library/Caches/Yarn", .root, .safe, .high, ["yarn", "cache", "clean"],
          "Yarn’s offline cache of package archives. Fetched again on demand.",
          version: 2, regenerates: "the next install", cost: "a re-download"),
        r("pnpm.store", .packageCache, "pnpm", "~/Library/pnpm/store", .root, .review, .medium, ["pnpm", "store", "prune"],
          "pnpm’s shared store. Projects link into it, so only unreferenced packages are pruned; recovery may be smaller than the estimate.",
          version: 2, regenerates: "the next install that needs a pruned package", cost: "a re-download"),
        r("pip.cache", .packageCache, "pip", "~/Library/Caches/pip", .root, .safe, .high, ["pip3", "cache", "purge"],
          "pip’s wheel and download cache. Packages are downloaded again when needed.",
          version: 2, regenerates: "the next install", cost: "a re-download"),
        r("cargo.registry-cache", .packageCache, "Cargo", "~/.cargo/registry/cache", .root, .safe, .high, nil,
          "Downloaded crate archives. Cargo fetches them again on the next build that needs them.",
          version: 2, regenerates: "the next build that needs a crate", cost: "a re-download"),
        r("go.build-cache", .packageCache, "Go", "~/Library/Caches/go-build", .root, .safe, .high, ["go", "clean", "-cache"],
          "Go’s build cache. Rebuilt automatically by the next go build.",
          version: 2, regenerates: "the next go build", cost: "a slower first build"),
        r("gradle.caches", .packageCache, "Gradle", "~/.gradle/caches", .root, .review, .medium, nil,
          "Gradle dependency and build caches. Gradle also trims this itself over time. Quit IDEs and builds first. A Gradle home moved elsewhere is not found here.",
          version: 3, regenerates: "the next build (re-download and rebuild)", cost: "a re-download and a slower first build"),
        r("gradle.wrapper-dists", .packageCache, "Gradle", "~/.gradle/wrapper/dists", .children, .safe, .high, nil,
          "A Gradle distribution downloaded by a project's wrapper. Downloaded again by any project that needs it.",
          regenerates: "the next build of a project using this Gradle version", cost: "a download of about 150 MB"),
        r("jetbrains.caches", .devTool, "JetBrains", "~/Library/Caches/JetBrains", .children, .safe, .high, nil,
          "A JetBrains IDE's caches and indexes. Rebuilt when the IDE next opens a project. Your settings are elsewhere and are kept.",
          regenerates: "the next time the IDE opens a project", cost: "re-indexing"),
        r("jetbrains.logs", .devTool, "JetBrains", "~/Library/Logs/JetBrains", .children, .safe, .high, nil,
          "A JetBrains IDE's logs.", regenerates: "not needed; new logs are written as the IDE runs", cost: "none"),
        r("android.avd", .devTool, "Android", "tool:avdmanager", .tool(target: "android.avd"), .review, .medium, ["avdmanager", "delete", "avd", "-n", "{item}"],
          "An Android emulator device. It holds the emulator's own data and apps, so it is never selected for you.",
          regenerates: "creating the device again in Android Studio", cost: "its data and installed apps are lost",
          item: #"[A-Za-z0-9._-]{1,100}"#),
        r("cocoapods.cache", .packageCache, "CocoaPods", "~/Library/Caches/CocoaPods", .root, .safe, .high, ["pod", "cache", "clean", "--all"],
          "CocoaPods’ download cache. Pods are fetched again on the next install.",
          version: 2, regenerates: "the next pod install", cost: "a re-download"),
        r("docker.builder-cache", .devTool, "Docker", "tool:docker", .tool(target: "builder-cache"), .safe, .high, ["docker", "builder", "prune", "-f"],
          "Docker’s build cache. Images in use, containers and volumes are not touched by this command.",
          version: 2, regenerates: "the next image build", cost: "a slower first build"),
        // T-033: Docker's own prune commands, one per kind. Never `system prune`
        // and never `volume prune -a` (Rules.neverOffered).
        r("docker.images-dangling", .devTool, "Docker", "tool:docker", .tool(target: "images-dangling"), .safe, .high, ["docker", "image", "prune", "-f", "--filter", "until=24h"],
          "Image layers no tag points to, older than a day. Nothing running uses them.",
          regenerates: "the next build or pull that needs them", cost: "a re-download or rebuild"),
        r("docker.containers-stopped", .devTool, "Docker", "tool:docker", .tool(target: "containers-stopped"), .review, .medium, ["docker", "container", "prune", "-f", "--filter", "until=24h"],
          "Containers stopped for more than a day. Anything written inside them (not in a volume) is lost.",
          regenerates: "running the container again", cost: "changes made inside the containers are lost"),
        r("docker.images-unused", .devTool, "Docker", "tool:docker", .tool(target: "images-unused"), .review, .medium, ["docker", "image", "prune", "-a", "-f", "--filter", "until=24h"],
          "Images no container uses, older than a day.",
          regenerates: "pulling or building them again", cost: "a re-download or rebuild"),
        r("docker.volumes-anonymous", .devTool, "Docker", "tool:docker", .tool(target: "volumes-anonymous"), .review, .medium, ["docker", "volume", "prune", "-f"],
          "Volumes without a name that no container uses. Named volumes are never touched (Docker 23 and later).",
          regenerates: "not recoverable: data in them is gone", cost: "their data"),
        r("ipsw.firmware", .singleFile, "Finder", "~/Library/iTunes/iPhone Software Updates", .files(glob: "*.ipsw"), .safe, .high, nil,
          "A downloaded device firmware image. It can be downloaded again from Apple when needed.",
          version: 2, regenerates: "a download from Apple when a restore needs it", cost: "a large re-download"),
        r("project.cargo-target", .buildArtifact, "Cargo", "project:", .sentinel(dir: "target", sentinels: ["Cargo.toml"], sentinelPrefix: nil, requireAny: []), .review, .medium, nil,
          "Rust build output. cargo build regenerates it; a recently built project will need a full rebuild.",
          version: 2, regenerates: "the next cargo build", cost: "a full rebuild"),
        r("project.node-modules", .buildArtifact, "npm", "project:", .sentinel(dir: "node_modules", sentinels: ["package.json"], sentinelPrefix: nil, requireAny: ["package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lockb"]), .review, .medium, nil,
          "Installed dependencies. Reinstalled from the lockfile; check the project still installs if you work offline.",
          version: 2, regenerates: "the next install from the lockfile", cost: "a re-download"),
        r("project.next", .buildArtifact, "Next.js", "project:", .sentinel(dir: ".next", sentinels: [], sentinelPrefix: "next.config.", requireAny: []), .safe, .high, nil,
          "Next.js build output and cache. Regenerated by the next dev or build run.",
          version: 2, regenerates: "the next dev or build run", cost: "a slower first build"),
        // T-016: more project types. Each folder is matched only beside its
        // sentinel file; plain build/ or dist/ folders without one are never
        // offered (they may be committed release artefacts).
        r("project.swiftpm-build", .buildArtifact, "SwiftPM", "project:", .sentinel(dir: ".build", sentinels: ["Package.swift"], sentinelPrefix: nil, requireAny: []), .review, .medium, nil,
          "Swift package build output and fetched checkouts. swift build recreates them.",
          regenerates: "the next swift build", cost: "re-fetched checkouts and a full rebuild"),
        r("project.gradle-build", .buildArtifact, "Gradle", "project:", .sentinel(dir: "build", sentinels: ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"], sentinelPrefix: nil, requireAny: []), .review, .medium, nil,
          "Gradle build output for this project. The next Gradle build recreates it.",
          regenerates: "the next Gradle build", cost: "a full rebuild"),
        r("project.python-venv", .buildArtifact, "Python", "project:", .sentinel(dir: ".venv", sentinels: ["pyproject.toml", "requirements.txt"], sentinelPrefix: nil, requireAny: []), .review, .medium, nil,
          "A Python virtual environment. It can be recreated from the project's requirements; packages installed by hand into it are lost.",
          regenerates: "recreating the environment from the project's requirements", cost: "a re-download; manual installs are lost"),
        r("project.pods", .buildArtifact, "CocoaPods", "project:", .sentinel(dir: "Pods", sentinels: ["Podfile.lock"], sentinelPrefix: nil, requireAny: []), .review, .medium, nil,
          "Installed CocoaPods for this project. pod install recreates them from Podfile.lock.",
          regenerates: "the next pod install", cost: "a re-download"),
        r("project.nuxt", .buildArtifact, "Nuxt", "project:", .sentinel(dir: ".nuxt", sentinels: [], sentinelPrefix: "nuxt.config.", requireAny: []), .safe, .high, nil,
          "Nuxt's generated build folder. Regenerated by the next dev or build run.",
          regenerates: "the next dev or build run", cost: "a slower first build"),
        r("protected.ollama", .protected, "Ollama", "~/.ollama/models", .root, .protected, .high, nil,
          "Model weights. They are not reproducible from source on this Mac, so they are never removed."),
        // v2 (T-034): narrowed to the repositories; the xet cache beside it is safe.
        r("protected.huggingface", .protected, "Hugging Face", "~/.cache/huggingface/hub", .root, .protected, .high, nil,
          "Downloaded models and datasets. Never removed as files: repositories share data, so they are removed only through Hugging Face's own tool.", version: 2),
        r("hf.xet-cache", .packageCache, "Hugging Face", "~/.cache/huggingface/xet", .root, .safe, .high, nil,
          "Hugging Face's chunk cache for faster downloads. Its documentation says it can be deleted.",
          regenerates: "the next download", cost: "slower next download"),
        r("hf.cache-prune", .packageCache, "Hugging Face", "tool:hf", .tool(target: "hf.cache-prune"), .safe, .high, ["hf", "cache", "prune", "--yes"],
          "Revisions no model points to, partial downloads and orphaned data, removed by Hugging Face's own tool.",
          regenerates: "the next download that needs them", cost: "a re-download"),
        r("hf.repo", .packageCache, "Hugging Face", "tool:hf", .tool(target: "hf.repo"), .review, .medium, ["hf", "cache", "rm", "{item}", "--yes"],
          "A downloaded model or dataset, removed by Hugging Face's own tool (repositories share data, so it is never removed as files).",
          regenerates: "downloading it again", cost: "a re-download",
          item: #"(models|datasets|spaces)--[A-Za-z0-9._-]+(--[A-Za-z0-9._-]+)*"#),
        r("ollama.model", .packageCache, "Ollama", "tool:ollama", .tool(target: "ollama.model"), .review, .medium, ["ollama", "rm", "{item}"],
          "A model you pulled. Removing it is your choice, never a default.",
          regenerates: "ollama pull", cost: "a re-download",
          item: #"[a-z0-9][a-z0-9._:/-]{0,127}"#),
        r("protected.jetbrains-config", .protected, "JetBrains", "~/Library/Application Support/JetBrains", .root, .protected, .high, nil,
          "Your JetBrains IDE settings, plugins and keymaps. Never removed."),
        r("protected.xcode-archives", .protected, "Xcode", "~/Library/Developer/Xcode/Archives", .root, .protected, .high, nil,
          "App archives. They hold the debug symbols needed to read crash reports from builds you shipped, which cannot be made again. Never removed."),
        // T-036
        r("uv.cache", .packageCache, "uv", "~/.cache/uv", .root, .safe, .high, ["uv", "cache", "prune"],
          "uv's package cache. Removes entries nothing uses; packages are downloaded again on demand. A cache moved elsewhere is not found here.",
          regenerates: "the next install that needs them", cost: "a re-download"),
        r("conda.cache", .packageCache, "conda", "tool:conda", .tool(target: "conda.cache"), .safe, .high, ["conda", "clean", "--all", "--yes"],
          "conda's package tarballs and caches. Environments are not touched.",
          regenerates: "the next install that needs them", cost: "a re-download"),
        r("nuget.http-cache", .packageCache, "NuGet", "tool:dotnet", .tool(target: "nuget.http-cache"), .safe, .high, ["dotnet", "nuget", "locals", "http-cache", "--clear"],
          "NuGet's download cache.", regenerates: "the next restore", cost: "a re-download"),
        r("nuget.temp", .packageCache, "NuGet", "tool:dotnet", .tool(target: "nuget.temp"), .safe, .high, ["dotnet", "nuget", "locals", "temp", "--clear"],
          "NuGet's temporary files.", regenerates: "not needed", cost: "none"),
        r("nuget.global-packages", .packageCache, "NuGet", "tool:dotnet", .tool(target: "nuget.global-packages"), .review, .medium, ["dotnet", "nuget", "locals", "global-packages", "--clear"],
          "Every package every .NET project restored. Each project restores again.", regenerates: "every project's next restore", cost: "a re-download for every project"),
        // T-037
        r("yarn.berry-mirror", .packageCache, "Yarn", "tool:yarn", .tool(target: "yarn.berry-mirror"), .safe, .high, ["yarn", "cache", "clean", "--mirror"],
          "Yarn 2+'s global mirror of package archives.", regenerates: "the next install", cost: "a re-download"),
        r("playwright.browsers", .devTool, "Playwright", "~/Library/Caches/ms-playwright", .children, .review, .medium, nil,
          "A browser build Playwright downloaded for testing. A project on an older Playwright may still need it.",
          regenerates: "npx playwright install", cost: "a browser download"),
        r("bun.cache", .packageCache, "Bun", "~/.bun/install/cache", .root, .safe, .high, nil,
          "Bun's package cache. node_modules folders are copies that share space with it, so removing it may free little.",
          regenerates: "the next install", cost: "a re-download"),
        r("protected.docker-vm", .protected, "Docker", "~/Library/Containers/com.docker.docker/Data/vms/0/data", .files(glob: "Docker.raw"), .protected, .high, nil,
          "Docker’s virtual disk. It holds your images, containers and volumes, so it is never removed."),
        r("protected.rustup", .protected, "rustup", "~/.rustup", .root, .protected, .high, nil, "Installed Rust toolchains. Never removed."),
        r("protected.nvm", .protected, "nvm", "~/.nvm", .root, .protected, .high, nil, "Installed Node.js versions. Never removed."),
    ]

    static func encode(_ m: SafetyRule.Match) -> (kind: String, value: String?) {
        switch m {
        case .root: ("root", nil)
        case .children: ("children", nil)
        case .files(let g): ("files", g)
        case .tool(let t): ("tool", t)
        case .sentinel(let d, let s, let p, let req):
            ("sentinel", JSON.encode(["dir": [d], "sentinels": s, "prefix": p.map { [$0] } ?? [], "requireAny": req]))
        }
    }

    static func decode(kind: String, value: String?) -> SafetyRule.Match {
        switch kind {
        case "children": return .children
        case "files": return .files(glob: value ?? "*")
        case "tool": return .tool(target: value ?? "")
        case "sentinel":
            let d = JSON.decode(value, as: [String: [String]].self) ?? [:]
            return .sentinel(dir: d["dir"]?.first ?? "", sentinels: d["sentinels"] ?? [], sentinelPrefix: d["prefix"]?.first, requireAny: d["requireAny"] ?? [])
        default: return .root
        }
    }

    /// Inserts rule versions not yet stored. Safe on every launch.
    public static func ensure(_ db: Database) throws {
        for rule in v1 {
            let m = encode(rule.match)
            try db.run("""
                INSERT OR IGNORE INTO safety_rules (id, rule_key, version, category, owner_tool, root_template, match_kind, match_value, classification, confidence, cleanup_argv, explanation, active, created_at,
                  regenerates_on, cost_hint, item_pattern)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?)
                """, ID.make(), rule.key, rule.version, rule.category.rawValue, rule.ownerTool, rule.rootTemplate, m.kind, m.value,
                rule.classification.rawValue, rule.confidence.rawValue, rule.cleanupArgv.map { JSON.encode($0) }, rule.explanation, Stamp.nowIso(),
                rule.regeneratesOn, rule.costHint, rule.itemPattern)
        }
    }

    /// The newest active version of each rule, as stored.
    public static func active(_ db: Database) throws -> [SafetyRule] {
        try db.all("""
            SELECT r.* FROM safety_rules r WHERE r.active = 1
              AND r.version = (SELECT MAX(version) FROM safety_rules x WHERE x.rule_key = r.rule_key AND x.active = 1)
            ORDER BY r.rule_key
            """).map { row in
            var rule = SafetyRule(key: row.text("rule_key"), version: row.intValue("version"), category: TargetCategory(rawValue: row.text("category")) ?? .protected,
                                  ownerTool: row.text("owner_tool"), rootTemplate: row.text("root_template"), match: decode(kind: row.text("match_kind"), value: row.string("match_value")),
                                  classification: Classification(rawValue: row.text("classification")) ?? .protected, confidence: Confidence(rawValue: row.text("confidence")) ?? .low,
                                  cleanupArgv: JSON.decode(row.string("cleanup_argv"), as: [String].self), explanation: row.text("explanation"))
            rule.id = row.text("id")
            rule.regeneratesOn = row.string("regenerates_on"); rule.costHint = row.string("cost_hint"); rule.itemPattern = row.string("item_pattern")
            return rule
        }
    }

    public static func digest(_ rules: [SafetyRule]) -> String { sha256(rules.map { "\($0.key)@\($0.version)" }.joined(separator: ",")) }

    /// Every command the app runs must come from a rule: this is the allow-list check.
    ///
    /// T-030: a rule's argv may contain one `{item}` token. A concrete argv
    /// matches it when every other token is identical and the item passes
    /// `itemAllowed` for the rule's pattern. No shell is ever involved: the item
    /// reaches the tool as one argument.
    public static func isAllowListed(_ argv: [String], in rules: [SafetyRule]) -> Bool {
        rules.contains { rule in
            guard let template = rule.cleanupArgv else { return false }
            if template == argv { return !template.contains(itemToken) }
            guard template.filter({ $0 == itemToken }).count == 1, template.count == argv.count, let pattern = rule.itemPattern else { return false }
            for (t, a) in zip(template, argv) {
                if t == itemToken { guard itemAllowed(a, pattern: pattern) else { return false } }
                else if t != a { return false }
            }
            return true
        }
    }

    public static let itemToken = "{item}"

    /// An item name a command may act on: matches the rule's anchored pattern,
    /// is 1 to 200 characters, never starts with "-" (no option injection), and
    /// has no whitespace or control characters.
    public static func itemAllowed(_ v: String, pattern: String) -> Bool {
        guard (1...200).contains(v.count), !v.hasPrefix("-"),
              !v.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else { return false }
        let anchored = (pattern.hasPrefix("^") ? "" : "^") + pattern + (pattern.hasSuffix("$") ? "" : "$")
        return v.range(of: anchored, options: .regularExpression) != nil
    }

    /// The concrete command for one item (T-030): the template with `{item}` replaced.
    public static func argv(_ template: [String], item: String) -> [String] { template.map { $0 == itemToken ? item : $0 } }
}
