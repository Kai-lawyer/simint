import Foundation

enum ShutdownPersistSelfTest {
    static func run() -> (ok: Bool, failures: [String], steps: [String]) {
        var failures: [String] = []
        var steps: [String] = ["v16_shutdown_persist"]
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("simint-v16-persist-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Manual stop persist, including an empty final, is written immediately (no worker `done` required).
        let dir1 = root.appendingPathComponent("stop", isDirectory: true).path
        let rows1: [[String: Any]] = [
            ["time_cst": "2026-11-24 19:57:31 CST", "source": "nearend-mic", "source_label": "近端麦克风", "event_id": "u10", "revision": 1, "state": "final", "original": "OK，可以了，谢谢，拜拜。", "translation": "OK，可以了，谢谢，拜拜。", "mt_to": "zh", "segment_reason": "silence"],
            ["time_cst": "2026-11-24 19:57:35 CST", "source": "nearend-mic", "source_label": "近端麦克风", "event_id": "u12", "revision": 1, "state": "final", "original": "", "translation": "", "mt_to": "", "segment_reason": "stop_flush"]
        ]
        let r1 = SessionTextPersist.write(dir: dir1, reason: "manual_stop", rows: rows1, cst: "2026-11-24 19:57:35 CST")
        if !r1.ok { failures.append("manual_stop_persist_failed:\(r1.error)") }
        if r1.nRows != 2 || r1.nFinals != 2 { failures.append("manual_stop_counts") }
        let t1 = (try? String(contentsOfFile: r1.txtPath, encoding: .utf8)) ?? ""
        if !t1.contains("OK，可以了，谢谢，拜拜。") { failures.append("manual_stop_missing_last_visible") }
        if !t1.contains("u12") { failures.append("manual_stop_missing_empty_final_row") }
        steps.append("manual_stop_persist_ok=\(r1.ok)")

        // 2. Late final after the first persist rewrites the same files (idempotent, no duplicate session).
        var rows2 = rows1
        rows2.append(["time_cst": "2026-11-24 19:57:35 CST", "source": "system-audio", "source_label": "系统音频", "event_id": "u08", "revision": 1, "state": "final", "original": "I don't know.", "translation": "我不知道。", "mt_to": "zh", "segment_reason": "stop_flush"])
        let r2 = SessionTextPersist.write(dir: dir1, reason: "late_final", rows: rows2, cst: "2026-11-24 19:57:35 CST")
        if !r2.ok { failures.append("late_final_persist_failed:\(r2.error)") }
        let t2 = (try? String(contentsOfFile: r2.txtPath, encoding: .utf8)) ?? ""
        if !t2.contains("I don't know.") || !t2.contains("我不知道。") { failures.append("late_final_not_appended") }
        let rec2 = (try? String(contentsOfFile: r2.recordPath, encoding: .utf8)) ?? ""
        if !rec2.contains("late_final") { failures.append("late_final_record_reason") }
        if r2.jsonlPath != r1.jsonlPath { failures.append("late_final_should_reuse_paths") }
        steps.append("late_final_persist_ok=\(r2.ok)")

        // 3. Repeated persist (double stop) is idempotent: same paths, same content length stable on third write with same rows.
        let r3a = SessionTextPersist.write(dir: dir1, reason: "manual_stop", rows: rows2, cst: "2026-11-24 19:57:36 CST")
        let r3b = SessionTextPersist.write(dir: dir1, reason: "manual_stop", rows: rows2, cst: "2026-11-24 19:57:36 CST")
        let a = (try? String(contentsOfFile: r3a.txtPath, encoding: .utf8)) ?? ""
        let b = (try? String(contentsOfFile: r3b.txtPath, encoding: .utf8)) ?? ""
        if a != b { failures.append("repeated_stop_not_idempotent") }
        steps.append("repeated_stop_idempotent")

        // 4. Save failure is recorded, not silently dropped.
        let fileAsDir = root.appendingPathComponent("not-a-dir").path
        fm.createFile(atPath: fileAsDir, contents: Data("x".utf8))
        let rFail = SessionTextPersist.write(dir: fileAsDir, reason: "manual_stop", rows: rows1, cst: "2026-11-24 19:57:35 CST")
        if rFail.ok { failures.append("save_failure_incorrectly_ok") }
        if rFail.error.isEmpty { failures.append("save_failure_missing_error") }
        steps.append("save_failure_diagnosable=\(!rFail.ok)")

        // 5. Quit policy: wait only when persist is armed, worker done has not arrived, and grace > 0.
        if SessionTextPersist.shouldWaitForTail(armed: true, doneReceived: false, graceS: 8) != true {
            failures.append("grace_should_wait")
        }
        if SessionTextPersist.shouldWaitForTail(armed: true, doneReceived: true, graceS: 8) != false {
            failures.append("grace_should_not_wait_after_done")
        }
        if SessionTextPersist.shouldWaitForTail(armed: false, doneReceived: false, graceS: 8) != false {
            failures.append("grace_should_not_wait_if_not_armed")
        }
        if SessionTextPersist.shouldWaitForTail(armed: true, doneReceived: false, graceS: 0) != false {
            failures.append("grace_zero_must_not_block_selftest")
        }
        steps.append("quit_grace_policy_ok")

        // 6. Empty export dir is a diagnosable failure.
        let rEmpty = SessionTextPersist.write(dir: "", reason: "manual_stop", rows: rows1, cst: "2026-11-24 19:57:35 CST")
        if rEmpty.ok || rEmpty.error != "empty_export_dir" { failures.append("empty_dir_not_diagnosed") }

        // 7. persist_record.json write failure must propagate; must not report overall success.
        let recRoot = root.appendingPathComponent("record-fail", isDirectory: true)
        try? fm.createDirectory(at: recRoot, withIntermediateDirectories: true)
        try? fm.createDirectory(at: recRoot.appendingPathComponent("persist_record.json"), withIntermediateDirectories: true)
        let rRec = SessionTextPersist.write(dir: recRoot.path, reason: "manual_stop", rows: rows1, cst: "2026-11-24 19:57:35 CST")
        if rRec.ok { failures.append("record_write_failure_incorrectly_ok") }
        if !rRec.error.contains("record_write_failed") { failures.append("record_write_failure_not_propagated:\(rRec.error)") }
        steps.append("record_write_failure_propagated=\(!rRec.ok)")

        return (failures.isEmpty, failures, steps)
    }
}
