import Foundation

/// Formal-meeting vs short-test limit resolution. Interlock/session lock are unchanged elsewhere.
enum TestLimitPolicy {
    /// Bound into session budget when no short-test valve is armed. Not a product meeting cap.
    static let formalNoShortCapS: TimeInterval = 86_400
    /// Default number shown if the user later turns the short-test valve on in the UI.
    static let defaultValveS: TimeInterval = 30

    struct Resolution: Equatable {
        var autoStopEnabled: Bool
        var limitS: TimeInterval
        var limitExplicit: Bool
        var budgetLimitS: TimeInterval
        var mode: String
    }

    /// New default: official use is manual stop (auto-stop off). An explicit authorized
    /// `--short-test-limit-s` arms the valve with that value so 15/30/120 cannot be
    /// bypassed by the new default. `--no-auto-stop` still forces the valve off.
    static func resolve(explicitLimitS: TimeInterval?, noAutoStop: Bool) -> Resolution {
        var enabled = false
        var limit = defaultValveS
        var explicit = false
        if let v = explicitLimitS, v > 0 {
            limit = v
            explicit = true
            enabled = true
        }
        if noAutoStop {
            enabled = false
        }
        let budget = (enabled || explicit) ? limit : formalNoShortCapS
        let mode: String
        if enabled {
            mode = "short_test_limit_armed"
        } else if explicit {
            mode = "explicit_limit_recorded_but_auto_stop_forced_off"
        } else {
            mode = "formal_manual_stop"
        }
        return Resolution(autoStopEnabled: enabled, limitS: limit, limitExplicit: explicit, budgetLimitS: budget, mode: mode)
    }
}

enum ExitSaveCompleteness: String {
    case none
    case failed
    case partial
    case complete

    var userLabel: String {
        switch self {
        case .none: return "尚未保存"
        case .failed: return "保存失败"
        case .partial: return "已部分保存（末句或译文可能尚未齐，不能当作全部完成）"
        case .complete: return "已完整保存（识别与翻译任务已结束）"
        }
    }
}

enum ExitTailChoice: String {
    case waitMore
    case exitPartial
    case cancelExit
}

enum UserRunStatus: String {
    case idle
    case ready
    case capturing
    case processingOrSaving
    case completeSaved
    case partialSaved
    case failed

    var label: String {
        switch self {
        case .idle: return "空闲（采集关闭）"
        case .ready: return "准备就绪（采集关闭，可手动开始）"
        case .capturing: return "采集中"
        case .processingOrSaving: return "正在处理或保存"
        case .completeSaved: return ExitSaveCompleteness.complete.userLabel
        case .partialSaved: return ExitSaveCompleteness.partial.userLabel
        case .failed: return ExitSaveCompleteness.failed.userLabel
        }
    }
}

enum ExitAndSavePolicy {
    /// Having some subtitle rows on disk is not enough to claim the last translation is complete.
    static func completeness(persistOk: Bool, receivedDone: Bool, armed: Bool, nFinals: Int) -> ExitSaveCompleteness {
        // A successful write of an empty, unarmed session is not a "partial save".
        // Some subtitle rows without worker done remain partial, never complete.
        if !persistOk {
            return (armed || nFinals > 0) ? .failed : .none
        }
        if receivedDone { return .complete }
        if armed || nFinals > 0 { return .partial }
        return .none
    }

    /// A pending tail requires a real wait-or-cancel prompt. A silent 8s timeout must not claim complete.
    static func requiresExitPrompt(armed: Bool, receivedDone: Bool) -> Bool {
        return armed && !receivedDone
    }

    /// Fact: a later final might still arrive. This must not be used as a silent auto-quit.
    static func pendingTail(armed: Bool, doneReceived: Bool) -> Bool {
        return armed && !doneReceived
    }

    static func silentTimeoutMayClaimComplete() -> Bool { false }

    static func promptTitle() -> String { "还有内容可能尚未保存完整" }

    static func promptBody(graceS: TimeInterval) -> String {
        return "停止后，最后一句识别或翻译可能还在处理。现在不能当作“已全部保存”。\n\n选择「继续等待」将再等待最多 \(Int(graceS)) 秒；若仍未完成，会再次询问，不会悄悄当成全部保存。选择「仍要退出」只保存目前已收到的文字（未完成的译文不会被本应用自动合并，也不能保证任意负载都能在短时间完成）。选择「取消退出」则留在应用中。"
    }

    static func afterWaitStillIncompleteMayClaimComplete() -> Bool { false }

    /// Any automatic approve-to-quit path must require an actual successful persist.
    static func autoApproveExitRequiresPersistSuccess() -> Bool { true }

    /// A failed persist is not an incomplete-but-written tail; it needs retry/cancel, not silent quit.
    static func requiresSaveFailurePrompt(persistOk: Bool, armed: Bool, nFinals: Int, nRows: Int = 0) -> Bool {
        return !persistOk && (armed || nFinals > 0 || nRows > 0)
    }

    static func saveFailurePromptTitle() -> String { "当前保存未成功" }

    static func saveFailurePromptBody() -> String {
        return "刚才把字幕或译文写入文件时没有成功。内存里的末句还在，但不能当作已经保存完整。\n\n请选择「重试保存」。选择「取消退出」则留在应用中，稍后可以再保存。只有在你明确了解尚未写入的内容可能丢失之后，才选择「仍要退出（未保存完整）」；应用不会自动替你丢弃。"
    }
}

enum ExitSaveFailureChoice: String {
    case retrySave
    case cancelExit
    case discardUnsaved
}
