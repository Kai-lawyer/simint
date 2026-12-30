import Foundation

/// Isolated non-device self-test. Must never call AV/SCK, play audio, or write PCM.

enum PipelineSelfTest {
    static func makeFreshBudgetDir(sessionId: String) -> String {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("simint-v11-selftest-\(sessionId)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    static func bindBudget(_ cap: CapturePath, sessionId: String, limitS: TimeInterval, dir: String? = nil) -> String {
        let d = dir ?? makeFreshBudgetDir(sessionId: sessionId)
        _ = cap.configureSessionBudget(exportDir: d, sessionId: sessionId, limitS: limitS)
        return d
    }

    static func backdateOpenRun(inDir dir: String, secondsAgo: TimeInterval) {
        let url = URL(fileURLWithPath: dir).appendingPathComponent(SessionBudget.fileName)
        guard let data = try? Data(contentsOf: url),
              var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        obj["open_run_started_at_epoch"] = Date().addingTimeInterval(-secondsAgo).timeIntervalSince1970
        if let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: url, options: .atomic)
        }
    }

    static func run(limitS: TimeInterval) -> [String: Any] {
        var failures: [String] = []
        var steps: [[String: Any]] = []
        func note(_ name: String, _ rec: [String: Any] = [:]) {
            var r = rec
            r["step"] = name
            r["cst"] = CapturePath.cstNow()
            steps.append(r)
        }
        if CapturePath.captureAllowedByInterlock {
            failures.append("interlock_was_set_refusing_to_run")
            return result(false, failures, steps, extra: ["refused": true])
        }

        let cap = CapturePath.shared
        cap.resetForIsolatedSelfTest()
        let sink = MockLiveSink()
        do { try sink.start() } catch {
            failures.append("mock_sink_start_failed:\(error)")
            return result(false, failures, steps, extra: [:])
        }
        defer { sink.stop() }
        cap.configureTransport(host: "127.0.0.1", port: sink.port, timeout: 2, sessionId: "sess-v9-pipeline-self-test")
        let dir1 = bindBudget(cap, sessionId: "sess-v9-pipeline-self-test", limitS: limitS)

        // --- 1. first synthetic start ---
        let clock = UnifiedClock()
        let ring = MemoryPCMRing(source: .systemAudio, maxSeconds: 30)
        do {
            try cap.beginSyntheticSession(
                rings: [ring],
                clock: clock,
                sessionId: "sess-v9-pipeline-self-test",
                sourceLabels: [CaptureSource.systemAudio.rawValue: "synthetic-system"],
                silenceHoldS: 0.3,
                maxUtteranceS: 8
            )
        } catch {
            failures.append("first_synthetic_start_failed:\(error)")
            sink.stop()
            return result(false, failures, steps, extra: cap.debugState())
        }
        let firstAt = cap.firstSuccessfulStartAt
        if firstAt == nil { failures.append("first_successful_start_at_missing") }
        let deadline = cap.firstSuccessAbsoluteDeadline(limitS: limitS)
        if deadline == nil { failures.append("absolute_deadline_missing") }
        if cap.deviceApiEntered { failures.append("device_api_entered_on_synthetic_start") }
        if cap.status != .running { failures.append("status_not_running_after_first_start") }
        note("first_start", ["status": cap.status.rawValue, "device_api": cap.deviceApiEntered, "deadline_set": deadline != nil])

        // Inject in-memory tone through the production callback entry, then convert-count a copy.
        let tone = InMemoryTone.selfTestPattern()
        let t0 = clock.nowHostNs()
        cap.appendFromCaptureCallback(into: ring, samples: tone, relTimeS: 0, hostTimeNs: t0, tGenerateHostNs: t0, utteranceId: "utt-self-test")
        // Exercise format-conversion counters without devices: wrap already-mono Int16 as a no-op resample path.
        PCMConvert.noteInMemoryPassthrough(sampleCount: tone.count)
        Thread.sleep(forTimeInterval: 0.45)
        let mid = cap.pipelineSnapshot()
        if (mid["callback_samples_appended"] as? Int ?? 0) < tone.count {
            failures.append("callback_did_not_count_appended_samples")
        }
        if (mid["transport_samples_sent"] as? Int ?? 0) <= 0 && (mid["pump_samples_sent"] as? Int ?? 0) <= 0 {
            // may still be in flight; wait a bit more
            Thread.sleep(forTimeInterval: 0.4)
        }
        note("after_inject", cap.pipelineSnapshot())

        // --- 2. repeat and concurrent start must refuse; deadline unchanged ---
        let dlBefore = cap.firstSuccessAbsoluteDeadline(limitS: limitS)
        var refuseCount = 0
        let g = DispatchGroup()
        let refuseLock = NSLock()
        for _ in 0..<8 {
            g.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let r = cap.requestStart(mode: .systemOnly)
                if r.isRefused {
                    refuseLock.lock(); refuseCount += 1; refuseLock.unlock()
                } else if case .started = r {
                    refuseLock.lock(); failures.append("concurrent_start_was_accepted"); refuseLock.unlock()
                }
                g.leave()
            }
        }
        // Also sequential UI-style repeats:
        for _ in 0..<5 {
            let r = cap.requestStart(mode: .systemOnly)
            if r.isRefused { refuseCount += 1 }
            else if case .started = r { failures.append("repeat_start_was_accepted") }
        }
        _ = g.wait(timeout: .now() + 2)
        let dlAfter = cap.firstSuccessAbsoluteDeadline(limitS: limitS)
        if dlBefore != dlAfter { failures.append("first_success_deadline_was_reset") }
        if refuseCount < 5 { failures.append("not_enough_repeat_refusals:\(refuseCount)") }
        if cap.deviceApiEntered { failures.append("device_api_entered_during_repeat") }
        note("repeat_concurrent", ["refuse_count": refuseCount, "deadline_unchanged": dlBefore == dlAfter])

        // --- 3. auto-stop at original absolute deadline (do not re-arm) ---
        let wait = max(0.05, (dlAfter ?? Date()).timeIntervalSinceNow) + 0.15
        // Simulate the app auto-stop path: finish with end_of_session only when deadline reached.
        if wait > 0 { Thread.sleep(forTimeInterval: min(wait, 3)) }
        let stopStats = cap.finishCaptureSession(reason: "auto_stop_self_test", sendEndAll: false)
        Thread.sleep(forTimeInterval: 0.2)
        let afterAuto = sink.snapshot()
        if cap.status == .running || cap.status == .starting {
            failures.append("still_active_after_auto_stop:\(cap.status.rawValue)")
        }
        if cap.deviceApiEntered { failures.append("device_api_still_set_after_stop") }
        if (afterAuto["currently_open"] as? Int ?? 0) != 0 {
            failures.append("sink_connection_still_open_after_auto_stop")
        }
        if (afterAuto["end_all"] as? Int ?? 0) != 0 {
            failures.append("end_all_was_sent_on_auto_stop")
        }
        if (afterAuto["end_of_session"] as? Int ?? 0) < 1 {
            failures.append("end_of_session_not_seen_on_auto_stop")
        }
        if cap.liveClientConnected {
            failures.append("live_client_still_connected_after_auto_stop")
        }
        note("auto_stop", ["stop_stats": stopStats, "sink": afterAuto, "status": cap.status.rawValue])
        _ = DiagnosticExport.write(toDir: dir1, reason: "auto_stop_self_test")
        if !FileManager.default.fileExists(atPath: URL(fileURLWithPath: dir1).appendingPathComponent("diagnostic_export.json").path) {
            failures.append("diagnostic_missing_after_auto_stop")
        }
        if cap.firstSuccessfulStartAt == nil { failures.append("first_success_cleared_after_auto_stop") }
        let afterStopStart = cap.requestStartSyntheticForTest(sessionId: "sess-v9-pipeline-self-test")
        if case .refusedBudgetExhausted = afterStopStart {
            // expected: same session after the absolute deadline must not reset
        } else {
            failures.append("same_session_start_after_deadline_not_budget_refused:\(String(describing: afterStopStart))")
        }
        note("auto_stop_budget_held", ["restart_result": String(describing: afterStopStart)])

        // --- 4. failed start leaves no fake running state / no leftover client ---
        cap.resetForIsolatedSelfTest()
        cap.configureTransport(host: "127.0.0.1", port: 1, timeout: 0.35, sessionId: "sess-v9-fail-start")
        let dirFail = bindBudget(cap, sessionId: "sess-v9-fail-start", limitS: limitS)
        let failResult = cap.requestStartSyntheticForTest(sessionId: "sess-v9-fail-start")
        if case .started = failResult { failures.append("fail_start_reported_started") }
        if cap.status == .running || cap.status == .starting {
            failures.append("fail_start_left_active_status:\(cap.status.rawValue)")
        }
        if cap.liveClientConnected { failures.append("fail_start_left_live_client") }
        if cap.deviceApiEntered { failures.append("fail_start_entered_device_api") }
        if cap.pumpStarted { failures.append("fail_start_left_pump_started") }
        if cap.firstSuccessfulStartAt != nil { failures.append("fail_start_set_first_success") }
        let failDiag = DiagnosticExport.write(toDir: dirFail, reason: "start_failed")
        let failObs = failDiag["observation"] as? [String: String] ?? [:]
        if failObs["pump_samples_sent_observation"] != "unknown_not_observed" {
            failures.append("fail_start_pump_should_be_unknown_not_observed")
        }
        if failDiag["write_ok"] as? Bool != true { failures.append("fail_start_diagnostic_not_written") }
        note("failed_start", ["result": String(describing: failResult), "status": cap.status.rawValue, "observation": failObs])

        // --- 5. manual stop + exit path: end_of_session, not end_all; sockets close ---
        cap.resetForIsolatedSelfTest()
        let sink2 = MockLiveSink()
        do { try sink2.start() } catch {
            failures.append("second_sink_failed:\(error)")
            return result(failures.isEmpty, failures, steps, extra: [:])
        }
        defer { sink2.stop() }
        cap.configureTransport(host: "127.0.0.1", port: sink2.port, timeout: 2, sessionId: "sess-v9-manual-stop")
        let dirMan = bindBudget(cap, sessionId: "sess-v9-manual-stop", limitS: 15)
        let ring2 = MemoryPCMRing(source: .systemAudio, maxSeconds: 30)
        do {
            try cap.beginSyntheticSession(
                rings: [ring2],
                clock: UnifiedClock(),
                sessionId: "sess-v9-manual-stop",
                sourceLabels: [CaptureSource.systemAudio.rawValue: "synthetic-system"],
                silenceHoldS: 0.3,
                maxUtteranceS: 8
            )
        } catch {
            failures.append("manual_session_start_failed:\(error)")
        }
        let tone2 = InMemoryTone.sine(seconds: 0.15, hz: 520)
        let t1 = UnifiedClock().nowHostNs()
        cap.appendFromCaptureCallback(into: ring2, samples: tone2, relTimeS: 0, hostTimeNs: t1, tGenerateHostNs: t1)
        Thread.sleep(forTimeInterval: 0.3)
        let man = cap.finishCaptureSession(reason: "manual_stop_self_test", sendEndAll: false)
        Thread.sleep(forTimeInterval: 0.15)
        let sink2s = sink2.snapshot()
        if (sink2s["end_all"] as? Int ?? 0) != 0 { failures.append("end_all_on_manual_stop") }
        if (sink2s["end_of_session"] as? Int ?? 0) < 1 { failures.append("end_of_session_missing_on_manual_stop") }
        if (sink2s["currently_open"] as? Int ?? 0) != 0 { failures.append("manual_stop_left_open_connection") }
        if cap.liveClientConnected { failures.append("manual_stop_left_client") }
        _ = DiagnosticExport.write(toDir: dirMan, reason: "manual_stop_self_test")
        if !FileManager.default.fileExists(atPath: URL(fileURLWithPath: dirMan).appendingPathComponent("diagnostic_export.json").path) {
            failures.append("diagnostic_missing_after_manual_stop")
        }
        // Exit-style finalize must also avoid END_ALL
        cap.resetForIsolatedSelfTest()
        cap.configureTransport(host: "127.0.0.1", port: sink2.port, timeout: 2, sessionId: "sess-v9-exit")
        let dirExit = bindBudget(cap, sessionId: "sess-v9-exit", limitS: 15)
        let ring3 = MemoryPCMRing(source: .systemAudio, maxSeconds: 30)
        try? cap.beginSyntheticSession(
            rings: [ring3], clock: UnifiedClock(), sessionId: "sess-v9-exit",
            sourceLabels: [CaptureSource.systemAudio.rawValue: "synthetic-system"],
            silenceHoldS: 0.3, maxUtteranceS: 8
        )
        _ = cap.finalizeForAppExit()
        Thread.sleep(forTimeInterval: 0.15)
        let exitSink = sink2.snapshot()
        if (exitSink["end_all"] as? Int ?? 0) != 0 { failures.append("end_all_on_app_exit_finalize") }
        if cap.liveClientConnected { failures.append("exit_left_client") }
        if cap.status == .running { failures.append("exit_left_running") }
        _ = DiagnosticExport.write(toDir: dirExit, reason: "app_exit")
        if !FileManager.default.fileExists(atPath: URL(fileURLWithPath: dirExit).appendingPathComponent("diagnostic_export.json").path) {
            failures.append("diagnostic_missing_after_exit")
        }
        note("manual_and_exit", ["manual": man, "sink_manual": sink2s, "sink_after_exit": exitSink])

        // --- 6. stop / quit received while start is in .starting (production beginSyntheticSession) ---
        cap.resetForIsolatedSelfTest()
        let sink3 = MockLiveSink()
        do { try sink3.start() } catch {
            failures.append("start_in_progress_sink_failed:\(error)")
        }
        cap.configureTransport(host: "127.0.0.1", port: sink3.port, timeout: 2, sessionId: "sess-v9-stop-during-start")
        _ = bindBudget(cap, sessionId: "sess-v9-stop-during-start", limitS: 15)
        let hold = DispatchSemaphore(value: 0)
        cap.startHoldForTest = hold
        var midStartResult: StartRequestResult = .failed("not_started")
        let gStart = DispatchGroup()
        gStart.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            midStartResult = cap.requestStartSyntheticForTest(sessionId: "sess-v9-stop-during-start")
            gStart.leave()
        }
        var spins = 0
        while cap.status != .starting && spins < 100 {
            Thread.sleep(forTimeInterval: 0.02)
            spins += 1
        }
        if cap.status != .starting { failures.append("did_not_observe_starting_before_stop:\(cap.status.rawValue)") }
        if cap.firstSuccessfulStartAt != nil { failures.append("first_success_set_before_start_finished") }
        let stopMid = cap.finishCaptureSession(reason: "stop_during_start", sendEndAll: false)
        hold.signal()
        _ = gStart.wait(timeout: .now() + 3)
        cap.startHoldForTest = nil
        Thread.sleep(forTimeInterval: 0.15)
        let sink3s = sink3.snapshot()
        if case .started = midStartResult { failures.append("in_progress_start_reported_started_after_stop") }
        if cap.status == .running || cap.status == .starting { failures.append("stop_during_start_left_active:\(cap.status.rawValue)") }
        if cap.firstSuccessfulStartAt != nil { failures.append("stop_during_start_set_first_success") }
        if cap.liveClientConnected { failures.append("stop_during_start_left_client") }
        if cap.pumpStarted { failures.append("stop_during_start_left_pump") }
        if (sink3s["currently_open"] as? Int ?? 0) != 0 { failures.append("stop_during_start_left_open_connection") }
        if (sink3s["end_all"] as? Int ?? 0) != 0 { failures.append("stop_during_start_sent_end_all") }
        note("stop_during_start", ["result": String(describing: midStartResult), "status": cap.status.rawValue, "sink": sink3s, "stop": stopMid])
        sink3.stop()

        cap.resetForIsolatedSelfTest()
        let sink3b = MockLiveSink()
        do { try sink3b.start() } catch {
            failures.append("quit_during_start_sink_failed:\(error)")
        }
        cap.configureTransport(host: "127.0.0.1", port: sink3b.port, timeout: 2, sessionId: "sess-v9-quit-during-start")
        _ = bindBudget(cap, sessionId: "sess-v9-quit-during-start", limitS: 15)
        let hold2 = DispatchSemaphore(value: 0)
        cap.startHoldForTest = hold2
        var quitStartResult: StartRequestResult = .failed("not_started")
        let gQuit = DispatchGroup()
        gQuit.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            quitStartResult = cap.requestStartSyntheticForTest(sessionId: "sess-v9-quit-during-start")
            gQuit.leave()
        }
        spins = 0
        while cap.status != .starting && spins < 100 {
            Thread.sleep(forTimeInterval: 0.02)
            spins += 1
        }
        _ = cap.finalizeForAppExit()
        hold2.signal()
        _ = gQuit.wait(timeout: .now() + 3)
        cap.startHoldForTest = nil
        Thread.sleep(forTimeInterval: 0.15)
        let sink3bs = sink3b.snapshot()
        if case .started = quitStartResult { failures.append("in_progress_start_reported_started_after_quit") }
        if cap.status == .running || cap.status == .starting { failures.append("quit_during_start_left_active:\(cap.status.rawValue)") }
        if cap.firstSuccessfulStartAt != nil { failures.append("quit_during_start_set_first_success") }
        if cap.liveClientConnected { failures.append("quit_during_start_left_client") }
        if (sink3bs["currently_open"] as? Int ?? 0) != 0 { failures.append("quit_during_start_left_open_connection") }
        if (sink3bs["end_all"] as? Int ?? 0) != 0 { failures.append("quit_during_start_sent_end_all") }
        note("quit_during_start", ["result": String(describing: quitStartResult), "status": cap.status.rawValue, "sink": sink3bs])
        sink3b.stop()

        // --- 7. device-stage failure (production performStart catch, no AV/SCK) ---
        cap.resetForIsolatedSelfTest()
        let sink4 = MockLiveSink()
        do { try sink4.start() } catch {
            failures.append("device_fail_sink_failed:\(error)")
        }
        cap.configureTransport(host: "127.0.0.1", port: sink4.port, timeout: 2, sessionId: "sess-v9-device-stage-fail")
        let dirDevFail = bindBudget(cap, sessionId: "sess-v9-device-stage-fail", limitS: 15)
        let devFail = cap.failDuringDeviceStageForTest(mode: .systemOnly)
        Thread.sleep(forTimeInterval: 0.15)
        let sink4s = sink4.snapshot()
        if case .started = devFail { failures.append("device_stage_failure_reported_started") }
        if cap.status != .failed { failures.append("device_stage_status_not_failed:\(cap.status.rawValue)") }
        if cap.liveClientConnected { failures.append("device_stage_failure_left_client") }
        if cap.deviceApiEntered { failures.append("device_stage_failure_left_deviceApiEntered") }
        if cap.pumpStarted { failures.append("device_stage_failure_left_pump") }
        if cap.firstSuccessfulStartAt != nil { failures.append("device_stage_failure_set_first_success") }
        if (sink4s["currently_open"] as? Int ?? 0) != 0 { failures.append("device_stage_failure_left_open_connection") }
        let life = cap.lifecycleLog.map { ($0["step"] as? String) ?? "" }
        if !life.contains("device_api_failed") { failures.append("device_api_failed_not_in_lifecycle") }
        if !life.contains("device_api_injected_begin") { failures.append("device_api_injected_begin_missing") }
        if life.contains("device_api_system_begin") || life.contains("device_api_nearend_begin") {
            failures.append("real_device_api_begin_logged_in_injected_failure")
        }
        note("device_stage_failure", ["result": String(describing: devFail), "status": cap.status.rawValue, "sink": sink4s, "lifecycle_steps": life])
        _ = DiagnosticExport.write(toDir: dirDevFail, reason: "start_failed_device_stage")
        if !FileManager.default.fileExists(atPath: URL(fileURLWithPath: dirDevFail).appendingPathComponent("diagnostic_export.json").path) {
            failures.append("diagnostic_missing_after_device_stage_failure")
        }
        sink4.stop()

        // --- 8. session total budget survives stop / unclean process restart; new dir only for new allowance ---
        cap.resetForIsolatedSelfTest()
        let sinkB = MockLiveSink()
        do { try sinkB.start() } catch {
            failures.append("budget_restart_sink_failed:\(error)")
        }
        let sidB = "sess-v11-budget-restart"
        cap.configureTransport(host: "127.0.0.1", port: sinkB.port, timeout: 2, sessionId: sidB)
        let dirB = bindBudget(cap, sessionId: sidB, limitS: 2.0)
        let ringB = MemoryPCMRing(source: .systemAudio, maxSeconds: 30)
        do {
            try cap.beginSyntheticSession(
                rings: [ringB], clock: UnifiedClock(), sessionId: sidB,
                sourceLabels: [CaptureSource.systemAudio.rawValue: "synthetic-system"],
                silenceHoldS: 0.3, maxUtteranceS: 8
            )
        } catch {
            failures.append("budget_restart_start_failed:\(error)")
        }
        Thread.sleep(forTimeInterval: 0.2)
        let budgetFile = URL(fileURLWithPath: dirB).appendingPathComponent(SessionBudget.fileName)
        if !FileManager.default.fileExists(atPath: budgetFile.path) {
            failures.append("session_budget_json_missing_after_start")
        }
        // Simulate unclean process death: drop in-memory state without noteRunEnded.
        cap.resetForIsolatedSelfTest()
        backdateOpenRun(inDir: dirB, secondsAgo: 2.2)
        cap.configureTransport(host: "127.0.0.1", port: sinkB.port, timeout: 2, sessionId: sidB)
        if let bindErr = cap.configureSessionBudget(exportDir: dirB, sessionId: sidB, limitS: 2.0) {
            failures.append("budget_rebind_failed:\(bindErr)")
        }
        if !cap.sessionBudget.loadedFromDisk { failures.append("process_restart_budget_not_loaded_from_disk") }
        if cap.firstSuccessfulStartAt == nil { failures.append("process_restart_did_not_restore_first_success") }
        let restartStart = cap.requestStartSyntheticForTest(sessionId: sidB)
        if case .refusedBudgetExhausted = restartStart {
            // required boundary: restart must not grant a new 2s
        } else {
            failures.append("process_restart_did_not_refuse_exhausted:\(String(describing: restartStart))")
        }
        note("process_restart_budget", ["result": String(describing: restartStart), "loaded": cap.sessionBudget.loadedFromDisk])

        // Explicit new session prep (new export dir, no budget file) may start a new allowance.
        cap.resetForIsolatedSelfTest()
        cap.configureTransport(host: "127.0.0.1", port: sinkB.port, timeout: 2, sessionId: "sess-v11-budget-new")
        _ = bindBudget(cap, sessionId: "sess-v11-budget-new", limitS: 2.0)
        let newStart = cap.requestStartSyntheticForTest(sessionId: "sess-v11-budget-new")
        if case .started = newStart {
            _ = cap.finishCaptureSession(reason: "new_session_prep_stop", sendEndAll: false)
        } else {
            failures.append("new_prepared_dir_did_not_allow_start:\(String(describing: newStart))")
        }
        note("new_session_prep", ["result": String(describing: newStart)])

        // Same directory, different session id must be refused.
        cap.resetForIsolatedSelfTest()
        cap.configureTransport(host: "127.0.0.1", port: sinkB.port, timeout: 2, sessionId: "sess-v11-mismatch")
        let mis = cap.configureSessionBudget(exportDir: dirB, sessionId: "sess-v11-mismatch", limitS: 2.0)
        if mis == nil { failures.append("same_dir_different_session_bind_should_error") }
        let misStart = cap.requestStartSyntheticForTest(sessionId: "sess-v11-mismatch")
        if case .refusedNoSessionPrep = misStart {
            // expected
        } else {
            failures.append("same_dir_different_session_not_refused:\(String(describing: misStart))")
        }
        note("session_mismatch", ["bind_error": mis ?? "", "result": String(describing: misStart)])

        // No export-dir: fail closed.
        cap.resetForIsolatedSelfTest()
        cap.configureTransport(host: "127.0.0.1", port: sinkB.port, timeout: 2, sessionId: "sess-v11-no-dir")
        let emptyStart = cap.requestStartSyntheticForTest(sessionId: "sess-v11-no-dir")
        if case .refusedNoSessionPrep = emptyStart {
            // expected
        } else {
            failures.append("empty_export_dir_not_refused:\(String(describing: emptyStart))")
        }
        note("no_export_dir", ["result": String(describing: emptyStart)])

        // Manual stop then rebind same dir: consumed time kept, not a silent reset.
        cap.resetForIsolatedSelfTest()
        let sinkC = MockLiveSink()
        do { try sinkC.start() } catch {
            failures.append("manual_budget_sink_failed:\(error)")
        }
        let sidC = "sess-v11-manual-budget"
        cap.configureTransport(host: "127.0.0.1", port: sinkC.port, timeout: 2, sessionId: sidC)
        let dirC = bindBudget(cap, sessionId: sidC, limitS: 5.0)
        let ringC = MemoryPCMRing(source: .systemAudio, maxSeconds: 30)
        do {
            try cap.beginSyntheticSession(
                rings: [ringC], clock: UnifiedClock(), sessionId: sidC,
                sourceLabels: [CaptureSource.systemAudio.rawValue: "synthetic-system"],
                silenceHoldS: 0.3, maxUtteranceS: 8
            )
        } catch {
            failures.append("manual_budget_start_failed:\(error)")
        }
        Thread.sleep(forTimeInterval: 0.4)
        _ = cap.finishCaptureSession(reason: "manual_stop_budget", sendEndAll: false)
        _ = DiagnosticExport.write(toDir: dirC, reason: "manual_stop")
        cap.resetForIsolatedSelfTest()
        _ = cap.configureSessionBudget(exportDir: dirC, sessionId: sidC, limitS: 5.0)
        let remAfterManual = cap.sessionBudget.remainingSeconds() ?? 99
        if remAfterManual > 4.9 { failures.append("budget_reset_after_manual_stop_and_rebind:\(remAfterManual)") }
        if remAfterManual <= 0 { failures.append("manual_budget_unexpectedly_exhausted:\(remAfterManual)") }
        cap.configureTransport(host: "127.0.0.1", port: sinkC.port, timeout: 2, sessionId: sidC)
        let again = cap.requestStartSyntheticForTest(sessionId: sidC)
        if case .started = again {
            _ = cap.finishCaptureSession(reason: "manual_budget_second_stop", sendEndAll: false)
        } else {
            failures.append("same_session_remaining_budget_should_allow_start:\(String(describing: again))")
        }
        note("manual_stop_budget_kept", ["remaining_after_rebind": remAfterManual, "second_start": String(describing: again)])
        sinkC.stop()
        sinkB.stop()

        // --- 9. measured zero vs unknown_not_observed ---
        cap.resetForIsolatedSelfTest()
        let dirU = bindBudget(cap, sessionId: "sess-v11-unknown-diag", limitS: 5)
        let recUnknown = DiagnosticExport.write(toDir: dirU, reason: "never_started")
        let obsU = recUnknown["observation"] as? [String: String] ?? [:]
        if obsU["callback_samples_appended_observation"] != "unknown_not_observed" {
            failures.append("unstarted_callback_should_be_unknown_not_observed")
        }
        if obsU["pump_samples_sent_observation"] != "unknown_not_observed" {
            failures.append("unstarted_pump_should_be_unknown_not_observed")
        }
        if obsU["transport_samples_sent_observation"] != "unknown_not_observed" {
            failures.append("unstarted_transport_should_be_unknown_not_observed")
        }
        let sinkM = MockLiveSink()
        do { try sinkM.start() } catch {
            failures.append("diag_measured_sink_failed:\(error)")
        }
        cap.configureTransport(host: "127.0.0.1", port: sinkM.port, timeout: 2, sessionId: "sess-v11-unknown-diag")
        _ = cap.configureSessionBudget(exportDir: dirU, sessionId: "sess-v11-unknown-diag", limitS: 5)
        let ringM = MemoryPCMRing(source: .systemAudio, maxSeconds: 30)
        do {
            try cap.beginSyntheticSession(
                rings: [ringM], clock: UnifiedClock(), sessionId: "sess-v11-unknown-diag",
                sourceLabels: [CaptureSource.systemAudio.rawValue: "synthetic-system"],
                silenceHoldS: 0.3, maxUtteranceS: 8
            )
            let toneM = InMemoryTone.sine(seconds: 0.1, hz: 440)
            let tM = UnifiedClock().nowHostNs()
            cap.appendFromCaptureCallback(into: ringM, samples: toneM, relTimeS: 0, hostTimeNs: tM, tGenerateHostNs: tM)
            Thread.sleep(forTimeInterval: 0.3)
        } catch {
            failures.append("diag_measured_start_failed:\(error)")
        }
        let recMeasured = DiagnosticExport.write(toDir: dirU, reason: "after_synthetic_pump")
        let obsM = recMeasured["observation"] as? [String: String] ?? [:]
        if obsM["pump_samples_sent_observation"] != "measured" {
            failures.append("after_pump_should_be_measured_even_if_counts_are_zero_or_nonzero")
        }
        if obsM["callback_samples_appended_observation"] != "measured" {
            failures.append("after_pump_callback_should_be_measured")
        }
        let jsonl = URL(fileURLWithPath: dirU).appendingPathComponent("diagnostic_snapshots.jsonl")
        if let txt = try? String(contentsOf: jsonl, encoding: .utf8) {
            if txt.split(separator: "\n").filter({ !$0.isEmpty }).count < 2 {
                failures.append("diagnostic_jsonl_did_not_append_both_snapshots")
            }
        } else {
            failures.append("diagnostic_jsonl_missing")
        }
        _ = cap.finishCaptureSession(reason: "diag_measured_stop", sendEndAll: false)
        note("zero_vs_unknown", ["unknown": obsU, "measured": obsM])
        sinkM.stop()

        // v15 non-device stability cases (transport persist, late append, empty-final display, configurable limits).
        cap.resetForIsolatedSelfTest()
        cap.configureTransport(host: "127.0.0.1", port: sink.port, timeout: 2, sessionId: "sess-v15-stability")
        let stab = StabilitySelfTest.run(cap: cap, sinkPort: sink.port)
        failures.append(contentsOf: stab.failures)
        steps.append(contentsOf: stab.steps)
        note("v15_stability", ["ok": stab.failures.isEmpty, "n_failures": stab.failures.count, "n_steps": stab.steps.count])

        let shut = ShutdownPersistSelfTest.run()
        failures.append(contentsOf: shut.failures)
        steps.append(["step": "v16_shutdown_persist", "ok": shut.ok, "failures": shut.failures, "detail": shut.steps])
        note("v16_shutdown_persist", ["ok": shut.ok, "n_failures": shut.failures.count, "n_steps": shut.steps.count, "coverage": "file persist + quit policy; not real worker e2e and not device"])

        let ui = FinalUIPolicySelfTest.run()
        failures.append(contentsOf: ui.failures)
        steps.append(["step": "v17_final_ui_policy", "ok": ui.ok, "failures": ui.failures, "detail": ui.steps])
        note("v17_final_ui_policy", ["ok": ui.ok, "n_failures": ui.failures.count, "n_steps": ui.steps.count, "coverage": "default manual stop, explicit limit arming, save completeness, exit prompt policy, empty-final data; not a visual GUI observation and not a device test"])

        // Device start must still be blocked by interlock (this process never sets the env).
        cap.resetForIsolatedSelfTest()
        _ = bindBudget(cap, sessionId: "sess-v11-interlock", limitS: 15)
        let dev = cap.requestStart(mode: .systemOnly)
        if case .started = dev { failures.append("device_start_accepted_without_interlock") }
        if cap.deviceApiEntered { failures.append("interlock_bypass_device_api") }
        note("interlock_still_blocks_devices", ["result": String(describing: dev)])

        let ok = failures.isEmpty
        let extra: [String: Any] = [
            "sink_final": sink.snapshot(),
            "pipeline": cap.pipelineSnapshot(),
            "device_api_entered": cap.deviceApiEntered,
            "interlock_allowed": CapturePath.captureAllowedByInterlock,
            "tone_samples_generated": tone.count,
            "sink_kind": "mock_live_sink_not_real_worker",
            "real_worker_started": false,
            "uses_production_capture_path": true,
            "note": "Synthetic in-memory only. No microphone, system-audio device, playback, or PCM files. Mock sink results are not a real worker ingress test. Session budget process-restart is simulated by memory reset plus session_budget.json reload, not a real App relaunch with devices."
        ]
        return result(ok, failures, steps, extra: extra)
    }

    private static func result(_ ok: Bool, _ failures: [String], _ steps: [[String: Any]], extra: [String: Any]) -> [String: Any] {
        var rec: [String: Any] = [
            "ok": ok,
            "failures": failures,
            "steps": steps,
            "cst": CapturePath.cstNow(),
            "kind": "pipeline_self_test_non_device",
            "real_system_audio_tested": false,
            "real_nearend_mic_tested": false,
            "aec_tested": false,
            "dual_path_tested": false,
            "latency_tested": false,
            "long_run_tested": false
        ]
        for (k, v) in extra { rec[k] = v }
        return rec
    }
}
