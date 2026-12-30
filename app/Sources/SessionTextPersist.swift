import Foundation

struct SessionTextPersistResult: Equatable {
    var ok: Bool
    var reason: String
    var cst: String
    var nRows: Int
    var nFinals: Int
    var error: String
    var recordPath: String
    var jsonlPath: String
    var txtPath: String
    var transcriptPath: String
}

enum SessionTextPersist {
    static let schema = "simint_session_text_persist_v1"

    /// Atomic text/count persist. No PCM. Rewrites of the same filenames are idempotent.
    static func write(dir: String, reason: String, rows: [[String: Any]], cst: String, extra: [String: Any] = [:]) -> SessionTextPersistResult {
        var result = SessionTextPersistResult(
            ok: false, reason: reason, cst: cst, nRows: rows.count,
            nFinals: rows.filter { ($0["state"] as? String) == "final" }.count,
            error: "", recordPath: "", jsonlPath: "", txtPath: "", transcriptPath: ""
        )
        let fm = FileManager.default
        if dir.isEmpty {
            result.error = "empty_export_dir"
            return result
        }
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            result.error = "mkdir_failed: \(error.localizedDescription)"
            return result
        }

        let jsonlURL = URL(fileURLWithPath: dir).appendingPathComponent("bilingual_export.jsonl")
        let txtURL = URL(fileURLWithPath: dir).appendingPathComponent("bilingual_export.txt")
        let trURL = URL(fileURLWithPath: dir).appendingPathComponent("session_transcript.txt")
        let recURL = URL(fileURLWithPath: dir).appendingPathComponent("persist_record.json")
        result.jsonlPath = jsonlURL.path
        result.txtPath = txtURL.path
        result.transcriptPath = trURL.path
        result.recordPath = recURL.path

        var jsonLines: [String] = []
        var textLines: [String] = ["时间\t来源\t修订ID\t状态\t原文\t译文"]
        var trLines: [String] = ["# session transcript (text only, no PCM)", "reason=\(reason) cst=\(cst) n=\(rows.count)"]
        for s in rows {
            let time = str(s["time_cst"])
            let source = str(s["source"])
            let label = str(s["source_label"]).isEmpty ? source : str(s["source_label"])
            let eventId = str(s["event_id"])
            let revision = s["revision"] ?? 0
            let state = str(s["state"])
            let original = str(s["original"]).replacingOccurrences(of: "\t", with: " ")
            let translation = str(s["translation"]).replacingOccurrences(of: "\t", with: " ")
            let visibleFlag = s["display_visible"] as? Bool
            let obj: [String: Any] = [
                "time_cst": time,
                "source": source,
                "source_label": label,
                "event_id": eventId,
                "revision": revision,
                "state": state,
                "original": str(s["original"]),
                "translation": str(s["translation"]),
                "mt_to": str(s["mt_to"]),
                "segment_reason": str(s["segment_reason"]),
                "t_content_start_rel_s": s["t_content_start_rel_s"] as Any,
                "t_content_end_rel_s": s["t_content_end_rel_s"] as Any,
                "display_visible": visibleFlag as Any,
                "note": "text export only; no PCM or encoded audio. User-facing txt omits empty or suppressed-duplicate rows."
            ]
            guard JSONSerialization.isValidJSONObject(obj) else {
                result.error = "row_serialization_failed: invalid JSON row"
                return finalizeRecord(result: result, extra: extra)
            }
            do {
                let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
                jsonLines.append(String(decoding: data, as: UTF8.self))
            } catch {
                result.error = "row_serialization_failed: \(error.localizedDescription)"
                return finalizeRecord(result: result, extra: extra)
            }
            let textVisible = !str(s["original"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !str(s["translation"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let show = CaptionOrderPolicy.shouldDisplay(textVisible: textVisible, flaggedVisible: visibleFlag)
            if show {
                textLines.append("\(time)\t\(label)\t\(eventId)#\(revision)\t\(state)\t\(original)\t\(translation)")
                trLines.append("[\(time)] [\(label)] [\(state)] \(original)")
                if !str(s["translation"]).isEmpty {
                    trLines.append("  MT: \(str(s["translation"]))")
                }
            }
        }

        do {
            try jsonLines.joined(separator: "\n").appending("\n").write(to: jsonlURL, atomically: true, encoding: .utf8)
            try textLines.joined(separator: "\n").appending("\n").write(to: txtURL, atomically: true, encoding: .utf8)
            try trLines.joined(separator: "\n").appending("\n").write(to: trURL, atomically: true, encoding: .utf8)
        } catch {
            result.error = "write_failed: \(error.localizedDescription)"
            if let recErr = writeRecord(url: recURL, result: result, extra: extra) {
                result.error += "; record_write_failed: \(recErr)"
            }
            return result
        }

        result.ok = true
        if let recErr = writeRecord(url: recURL, result: result, extra: extra) {
            result.ok = false
            result.error = "record_write_failed: \(recErr)"
            return result
        }
        result.ok = true
        return result
    }

    /// Publish the aggregate result after every requested text export. No cross-file transaction.
    static func finalizeRecord(result: SessionTextPersistResult, extra: [String: Any] = [:]) -> SessionTextPersistResult {
        var updated = result
        guard !result.recordPath.isEmpty else { return result }
        if let error = writeRecord(url: URL(fileURLWithPath: result.recordPath), result: result, extra: extra) {
            updated.ok = false
            let message = "record_write_failed: \(error)"
            if !updated.error.contains(message) {
                updated.error += (updated.error.isEmpty ? "" : "; ") + message
            }
        }
        return updated
    }

    static func shouldWaitForTail(armed: Bool, doneReceived: Bool, graceS: TimeInterval) -> Bool {
        return armed && !doneReceived && graceS > 0
    }

    private static func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    /// Returns a diagnosable error string when the promised persist_record write fails. Never swallow.
    private static func writeRecord(url: URL, result: SessionTextPersistResult, extra: [String: Any]) -> String? {
        var rec: [String: Any] = [
            "schema": schema,
            "ok": result.ok,
            "reason": result.reason,
            "cst": result.cst,
            "n_rows": result.nRows,
            "n_finals": result.nFinals,
            "error": result.error,
            "paths": [
                "bilingual_jsonl": result.jsonlPath,
                "bilingual_txt": result.txtPath,
                "transcript": result.transcriptPath,
                "record": result.recordPath
            ],
            "note": "Text/counts only. No PCM. Rewrites are idempotent. A failed write must not be treated as a silent drop."
        ]
        for (k, v) in extra { rec[k] = v }
        guard JSONSerialization.isValidJSONObject(rec) else { return "invalid record JSON object" }
        do {
            let data = try JSONSerialization.data(withJSONObject: rec, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
