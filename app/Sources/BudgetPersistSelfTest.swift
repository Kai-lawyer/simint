import Foundation
import AppKit

/// Cross-process, non-device roles that exercise production SessionBudget + CapturePath.
/// Must never set SIMINT_ALLOW_CAPTURE, call device APIs, play audio, or write PCM.
enum BudgetPersistSelfTest {
    static func runAndQuit(role: String, exportDir: String, sessionId: String, limitS: TimeInterval, holdS: TimeInterval, outPath: String) {
        var rec: [String: Any] = [
            "kind": "budget_persist_process_role",
            "role": role,
            "pid": Int(getpid()),
            "cst": CapturePath.cstNow(),
            "export_dir": exportDir,
            "session_id": sessionId,
            "limit_s": limitS,
            "real_system_audio_tested": false,
            "real_worker_started": false,
            "sink_kind": "mock_live_sink_not_real_worker",
            "uses_production_capture_path": true,
            "uses_production_session_budget": true,
            "note": "Independent OS process using production SessionBudget and CapturePath synthetic pump. Not a real worker or device test. No PCM or base64."
        ]
        if CapturePath.captureAllowedByInterlock {
            rec["ok"] = false
            rec["failures"] = ["interlock_was_set_refusing_to_run"]
            write(rec, to: outPath)
            NSApp.terminate(nil)
            return
        }
        if exportDir.isEmpty {
            rec["ok"] = false
            rec["failures"] = ["export_dir_required"]
            write(rec, to: outPath)
            NSApp.terminate(nil)
            return
        }
        let cap = CapturePath.shared
        cap.resetForIsolatedSelfTest()
        cap.preferredStartMode = .systemOnly
        if let err = cap.configureSessionBudget(exportDir: exportDir, sessionId: sessionId, limitS: limitS) {
            rec["bind_error"] = err
            // mismatch / lock failures are valid outcomes for some roles
        }
        rec["loaded_from_disk"] = cap.sessionBudget.loadedFromDisk
        rec["budget_after_bind"] = cap.sessionBudget.snapshot()

        switch role {
        case "consume-exit":
            rec = merge(rec, consumeExit(cap: cap, exportDir: exportDir, sessionId: sessionId, limitS: limitS))
        case "reload-check":
            rec = merge(rec, reloadCheck(cap: cap, exportDir: exportDir, sessionId: sessionId))
        case "hold-unclean":
            rec = merge(rec, holdUnclean(cap: cap, exportDir: exportDir, sessionId: sessionId, holdS: holdS, outPath: outPath))
            // holdUnclean writes a started marker then sleeps; may be SIGKILL'd
            write(rec, to: outPath)
            // Stay alive until the harness kills this process; do not finalize budget.
            while true { Thread.sleep(forTimeInterval: 30) }
        case "try-start-hold":
            rec = merge(rec, tryStartHold(cap: cap, exportDir: exportDir, sessionId: sessionId, holdS: holdS))
        default:
            rec["ok"] = false
            rec["failures"] = ["unknown_role:\(role)"]
        }
        write(rec, to: outPath)
        NSApp.terminate(nil)
    }

    private static func consumeExit(cap: CapturePath, exportDir: String, sessionId: String, limitS: TimeInterval) -> [String: Any] {
        var failures: [String] = []
        let sink = MockLiveSink()
        do { try sink.start() } catch {
            return ["ok": false, "failures": ["sink_failed:\(error)"]]
        }
        defer { sink.stop() }
        cap.configureTransport(host: "127.0.0.1", port: sink.port, timeout: 2, sessionId: sessionId)
        _ = cap.configureSessionBudget(exportDir: exportDir, sessionId: sessionId, limitS: limitS)
        let started = cap.requestStartSyntheticForTest(sessionId: sessionId)
        if case .started = started {
            injectProductionTone(cap: cap)
            // Stay running until the session budget is exhausted, then finish via production path.
            var spins = 0
            while true {
                if case .refusedExhausted = cap.sessionBudget.checkAllowStart() { break }
                if spins > 200 { break }
                Thread.sleep(forTimeInterval: 0.05)
                spins += 1
            }
            Thread.sleep(forTimeInterval: 0.05)
            _ = cap.finishCaptureSession(reason: "budget_persist_consume_exit", sendEndAll: false)
        } else {
            failures.append("consume_did_not_start:\(String(describing: started))")
        }
        let diag = DiagnosticExport.write(toDir: exportDir, reason: "budget_persist_consume_exit")
        let obs = diag["observation"] as? [String: String] ?? [:]
        if obs["callback_samples_appended_observation"] != "measured" {
            failures.append("callback_observation_not_measured_from_production_path")
        }
        if obs["convert_output_samples_observation"] != "measured" {
            failures.append("convert_observation_not_measured_from_production_path")
        }
        if obs["pump_samples_sent_observation"] != "measured" {
            failures.append("pump_observation_not_measured_from_production_path")
        }
        let pipe = cap.pipelineSnapshot()
        if (pipe["callback_samples_appended"] as? Int ?? 0) <= 0 {
            failures.append("production_callback_count_not_recorded")
        }
        if (pipe["convert_output_samples"] as? Int ?? 0) <= 0 && (pipe["convert_calls"] as? Int ?? 0) <= 0 {
            failures.append("production_convert_count_not_recorded")
        }
        if (pipe["pump_samples_sent"] as? Int ?? 0) <= 0 {
            failures.append("production_pump_count_not_recorded")
        }
        return [
            "ok": failures.isEmpty,
            "failures": failures,
            "start_result": String(describing: started),
            "diagnostic_observation": obs,
            "pipeline": selectedPipeline(pipe),
            "budget_after": cap.sessionBudget.snapshot(),
            "diagnostic_write_ok": diag["write_ok"] as? Bool ?? false,
            "observation_source": "CapturePath.pipelineSnapshot + DiagnosticExport.observationState (not mock sink)"
        ]
    }

    private static func reloadCheck(cap: CapturePath, exportDir: String, sessionId: String) -> [String: Any] {
        var failures: [String] = []
        let decision = cap.sessionBudget.checkAllowStart()
        let start = cap.requestStartSyntheticForTest(sessionId: sessionId)
        var kind = "other"
        switch decision {
        case .refusedExhausted:
            kind = "refused_exhausted"
        case .refusedRunHeld(_, let reason):
            kind = "refused_run_held"
            _ = reason
        case .allowed(let rem, _):
            kind = "allowed"
            if rem > 0, case .started = start {
                _ = cap.finishCaptureSession(reason: "reload_check_unexpected_start_stop", sendEndAll: false)
            }
        case .refusedNoExportDir:
            kind = "refused_no_export_dir"
        case .refusedSessionMismatch:
            kind = "refused_session_mismatch"
        case .refusedInvalid(let s):
            kind = "refused_invalid:\(s)"
        }
        if !cap.sessionBudget.loadedFromDisk {
            failures.append("reload_did_not_load_existing_budget_file")
        }
        if cap.firstSuccessfulStartAt == nil {
            // Only a failure when a prior process had already started successfully (file should have first_success).
            let snap = cap.sessionBudget.snapshot()
            if snap["first_success_at_cst"] as? String == "" {
                failures.append("reload_missing_first_success")
            }
        }
        _ = DiagnosticExport.write(toDir: exportDir, reason: "budget_persist_reload_check")
        let refused: Bool
        if case .refusedBudgetExhausted = start { refused = true }
        else if case .refusedNoSessionPrep = start { refused = true }
        else { refused = start.isRefused }
        return [
            "ok": failures.isEmpty,
            "failures": failures,
            "decision_kind": kind,
            "start_result": String(describing: start),
            "start_refused": refused,
            "budget_after": cap.sessionBudget.snapshot(),
            "loaded_from_disk": cap.sessionBudget.loadedFromDisk
        ]
    }

    private static func holdUnclean(cap: CapturePath, exportDir: String, sessionId: String, holdS: TimeInterval, outPath: String) -> [String: Any] {
        var failures: [String] = []
        let sink = MockLiveSink()
        do { try sink.start() } catch {
            return ["ok": false, "failures": ["sink_failed:\(error)"], "started": false]
        }
        cap.configureTransport(host: "127.0.0.1", port: sink.port, timeout: 2, sessionId: sessionId)
        _ = cap.configureSessionBudget(exportDir: exportDir, sessionId: sessionId, limitS: cap.sessionBudget.limitS)
        let started = cap.requestStartSyntheticForTest(sessionId: sessionId)
        if case .started = started {
            injectProductionTone(cap: cap)
        } else {
            failures.append("hold_unclean_did_not_start:\(String(describing: started))")
        }
        let didStart: Bool
        if case .started = started { didStart = true } else { didStart = false }
        let snap = cap.sessionBudget.snapshot()
        let marker: [String: Any] = [
            "started": didStart,
            "pid": Int(getpid()),
            "cst": CapturePath.cstNow(),
            "role": "hold-unclean",
            "start_result": String(describing: started),
            "budget": snap,
            "first_success_at_epoch": snap["first_success_at_epoch"] as Any,
            "hold_s_requested": holdS,
            "note": "Process will stay running without noteRunEnded until the harness SIGKILLs it."
        ]
        write(marker, to: outPath)
        let startedPath = URL(fileURLWithPath: exportDir).appendingPathComponent("hold_unclean_started.json")
        write(marker, to: startedPath.path)
        return [
            "ok": failures.isEmpty,
            "failures": failures,
            "started": didStart,
            "start_result": String(describing: started),
            "budget": snap,
            "will_await_sigkill": true
        ]
    }

    private static func tryStartHold(cap: CapturePath, exportDir: String, sessionId: String, holdS: TimeInterval) -> [String: Any] {
        var failures: [String] = []
        let sink = MockLiveSink()
        do { try sink.start() } catch {
            return ["ok": false, "failures": ["sink_failed:\(error)"]]
        }
        defer { sink.stop() }
        cap.configureTransport(host: "127.0.0.1", port: sink.port, timeout: 2, sessionId: sessionId)
        let decisionBefore = cap.sessionBudget.checkAllowStart()
        var remainingBefore: Double = -1
        if case .allowed(let rem, _) = decisionBefore { remainingBefore = rem }
        if case .refusedExhausted(let rem, _) = decisionBefore { remainingBefore = rem }
        let startedAt = Date()
        let started = cap.requestStartSyntheticForTest(sessionId: sessionId)
        var didStart = false
        if case .started = started {
            didStart = true
            injectProductionTone(cap: cap)
            Thread.sleep(forTimeInterval: max(0.1, holdS))
            _ = cap.finishCaptureSession(reason: "budget_persist_try_start_hold", sendEndAll: false)
        }
        _ = DiagnosticExport.write(toDir: exportDir, reason: "budget_persist_try_start_hold")
        let snap = cap.sessionBudget.snapshot()
        return [
            "ok": failures.isEmpty,
            "failures": failures,
            "start_result": String(describing: started),
            "did_start": didStart,
            "remaining_before_start_s": remainingBefore,
            "decision_before": SessionBudget.decisionRecord(decisionBefore),
            "started_at_epoch": startedAt.timeIntervalSince1970,
            "first_success_at_epoch": snap["first_success_at_epoch"] as Any,
            "budget_after": snap,
            "hold_s": holdS
        ]
    }

    private static func injectProductionTone(cap: CapturePath) {
        cap.injectInMemoryToneForBudgetTest()
        Thread.sleep(forTimeInterval: 0.25)
    }

    private static func selectedPipeline(_ pipe: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for k in ["callback_invocations", "callback_samples_appended", "convert_calls", "convert_output_samples", "pump_started", "pump_frames_sent", "pump_samples_sent", "device_api_entered", "status", "observation"] {
            if let v = pipe[k] { out[k] = v }
        }
        return out
    }

    private static func merge(_ a: [String: Any], _ b: [String: Any]) -> [String: Any] {
        var c = a
        for (k, v) in b { c[k] = v }
        return c
    }

    static func write(_ rec: [String: Any], to path: String) {
        guard !path.isEmpty else { return }
        do {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: rec, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            fputs("budget_persist_self_test write error \(error)\n", stderr)
        }
    }
}
