import Foundation

/// The child of one `Shell.run`, shared with its timeout and with task cancellation.
private final class Child: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stopped: (any Error)?
    var failure: (any Error)? { lock.withLock { stopped } }

    func started(_ p: Process) {
        lock.withLock { process = p }
        if failure != nil { kill() }        // cancelled before it was running
    }

    func stop(_ reason: any Error) {
        let running = lock.withLock { () -> Bool in
            if let process, !process.isRunning { return false }
            if stopped == nil { stopped = reason }
            return process != nil
        }
        if running { kill() }
    }

    /// SIGTERM, then SIGKILL for a child that ignores it.
    private func kill() {
        lock.withLock { process }?.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if let p = self.lock.withLock({ self.process }), p.isRunning { Darwin.kill(p.processIdentifier, SIGKILL) }
        }
    }
}

/// What a pipe has sent, read on its own thread.
private final class Output: @unchecked Sendable { var data = Data() }

enum ShellError: Error, Equatable { case notFound(String), timedOut, failed(Int32, String) }

/// Runs a binary with an argument array (never a shell string) and returns stdout.
enum Shell {
    static func run(_ path: String, _ args: [String], stdin: String? = nil, timeout: TimeInterval = 20) async throws -> String {
        let child = Child()
        return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                p.environment = env
                let out = Pipe(), err = Pipe()
                p.standardOutput = out; p.standardError = err
                let inPipe = Pipe()
                p.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe
                do { try p.run() } catch { cont.resume(throwing: ShellError.notFound(path)); return }
                if let stdin {
                    // write(contentsOf:) throws on a broken pipe; the older write(_:) raises an exception that Swift cannot catch.
                    try? inPipe.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
                    try? inPipe.fileHandleForWriting.close()
                }
                child.started(p)
                let timer = DispatchWorkItem { child.stop(ShellError.timedOut) }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                // Drain both pipes before waiting so a chatty child cannot deadlock on a full pipe.
                let data = Output(), errData = Output(), drained = DispatchGroup()
                for (pipe, into) in [(out, data), (err, errData)] {
                    DispatchQueue.global().async(group: drained) { into.data = pipe.fileHandleForReading.readDataToEndOfFile() }
                }
                // A grandchild can hold a pipe open after the child has gone: give up rather than wait for it.
                if drained.wait(timeout: .now() + timeout + 4) == .timedOut {
                    child.stop(ShellError.timedOut)
                    timer.cancel()
                    cont.resume(throwing: child.failure ?? ShellError.timedOut); return
                }
                p.waitUntilExit()
                timer.cancel()
                if let failure = child.failure { cont.resume(throwing: failure); return }
                let text = String(decoding: data.data, as: UTF8.self)
                if p.terminationStatus == 0 { cont.resume(returning: text) }
                else { cont.resume(throwing: ShellError.failed(p.terminationStatus, String(decoding: errData.data, as: UTF8.self))) }
            }
        }
        } onCancel: {
            child.stop(CancellationError())
        }
    }

    static func find(_ name: String) -> String? {
        ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
            .map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
