import Foundation

/// First-class product launch: open the app, own a session directory, start the
/// bundled worker, and allow immediate capture. No 3-minute start window.
/// v1.0: the packaged .app contains worker/config + a relocatable Python runtime;
/// sessions live in the user's Application Support folder (not a worktree path).
enum ProductSession {
    /// User-facing data directory. Each Mac keeps its own local history; nothing is synced.
    static var sessionsRoot: String {
        let fm = FileManager.default
        if let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return support.appendingPathComponent("凯总同传", isDirectory: true)
                .appendingPathComponent("sessions", isDirectory: true).path
        }
        return (NSTemporaryDirectory() as NSString).appendingPathComponent("凯总同传/sessions")
    }
    static var ownedWorkerProcess: Process?
    static var ownedWorkerPid: Int32 = 0

    /// Prefer the worker + Python runtime inside the app bundle. Keep the old
    /// prototype-tree lookup only as a development fallback.
    static func prototypeRoot(fromAppBundle bundlePath: String) -> String? {
        let fm = FileManager.default
        if let res = Bundle.main.resourceURL?.path {
            let worker = (res as NSString).appendingPathComponent("worker/simint_worker.py")
            if fm.isReadableFile(atPath: worker) { return res }
        }
        let contentsRes = (bundlePath as NSString).appendingPathComponent("Contents/Resources")
        let bundledWorker = (contentsRes as NSString).appendingPathComponent("worker/simint_worker.py")
        if fm.isReadableFile(atPath: bundledWorker) { return contentsRes }
        // .../prototypes/<ver>/build/SimIntMin.app
        let app = URL(fileURLWithPath: bundlePath)
        let proto = app.deletingLastPathComponent().deletingLastPathComponent()
        let worker = proto.appendingPathComponent("worker/simint_worker.py")
        return fm.isReadableFile(atPath: worker.path) ? proto.path : nil
    }

    static var pythonPath: String {
        let fm = FileManager.default
        if let res = Bundle.main.resourceURL?.path {
            let p = (res as NSString).appendingPathComponent("python/bin/python3")
            if fm.isExecutableFile(atPath: p) { return p }
        }
        // Development fallback only; the packaged app uses the bundled runtime.
        if let env = ProcessInfo.processInfo.environment["SIMINT_PYTHON"],
           !env.isEmpty, fm.isExecutableFile(atPath: env) {
            return env
        }
        return "/usr/bin/python3"
    }

    static func uniqueSession(now: Date = Date()) -> (dir: String, sid: String) {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(identifier: "Asia/Shanghai")
        fmt.dateFormat = "yyyy-MM-dd-HHmmss"
        let stamp = fmt.string(from: now)
        var name = "\(stamp)-v1.0-open"
        var dir = (sessionsRoot as NSString).appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: dir) {
            name = "\(stamp)-v1.0-open-\(n)"
            dir = (sessionsRoot as NSString).appendingPathComponent(name)
            n += 1
        }
        return (dir, "sess-v1.0-open-\(stamp)")
    }

    static func prepareOpenSession() throws -> (dir: String, sid: String) {
        let pair = uniqueSession()
        let fm = FileManager.default
        for sub in ["output", "logs", "cache/tmp", "run", "end"] {
            try fm.createDirectory(atPath: (pair.dir as NSString).appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        try "[]\n".write(toFile: (pair.dir as NSString).appendingPathComponent("job-empty.json"), atomically: true, encoding: .utf8)
        try (pair.sid + "\n").write(toFile: (pair.dir as NSString).appendingPathComponent("run/session-id.txt"), atomically: true, encoding: .utf8)
        InferenceBackendIO.write(backend: .api, sessionDir: pair.dir)
        return pair
    }

    static func enableBundledCaptureInterlock() {
        setenv("SIMINT_ALLOW_CAPTURE", "1", 1)
    }

    static func startOwnedWorker(sessionDir: String, workerScript: String, eventPort: UInt16, livePort: UInt16) throws {
        if !FileManager.default.isExecutableFile(atPath: pythonPath) {
            throw NSError(domain: "ProductSession", code: 1, userInfo: [NSLocalizedDescriptionKey: "python not found at \(pythonPath)"])
        }
        if !FileManager.default.isReadableFile(atPath: workerScript) {
            throw NSError(domain: "ProductSession", code: 2, userInfo: [NSLocalizedDescriptionKey: "worker script not found at \(workerScript)"])
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = [
            "-u", "SIMINT_ALLOW_CAPTURE",
            "PYTHONDONTWRITEBYTECODE=1", "PYTHONNOUSERSITE=1",
            "HF_HUB_OFFLINE=1", "TRANSFORMERS_OFFLINE=1",
            "TMPDIR=\(sessionDir)/cache/tmp/",
            pythonPath, "-B", workerScript,
            "--root", sessionDir,
            "--job", "\(sessionDir)/job-empty.json",
            "--events-out", "\(sessionDir)/output/events.jsonl",
            "--results-out", "\(sessionDir)/output/results.json",
            "--wait-for-client-sec", "86400",
            "--live-only"
        ]
        proc.currentDirectoryURL = URL(fileURLWithPath: sessionDir)
        let out = FileHandle(forWritingAtPath: {
            let p = "\(sessionDir)/logs/worker.nohup.out"
            FileManager.default.createFile(atPath: p, contents: nil)
            return p
        }())
        proc.standardOutput = out
        proc.standardError = out
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "SIMINT_ALLOW_CAPTURE")
        proc.environment = env
        try proc.run()
        ownedWorkerProcess = proc
        ownedWorkerPid = proc.processIdentifier
        try "\(proc.processIdentifier)\n".write(toFile: "\(sessionDir)/run/worker.pid", atomically: true, encoding: .utf8)
    }

    static func readPublishedPort(_ path: String) -> UInt16? {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let v = UInt16(trimmed), v > 0 else { return nil }
        return v
    }

    /// Event/live sockets are bound before ASR load. Wait only for the port files.
    static func waitForPublishedPorts(sessionDir: String, timeoutS: TimeInterval) -> (event: UInt16, live: UInt16)? {
        let evp = (sessionDir as NSString).appendingPathComponent("run/event.port")
        let lvp = (sessionDir as NSString).appendingPathComponent("run/live.port")
        let deadline = Date().addingTimeInterval(timeoutS)
        while Date() < deadline {
            if let e = readPublishedPort(evp), let l = readPublishedPort(lvp) {
                return (e, l)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    static func stopPublishedLlama(sessionDir: String) {
        let pidPath = (sessionDir as NSString).appendingPathComponent("run/llama-server.pid")
        guard let raw = try? String(contentsOfFile: pidPath, encoding: .utf8) else { return }
        guard let pid = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return }
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    static func stopOwnedWorker(sessionDir: String? = nil) {
        guard let proc = ownedWorkerProcess, proc.isRunning else {
            if ownedWorkerPid > 0 {
                kill(ownedWorkerPid, SIGTERM)
            }
            ownedWorkerProcess = nil
            if let sessionDir { stopPublishedLlama(sessionDir: sessionDir) }
            return
        }
        proc.terminate()
        let deadline = Date().addingTimeInterval(8)
        while proc.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        ownedWorkerProcess = nil
        if let sessionDir { stopPublishedLlama(sessionDir: sessionDir) }
    }
}
