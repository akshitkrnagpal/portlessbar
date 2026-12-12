import Darwin
import Foundation

struct CommandResult: Sendable {
    var status: Int32
    var output: String
}

/// Runs a subprocess with bounded in-memory output, timeout escalation, and cancellation.
/// Foundation's callbacks and cancellation can arrive on different threads; the lock
/// owns process launch, pipe draining, completion, and the continuation's lifetime.
private final class CommandExecution: @unchecked Sendable {
    private static let maxOutputBytes = 256 * 1024
    private let lock = NSLock()
    private let process = Process()
    private let pipe = Pipe()
    private var output = Data()
    private var continuation: CheckedContinuation<CommandResult, Error>?
    private var pendingError: Error?
    private var finished = false
    private var timeout: DispatchWorkItem?
    private var escalation: DispatchWorkItem?

    func execute(executable: String, arguments: [String], environment: [String: String], timeout seconds: TimeInterval) async throws -> CommandResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                DispatchQueue.global(qos: .utility).async {
                    self.start(c, executable: executable, arguments: arguments, environment: environment, seconds: seconds)
                }
            }
        } onCancel: { self.stop(CancellationError()) }
    }

    private func append(_ chunk: Data) {
        let remaining = Self.maxOutputBytes - output.count
        if remaining > 0 { output.append(chunk.prefix(remaining)) }
    }

    /// Must be called while holding `lock`. Non-blocking reads keep the handler and
    /// `finish()` serialized so bytes are never dropped and closed handles are never touched.
    private func drainLocked() {
        guard !finished else { return }
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        guard fd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                append(Data(buf.prefix(n)))
            } else if n == 0 {
                reader.readabilityHandler = nil
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
    }

    private func start(_ c: CheckedContinuation<CommandResult, Error>, executable: String, arguments: [String], environment: [String: String], seconds: TimeInterval) {
        let launchError: Error? = lock.withLock {
            continuation = c
            if let pendingError { return pendingError }
            let reader = pipe.fileHandleForReading
            let fd = reader.fileDescriptor
            if fd >= 0 { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe
            process.standardError = pipe
            reader.readabilityHandler = { [weak self] _ in
                self?.lock.withLock { self?.drainLocked() }
            }
            process.terminationHandler = { _ in self.finish() }
            do {
                try process.run()
                try? pipe.fileHandleForWriting.close()
                let timer = DispatchWorkItem {
                    self.stop(PortlessError.message("The Portless command timed out. Check Portless in Terminal and try again."))
                }
                timeout = timer
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: timer)
                return nil
            } catch {
                return error
            }
        }
        if let launchError { finish(error: launchError) }
    }

    private func stop(_ error: Error) {
        lock.withLock {
            guard !finished else { return }
            pendingError = pendingError ?? error
            guard process.isRunning else { return }
            process.terminate()
            // Wait asynchronously for termination, then escalate if SIGTERM was ignored.
            if escalation == nil {
                let timer = DispatchWorkItem {
                    self.lock.withLock {
                        if !self.finished, self.process.isRunning { kill(self.process.processIdentifier, SIGKILL) }
                    }
                }
                escalation = timer
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2, execute: timer)
            }
        }
    }

    private func finish(error: Error? = nil) {
        let done: (CheckedContinuation<CommandResult, Error>, Result<CommandResult, Error>)? = lock.withLock {
            guard !finished, let c = continuation else { return nil }
            drainLocked()
            finished = true
            continuation = nil
            timeout?.cancel(); timeout = nil
            escalation?.cancel(); escalation = nil
            process.terminationHandler = nil
            let reader = pipe.fileHandleForReading
            reader.readabilityHandler = nil
            try? reader.close()
            try? pipe.fileHandleForWriting.close()
            if let failure = pendingError ?? error { return (c, .failure(failure)) }
            return (c, .success(CommandResult(status: process.terminationStatus, output: String(decoding: output, as: UTF8.self))))
        }
        if let (c, outcome) = done { c.resume(with: outcome) }
    }
}

enum Commands {
    static func execute(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval = 30) async throws -> CommandResult {
        try await CommandExecution().execute(executable: executable, arguments: arguments, environment: environment, timeout: timeout)
    }
}
