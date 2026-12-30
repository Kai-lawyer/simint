import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// File-backed capture budget for one prepared session directory.
/// Counts and clocks only. Never stores PCM, base64, or raw audio.
/// A new allowance is created only when session_budget.json is absent.
/// Session run-ownership: at most one living process may hold the right to
/// run (enter pump/device) for this directory. This is not a whole-App
/// single-instance lock. Unknown PID/start-time liveness is fail-closed:
/// do not grant a run and do not reset consumed / first-success.
final class SessionBudget: @unchecked Sendable {
    static let fileName = "session_budget.json"
    static let lockFileName = "session_budget.lock"

    struct ProcessIdentity: Equatable {
        var pid: Int32
        var startSec: Int64
        var startUsec: Int32
    }

    enum Liveness: Equatable {
        case provenLive
        case provenDead
        case unknown(String)
    }

    enum Decision: Equatable {
        case allowed(remainingS: TimeInterval, absoluteDeadline: Date)
        case refusedExhausted(remainingS: TimeInterval, reason: String)
        case refusedRunHeld(ownerPid: Int32, reason: String)
        case refusedNoExportDir
        case refusedSessionMismatch(storedId: String)
        case refusedInvalid(String)
    }

    private let lock = NSLock()
    private(set) var exportDir: String = ""
    private(set) var sessionId: String = ""
    /// Unbound fallback only. 15s was a prior test authorization, not a product cap. Callers must pass an explicit limit for a short test.
    private(set) var limitS: TimeInterval = 30
    private(set) var firstSuccessAt: Date? = nil
    private(set) var consumedRunningS: TimeInterval = 0
    private(set) var openRunStartedAt: Date? = nil
    private(set) var openRunPid: Int32? = nil
    private(set) var runOwner: ProcessIdentity? = nil
    private(set) var runClaimedAt: Date? = nil
    private(set) var loadedFromDisk: Bool = false
    private(set) var lastBindError: String = ""
    private(set) var lastLockError: String = ""

    var isBound: Bool {
        lock.lock(); defer { lock.unlock() }
        return !exportDir.isEmpty && !sessionId.isEmpty
    }

    var fileURL: URL? {
        lock.lock(); let dir = exportDir; lock.unlock()
        guard !dir.isEmpty else { return nil }
        return URL(fileURLWithPath: dir).appendingPathComponent(Self.fileName)
    }

    func bind(exportDir: String, sessionId: String, limitS: TimeInterval) -> String? {
        let dir = exportDir.trimmingCharacters(in: .whitespacesAndNewlines)
        let sid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        if dir.isEmpty {
            lock.lock()
            self.exportDir = ""
            self.sessionId = sid
            self.limitS = limitS
            self.firstSuccessAt = nil
            self.consumedRunningS = 0
            self.openRunStartedAt = nil
            self.openRunPid = nil
            self.runOwner = nil
            self.runClaimedAt = nil
            self.loadedFromDisk = false
            self.lastBindError = "export_dir_required_for_session_budget"
            lock.unlock()
            return self.lastBindError
        }
        if sid.isEmpty {
            return "session_id_required_for_session_budget"
        }
        return withDiskLock(dir: dir, failValue: "budget_disk_lock_failed") {
            lock.lock()
            self.exportDir = dir
            self.sessionId = sid
            self.limitS = limitS > 0 ? limitS : 30
            self.lastBindError = ""
            lock.unlock()
            if let err = reloadFromDiskAssumingDiskLock(expectedSessionId: sid, incomingLimit: limitS) {
                lock.lock(); self.lastBindError = err; lock.unlock()
                return err
            }
            return nil
        }
    }

    func unbindForIsolatedSelfTest() {
        lock.lock()
        exportDir = ""
        sessionId = ""
        limitS = 30
        firstSuccessAt = nil
        consumedRunningS = 0
        openRunStartedAt = nil
        openRunPid = nil
        runOwner = nil
        runClaimedAt = nil
        loadedFromDisk = false
        lastBindError = ""
        lastLockError = ""
        lock.unlock()
    }

    /// Observe-only. Does not claim run ownership.
    func checkAllowStart(now: Date = Date()) -> Decision {
        let (dir, sid) = boundDirAndSession()
        if dir.isEmpty || sid.isEmpty {
            return .refusedNoExportDir
        }
        var decision: Decision = .refusedInvalid("budget_disk_lock_failed")
        let locked = withDiskLock(dir: dir, failValue: false) {
            if let err = reloadFromDiskAssumingDiskLock(expectedSessionId: sid, incomingLimit: nil) {
                decision = decisionFromReloadError(err)
                return true
            }
            decision = decisionFromMemory(now: now, claiming: false)
            return true
        }
        if !locked { return .refusedInvalid("budget_disk_lock_failed") }
        return decision
    }

    /// Claim exclusive session run-ownership under the disk lock, or refuse.
    /// Must be called before any pump or device API. Same-process re-claim is allowed.
    func tryClaimRun(now: Date = Date()) -> Decision {
        let (dir, sid) = boundDirAndSession()
        if dir.isEmpty || sid.isEmpty {
            return .refusedNoExportDir
        }
        var decision: Decision = .refusedInvalid("budget_disk_lock_failed")
        let locked = withDiskLock(dir: dir, failValue: false) {
            if let err = reloadFromDiskAssumingDiskLock(expectedSessionId: sid, incomingLimit: nil) {
                decision = decisionFromReloadError(err)
                return true
            }
            decision = decisionFromMemory(now: now, claiming: true)
            if case .allowed = decision {
                guard let me = SessionBudget.currentIdentity() else {
                    decision = .refusedInvalid("owner_identity_unreadable")
                    return true
                }
                lock.lock()
                runOwner = me
                if runClaimedAt == nil { runClaimedAt = now }
                lock.unlock()
                _ = persistAssumingDiskLock()
            }
            return true
        }
        if !locked { return .refusedInvalid("budget_disk_lock_failed") }
        return decision
    }

    /// Release a claim that never became a successful run (connect/interlock/abort).
    /// Does not change first_success or consumed.
    func releaseClaimIfUnstarted() {
        let (dir, sid) = boundDirAndSession()
        guard !dir.isEmpty else { return }
        _ = withDiskLock(dir: dir, failValue: false) { () -> Bool in
            _ = reloadFromDiskAssumingDiskLock(expectedSessionId: sid, incomingLimit: nil)
            guard let me = SessionBudget.currentIdentity() else { return true }
            lock.lock()
            let isSelf = (runOwner == me)
            let hasOpen = openRunStartedAt != nil
            if isSelf && !hasOpen {
                runOwner = nil
                runClaimedAt = nil
            }
            lock.unlock()
            if isSelf && !hasOpen {
                _ = persistAssumingDiskLock()
            }
            return true
        }
    }

    func noteSuccessfulStart(now: Date = Date()) {
        let (dir, sid) = boundDirAndSession()
        guard !dir.isEmpty else { return }
        _ = withDiskLock(dir: dir, failValue: false) { () -> Bool in
            _ = reloadFromDiskAssumingDiskLock(expectedSessionId: sid, incomingLimit: nil)
            guard let me = SessionBudget.currentIdentity() else { return true }
            lock.lock()
            let otherLiveOrUnknown: Bool = {
                guard let owner = runOwner, owner != me else { return false }
                switch SessionBudget.liveness(owner) {
                case .provenDead: return false
                case .provenLive, .unknown: return true
                }
            }()
            if otherLiveOrUnknown {
                lock.unlock()
                return true
            }
            if firstSuccessAt == nil { firstSuccessAt = now }
            if runOwner == nil { runOwner = me }
            if runClaimedAt == nil { runClaimedAt = now }
            if openRunStartedAt == nil {
                openRunStartedAt = now
                openRunPid = me.pid
            }
            lock.unlock()
            _ = persistAssumingDiskLock()
            return true
        }
    }

    func noteRunEnded(now: Date = Date()) {
        let (dir, sid) = boundDirAndSession()
        guard !dir.isEmpty else { return }
        _ = withDiskLock(dir: dir, failValue: false) { () -> Bool in
            _ = reloadFromDiskAssumingDiskLock(expectedSessionId: sid, incomingLimit: nil)
            let me = SessionBudget.currentIdentity()
            lock.lock()
            let owner = runOwner
            let canRelease: Bool
            if let me, let owner {
                if owner == me {
                    canRelease = true
                } else if SessionBudget.liveness(owner) == .provenDead {
                    canRelease = true
                } else {
                    canRelease = false
                }
            } else if owner == nil {
                // No recorded owner: only fold if this process clearly has an open run of its own.
                canRelease = (openRunPid == nil || openRunPid == getpid())
                    && (me != nil)
            } else {
                // Owner recorded but our identity is unreadable: do not clear.
                canRelease = false
            }
            if canRelease {
                if let started = openRunStartedAt {
                    consumedRunningS += max(0, now.timeIntervalSince(started))
                }
                openRunStartedAt = nil
                openRunPid = nil
                runOwner = nil
                runClaimedAt = nil
            }
            lock.unlock()
            if canRelease {
                _ = persistAssumingDiskLock()
            }
            return true
        }
    }

    func remainingSeconds(now: Date = Date()) -> TimeInterval? {
        switch checkAllowStart(now: now) {
        case .allowed(let rem, _):
            return rem
        case .refusedExhausted(let rem, _):
            return max(0, rem)
        default:
            return remainingBudgetOnly(now: now)
        }
    }

    func absoluteDeadline() -> Date? {
        lock.lock()
        let first = firstSuccessAt
        let limit = limitS
        lock.unlock()
        guard let first, limit > 0 else { return nil }
        return first.addingTimeInterval(limit)
    }

    func restoreFirstSuccessToCapturePath() -> Date? {
        lock.lock(); defer { lock.unlock() }
        return firstSuccessAt
    }

    func snapshot(now: Date = Date()) -> [String: Any] {
        let decision = checkAllowStart(now: now)
        lock.lock()
        let rec: [String: Any] = [
            "export_dir": exportDir,
            "session_id": sessionId,
            "limit_s": limitS,
            "first_success_at_cst": firstSuccessAt.map { SessionBudget.cst($0) } ?? "",
            "first_success_at_epoch": firstSuccessAt.map { $0.timeIntervalSince1970 } ?? NSNull(),
            "absolute_deadline_cst": firstSuccessAt.map { SessionBudget.cst($0.addingTimeInterval(limitS)) } ?? "",
            "consumed_running_s": consumedRunningS,
            "open_run_started_at_cst": openRunStartedAt.map { SessionBudget.cst($0) } ?? "",
            "open_run_pid": openRunPid.map { Int($0) } ?? NSNull(),
            "run_owner_pid": runOwner.map { Int($0.pid) } ?? NSNull(),
            "run_owner_start_sec": runOwner.map { $0.startSec } ?? NSNull(),
            "run_owner_start_usec": runOwner.map { Int($0.startUsec) } ?? NSNull(),
            "loaded_from_disk": loadedFromDisk,
            "bound": !exportDir.isEmpty && !sessionId.isEmpty,
            "file_name": SessionBudget.fileName,
            "lock_file_name": SessionBudget.lockFileName,
            "pid": Int(getpid()),
            "note": "Clocks and counts only. No PCM or base64. Session run-ownership: one living holder at a time. Unknown owner liveness is fail-closed.",
            "decision": Self.decisionRecord(decision)
        ]
        lock.unlock()
        return rec
    }

    static func decisionRecord(_ d: Decision) -> [String: Any] {
        switch d {
        case .allowed(let rem, let dl):
            return ["kind": "allowed", "remaining_s": rem, "absolute_deadline_cst": cst(dl)]
        case .refusedExhausted(let rem, let reason):
            return ["kind": "refused_exhausted", "remaining_s": rem, "reason": reason]
        case .refusedRunHeld(let pid, let reason):
            return ["kind": "refused_run_held", "owner_pid": Int(pid), "reason": reason]
        case .refusedNoExportDir:
            return ["kind": "refused_no_export_dir", "reason": "export_dir_required_for_session_budget"]
        case .refusedSessionMismatch(let stored):
            return ["kind": "refused_session_mismatch", "stored_session_id": stored]
        case .refusedInvalid(let s):
            return ["kind": "refused_invalid", "reason": s]
        }
    }

    // MARK: - Lock / reload

    private func boundDirAndSession() -> (String, String) {
        lock.lock()
        let dir = exportDir
        let sid = sessionId
        lock.unlock()
        return (dir, sid)
    }

    private func decisionFromReloadError(_ err: String) -> Decision {
        if err.hasPrefix("session_id_mismatch") {
            let stored = err.split(separator: "=").last.map(String.init) ?? ""
            return .refusedSessionMismatch(storedId: stored)
        }
        return .refusedInvalid(err)
    }

    private func withDiskLock<T>(dir: String, failValue: T, _ body: () -> T) -> T {
        guard !dir.isEmpty else { return failValue }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = URL(fileURLWithPath: dir).appendingPathComponent(Self.lockFileName).path
        let fd = open(path, O_CREAT | O_RDWR, 0o644)
        if fd < 0 {
            lock.lock(); lastLockError = "budget_disk_lock_open_failed"; lock.unlock()
            return failValue
        }
        if flock(fd, LOCK_EX) != 0 {
            close(fd)
            lock.lock(); lastLockError = "budget_disk_lock_failed"; lock.unlock()
            return failValue
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        lock.lock(); lastLockError = ""; lock.unlock()
        return body()
    }

    /// Caller holds the disk lock. Folds only when the owner is proven dead.
    @discardableResult
    private func reloadFromDiskAssumingDiskLock(expectedSessionId: String?, incomingLimit: TimeInterval?) -> String? {
        lock.lock()
        let dir = exportDir
        let sid = expectedSessionId ?? sessionId
        let fallbackLimit = incomingLimit ?? limitS
        lock.unlock()
        let url = URL(fileURLWithPath: dir).appendingPathComponent(Self.fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            lock.lock()
            loadedFromDisk = false
            lastBindError = ""
            lock.unlock()
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return "budget_file_unreadable"
            }
            let storedId = (obj["session_id"] as? String) ?? ""
            if !sid.isEmpty && storedId != sid {
                lock.lock()
                loadedFromDisk = true
                lastBindError = "session_id_mismatch_stored=\(storedId)"
                lock.unlock()
                return lastBindError
            }
            let storedLimit = obj["limit_s"] as? Double ?? fallbackLimit
            let first = Self.date(from: obj["first_success_at_epoch"])
            var consumed = obj["consumed_running_s"] as? Double ?? 0
            var open = Self.date(from: obj["open_run_started_at_epoch"])
            var openPid = Self.int32(from: obj["open_run_pid"])
            var owner = Self.identity(from: obj)
            var claimed = Self.date(from: obj["run_claimed_at_epoch"])
            var dirty = false
            if owner == nil, let pid = openPid, pid > 0 {
                owner = ProcessIdentity(pid: pid, startSec: 0, startUsec: 0)
            }
            if let ident = owner {
                switch SessionBudget.liveness(ident) {
                case .provenDead:
                    if let started = open {
                        consumed += max(0, Date().timeIntervalSince(started))
                    }
                    open = nil
                    openPid = nil
                    owner = nil
                    claimed = nil
                    dirty = true
                case .provenLive, .unknown:
                    break
                }
            } else if open != nil {
                // Open run with no pid at all: unknown, not proven dead. Do not fold or clear.
            }
            lock.lock()
            self.sessionId = storedId.isEmpty ? sid : storedId
            self.limitS = storedLimit > 0 ? storedLimit : fallbackLimit
            self.firstSuccessAt = first
            self.consumedRunningS = consumed
            self.openRunStartedAt = open
            self.openRunPid = openPid
            self.runOwner = owner
            self.runClaimedAt = claimed
            self.loadedFromDisk = true
            self.lastBindError = ""
            lock.unlock()
            if dirty {
                _ = persistAssumingDiskLock()
            }
            return nil
        } catch {
            return "budget_file_read_failed:\(error)"
        }
    }

    private func decisionFromMemory(now: Date, claiming: Bool) -> Decision {
        lock.lock()
        let dir = exportDir
        let sid = sessionId
        let limit = limitS
        let first = firstSuccessAt
        var consumed = consumedRunningS
        let open = openRunStartedAt
        let owner = runOwner
        let mismatch = lastBindError.hasPrefix("session_id_mismatch")
        let storedMismatch = lastBindError
        lock.unlock()
        if mismatch {
            let stored = storedMismatch.split(separator: "=").last.map(String.init) ?? ""
            return .refusedSessionMismatch(storedId: stored)
        }
        if dir.isEmpty || sid.isEmpty {
            return .refusedNoExportDir
        }
        let me = SessionBudget.currentIdentity()
        if let owner {
            switch SessionBudget.liveness(owner) {
            case .provenLive:
                if me == nil || owner != me {
                    return .refusedRunHeld(ownerPid: owner.pid, reason: "session_run_held_by_living_process")
                }
                // Self already holds the claim.
            case .unknown(let why):
                if me == nil || owner != me {
                    return .refusedRunHeld(ownerPid: owner.pid, reason: "session_run_held_owner_liveness_unknown:\(why)")
                }
            case .provenDead:
                break
            }
        }
        if let started = open {
            consumed += max(0, now.timeIntervalSince(started))
        }
        let remaining: TimeInterval
        let deadline: Date
        if let first {
            deadline = first.addingTimeInterval(limit)
            remaining = min(deadline.timeIntervalSince(now), limit - consumed)
        } else if consumed >= limit - 0.0005 {
            return .refusedExhausted(remainingS: 0, reason: "session_budget_exhausted")
        } else {
            remaining = max(0, limit - consumed)
            deadline = now.addingTimeInterval(remaining)
        }
        if remaining <= 0.0005 {
            return .refusedExhausted(remainingS: max(0, remaining), reason: "session_budget_exhausted")
        }
        if claiming, me == nil {
            return .refusedInvalid("owner_identity_unreadable")
        }
        return .allowed(remainingS: remaining, absoluteDeadline: deadline)
    }

    private func remainingBudgetOnly(now: Date) -> TimeInterval? {
        lock.lock()
        let limit = limitS
        let first = firstSuccessAt
        var consumed = consumedRunningS
        let open = openRunStartedAt
        let bound = !exportDir.isEmpty && !sessionId.isEmpty
        lock.unlock()
        guard bound, limit > 0 else { return nil }
        if let started = open {
            consumed += max(0, now.timeIntervalSince(started))
        }
        if let first {
            return max(0, min(first.addingTimeInterval(limit).timeIntervalSince(now), limit - consumed))
        }
        return max(0, limit - consumed)
    }

    @discardableResult
    private func persistAssumingDiskLock() -> Bool {
        lock.lock()
        let dir = exportDir
        let rec: [String: Any] = [
            "session_id": sessionId,
            "export_dir": exportDir,
            "limit_s": limitS,
            "first_success_at_epoch": firstSuccessAt.map { $0.timeIntervalSince1970 } ?? NSNull(),
            "first_success_at_cst": firstSuccessAt.map { SessionBudget.cst($0) } ?? "",
            "consumed_running_s": consumedRunningS,
            "open_run_started_at_epoch": openRunStartedAt.map { $0.timeIntervalSince1970 } ?? NSNull(),
            "open_run_pid": openRunPid.map { Int($0) } ?? NSNull(),
            "run_owner_pid": runOwner.map { Int($0.pid) } ?? NSNull(),
            "run_owner_start_sec": runOwner.map { $0.startSec } ?? NSNull(),
            "run_owner_start_usec": runOwner.map { Int($0.startUsec) } ?? NSNull(),
            "run_claimed_at_epoch": runClaimedAt.map { $0.timeIntervalSince1970 } ?? NSNull(),
            "updated_cst": SessionBudget.cst(Date()),
            "schema": "simint_session_budget_v3",
            "note": "Clocks and counts only. No PCM or base64. Session run-ownership requires exclusive lock. Unknown liveness is fail-closed."
        ]
        lock.unlock()
        guard !dir.isEmpty else { return false }
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: rec, options: [.prettyPrinted, .sortedKeys])
            let url = URL(fileURLWithPath: dir).appendingPathComponent(Self.fileName)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func currentIdentity() -> ProcessIdentity? {
        let pid = getpid()
        guard let tv = processStartTime(pid) else { return nil }
        return ProcessIdentity(pid: pid, startSec: Int64(tv.tv_sec), startUsec: tv.tv_usec)
    }

    static func liveness(_ ident: ProcessIdentity) -> Liveness {
        if ident.pid <= 0 { return .unknown("invalid_pid") }
        if ident.startSec <= 0 {
            if kill(ident.pid, 0) != 0 && errno == ESRCH { return .provenDead }
            return .unknown("missing_owner_starttime")
        }
        var exists: Bool? = nil
        if kill(ident.pid, 0) == 0 {
            exists = true
        } else if errno == ESRCH {
            exists = false
        } else {
            // EPERM or other: not proven dead; try start-time next.
            exists = nil
        }
        if exists == false { return .provenDead }
        guard let tv = processStartTime(ident.pid) else {
            if let exists, exists == false { return .provenDead }
            if kill(ident.pid, 0) != 0 && errno == ESRCH { return .provenDead }
            return .unknown("starttime_unreadable")
        }
        if Int64(tv.tv_sec) != ident.startSec || tv.tv_usec != ident.startUsec {
            return .provenDead
        }
        return .provenLive
    }

    static func processStartTime(_ pid: Int32) -> timeval? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = mib.withUnsafeMutableBufferPointer { buf -> Int32 in
            sysctl(buf.baseAddress, 4, &info, &size, nil, 0)
        }
        if rc != 0 || size == 0 { return nil }
        return info.kp_proc.p_starttime
    }

    static func identity(from obj: [String: Any]) -> ProcessIdentity? {
        guard let pid = int32(from: obj["run_owner_pid"]), pid > 0 else { return nil }
        let sec: Int64
        if let s = obj["run_owner_start_sec"] as? Int { sec = Int64(s) }
        else if let s = obj["run_owner_start_sec"] as? Int64 { sec = s }
        else if let n = obj["run_owner_start_sec"] as? NSNumber { sec = n.int64Value }
        else { return ProcessIdentity(pid: pid, startSec: 0, startUsec: 0) } // missing starttime → unknown, not dead
        let usec: Int32
        if let u = int32(from: obj["run_owner_start_usec"]) { usec = u } else { usec = 0 }
        return ProcessIdentity(pid: pid, startSec: sec, startUsec: usec)
    }

    private static func date(from any: Any?) -> Date? {
        if any is NSNull { return nil }
        if let d = any as? Double { return Date(timeIntervalSince1970: d) }
        if let n = any as? NSNumber { return Date(timeIntervalSince1970: n.doubleValue) }
        return nil
    }

    private static func int32(from any: Any?) -> Int32? {
        if any is NSNull { return nil }
        if let i = any as? Int { return Int32(i) }
        if let n = any as? NSNumber { return n.int32Value }
        if let d = any as? Double { return Int32(d) }
        return nil
    }

    static func cst(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss 'CST'"
        return f.string(from: date)
    }
}
