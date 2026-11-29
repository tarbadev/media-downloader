import Foundation

/// Runs external commands one at a time, streaming their output line by line, and can interrupt the
/// current one (for Cancel).
public final class ProcessRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Process?

    public init() {}

    private func setCurrent(_ p: Process?) {
        lock.lock()
        current = p
        lock.unlock()
    }

    private var currentProcess: Process? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public var isRunning: Bool { currentProcess?.isRunning ?? false }

    /// Runs `exe`. Output lines are delivered on `queue`, in order; the exit code is returned after the last
    /// line has been delivered. Returns -1 (after an `ERROR:` line on stderr) if the command can't start.
    public func run(_ exe: URL, _ args: [String], currentDirectory: URL? = nil, queue: DispatchQueue = .main,
                    onStdout: @escaping (String) -> Void = { _ in },
                    onStderr: @escaping (String) -> Void = { _ in }) async -> Int32 {
        await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
            let p = Process()
            p.executableURL = exe
            p.arguments = args
            if let currentDirectory { p.currentDirectoryURL = currentDirectory }
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.standardInput = FileHandle.nullDevice
            // Done once the process has exited and both pipes are drained. (Not `waitUntilExit()`: from a
            // background thread it can miss the exit and block forever.)
            let group = DispatchGroup()
            group.enter()
            p.terminationHandler = { _ in group.leave() }
            do {
                try p.run()
            } catch {
                queue.async {
                    onStderr("ERROR: Couldn't start \(exe.lastPathComponent): \(error.localizedDescription)")
                    cont.resume(returning: -1)
                }
                return
            }
            setCurrent(p)

            for (pipe, handler) in [(out, onStdout), (err, onStderr)] {
                group.enter()
                DispatchQueue.global().async {
                    Self.readLines(from: pipe.fileHandleForReading) { line in queue.async { handler(line) } }
                    group.leave()
                }
            }
            group.notify(queue: .global()) {
                self.setCurrent(nil)
                let code = p.terminationStatus
                queue.async { cont.resume(returning: code) }
            }
        }
    }

    /// Runs `exe` and returns its stdout, or nil if it fails or takes longer than `timeout`.
    public static func capture(_ exe: URL, _ args: [String], timeout: TimeInterval) async -> String? {
        let runner = ProcessRunner()
        var output = ""
        let queue = DispatchQueue(label: "capture")
        let timer = DispatchWorkItem { runner.currentProcess?.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let code = await runner.run(exe, args, queue: queue, onStdout: { output += $0 + "\n" })
        timer.cancel()
        return code == 0 ? output : nil
    }

    /// Asks the current command to stop (like Ctrl-C), then kills it if it's still running 3 s later.
    public func interrupt() {
        guard let p = currentProcess, p.isRunning else { return }
        p.interrupt()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
    }

    private static func readLines(from handle: FileHandle, _ emit: (String) -> Void) {
        var buffer = Data()
        while case let chunk = handle.availableData, !chunk.isEmpty {
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                emit(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
                buffer.removeSubrange(buffer.startIndex...nl)
            }
        }
        if !buffer.isEmpty { emit(String(decoding: buffer, as: UTF8.self)) }
    }
}
