import Darwin
import Foundation

/// Starts the release build of the app as a child process and reads its start marks.
/// The app writes the marks only because FINDERCHEN_MEASURE_START is set. All of its settings come
/// from `supportDirectory`, so it opens one window on an invented folder and shows no hint.
final class AppRun {
    struct Result {
        /// Process start until the app's `main`: the system loads the app and its libraries.
        var beforeMain: Double
        /// Process start until the first window is on screen with its list drawn.
        var untilDrawn: Double
    }

    /// Process id of the running app, for the signal handlers; 0 when none runs.
    nonisolated(unsafe) static var current: pid_t = 0
    /// Set while the app is being started: a signal in that gap cannot name the process yet, so
    /// the handler only notes it in `signalled` and the start code deals with it.
    nonisolated(unsafe) static var launching = false
    nonisolated(unsafe) static var signalled: Int32 = 0

    private let process = Process()
    private var buffer = Data()
    private var marks: [String: UInt64] = [:]
    private var spawned: UInt64 = 0

    var processID: pid_t { process.processIdentifier }

    /// Starts the app and waits for the mark of the first drawn window; nil if it does not come.
    init?(app: URL, supportDirectory: URL, timeout: TimeInterval = 20) {
        let executable = app.appendingPathComponent("Contents/MacOS/finderchen")
        process.executableURL = executable
        var environment = ProcessInfo.processInfo.environment
        environment["FINDERCHEN_SUPPORT_DIR"] = supportDirectory.path
        environment["FINDERCHEN_MEASURE_START"] = "1"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { self?.read(data) }
        }
        spawned = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        Self.launching = true
        do { try process.run() } catch {
            Self.launching = false
            return nil
        }
        Self.current = process.processIdentifier
        Self.launching = false
        if Self.signalled != 0 {
            // Ctrl-C or kill came while the process was starting: stop it and leave.
            kill(Self.current, SIGTERM)
            process.waitUntilExit()
            _exit(128 + Self.signalled)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while marks["first-window-drawn"] == nil, Date() < deadline, process.isRunning {
            RunLoop.current.run(mode: .default, before: deadline)
        }
        guard marks["first-window-drawn"] != nil else {
            stop()
            return nil
        }
    }

    var result: Result? {
        guard let main = marks["main"], let drawn = marks["first-window-drawn"] else { return nil }
        return Result(beforeMain: Double(main &- spawned) / 1e6, untilDrawn: Double(drawn &- spawned) / 1e6)
    }

    private func read(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...newline)
            let parts = line.split(separator: " ")
            if parts.count == 3, parts[0] == "finderchen-measure", let time = UInt64(parts[2]) {
                marks[String(parts[1])] = time
            }
        }
    }

    /// CPU time (user and system) of the process in seconds so far.
    var cpuSeconds: Double? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(process.processIdentifier, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let ticks = info.pti_total_user + info.pti_total_system
        return Double(ticks) * Double(base.numer) / Double(base.denom) / 1e9
    }

    /// Ends the process we started, by its process id, and waits for it.
    func stop() {
        Self.current = 0
        (process.standardError as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }
}
