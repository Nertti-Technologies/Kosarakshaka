import SwiftUI
import TipKit

/// Five tips at most (T-064), one a day at most, each after the moment it
/// helps with, never while a cleanup runs. A tip sits beside the control it
/// explains (a popover with an arrow), never over it.
enum KosaTips {
    /// What the tips' rules read. Updated by the app as things happen.
    @Parameter static var hasScanned: Bool = false
    @Parameter static var hasCleaned: Bool = false
    @Parameter static var scans: Int = 0
    @Parameter static var running: Bool = false

    /// TipKit runs in real use; in the sandbox only with `-KosaTips`, so UI
    /// tests and screenshots are not interrupted. `-KosaResetTips` (debug)
    /// starts the tips afresh.
    static func configure(sandbox: Bool) {
        #if DEBUG || KOSA_TEST_HOOKS
        let args = ProcessInfo.processInfo.arguments
        if sandbox && !args.contains("-KosaTips") { return }
        if args.contains("-KosaResetTips") { try? Tips.resetDatastore() }
        #endif
        try? Tips.configure([.displayFrequency(.daily)])
    }
}

struct TideTip: Tip {
    var title: Text { Text("The sea is your free space") }
    var message: Text? { Text("When a cleanup frees space, the tide goes out and the sand it uncovers is what came back.") }
    var rules: [Rule] { #Rule(KosaTips.$hasCleaned) { $0 }; #Rule(KosaTips.$running) { !$0 } }
}

struct QuickLookTip: Tip {
    var title: Text { Text("Look before you clean") }
    var message: Text? { Text("Right-click any item for Quick Look or Show in Finder.") }
    var rules: [Rule] { #Rule(KosaTips.$hasScanned) { $0 }; #Rule(KosaTips.$running) { !$0 } }
}

struct SpaceTip: Tip {
    var title: Text { Text("Where did the rest go?") }
    var message: Text? { Text("Space explains the used space Kośarakṣaka did not clean: snapshots, purgeable space and what is left over.") }
    var rules: [Rule] { #Rule(KosaTips.$hasCleaned) { $0 }; #Rule(KosaTips.$running) { !$0 } }
}

struct CompareTip: Tip {
    var title: Text { Text("What grew?") }
    var message: Text? { Text("Compare two scans to see what grew since last time.") }
    var rules: [Rule] { #Rule(KosaTips.$scans) { $0 >= 2 }; #Rule(KosaTips.$running) { !$0 } }
}

struct MenuBarTip: Tip {
    var title: Text { Text("Free space at a glance") }
    var message: Text? { Text("Turn on monitoring and Kośarakṣaka Monitor shows free space in the menu bar, even when this app is closed.") }
    var rules: [Rule] { #Rule(KosaTips.$scans) { $0 >= 3 }; #Rule(KosaTips.$running) { !$0 } }
}
