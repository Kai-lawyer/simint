import Foundation

/// v15 non-device stability cases. No AV/SCK, no playback, no PCM files, no live worker.
enum StabilitySelfTest {
    struct Outcome {
        var failures: [String]
        var steps: [[String: Any]]
    }

    static func run(cap: CapturePath, sinkPort: UInt16) -> Outcome {
        var failures: [String] = []
        var steps: [[String: Any]] = []
        func note(_ name: String, _ rec: [String: Any] = [:]) {
            var r = rec
            r["step"] = name
            r["cst"] = CapturePath.cstNow()
            steps.append(r)
        }

        flagTruth(&failures, note: note)
        emptyFinalDisplay(&failures, note: note)
        configurableLimits(cap, &failures, note: note)
        transportPersistAndLateAppend(cap, sinkPort: sinkPort, &failures, note: note)
        ingestStopExcludesFlushWait(cap, sinkPort: sinkPort, &failures, note: note)
        restartAfterStop(cap, sinkPort: sinkPort, &failures, note: note)

        return Outcome(failures: failures, steps: steps)
    }

    private static func flagTruth(_ failures: inout [String], note: (String, [String: Any]) -> Void) {
        let cases: [(Bool, Int, Bool, String)] = [
            (false, 240640, false, "synthetic_system_samples_must_not_forge_real_flag"),
            (false, 0, false, "no_device_no_samples"),
            (true, 0, false, "device_without_samples_is_not_real_tested"),
            (true, 1600, true, "device_plus_samples_is_real_tested")
        ]
        for (device, samples, expected, name) in cases {
            let got = DiagnosticFlags.realSourceTested(deviceApiEnteredThisSession: device, sourceSamples: samples)
            if got != expected { failures.append("diagnostic_flag_\(name): got \(got)") }
        }
        note("diagnostic_flag_truth", ["n_cases": cases.count])
    }

    private static func emptyFinalDisplay(_ failures: inout [String], note: (String, [String: Any]) -> Void) {
        func utt(_ id: String, asr: String, mt: String) -> Utterance {
            Utterance(eventId: id, revision: 1, state: "final", source: "system-audio", sourceLabel: "系统音频", asr: asr, mt: mt, mtTo: "zh", kind: "final")
        }
        let valid = utt("system-audio-u01", asr: "This is a fixed English test sentence.", mt: "这是一句固定英文测试句。")
        let empty = utt("system-audio-u02", asr: "", mt: "   ")
        let later = utt("nearend-mic-u02", asr: "这是近端麦克风测试。", mt: "This is a near-end microphone test.")
        if SubtitleDisplay.hasVisibleCaption(asr: "", mt: "  ") { failures.append("empty_final_marked_visible") }
        if !SubtitleDisplay.hasVisibleCaption(asr: valid.asr, mt: valid.mt) { failures.append("valid_caption_not_visible") }
        let afterEmpty = SubtitleDisplay.lastVisible(in: [valid, empty])
        if afterEmpty?.eventId != "system-audio-u01" { failures.append("empty_final_cleared_last_valid:\(afterEmpty?.eventId ?? "nil")") }
        let afterLater = SubtitleDisplay.lastVisible(in: [valid, empty, later])
        if afterLater?.eventId != "nearend-mic-u02" { failures.append("later_valid_not_selected:\(afterLater?.eventId ?? "nil")") }
        if SubtitleDisplay.lastVisible(in: [empty]) != nil { failures.append("only_empty_should_have_no_float_caption") }
        note("empty_final_display", ["kept": afterEmpty?.eventId ?? "", "later": afterLater?.eventId ?? ""])
    }

    private static func configurableLimits(_ cap: CapturePath, _ failures: inout [String], note: (String, [String: Any]) -> Void) {
        // Verify 30/60/120 can be configured. Do not wait those durations and do not bake 15 as a product cap.
        var rec: [String: Any] = [:]
        for limit in [30.0, 60.0, 120.0] {
            cap.resetForIsolatedSelfTest()
            let sid = "sess-v15-limit-\(Int(limit))"
            _ = PipelineSelfTest.bindBudget(cap, sessionId: sid, limitS: limit)
            let snap = cap.sessionBudget.snapshot()
            let stored = snap["limit_s"] as? Double ?? -1
            if abs(stored - limit) > 0.0001 { failures.append("limit_not_stored_\(Int(limit)):\(stored)") }
            if let rem = cap.sessionBudget.remainingSeconds() {
                if abs(rem - limit) > 0.05 { failures.append("remaining_not_near_limit_\(Int(limit)):\(rem)") }
            } else {
                failures.append("remaining_missing_\(Int(limit))")
            }
            rec["limit_\(Int(limit))"] = stored
        }
        // Explicit 15 remains a valid short-test override, not a hidden default of a new unbound budget.
        cap.resetForIsolatedSelfTest()
        let unbound = cap.sessionBudget.snapshot()["limit_s"] as? Double ?? -1
        if abs(unbound - 30) > 0.0001 { failures.append("unbound_fallback_is_not_30:\(unbound)") }
        rec["unbound_fallback"] = unbound
        note("configurable_limits_30_60_120", rec)
    }

    private static func startSynthetic(_ cap: CapturePath, sessionId: String, sinkPort: UInt16) -> MemoryPCMRing? {
        cap.resetForIsolatedSelfTest()
        cap.configureTransport(host: "127.0.0.1", port: sinkPort, timeout: 2, sessionId: sessionId)
        _ = PipelineSelfTest.bindBudget(cap, sessionId: sessionId, limitS: 30)
        let clock = UnifiedClock()
        let ring = MemoryPCMRing(source: .systemAudio, maxSeconds: 30)
        do {
            try cap.beginSyntheticSession(
                rings: [ring],
                clock: clock,
                sessionId: sessionId,
                sourceLabels: [CaptureSource.systemAudio.rawValue: "synthetic-system"],
                silenceHoldS: 0.3,
                maxUtteranceS: 8
            )
        } catch {
            return nil
        }
        return ring
    }

    private static func transportPersistAndLateAppend(_ cap: CapturePath, sinkPort: UInt16, _ failures: inout [String], note: (String, [String: Any]) -> Void) {
        let sid = "sess-v15-transport-persist"
        guard let ring = startSynthetic(cap, sessionId: sid, sinkPort: sinkPort) else {
            failures.append("transport_persist_synthetic_start_failed")
            note("transport_persist", ["started": false])
            return
        }
        if cap.deviceApiEntered || cap.deviceApiEnteredThisSession {
            failures.append("synthetic_marked_device_api")
        }
        let tone = InMemoryTone.selfTestPattern()
        let t0 = UnifiedClock().nowHostNs()
        cap.appendFromCaptureCallback(into: ring, samples: tone, relTimeS: 0, hostTimeNs: t0, tGenerateHostNs: t0, utteranceId: "utt-v15-persist")
        cap.appendFromCaptureCallback(into: ring, samples: [], relTimeS: 0.01, hostTimeNs: t0, tGenerateHostNs: t0, utteranceId: "utt-v15-empty")
        PCMConvert.noteInMemoryPassthrough(sampleCount: tone.count)
        Thread.sleep(forTimeInterval: 0.5)
        _ = cap.finishCaptureSession(reason: "v15_transport_persist", sendEndAll: false)
        Thread.sleep(forTimeInterval: 0.15)

        let snap = cap.pipelineSnapshot()
        let transport = snap["transport_samples_sent"] as? Int ?? 0
        let persisted = snap["transport_persisted_this_session"] as? Bool ?? false
        let liveGone = cap.liveClient == nil
        if !liveGone { failures.append("live_client_still_present_after_finish") }
        if !persisted { failures.append("transport_not_marked_persisted") }
        if transport <= 0 { failures.append("post_stop_transport_was_zero_or_missing:\(transport)") }

        let appendedBeforeLate = snap["callback_samples_appended"] as? Int ?? 0
        let lateTone = InMemoryTone.sine(seconds: 0.1, hz: 330)
        let t1 = UnifiedClock().nowHostNs()
        cap.appendFromCaptureCallback(into: ring, samples: lateTone, relTimeS: 1.0, hostTimeNs: t1, tGenerateHostNs: t1, utteranceId: "utt-v15-late")
        let afterLate = cap.pipelineSnapshot()
        let ignored = afterLate["late_callback_samples_ignored"] as? Int ?? 0
        let appendedAfter = afterLate["callback_samples_appended"] as? Int ?? 0
        if ignored < lateTone.count { failures.append("late_callback_not_ignored:\(ignored)") }
        if appendedAfter != appendedBeforeLate { failures.append("late_callback_appended_into_ring:\(appendedAfter)") }

        let rec = DiagnosticExport.record(reason: "v15_synthetic_must_not_forge_real_flags")
        let realSys = rec["real_system_audio_tested"] as? Bool ?? true
        let realNear = rec["real_nearend_mic_tested"] as? Bool ?? true
        if realSys { failures.append("synthetic_forged_real_system_audio_tested") }
        if realNear { failures.append("synthetic_forged_real_nearend_mic_tested") }
        let sysSamples = rec["system_audio_samples_this_session"] as? Int ?? 0
        if sysSamples <= 0 { failures.append("synthetic_system_samples_missing_in_export") }

        note("transport_persist_and_late_append", [
            "transport_samples_sent": transport,
            "persisted": persisted,
            "live_client_nil": liveGone,
            "late_ignored": ignored,
            "real_system_audio_tested": realSys,
            "real_nearend_mic_tested": realNear,
            "system_audio_samples": sysSamples
        ])
    }

    private static func ingestStopExcludesFlushWait(_ cap: CapturePath, sinkPort: UInt16, _ failures: inout [String], note: (String, [String: Any]) -> Void) {
        let sid = "sess-v15-ingest-stop-clock"
        guard let ring = startSynthetic(cap, sessionId: sid, sinkPort: sinkPort) else {
            failures.append("ingest_clock_synthetic_start_failed")
            note("ingest_stop_clock", ["started": false])
            return
        }
        let tone = InMemoryTone.sine(seconds: 0.1, hz: 440)
        let t0 = UnifiedClock().nowHostNs()
        cap.appendFromCaptureCallback(into: ring, samples: tone, relTimeS: 0, hostTimeNs: t0, tGenerateHostNs: t0, utteranceId: "utt-v15-clock")
        Thread.sleep(forTimeInterval: 0.2)
        cap.stopIngestKeepingRings()
        let ingestAt = cap.ingestStoppedAt
        if ingestAt == nil { failures.append("ingest_stopped_at_missing") }
        Thread.sleep(forTimeInterval: 0.5)
        let wallBeforeFinish = Date()
        _ = cap.finishCaptureSession(reason: "v15_ingest_clock", sendEndAll: false)
        let snap = cap.sessionBudget.snapshot()
        let consumed = snap["consumed_running_s"] as? Double ?? -1
        guard let first = cap.firstSuccessfulStartAt, let ingestAt else {
            note("ingest_stop_clock", ["consumed": consumed])
            return
        }
        let ingestDur = max(0, ingestAt.timeIntervalSince(first))
        let wallIncludingWait = wallBeforeFinish.timeIntervalSince(first)
        // Post-ingest flush wait must not be billed as capture time. Do not treat a 0.125s leftover as the product issue.
        if consumed - ingestDur > 0.2 {
            failures.append("consumed_exceeds_ingest_duration: consumed=\(consumed) ingest=\(ingestDur)")
        }
        if wallIncludingWait - consumed < 0.3 {
            failures.append("consumed_appears_to_include_post_ingest_wait: consumed=\(consumed) wall=\(wallIncludingWait)")
        }
        note("ingest_stop_clock", [
            "consumed_running_s": consumed,
            "ingest_duration_s": ingestDur,
            "wall_including_wait_s": wallIncludingWait
        ])
    }

    private static func restartAfterStop(_ cap: CapturePath, sinkPort: UInt16, _ failures: inout [String], note: (String, [String: Any]) -> Void) {
        let sid1 = "sess-v15-restart-a"
        guard startSynthetic(cap, sessionId: sid1, sinkPort: sinkPort) != nil else {
            failures.append("restart_first_start_failed")
            note("restart_after_stop", ["started": false])
            return
        }
        _ = cap.finishCaptureSession(reason: "v15_restart_first", sendEndAll: false)
        cap.resetForIsolatedSelfTest()
        cap.configureTransport(host: "127.0.0.1", port: sinkPort, timeout: 2, sessionId: "sess-v15-restart-b")
        guard startSynthetic(cap, sessionId: "sess-v15-restart-b", sinkPort: sinkPort) != nil else {
            failures.append("restart_second_start_failed")
            note("restart_after_stop", ["second": false])
            return
        }
        if cap.status != .running { failures.append("restart_status_not_running:\(cap.status.rawValue)") }
        if cap.deviceApiEntered { failures.append("restart_device_api_entered") }
        _ = cap.finishCaptureSession(reason: "v15_restart_second", sendEndAll: false)
        note("restart_after_stop", ["status_after_second_start_was_running": true])
    }
}
