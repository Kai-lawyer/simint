import Foundation

/// Text-only diagnostic snapshots for every start/stop/exit path.
/// Distinguishes measured zero from not-observed/unknown. Never writes PCM or base64.
/// Real-device source flags. Synthetic rings or a mock sink must not set these (do not forge a field pass).
enum DiagnosticFlags {
    static func realSourceTested(deviceApiEnteredThisSession: Bool, sourceSamples: Int) -> Bool {
        deviceApiEnteredThisSession && sourceSamples > 0
    }
}

enum DiagnosticExport {
    static func observationState(deviceApiEntered: Bool, pumpStarted: Bool, liveClientPresent: Bool) -> [String: String] {
        let audioObserved = deviceApiEntered || pumpStarted
        let transportObserved = liveClientPresent
        func audio(_ key: String) -> (String, String) {
            (key, audioObserved ? "measured" : "unknown_not_observed")
        }
        func transport(_ key: String) -> (String, String) {
            (key, transportObserved ? "measured" : "unknown_not_observed")
        }
        var out: [String: String] = [
            "schema": "simint_diagnostic_observation_v1"
        ]
        for k in ["callback_invocations", "callback_samples_appended", "callback_empty", "convert_calls", "convert_output_samples", "convert_empty_output", "convert_errors", "pump_frames_sent", "pump_samples_sent", "pump_dropped", "pump_sends_after_stop", "pump_blocked_no_client"] {
            let pair = audio(k + "_observation")
            out[pair.0] = pair.1
        }
        for k in ["transport_frames_sent", "transport_samples_sent", "transport_send_failures", "transport_connected"] {
            let pair = transport(k + "_observation")
            out[pair.0] = pair.1
        }
        out["note"] = "measured includes genuine zeros after a pump or device-stage start. unknown_not_observed means that stage did not run, so a raw 0 is not proof of silence."
        return out
    }

    static func record(reason: String, extra: [String: Any] = [:]) -> [String: Any] {
        let cap = CapturePath.shared
        var snap = cap.pipelineSnapshot()
        let device = ((snap["device_api_entered"] as? Bool) ?? cap.deviceApiEntered)
            || ((snap["device_api_entered_this_session"] as? Bool) ?? cap.deviceApiEnteredThisSession)
        let pump = ((snap["pump_started"] as? Bool) ?? cap.pumpStarted)
            || ((snap["pump_started_this_session"] as? Bool) ?? cap.pumpStartedThisSession)
        let livePresent = cap.liveClient != nil || cap.transportObservedThisSession
        let obs = observationState(deviceApiEntered: device, pumpStarted: pump, liveClientPresent: livePresent)
        let by = (snap["callback_by_source"] as? [String: Int]) ?? [:]
        let sysSamples = by["system-audio"] ?? 0
        let nearSamples = by["nearend-mic"] ?? 0
        // Real-device flags require this-session device API plus nonempty source counts.
        // Synthetic rings or a mock sink must not set these flags (do not forge a field pass).
        let realSys = DiagnosticFlags.realSourceTested(deviceApiEnteredThisSession: device, sourceSamples: sysSamples)
        let realNear = DiagnosticFlags.realSourceTested(deviceApiEnteredThisSession: device, sourceSamples: nearSamples)
        var rec: [String: Any] = [
            "reason": reason,
            "cst": CapturePath.cstNow(),
            "pipeline": snap,
            "observation": obs,
            "lifecycle": cap.lifecycleLog,
            "budget": cap.sessionBudget.snapshot(),
            "errors": cap.lastError,
            "status": cap.status.rawValue,
            "device_api_entered": device,
            "pump_started": pump,
            "system_audio_samples_this_session": sysSamples,
            "nearend_samples_this_session": nearSamples,
            "real_system_audio_tested": realSys,
            "real_nearend_mic_tested": realNear,
            "note": "Text diagnostic only. No PCM or base64. Do not treat mock sink results as a real worker test. real_system_audio_tested / real_nearend_mic_tested are true only when this session entered the device API and that source had nonempty samples. Transport totals may be persisted after the client is closed and must not be read as a product or AEC pass."
        ]
        for (k, v) in extra { rec[k] = v }
        return rec
    }

    /// Writes the latest JSON and appends one JSONL line into the session export dir.
    @discardableResult
    static func write(toDir dir: String, reason: String, extra: [String: Any] = [:]) -> [String: Any] {
        var rec = record(reason: reason, extra: extra)
        rec["export_dir"] = dir
        guard !dir.isEmpty else {
            rec["write_ok"] = false
            rec["write_error"] = "empty_export_dir"
            return rec
        }
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: rec, options: [.prettyPrinted, .sortedKeys])
            let latest = URL(fileURLWithPath: dir).appendingPathComponent("diagnostic_export.json")
            try data.write(to: latest, options: .atomic)
            let lineData = try JSONSerialization.data(withJSONObject: rec, options: [.sortedKeys])
            let jsonl = URL(fileURLWithPath: dir).appendingPathComponent("diagnostic_snapshots.jsonl")
            if !FileManager.default.fileExists(atPath: jsonl.path) {
                FileManager.default.createFile(atPath: jsonl.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: jsonl)
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(lineData)
            handle.write(Data([0x0a]))
            rec["write_ok"] = true
            rec["latest_path"] = latest.path
            rec["jsonl_path"] = jsonl.path
        } catch {
            rec["write_ok"] = false
            rec["write_error"] = String(describing: error)
        }
        return rec
    }
}
