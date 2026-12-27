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

    /// The reason is kept even when the child has already gone: a grandchild may still hold its pipes.
    func stop(_ reason: any Error) {
        let running = lock.withLock { () -> Bool in
            if stopped == nil { stopped = reason }
            return process?.isRunning == true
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
                // The timeout starts before anything that can block.
                child.started(p)
                let timer = DispatchWorkItem { child.stop(ShellError.timedOut) }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                if let stdin {
                    // Written apart, so a child that does not read cannot hold up the timeout. A closed pipe is an error, not a signal.
                    let input = inPipe.fileHandleForWriting
                    _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
                    DispatchQueue.global().async {
                        try? input.write(contentsOf: Data(stdin.utf8))
                        try? input.close()
                    }
                }
                let read = drain([out.fileHandleForReading.fileDescriptor, err.fileHandleForReading.fileDescriptor]) { child.failure != nil }
                p.waitUntilExit()          // a stopped child is killed within 2 s, so this reaps it
                timer.cancel()
                try? out.fileHandleForReading.close(); try? err.fileHandleForReading.close()
                if let failure = child.failure { cont.resume(throwing: failure); return }
                let text = String(decoding: read[0], as: UTF8.self)
                if p.terminationStatus == 0 { cont.resume(returning: text) }
                else { cont.resume(throwing: ShellError.failed(p.terminationStatus, String(decoding: read[1], as: UTF8.self))) }
            }
        }
        } onCancel: {
            child.stop(CancellationError())
        }
    }

    /// Reads the pipes together, so a full one cannot stall the child, until they close or `giveUp` says to stop: a
    /// grandchild can hold them open long after the child has gone.
    private static func drain(_ fds: [Int32], giveUp: () -> Bool) -> [Data] {
        var data = fds.map { _ in Data() }
        var waiting = fds.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while waiting.contains(where: { $0.fd >= 0 }), !giveUp() {
            guard poll(&waiting, nfds_t(waiting.count), 100) > 0 else { continue }
            for i in waiting.indices where waiting[i].revents != 0 {
                let n = Darwin.read(waiting[i].fd, &buffer, buffer.count)
                if n > 0 { data[i].append(contentsOf: buffer[0..<n]) }
                else if n == 0 || errno != EINTR { waiting[i].fd = -1 }         // poll skips a negative fd
            }
        }
        return data
    }

    static func find(_ name: String) -> String? {
        ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
            .map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
