import Foundation

public struct ProcessError: Error, LocalizedError, Sendable {
    public enum Code: String, Sendable { case notFound = "not_found", timeout, exitNonZero = "exit_nonzero", denied, badArgv = "bad_argv" }
    public let code: Code
    public let message: String
    public var exitCode: Int32? = nil
    public var errorDescription: String? { message }
}

/// The only way the app runs an external program: an argv array (never a
/// shell), a fixed search path, a scrubbed environment, a hard timeout, and
/// normalised errors.
public struct ProcessRunner: Sendable {
    public static let searchPath = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    public let extraPath: [String]
    public let home: String

    public init(home: String, extraPath: [String] = []) { self.home = home; self.extraPath = extraPath }

    public func which(_ name: String) -> String? {
        guard name.range(of: #"^[\w.+-]+$"#, options: .regularExpression) != nil else { return nil }
        for dir in extraPath + Self.searchPath {
            let p = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    public func run(_ argv: [String], timeout: TimeInterval = 120, cwd: String? = nil, env: [String: String] = [:]) async throws -> (stdout: String, stderr: String) {
        guard let first = argv.first, !first.isEmpty else { throw ProcessError(code: .badArgv, message: "Command must not be empty") }
        guard let bin = first.hasPrefix("/") ? first : which(first) else { throw ProcessError(code: .notFound, message: "\(first) is not installed") }
        var base = ["PATH": (extraPath + Self.searchPath).joined(separator: ":"), "HOME": home, "LANG": "en_US.UTF-8"]
        // xcrun needs an Xcode for simctl when the Mac selects the Command Line Tools.
        if (bin as NSString).lastPathComponent == "xcrun", let dir = DeveloperDirectory.forSimulatorTools() { base["DEVELOPER_DIR"] = dir }
        let environment = base.merging(env) { $1 }
        // All blocking work (launch, pipe draining, waiting) runs on dedicated GCD threads,
        // never on Swift's cooperative pool, so a slow child can never starve other tasks.
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(stdout: String, stderr: String), Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: bin)
                process.arguments = Array(argv.dropFirst())
                if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
                process.environment = environment
                let out = Pipe(), err = Pipe()
                process.standardOutput = out; process.standardError = err; process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    cont.resume(throwing: ProcessError(code: (error as NSError).code == NSFileReadNoPermissionError ? .denied : .notFound, message: "\(first) could not be started: \(error.localizedDescription)"))
                    return
                }
                let timedOut = Flag()
                let killer = DispatchWorkItem {
                    guard process.isRunning else { return }
                    timedOut.set(); process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                // Drain both pipes concurrently so a chatty program can never block on a full pipe.
                let group = DispatchGroup()
                let box = OutputBox()
                group.enter(); DispatchQueue.global().async { box.setOut(out.fileHandleForReading.readDataToEndOfFile()); group.leave() }
                group.enter(); DispatchQueue.global().async { box.setErr(err.fileHandleForReading.readDataToEndOfFile()); group.leave() }
                process.waitUntilExit()
                group.wait()
                killer.cancel()
                let stdout = String(decoding: box.out, as: UTF8.self), stderr = String(decoding: box.err, as: UTF8.self)
                if timedOut.isSet { cont.resume(throwing: ProcessError(code: .timeout, message: "\(first) did not finish within \(Int(timeout)) s")); return }
                guard process.terminationStatus == 0 else {
                    let tail = (stderr.isEmpty ? stdout : stderr).split(separator: "\n").suffix(3).joined(separator: " ").prefix(400)
                    cont.resume(throwing: ProcessError(code: .exitNonZero, message: "\(first) exited with code \(process.terminationStatus)\(tail.isEmpty ? "" : ": " + tail)", exitCode: process.terminationStatus))
                    return
                }
                cont.resume(returning: (stdout, stderr))
            }
        }
    }

    /// Retries a READ-ONLY command once after a short backoff. Never for side effects.
    public func runReadOnly(_ argv: [String], timeout: TimeInterval = 10, cwd: String? = nil, env: [String: String] = [:]) async throws -> (stdout: String, stderr: String) {
        do { return try await run(argv, timeout: timeout, cwd: cwd, env: env) }
        catch let e as ProcessError where e.code == .timeout || e.code == .exitNonZero {
            try? await Task.sleep(for: .milliseconds(250))
            return try await run(argv, timeout: timeout, cwd: cwd, env: env)
        }
    }
}

final class OutputBox: @unchecked Sendable {
    private let lock = NSLock(); private var o = Data(), e = Data()
    func setOut(_ d: Data) { lock.lock(); o = d; lock.unlock() }
    func setErr(_ d: Data) { lock.lock(); e = d; lock.unlock() }
    var out: Data { lock.lock(); defer { lock.unlock() }; return o }
    var err: Data { lock.lock(); defer { lock.unlock() }; return e }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
