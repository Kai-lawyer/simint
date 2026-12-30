import Foundation

enum FinalUIPolicySelfTest {
    static func run() -> (ok: Bool, failures: [String], steps: [String]) {
        var failures: [String] = []
        var steps: [String] = []

        // 1. Formal default: manual stop, test valve off, budget is not a 30s meeting cap.
        let formal = TestLimitPolicy.resolve(explicitLimitS: nil, noAutoStop: false)
        if formal.autoStopEnabled { failures.append("formal_default_must_not_arm_auto_stop") }
        if formal.limitExplicit { failures.append("formal_default_must_not_mark_limit_explicit") }
        if abs(formal.budgetLimitS - TestLimitPolicy.formalNoShortCapS) > 0.0001 {
            failures.append("formal_budget_must_be_no_short_cap_not_30:\(formal.budgetLimitS)")
        }
        if formal.mode != "formal_manual_stop" { failures.append("formal_mode=\(formal.mode)") }
        steps.append("formal_default_manual_stop")

        // 2. Explicit authorized limits 15/30/120 must arm the valve and bind that exact cap.
        for n in [15.0, 30.0, 120.0] {
            let r = TestLimitPolicy.resolve(explicitLimitS: n, noAutoStop: false)
            if !r.autoStopEnabled { failures.append("explicit_\(Int(n))_not_armed") }
            if !r.limitExplicit { failures.append("explicit_\(Int(n))_not_marked") }
            if abs(r.limitS - n) > 0.0001 || abs(r.budgetLimitS - n) > 0.0001 {
                failures.append("explicit_\(Int(n))_budget=\(r.budgetLimitS)")
            }
        }
        steps.append("explicit_15_30_120_arm_and_bind")

        // 3. --no-auto-stop forces the valve off, but an explicit limit is still recorded (not forgotten).
        let forced = TestLimitPolicy.resolve(explicitLimitS: 120, noAutoStop: true)
        if forced.autoStopEnabled { failures.append("no_auto_stop_must_force_off") }
        if !forced.limitExplicit || abs(forced.limitS - 120) > 0.0001 {
            failures.append("no_auto_stop_must_keep_explicit_120")
        }
        steps.append("no_auto_stop_force_off_keeps_explicit_value")

        // 4. Save completeness: some finals on disk + no worker done => partial, never complete.
        let partial = ExitAndSavePolicy.completeness(persistOk: true, receivedDone: false, armed: true, nFinals: 3)
        if partial != .partial { failures.append("partial_rows_must_not_be_complete:\(partial.rawValue)") }
        let complete = ExitAndSavePolicy.completeness(persistOk: true, receivedDone: true, armed: true, nFinals: 3)
        if complete != .complete { failures.append("done_and_ok_should_be_complete:\(complete.rawValue)") }
        let failed = ExitAndSavePolicy.completeness(persistOk: false, receivedDone: false, armed: true, nFinals: 1)
        if failed != .failed { failures.append("persist_fail_should_be_failed:\(failed.rawValue)") }
        if complete.userLabel.contains("部分") { failures.append("complete_label_looks_partial") }
        if !partial.userLabel.contains("不能当作全部完成") { failures.append("partial_label_must_refuse_complete_claim") }
        let emptyUnaimed = ExitAndSavePolicy.completeness(persistOk: true, receivedDone: false, armed: false, nFinals: 0)
        if emptyUnaimed != .none { failures.append("empty_unarmed_write_must_not_be_partial:\(emptyUnaimed.rawValue)") }
        steps.append("save_completeness_truth")

        // 5. Exit prompt is required while armed and not done; silent 8s must not claim complete.
        if ExitAndSavePolicy.requiresExitPrompt(armed: true, receivedDone: false) != true {
            failures.append("incomplete_must_prompt")
        }
        if ExitAndSavePolicy.requiresExitPrompt(armed: true, receivedDone: true) != false {
            failures.append("complete_must_not_prompt")
        }
        if ExitAndSavePolicy.requiresExitPrompt(armed: false, receivedDone: false) != false {
            failures.append("unarmed_must_not_prompt")
        }
        if ExitAndSavePolicy.silentTimeoutMayClaimComplete() { failures.append("silent_timeout_must_not_claim_complete") }
        if ExitAndSavePolicy.afterWaitStillIncompleteMayClaimComplete() { failures.append("second_timeout_must_not_claim_complete") }
        if ExitAndSavePolicy.pendingTail(armed: true, doneReceived: false) != true {
            failures.append("pending_tail_fact")
        }
        let body = ExitAndSavePolicy.promptBody(graceS: 8)
        for needle in ["继续等待", "仍要退出", "取消退出", "不会悄悄当成全部保存", "不能保证任意负载"] {
            if !body.contains(needle) { failures.append("prompt_missing:\(needle)") }
        }
        steps.append("exit_prompt_semantics")

        // 6. Status labels cover the required set.
        let need: [UserRunStatus] = [.idle, .ready, .capturing, .processingOrSaving, .completeSaved, .partialSaved, .failed]
        if Set(need.map { $0.rawValue }).count != 7 { failures.append("status_raw_collision") }
        if UserRunStatus.processingOrSaving.label != "正在处理或保存" { failures.append("processing_label") }
        if !UserRunStatus.completeSaved.label.contains("已完整保存") { failures.append("complete_status_label") }
        if !UserRunStatus.partialSaved.label.contains("已部分保存") { failures.append("partial_status_label") }
        steps.append("status_vocabulary")

        // 7. Empty-final display policy remains: last non-empty final wins (data layer, not GUI pixels).
        let valid = Utterance(eventId: "e1", revision: 1, state: "final", source: "nearend-mic", sourceLabel: "近端", asr: "hello", mt: "你好", mtTo: "zh", kind: "final")
        let empty = Utterance(eventId: "e2", revision: 1, state: "final", source: "nearend-mic", sourceLabel: "近端", asr: "", mt: "  ", mtTo: "zh", kind: "final")
        if SubtitleDisplay.lastVisible(in: [valid, empty])?.eventId != "e1" {
            failures.append("empty_final_cleared_last_visible")
        }
        steps.append("empty_final_last_visible")

        // 8. Save-failure exit must prompt; auto-approve requires persist success; discard is never the default policy.
        if !ExitAndSavePolicy.autoApproveExitRequiresPersistSuccess() {
            failures.append("auto_approve_must_require_persist_success")
        }
        if ExitAndSavePolicy.requiresSaveFailurePrompt(persistOk: false, armed: true, nFinals: 2, nRows: 2) != true {
            failures.append("failed_persist_must_prompt")
        }
        if ExitAndSavePolicy.requiresSaveFailurePrompt(persistOk: true, armed: true, nFinals: 2, nRows: 2) != false {
            failures.append("successful_persist_must_not_use_failure_prompt")
        }
        let failBody = ExitAndSavePolicy.saveFailurePromptBody()
        for needle in ["重试保存", "取消退出", "仍要退出（未保存完整）", "不会自动替你丢弃", "不能当作已经保存完整"] {
            if !failBody.contains(needle) { failures.append("save_failure_prompt_missing:\(needle)") }
        }
        if ExitAndSavePolicy.saveFailurePromptTitle().isEmpty { failures.append("save_failure_title") }
        steps.append("save_failure_exit_semantics")

        return (failures.isEmpty, failures, steps)
    }
}
