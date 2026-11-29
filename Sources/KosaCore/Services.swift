import Foundation

/// Configuration for one process (the app or the monitor helper).
public struct KosaConfig: Sendable {
    public enum Mode: String, Sendable { case real, sandbox }
    public let mode: Mode
    public let home: String
    public let databasePath: String
    public let sizeMode: PathSafety.SizeMode
    public let commandTimeout: TimeInterval
    public let gitTimeout: TimeInterval
    public let scanEntryCap: Int

    public init(mode: Mode, home: String, databasePath: String, commandTimeout: TimeInterval = 120, gitTimeout: TimeInterval = 10, scanEntryCap: Int = 2_000_000) {
        self.mode = mode
        // realpath, not resolvingSymlinksInPath: Foundation's version strips "/private",
        // which would make the home folder fail to match its own canonical paths.
        self.home = (try? PathSafety.realpath(home)) ?? home
        self.databasePath = databasePath
        // Allocated blocks measure real disk use; the sandbox uses sparse files, so it measures apparent size.
        self.sizeMode = mode == .sandbox ? .apparent : .allocated
        self.commandTimeout = commandTimeout
        self.gitTimeout = gitTimeout
        self.scanEntryCap = scanEntryCap
    }

    /// The real configuration: the owner's home and Application Support.
    public static func standard() -> KosaConfig {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Kosarakshaka")
        return KosaConfig(mode: .real, home: NSHomeDirectory(), databasePath: support.appendingPathComponent("kosa.db").path)
    }

    /// A sandbox configuration (debug builds and tests): a fake home and its own database.
    public static func sandbox(root: String) -> KosaConfig {
        KosaConfig(mode: .sandbox, home: (root as NSString).appendingPathComponent("home"), databasePath: (root as NSString).appendingPathComponent("kosa.db"))
    }
}

/// Everything the domain needs, passed explicitly so it can be tested.
public struct Services: Sendable {
    public let config: KosaConfig
    public let db: Database
    public let volumes: any Volumes
    public let tools: any Tools
    public let launchd: any Launchd
    public let backups: any Backups
    public let notifier: any Notifier
    public let authenticator: any Authenticator
    public let access: any AccessProbe
    public let snapshots: any Snapshots
    /// T-039: whether something has files open under a path.
    public let inUse: any InUseProbe
    public let git: Git
    public let runner: ProcessRunner
    public var log: Log

    public init(config: KosaConfig, db: Database, volumes: any Volumes, tools: any Tools, launchd: any Launchd, backups: any Backups, notifier: any Notifier, authenticator: any Authenticator, access: any AccessProbe, snapshots: any Snapshots, git: Git, runner: ProcessRunner, log: Log, inUse: any InUseProbe = UnknownInUseProbe()) {
        self.config = config; self.db = db; self.volumes = volumes; self.tools = tools; self.launchd = launchd; self.backups = backups
        self.notifier = notifier; self.authenticator = authenticator; self.access = access; self.snapshots = snapshots; self.inUse = inUse; self.git = git; self.runner = runner; self.log = log
    }

    /// Opens the database, applies migrations, seeds rules, recovers interrupted work, wires adapters.
    public static func boot(_ config: KosaConfig, migrator: Migrator = Migrator()) throws -> Services {
        // COUPLING (process-global, no visible seam): from here on this process
        // never downloads a file kept only in iCloud by reading it; reads of such
        // files fail instead. Measuring and cleanup rely on it. Any feature that
        // reads file contents (CSV export writes only; the Settings folder picker
        // only lists folders; a future preview would read) must expect it. Both
        // the app and the Kośarakṣaka Monitor login item boot through here.
        if setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) != 0 {
            Log(category: "boot", home: config.home).warn("could not stop dataless files materialising", ["errno": "\(errno)"])
        }
        let db = try Database(path: config.databasePath)
        try migrator.migrateUp(db)
        try Rules.ensure(db)
        try SettingsStore.ensure(db)
        let recovered = try Recovery.recoverInterrupted(db)
        try SpaceWalk.recover(db)
        _ = try? Scanner.prune(db)   // retention: archived scans older than 90 days
        let runner = ProcessRunner(home: config.home)
        let log = Log(category: "domain", home: config.home)
        if recovered.runs + recovered.scans > 0 { log.warn("recovered interrupted work after restart", ["runs": "\(recovered.runs)", "scans": "\(recovered.scans)"]) }
        switch config.mode {
        case .real:
            return Services(config: config, db: db, volumes: RealVolumes(home: config.home), tools: RealTools(runner: runner, timeout: config.commandTimeout),
                            launchd: RealLaunchd(runner: runner, home: config.home), backups: RealBackups(runner: runner), notifier: RealNotifier(),
                            authenticator: RealAuthenticator(), access: RealAccessProbe(), snapshots: RealSnapshots(runner: runner), git: Git(runner: runner, timeout: config.gitTimeout), runner: runner, log: log,
                            inUse: RealInUseProbe())
        case .sandbox:
            let store = SandboxStore(home: config.home)
            return Services(config: config, db: db, volumes: FakeVolumes(store: store), tools: FakeTools(store: store), launchd: FakeLaunchd(store: store),
                            backups: FakeBackups(store: store), notifier: FakeNotifier(store: store), authenticator: FakeAuthenticator(store: store), access: FakeAccessProbe(store: store), snapshots: FakeSnapshots(store: store),
                            git: Git(runner: runner, timeout: config.gitTimeout), runner: runner, log: log, inUse: FakeInUseProbe(store: store))
        }
    }

    public func with(correlation: String) -> Services { var s = self; s.log = log.with(correlation: correlation); return s }
}
