import AppKit
import SwiftUI
import Foundation
import Darwin

/// Display policy for captions. Empty finals must not replace the last visible caption on the float panel.
enum SubtitleDisplay {
    static func hasVisibleCaption(asr: String, mt: String) -> Bool {
        let a = asr.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = mt.trimmingCharacters(in: .whitespacesAndNewlines)
        return !a.isEmpty || !m.isEmpty
    }

    static func lastVisible(in utterances: [Utterance]) -> Utterance? {
        let visible = utterances.enumerated().compactMap { idx, u -> (Int, Utterance)? in
            let flagged = u.displayVisible
            guard CaptionOrderPolicy.shouldDisplay(textVisible: hasVisibleCaption(asr: u.asr, mt: u.mt), flaggedVisible: flagged) else { return nil }
            return (idx, u)
        }
        return visible.max(by: { a, b in
            let ka = CaptionOrderPolicy.startKey(a.1.tContentStartRelS, arrivalIndex: a.0)
            let kb = CaptionOrderPolicy.startKey(b.1.tContentStartRelS, arrivalIndex: b.0)
            if ka != kb { return ka < kb }
            let ea = a.1.tContentEndRelS ?? ka
            let eb = b.1.tContentEndRelS ?? kb
            if ea != eb { return ea < eb }
            return a.0 < b.0
        })?.1
    }

    static func orderedForDisplay(_ utterances: [Utterance]) -> [Utterance] {
        utterances.enumerated().sorted { a, b in
            let ka = CaptionOrderPolicy.startKey(a.element.tContentStartRelS, arrivalIndex: a.offset)
            let kb = CaptionOrderPolicy.startKey(b.element.tContentStartRelS, arrivalIndex: b.offset)
            if ka != kb { return ka < kb }
            let ea = a.element.tContentEndRelS ?? ka
            let eb = b.element.tContentEndRelS ?? kb
            if ea != eb { return ea < eb }
            return a.offset < b.offset
        }.map(\.element).filter { u in
            CaptionOrderPolicy.shouldDisplay(textVisible: hasVisibleCaption(asr: u.asr, mt: u.mt), flaggedVisible: u.displayVisible)
        }
    }
}

struct SubmitRecord: Codable {
    var event_id: String
    var revision: Int
    var state: String
    var source: String
    var source_label: String
    var source_file: String
    var kind: String
    var asr_text: String
    var mt_text: String
    var mt_to: String
    var direction_reason: String
    var t_model_response_unix: Double?
    var t_model_response_cst: String
    var t_ui_submit_main_thread_unix: Double
    var t_ui_submit_cst: String
    var delta_model_to_submit_s: Double?
    var ui_submitted: Bool
    var ui_window_is_visible: Bool
    var ui_on_screen_observed: Bool
    var session_id: String
    var path_kind: String
    var segment_reason: String
    var t_content_s: Double?
    var t_content_start_rel_s: Double? = nil
    var t_content_end_rel_s: Double? = nil
    var t_content_start_cst: String = ""
    var display_visible: Bool = true
    var suppress_reason: String = ""
    var note: String
}

final class Utterance: NSObject {
    var eventId: String
    var revision: Int
    var state: String
    var source: String
    var sourceLabel: String
    var asr: String
    var mt: String
    var mtTo: String
    var kind: String
    var tContentStartRelS: Double?
    var tContentEndRelS: Double?
    var displayVisible: Bool
    var suppressReason: String
    init(eventId: String, revision: Int, state: String, source: String, sourceLabel: String, asr: String, mt: String, mtTo: String, kind: String, tContentStartRelS: Double? = nil, tContentEndRelS: Double? = nil, displayVisible: Bool = true, suppressReason: String = "") {
        self.eventId = eventId
        self.revision = revision
        self.state = state
        self.source = source
        self.sourceLabel = sourceLabel
        self.asr = asr
        self.mt = mt
        self.mtTo = mtTo
        self.kind = kind
        self.tContentStartRelS = tContentStartRelS
        self.tContentEndRelS = tContentEndRelS
        self.displayVisible = displayVisible
        self.suppressReason = suppressReason
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    let uiState = V31AppState()
    var v31PendingNewSessionStartMode: CaptureStartMode?
    var fullWindow: NSWindow?
    var floatPanel: NSPanel?
    var fontSize: CGFloat = 18
    var subtitleFontSize: CGFloat = 20
    var lastPersistError = ""
    var captureSwitch: CaptureSwitchControl?
    var captureStateLabel: NSTextField?
    var mainFontControl: NSSegmentedControl?
    var mainScroll: NSScrollView?
    var returnLatestButton: NSButton?
    var followPolicy = AutoFollowPolicy()
    var presentationUpdating = false
    var savedViewport = NSPoint.zero
    var captureStartPending = false
    var captureRequestGeneration = 0
    var presentationTimer: Timer?
    var viewMode: String = "full"
    var workerHost = "127.0.0.1"
    var workerPort: UInt16 = 29783
    var submitLogPath: String = ""
    var exportDir: String = ""
    var sessionExportPath: String = ""
    var diagnosticExportPath: String = ""
    var injectJobPath: String = ""
    var livePort: UInt16 = 29983
    var quitWhenDone = false
    var connectTimeout: TimeInterval = 45
    var utterances: [Utterance] = []
    var submits: [SubmitRecord] = []
    var fullText: NSTextView?
    var floatText: NSTextView?
    var statusLabel: NSTextField?
    var fontLabel: NSTextField?
    var client: EventClient?
    var receivedDone = false
    var uiActions: [[String: String]] = []
    var injectRecords: [[String: Any]] = []
    var liveClient: LivePCMClient?
    var sessionId: String = "sess-v6-dual"
    var sessionIdExplicit = false
    var productOwnedSession = false
    var inferenceBackend: InferenceBackend = .api
    var backendAPIMenuItem: NSMenuItem?
    var backendConfigMenuItem: NSMenuItem?
    var protocolTraces: [SubmitRecord] = []
    var lifecycleRecords: [[String: Any]] = []
    var exportMode: String = "all"
    var exportModePopup: NSPopUpButton?
    var pumpStats: [[String: Any]] = []
    var feedRecords: [[String: Any]] = []
    var injectionStarted = false
    var selftestInjectStarted = false
    var selftestInjectWatcher: Timer?
    var captureMode: CaptureStartMode = .both
    var shortTestLimitS: TimeInterval = TestLimitPolicy.defaultValveS
    var shortTestAutoStopEnabled = false
    var shortTestLimitExplicit = false
    var noAutoStopForced = false
    var lastSaveCompleteness: ExitSaveCompleteness = .none
    var waitingForTail = false
    var pipelineSelfTest = false
    var pipelineSelfTestOut = ""
    var budgetPersistSelfTest = false
    var budgetPersistRole = ""
    var budgetPersistOut = ""
    var budgetHoldS: TimeInterval = 0.8
    var firstSuccessDeadline: Date?
    var captureModePopup: NSPopUpButton?
    var countdownLabel: NSTextField?
    var autoStopCheckbox: NSButton?
    var autoStopWork: DispatchWorkItem?
    var countdownTimer: Timer?
    var autoStopDeadline: Date?
    var workerReady = false
    var windowSelfTest = false
    var windowSelfTestOut = ""
    var pcmConvertSelfTest = false
    var pcmConvertSelfTestOut = ""
    var persistGraceS: TimeInterval = 8
    var textPersistArmed = false
    var terminateGraceWorkItem: DispatchWorkItem?
    /// True only while a user-initiated terminateLater transaction is outstanding.
    var exitTransactionActive = false
    /// Prevents a second NSApp.reply for the same or a stale transaction (repeat done / late done after cancel).
    var exitReplySent = false
    let iso = ISO8601DateFormatter()

    func applicationDidFinishLaunching(_ notification: Notification) {
        parseArgs(CommandLine.arguments)
        applyTestLimitPolicy()
        V31SettingsStore.applyEnvironment()
        // Restore the user's last source selection on normal launches only; headless
        // self-tests stay on their explicit mode.
        if !isHeadlessSelfTest {
            captureMode = AudioSettings.defaultSourceMode
        }
        if pcmConvertSelfTest || budgetPersistSelfTest || pipelineSelfTest || windowSelfTest {
            persistGraceS = 0
        }
        CapturePath.shared.preferredStartMode = captureMode
        if pcmConvertSelfTest {
            NSApp.setActivationPolicy(.prohibited)
            PCMConvertSelfTest.runAndQuit(outPath: pcmConvertSelfTestOut)
            return
        }
        if budgetPersistSelfTest {
            NSApp.setActivationPolicy(.prohibited)
            if !exportDir.isEmpty {
                _ = CapturePath.shared.configureSessionBudget(exportDir: exportDir, sessionId: sessionId, limitS: shortTestLimitS)
            }
            BudgetPersistSelfTest.runAndQuit(
                role: budgetPersistRole,
                exportDir: exportDir,
                sessionId: sessionId,
                limitS: shortTestLimitS,
                holdS: budgetHoldS,
                outPath: budgetPersistOut
            )
            return
        }
        if exportDir.isEmpty && !isHeadlessSelfTest {
            do {
                let pair = try ProductSession.prepareOpenSession()
                exportDir = pair.dir
                if !sessionIdExplicit { sessionId = pair.sid }
                productOwnedSession = true
                if submitLogPath.isEmpty { submitLogPath = (exportDir as NSString).appendingPathComponent("ui_submit.jsonl") }
                if sessionExportPath.isEmpty { sessionExportPath = (exportDir as NSString).appendingPathComponent("session_transcript.txt") }
                let appLog = (exportDir as NSString).appendingPathComponent("logs/app.log")
                FileManager.default.createFile(atPath: appLog, contents: nil)
                setenv("SIMINT_APP_LOG", appLog, 1)
                appendAppLog("product open session created export=\(exportDir) session=\(sessionId) (no 3-minute window; manual stop)")
            } catch {
                appendAppLog("product open session failed: \(error.localizedDescription)")
            }
        }
        if !exportDir.isEmpty {
            if let err = CapturePath.shared.configureSessionBudget(exportDir: exportDir, sessionId: sessionId, limitS: effectiveBudgetLimitS()) {
                appendAppLog("session budget bind issue: \(err)")
            } else {
                appendAppLog("session budget bound export=\(exportDir) session=\(sessionId) budget_limit_s=\(effectiveBudgetLimitS()) loaded_from_disk=\(CapturePath.shared.sessionBudget.loadedFromDisk)")
            }
        } else {
            appendAppLog("session budget not bound (no --export-dir); start will be refused until a prepared session directory is provided")
        }
        v31StartWorkerForCurrentSession()
        appendAppLog("launch font=\(fontSize) view=\(viewMode) port=\(workerPort) live=\(livePort) capture_mode=\(captureMode.rawValue) short_limit_s=\(shortTestLimitS) auto_stop=\(shortTestAutoStopEnabled) limit_explicit=\(shortTestLimitExplicit) budget_limit_s=\(effectiveBudgetLimitS()) capture=\(CapturePath.shared.status.rawValue) interlock=\(CapturePath.captureAllowedByInterlock) started=\(CapturePath.shared.startedThisProcess) (capture default off, formal default is manual stop)")
        appendAppLog("short_limit_s display default is \(TestLimitPolicy.defaultValveS) and is not an armed stop; official double-click uses auto_stop=\(shortTestAutoStopEnabled) budget_limit_s=\(effectiveBudgetLimitS()) limit_explicit=\(shortTestLimitExplicit). A 30s or 120s auto-stop requires an explicit --short-test-limit-s or the short-test checkbox.")
        // Idle stop only: exercises empty release, does not start or request permission.
        CapturePath.shared.stop()
        setupUI()
        if windowSelfTest {
            runWindowRestoreSelfTest()
            return
        }
        if pipelineSelfTest {
            runPipelineSelfTestAndQuit()
            return
        }
        connectWorker()
        startSelftestInjectWatcher()
    }

    var isHeadlessSelfTest: Bool {
        return pipelineSelfTest || windowSelfTest || budgetPersistSelfTest || pcmConvertSelfTest
    }

    func applyTestLimitPolicy() {
        let resolved = TestLimitPolicy.resolve(
            explicitLimitS: shortTestLimitExplicit ? shortTestLimitS : nil,
            noAutoStop: noAutoStopForced
        )
        shortTestAutoStopEnabled = resolved.autoStopEnabled
        shortTestLimitS = resolved.limitS
        appendAppLog("test-limit policy mode=\(resolved.mode) auto_stop=\(resolved.autoStopEnabled) limit_s=\(resolved.limitS) budget_limit_s=\(resolved.budgetLimitS) explicit=\(resolved.limitExplicit)")
    }

    func effectiveBudgetLimitS() -> TimeInterval {
        return TestLimitPolicy.resolve(
            explicitLimitS: shortTestLimitExplicit ? shortTestLimitS : nil,
            noAutoStop: noAutoStopForced
        ).budgetLimitS
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A fresh Command-Q after cancel is a new transaction, not a revival of a stale one.
        if !exitTransactionActive {
            exitReplySent = false
        }
        finalizeCaptureForExit(reason: "applicationShouldTerminate")
        let r = persistSessionText(reason: "applicationShouldTerminate")
        refreshUserFacingStatus(persist: r, preferProcessing: ExitAndSavePolicy.requiresExitPrompt(armed: textPersistArmed, receivedDone: receivedDone) || !r.ok)
        // Headless self-tests must not present a GUI alert or silently claim complete.
        if isHeadlessSelfTest {
            appendAppLog("headless self-test terminate completeness=\(lastSaveCompleteness.rawValue) received_done=\(receivedDone) persist_ok=\(r.ok) (no exit prompt, no complete claim unless done and persist succeeded)")
            ProductSession.stopOwnedWorker(sessionDir: exportDir.isEmpty ? nil : exportDir)
            return .terminateNow
        }
        if ExitAndSavePolicy.requiresSaveFailurePrompt(persistOk: r.ok, armed: textPersistArmed, nFinals: r.nFinals, nRows: r.nRows) {
            appendAppLog("terminate persist failed; presenting retry/cancel/explicit-discard prompt, not auto-approving exit")
            return handleSaveFailureExitChoice(askSaveFailureExitChoice(), fromLater: false)
        }
        if ExitAndSavePolicy.requiresExitPrompt(armed: textPersistArmed, receivedDone: receivedDone) {
            appendAppLog("terminate incomplete; presenting wait/exit-partial/cancel prompt (not a silent 8s complete claim)")
            return handleIncompleteExitChoice(askIncompleteExitChoice(), fromLater: false)
        }
        ProductSession.stopOwnedWorker(sessionDir: exportDir.isEmpty ? nil : exportDir)
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        ProductSession.stopOwnedWorker(sessionDir: exportDir.isEmpty ? nil : exportDir)
    }

    func askIncompleteExitChoice() -> ExitTailChoice {
        let alert = NSAlert()
        alert.messageText = ExitAndSavePolicy.promptTitle()
        alert.informativeText = ExitAndSavePolicy.promptBody(graceS: persistGraceS)
        alert.addButton(withTitle: "继续等待")
        alert.addButton(withTitle: "仍要退出")
        alert.addButton(withTitle: "取消退出")
        let resp = alert.runModal()
        switch resp {
        case .alertFirstButtonReturn: return .waitMore
        case .alertSecondButtonReturn: return .exitPartial
        default: return .cancelExit
        }
    }

    func handleIncompleteExitChoice(_ choice: ExitTailChoice, fromLater: Bool) -> NSApplication.TerminateReply {
        switch choice {
        case .cancelExit:
            appendAppLog("user cancelled exit while persist still incomplete")
            clearExitTransaction(reply: fromLater ? false : nil)
            return .terminateCancel
        case .exitPartial:
            let r = persistSessionText(reason: "exit_partial")
            lastSaveCompleteness = ExitAndSavePolicy.completeness(persistOk: r.ok, receivedDone: receivedDone, armed: textPersistArmed, nFinals: r.nFinals)
            refreshUserFacingStatus(persist: r, preferProcessing: false)
            appendAppLog("user chose exit-partial completeness=\(lastSaveCompleteness.rawValue) received_done=\(receivedDone) persist_ok=\(r.ok)")
            if ExitAndSavePolicy.requiresSaveFailurePrompt(persistOk: r.ok, armed: textPersistArmed, nFinals: r.nFinals, nRows: r.nRows) {
                appendAppLog("exit-partial persist failed; not auto-discarding, presenting save-failure prompt")
                return handleSaveFailureExitChoice(askSaveFailureExitChoice(), fromLater: fromLater)
            }
            clearExitTransaction(reply: fromLater ? true : nil)
            return .terminateNow
        case .waitMore:
            return beginWaitForTailThenPrompt(fromLater: fromLater)
        }
    }

    func askSaveFailureExitChoice() -> ExitSaveFailureChoice {
        let alert = NSAlert()
        alert.messageText = ExitAndSavePolicy.saveFailurePromptTitle()
        alert.informativeText = ExitAndSavePolicy.saveFailurePromptBody()
        alert.addButton(withTitle: "重试保存")
        alert.addButton(withTitle: "取消退出")
        alert.addButton(withTitle: "仍要退出（未保存完整）")
        let resp = alert.runModal()
        switch resp {
        case .alertFirstButtonReturn: return .retrySave
        case .alertSecondButtonReturn: return .cancelExit
        default: return .discardUnsaved
        }
    }

    func handleSaveFailureExitChoice(_ choice: ExitSaveFailureChoice, fromLater: Bool) -> NSApplication.TerminateReply {
        switch choice {
        case .cancelExit:
            appendAppLog("user cancelled exit after persist failure; memory rows retained")
            clearExitTransaction(reply: fromLater ? false : nil)
            return .terminateCancel
        case .discardUnsaved:
            appendAppLog("user explicitly discarded unsaved text after being warned persist failed completeness=\(lastSaveCompleteness.rawValue)")
            clearExitTransaction(reply: fromLater ? true : nil)
            return .terminateNow
        case .retrySave:
            appendAppLog("user chose retry persist after failure")
            let r = persistSessionText(reason: "save_retry")
            refreshUserFacingStatus(persist: r, preferProcessing: false)
            if ExitAndSavePolicy.requiresSaveFailurePrompt(persistOk: r.ok, armed: textPersistArmed, nFinals: r.nFinals, nRows: r.nRows) {
                appendAppLog("retry persist still failed; re-prompting, not auto-discarding")
                return handleSaveFailureExitChoice(askSaveFailureExitChoice(), fromLater: fromLater)
            }
            appendAppLog("retry persist succeeded completeness=\(lastSaveCompleteness.rawValue) received_done=\(receivedDone)")
            if ExitAndSavePolicy.requiresExitPrompt(armed: textPersistArmed, receivedDone: receivedDone) {
                appendAppLog("retry succeeded but worker done has not arrived; presenting incomplete-exit prompt")
                return handleIncompleteExitChoice(askIncompleteExitChoice(), fromLater: fromLater)
            }
            clearExitTransaction(reply: fromLater ? true : nil)
            return .terminateNow
        }
    }

    /// reply == nil means no NSApp.reply (initial applicationShouldTerminate return path).
    func clearExitTransaction(reply: Bool?) {
        waitingForTail = false
        terminateGraceWorkItem?.cancel()
        terminateGraceWorkItem = nil
        let shouldReply = exitTransactionActive && !exitReplySent && reply != nil
        exitTransactionActive = false
        if shouldReply, let reply {
            exitReplySent = true
            NSApp.reply(toApplicationShouldTerminate: reply)
        }
    }

    func beginWaitForTailThenPrompt(fromLater: Bool) -> NSApplication.TerminateReply {
        waitingForTail = true
        exitTransactionActive = true
        exitReplySent = false
        setOperationalStatus("状态：\(UserRunStatus.processingOrSaving.label)")
        appendAppLog("user chose wait-more persist-grace-s=\(persistGraceS); will re-prompt if still incomplete (not END_ALL, no complete claim on timeout)")
        terminateGraceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.terminateGraceWorkItem = nil
            guard self.exitTransactionActive, !self.exitReplySent else {
                self.appendAppLog("stale wait-more timer ignored; exit transaction already cleared")
                return
            }
            let r = self.persistSessionText(reason: "applicationShouldTerminate_wait")
            if self.receivedDone && r.ok {
                self.refreshUserFacingStatus(persist: r, preferProcessing: false)
                self.appendAppLog("wait-more received done; answering terminate with complete save")
                self.clearExitTransaction(reply: true)
                return
            }
            self.refreshUserFacingStatus(persist: r, preferProcessing: false)
            if ExitAndSavePolicy.requiresSaveFailurePrompt(persistOk: r.ok, armed: self.textPersistArmed, nFinals: r.nFinals, nRows: r.nRows) {
                self.appendAppLog("wait-more persist failed completeness=\(self.lastSaveCompleteness.rawValue); presenting save-failure prompt, not auto-exiting")
                _ = self.handleSaveFailureExitChoice(self.askSaveFailureExitChoice(), fromLater: true)
                return
            }
            self.appendAppLog("wait-more timed out still incomplete completeness=\(self.lastSaveCompleteness.rawValue); re-prompting, not claiming complete")
            _ = self.handleIncompleteExitChoice(self.askIncompleteExitChoice(), fromLater: true)
        }
        terminateGraceWorkItem = work
        let delay = persistGraceS > 0 ? persistGraceS : 0.05
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return .terminateLater
    }

    /// Actionable safety feedback uses the existing main window, never extra subtitle controls.
    /// Native presentation is not exercised by Foundation-only harnesses.
    func revealMainWindowForSafetyNotice() {
        guard !isHeadlessSelfTest else { return }
        let message = statusLabel?.stringValue ?? ""
        let actionableError = ["失败", "拒绝", "无法", "缺少", "未完整", "未保存"].contains(where: { message.contains($0) })
        let needed = !lastPersistError.isEmpty || waitingForTail || lastSaveCompleteness == .failed || lastSaveCompleteness == .partial || actionableError
        guard needed, !(fullWindow?.isVisible ?? false) else { return }
        _ = ensureMainWindow(orderFront: true)
        NSApp.activate(ignoringOtherApps: true)
        fullWindow?.makeKeyAndOrderFront(nil)
        appendAppLog("safety notice restored main window; no capture start, view selection or budget change")
    }
    func setOperationalStatus(_ message: String) {
        let failure = lastPersistError.isEmpty ? "" : "；保存失败：\(lastPersistError)；内存文字仍保留，可点击「保存会话」重试"
        let partial = lastPersistError.isEmpty && lastSaveCompleteness == .partial ? "；\(lastSaveCompleteness.userLabel)" : ""
        let full = message + failure + partial
        statusLabel?.stringValue = full
        uiState.statusNote = full
        revealMainWindowForSafetyNotice()
    }
    func refreshUserFacingStatus(persist: SessionTextPersistResult? = nil, preferProcessing: Bool = false) {
        if let persist {
            lastPersistError = persist.ok ? "" : persist.error
            lastSaveCompleteness = ExitAndSavePolicy.completeness(persistOk: persist.ok, receivedDone: receivedDone, armed: textPersistArmed, nFinals: persist.nFinals)
        }
        let status: UserRunStatus
        if CapturePath.shared.status == .running {
            status = .capturing
        } else if CapturePath.shared.status == .starting {
            status = .processingOrSaving
        } else if lastSaveCompleteness == .failed {
            status = .failed
        } else if preferProcessing || waitingForTail {
            status = .processingOrSaving
        } else if lastSaveCompleteness == .complete {
            status = .completeSaved
        } else if lastSaveCompleteness == .partial {
            status = .partialSaved
        } else if workerReady {
            status = .ready
        } else {
            status = .idle
        }
        let failureDetail: String
        if !lastPersistError.isEmpty {
            failureDetail = "；保存失败：\(lastPersistError)；内存文字仍保留，可点击「保存会话稿」重试"
        } else {
            failureDetail = ""
        }
        let partial = lastPersistError.isEmpty && lastSaveCompleteness == .partial && status != .partialSaved ? "；\(lastSaveCompleteness.userLabel)" : ""
        let finalText = "状态：\(status.label)\(failureDetail)\(partial)"
        statusLabel?.stringValue = finalText
        uiState.statusNote = finalText
        revealMainWindowForSafetyNotice()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindowFromMenu()
        return true
    }

    func parseArgs(_ args: [String]) {
        var i = 1
        while i < args.count {
            let a = args[i]
            func take() -> String { i += 1; return i < args.count ? args[i] : "" }
            switch a {
            case "--font-size":
                if let v = Double(take()) { fontSize = CGFloat(IndependentFontPolicy.normalized(v, scope: .main)) }
            case "--view":
                viewMode = take()
            case "--worker-host":
                workerHost = take()
            case "--worker-port":
                if let v = UInt16(take()) { workerPort = v }
            case "--submit-log":
                submitLogPath = take()
            case "--export-dir":
                exportDir = take()
            case "--session-export":
                sessionExportPath = take()
            case "--diagnostic-export":
                diagnosticExportPath = take()
            case "--inject-job":
                injectJobPath = take()
            case "--live-port":
                if let v = UInt16(take()) { livePort = v }
            case "--session-id":
                sessionId = take(); sessionIdExplicit = true
            case "--export-mode":
                exportMode = take()
            case "--quit-when-done":
                quitWhenDone = true
            case "--connect-timeout":
                if let v = Double(take()) { connectTimeout = v }
            case "--capture-mode":
                let raw = take()
                if let m = CaptureStartMode.parse(raw) {
                    captureMode = m
                } else {
                    fputs("unknown --capture-mode \(raw); expected nearend_only|system_only|both\n", stderr)
                }
            case "--short-test-limit-s":
                if let v = Double(take()), v > 0 {
                    shortTestLimitS = v
                    shortTestLimitExplicit = true
                }
            case "--no-auto-stop":
                noAutoStopForced = true
                shortTestAutoStopEnabled = false
            case "--window-self-test":
                windowSelfTest = true
                quitWhenDone = true
            case "--window-self-test-out":
                windowSelfTestOut = take()
            case "--pipeline-self-test":
                pipelineSelfTest = true
                quitWhenDone = true
            case "--pipeline-self-test-out":
                pipelineSelfTestOut = take()
            case "--budget-persist-self-test":
                budgetPersistSelfTest = true
                quitWhenDone = true
            case "--budget-persist-role":
                budgetPersistRole = take()
            case "--budget-persist-self-test-out":
                budgetPersistOut = take()
            case "--budget-hold-s":
                if let v = Double(take()), v > 0 { budgetHoldS = v }
            case "--pcmconvert-self-test":
                pcmConvertSelfTest = true
                quitWhenDone = true
            case "--pcmconvert-self-test-out":
                pcmConvertSelfTestOut = take()
            case "--persist-grace-s":
                if let v = Double(take()), v >= 0 { persistGraceS = v }
            default:
                break
            }
            i += 1
        }
    }

    func setupUI() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        installPersistentMenu()
        // Always construct both windows at launch so later layout switches
        // and close-button hides cannot drop references. Visibility follows viewMode.
        _ = ensureMainWindow(orderFront: viewMode == "full" || viewMode == "both")
        _ = ensureFloatPanel(orderFront: viewMode == "floating" || viewMode == "both")
        app.activate(ignoringOtherApps: false)
        uiState.fontSize = fontSize
        uiState.captureMode = captureMode
        uiState.showFloating = floatPanel?.isVisible ?? false
        uiState.refreshAPIState()
        refreshText()
        refreshCountdownLabel()
        presentationTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.syncCaptureControl() }
        syncCaptureControl()
    }

    func installPersistentMenu() {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "关于凯总同传", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem(title: "版本信息…", action: #selector(showVersionInfo), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        let showMainInApp = NSMenuItem(title: "显示主窗口", action: #selector(showMainWindowFromMenu), keyEquivalent: "0")
        showMainInApp.keyEquivalentModifierMask = [.command]
        appMenu.addItem(showMainInApp)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "隐藏凯总同传", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "退出凯总同传", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(NSMenuItem(title: "保存会话", action: #selector(saveSessionClicked), keyEquivalent: ""))
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(v31OpenSettingsFromMenu), keyEquivalent: ",")
        settingsItem.keyEquivalentModifierMask = [.command]
        fileMenu.addItem(settingsItem)
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(NSMenuItem(title: "导出诊断", action: #selector(exportDiagnosticClicked), keyEquivalent: ""))
        let fileItem = NSMenuItem(title: "文件", action: nil, keyEquivalent: "")
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        let windowMenu = NSMenu(title: "窗口")
        let showMain = NSMenuItem(title: "显示主窗口", action: #selector(showMainWindowFromMenu), keyEquivalent: "0")
        showMain.keyEquivalentModifierMask = [.command]
        windowMenu.addItem(showMain)
        windowMenu.addItem(NSMenuItem(title: "显示字幕窗口", action: #selector(showSubtitleWindowFromMenu), keyEquivalent: ""))
        let windowItem = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)

        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
        appendAppLog("v1.0 persistent menu installed")
    }

    func configureRetainedWindow(_ w: NSWindow) {
        w.isReleasedWhenClosed = false
        w.delegate = self
    }

    @discardableResult
    func ensureMainWindow(orderFront: Bool) -> NSWindow {
        if let w = fullWindow {
            configureRetainedWindow(w)
            if orderFront {
                w.makeKeyAndOrderFront(nil)
            }
            return w
        }
        let w = NSWindow(
            contentRect: NSRect(x: 120, y: 150, width: 1140, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        w.title = "凯总同传"
        w.minSize = NSSize(width: 980, height: 640)
        w.identifier = NSUserInterfaceItemIdentifier("simint-full")
        let host = NSHostingView(rootView: V31RootView(state: uiState, app: self))
        host.frame = NSRect(x: 0, y: 0, width: 1140, height: 740)
        w.contentView = host
        w.setContentSize(NSSize(width: 1140, height: 740))
        if let primary = NSScreen.screens.first {
            let vf = primary.visibleFrame
            let f = w.frame
            w.setFrameOrigin(NSPoint(x: vf.midX - f.width / 2, y: vf.midY - f.height / 2))
        } else {
            w.center()
        }
        configureRetainedWindow(w)
        fullWindow = w
        if orderFront {
            w.makeKeyAndOrderFront(nil)
        } else {
            w.orderOut(nil)
        }
        return w
    }

    @discardableResult
    func ensureFloatPanel(orderFront: Bool) -> NSPanel {
        if let p = floatPanel {
            configureRetainedWindow(p)
            if orderFront {
                p.orderFront(nil)
            }
            return p
        }
        let p = NSPanel(
            contentRect: NSRect(x: 200, y: 80, width: 640, height: 180),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        p.title = "凯总同传 — 字幕"
        p.identifier = NSUserInterfaceItemIdentifier("simint-float")
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.titlebarAppearsTransparent = true
        p.titleVisibility = .hidden
        p.hasShadow = false
        p.alphaValue = 1
        p.ignoresMouseEvents = false
        p.isMovableByWindowBackground = true
        p.minSize = NSSize(width: 360, height: 150)
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true
        p.contentView = buildFloatContent()
        configureRetainedWindow(p)
        floatPanel = p
        if orderFront {
            p.orderFront(nil)
        } else {
            p.orderOut(nil)
        }
        return p
    }

    func windowSnapshot(_ label: String) -> [String: Any] {
        return [
            "label": label,
            "cst": Self.cstNow(),
            "fullNil": fullWindow == nil,
            "floatNil": floatPanel == nil,
            "fullVisible": fullWindow?.isVisible ?? false,
            "floatVisible": floatPanel?.isVisible ?? false,
            "fullObject": fullWindow.map { String(describing: ObjectIdentifier($0)) } ?? "nil",
            "floatObject": floatPanel.map { String(describing: ObjectIdentifier($0)) } ?? "nil",
            "viewMode": viewMode,
            "captureMode": captureMode.rawValue,
            "captureStatus": CapturePath.shared.status.rawValue,
            "captureStarted": CapturePath.shared.startedThisProcess,
            "interlock": CapturePath.captureAllowedByInterlock,
            "deviceApiEntered": CapturePath.shared.deviceApiEntered,
            "pumpStarted": CapturePath.shared.pumpStarted,
        ]
    }

    /// Menu / dock restore. Must not change capture mode or start audio / worker / pump.
    @objc func showMainWindowFromMenu() {
        let beforeMode = captureMode
        let beforeStarted = CapturePath.shared.startedThisProcess
        let beforeStatus = CapturePath.shared.status
        let beforeDevice = CapturePath.shared.deviceApiEntered
        _ = ensureMainWindow(orderFront: true)
        NSApp.activate(ignoringOtherApps: true)
        fullWindow?.makeKeyAndOrderFront(nil)
        recordUIAction("menu", "show_main")
        appendAppLog("showMainWindowFromMenu capture_mode=\(captureMode.rawValue) unchanged=\(captureMode == beforeMode) started=\(CapturePath.shared.startedThisProcess)/was=\(beforeStarted) status=\(CapturePath.shared.status.rawValue)/was=\(beforeStatus.rawValue) deviceApi=\(CapturePath.shared.deviceApiEntered)/was=\(beforeDevice) interlock=\(CapturePath.captureAllowedByInterlock)")
        refreshUserFacingStatus()
    }

    @objc func showSubtitleWindowFromMenu() {
        let beforeMode = captureMode
        _ = ensureFloatPanel(orderFront: true)
        floatPanel?.orderFront(nil)
        recordUIAction("menu", "show_float")
        appendAppLog("showSubtitleWindowFromMenu capture_mode=\(captureMode.rawValue) unchanged=\(captureMode == beforeMode) started=\(CapturePath.shared.startedThisProcess)")
        refreshUserFacingStatus()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(showFullOnly) { menuItem.state = viewMode == "full" ? .on : .off }
        if menuItem.action == #selector(showFloatOnly) { menuItem.state = viewMode == "floating" ? .on : .off }
        if menuItem.action == #selector(showBoth) { menuItem.state = viewMode == "both" ? .on : .off }
        if menuItem.action == #selector(testLimitMenuSelected(_:)) {
            menuItem.state = shortTestAutoStopEnabled ? .on : .off; return !shortTestLimitExplicit
        }
        if menuItem.action == #selector(exportScopeSelected(_:)), let scope = menuItem.representedObject as? String { menuItem.state = exportMode == scope ? .on : .off }
        if menuItem.action == #selector(inferenceBackendSelected(_:)), let raw = menuItem.representedObject as? String {
            menuItem.state = inferenceBackend.rawValue == raw ? .on : .off
        }
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Hide and keep the reference (v7 recovery). Closing a window does not quit the app.
        sender.orderOut(nil)
        recordUIAction("window_close_hide", sender.identifier?.rawValue ?? sender.title)
        let anyVisible = (fullWindow?.isVisible ?? false) || (floatPanel?.isVisible ?? false)
        appendAppLog("close-button hid window, reference kept id=\(sender.identifier?.rawValue ?? "?") still_visible=\(anyVisible) capture_mode=\(captureMode.rawValue) status=\(CapturePath.shared.status.rawValue)")
        if !anyVisible {
            _ = finalizeCaptureIfNoWindowVisible(reason: "last_window_hidden")
        }
        revealMainWindowForSafetyNotice()
        return false
    }

    /// Safety boundary coordinated with window recovery:
    /// hiding a single window does not stop capture (the other window or the menu remains);
    /// when the last visible window is hidden, invalidate queued starts unconditionally;
    /// if a session is starting or running,
    /// finalize with end_of_session only (never unconditional END_ALL), keep the app
    /// alive, and keep both window objects recoverable from the persistent show-main menu.
    @discardableResult
    func finalizeCaptureIfNoWindowVisible(reason: String) -> [String: Any]? {
        let anyVisible = (fullWindow?.isVisible ?? false) || (floatPanel?.isVisible ?? false)
        if anyVisible { return nil }
        let wasPending = captureStartPending
        captureRequestGeneration += 1; captureStartPending = false
        syncCaptureControl()
        appendAppLog("last window hidden: pending cancelled=\(wasPending) generation=\(captureRequestGeneration)")
        let st = CapturePath.shared.status
        if st == .running || st == .starting {
            cancelAutoStop()
            let stats = CapturePath.shared.finishCaptureSession(reason: reason, sendEndAll: false)
            appendAppLog("last window hidden; finalized capture reason=\(reason) status=\(CapturePath.shared.status.rawValue) end_all=false app_stays_running; session budget kept")
            setOperationalStatus("状态：窗口已全部隐藏，采集已收尾（场次预算不重置，应用未退出，可用菜单恢复窗口）")
            writeDiagnosticExport(reason: reason)
            return stats
        }
        appendAppLog("last window hidden; capture already \(st.rawValue); no transport change")
        return nil
    }


    /// In-process check through production window/menu handlers. Not a visual GUI observation.
    /// Compiled into the App; this delivery does not launch it on the live desktop.
    func runWindowRestoreSelfTest() {
        let outPath = windowSelfTestOut.isEmpty
            ? (exportDir.isEmpty ? "/dev/stdout" : (exportDir as NSString).appendingPathComponent("window_self_test.json"))
            : windowSelfTestOut
        let before = windowSnapshot("start")
        let startMainId = fullWindow.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let startFloatId = floatPanel.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let startMode = captureMode
        let startStatus = CapturePath.shared.status
        let startStarted = CapturePath.shared.startedThisProcess
        let startDevice = CapturePath.shared.deviceApiEntered
        let startPump = CapturePath.shared.pumpStarted
        let startInterlock = CapturePath.captureAllowedByInterlock

        var steps: [[String: Any]] = [before]
        var failures: [String] = []

        func menuHasShowMain() -> Bool {
            guard let main = NSApp.mainMenu else { return false }
            for item in main.items {
                if item.action == #selector(showMainWindowFromMenu) { return true }
                if let sub = item.submenu {
                    for s in sub.items where s.action == #selector(showMainWindowFromMenu) && s.title == "显示主窗口" {
                        return true
                    }
                }
            }
            return false
        }
        if !menuHasShowMain() { failures.append("menu_missing_show_main") }

        func menuHasVersionInfo() -> Bool {
            guard let main = NSApp.mainMenu else { return false }
            for item in main.items {
                if let sub = item.submenu,
                   sub.items.contains(where: { $0.title == "版本信息…" }) {
                    return true
                }
            }
            return false
        }
        if !menuHasVersionInfo() { failures.append("menu_missing_version_info") }

        showFullOnly()
        steps.append(windowSnapshot("after_full"))
        showFloatOnly()
        steps.append(windowSnapshot("after_float_only"))
        if fullWindow == nil { failures.append("full_ref_lost_after_float_only") }
        if fullWindow?.isVisible == true { failures.append("full_still_visible_after_float_only") }
        showMainWindowFromMenu()
        steps.append(windowSnapshot("after_menu_restore_main_from_float"))
        if fullWindow?.isVisible != true { failures.append("main_not_visible_after_menu_from_float") }

        showBoth()
        steps.append(windowSnapshot("both_before_hides"))
        if let panel = floatPanel {
            _ = windowShouldClose(panel)
        }
        steps.append(windowSnapshot("after_hide_float"))
        if floatPanel == nil { failures.append("float_ref_lost_after_close") }
        showSubtitleWindowFromMenu()
        steps.append(windowSnapshot("after_menu_restore_float"))
        if floatPanel?.isVisible != true { failures.append("float_not_visible_after_menu") }
        if let w = fullWindow {
            _ = windowShouldClose(w)
        }
        steps.append(windowSnapshot("after_hide_main"))
        if fullWindow == nil { failures.append("full_ref_lost_after_close") }
        showMainWindowFromMenu()
        steps.append(windowSnapshot("after_menu_restore_main_from_close"))
        if fullWindow?.isVisible != true { failures.append("main_not_visible_after_close_restore") }

        if let w = fullWindow { _ = windowShouldClose(w) }
        if let panel = floatPanel { _ = windowShouldClose(panel) }
        steps.append(windowSnapshot("both_hidden"))
        if (fullWindow?.isVisible ?? false) || (floatPanel?.isVisible ?? false) {
            failures.append("windows_still_visible_after_both_hide")
        }
        showMainWindowFromMenu()
        steps.append(windowSnapshot("restore_after_both_hidden"))
        if fullWindow?.isVisible != true { failures.append("main_not_visible_after_both_hidden") }

        for i in 1...4 {
            showFloatOnly()
            showFullOnly()
            showBoth()
            steps.append(windowSnapshot("cycle_\(i)"))
        }
        let endMainId = fullWindow.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let endFloatId = floatPanel.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        if startMainId == "nil" || endMainId != startMainId { failures.append("main_object_changed \(startMainId)->\(endMainId)") }
        if startFloatId == "nil" || endFloatId != startFloatId { failures.append("float_object_changed \(startFloatId)->\(endFloatId)") }

        if captureMode != startMode { failures.append("capture_mode_changed") }
        if CapturePath.shared.status != startStatus { failures.append("capture_status_changed") }
        if CapturePath.shared.startedThisProcess != startStarted { failures.append("capture_started_changed") }
        if CapturePath.shared.deviceApiEntered != startDevice { failures.append("device_api_used_changed") }
        if CapturePath.shared.pumpStarted != startPump { failures.append("pump_started_changed") }
        if CapturePath.captureAllowedByInterlock != startInterlock { failures.append("interlock_changed") }
        if CapturePath.shared.pumpStarted { failures.append("pump_running") }

        let report: [String: Any] = [
            "kind": "window_restore_self_test",
            "layer": "in_process_production_handlers",
            "not_visual_gui_observation": true,
            "passed": failures.isEmpty,
            "failures": failures,
            "startMainId": startMainId,
            "endMainId": endMainId,
            "startFloatId": startFloatId,
            "endFloatId": endFloatId,
            "captureModeUnchanged": captureMode == startMode,
            "steps": steps,
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted])
            if outPath == "/dev/stdout" {
                if let text = String(data: data, encoding: .utf8) { print(text) }
            } else {
                try data.write(to: URL(fileURLWithPath: outPath))
            }
            appendAppLog("window self-test written \(outPath) passed=\(failures.isEmpty) failures=\(failures)")
        } catch {
            fputs("window self-test write failed: \(error)\n", stderr)
        }
        if quitWhenDone {
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
    }

    func buildFullContent() -> NSView {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 1050, height: 710))
        root.wantsLayer = true; root.layer?.backgroundColor = NSColor.white.cgColor
        let control = CaptureSwitchControl(frame: .zero)
        control.target = self; control.action = #selector(captureToggleTapped)
        control.translatesAutoresizingMaskIntoConstraints = false
        control.widthAnchor.constraint(equalToConstant: 52).isActive = true; control.heightAnchor.constraint(equalToConstant: 30).isActive = true
        captureSwitch = control
        let state = NSTextField(labelWithString: "已停止"); state.font = .systemFont(ofSize: 13, weight: .semibold)
        state.widthAnchor.constraint(equalToConstant: 84).isActive = true; captureStateLabel = state
        let mode = NSPopUpButton(frame: .zero, pullsDown: false)
        mode.addItems(withTitles: ["模式：近端", "模式：系统", "模式：双路"])
        mode.selectItem(at: captureMode == .nearendOnly ? 0 : (captureMode == .systemOnly ? 1 : 2))
        mode.target = self; mode.action = #selector(captureModeChanged); mode.bezelStyle = .rounded
        mode.widthAnchor.constraint(equalToConstant: 142).isActive = true; captureModePopup = mode
        let sizeLabel = NSTextField(labelWithString: "字号"); sizeLabel.textColor = .secondaryLabelColor; sizeLabel.font = .systemFont(ofSize: 12)
        let sizes = NSSegmentedControl(labels: ["A−", String(Int(fontSize)), "A+"], trackingMode: .momentary, target: self, action: #selector(mainFontSegment(_:)))
        sizes.segmentStyle = .rounded; sizes.widthAnchor.constraint(equalToConstant: 140).isActive = true; mainFontControl = sizes
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let save = NSButton(title: "保存会话", target: self, action: #selector(saveSessionClicked))
        save.bezelStyle = .rounded; save.widthAnchor.constraint(equalToConstant: 112).isActive = true
        let toolbar = NSStackView(views: [control, state, mode, sizeLabel, sizes, spacer, save])
        toolbar.orientation = .horizontal; toolbar.alignment = .centerY; toolbar.spacing = 12
        let notice = NoticeTextField(labelWithString: "")
        notice.maximumNumberOfLines = 0; notice.lineBreakMode = .byWordWrapping
        notice.font = .systemFont(ofSize: 12); notice.isHidden = true; statusLabel = notice
        let tv = CaptionCardTextView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        configureTextView(tv, floating: false); fullText = tv
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = false; scroll.documentView = tv; mainScroll = scroll
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(mainBoundsChanged(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        let col = NSStackView(views: [toolbar, notice, scroll]); col.orientation = .vertical; col.alignment = .leading; col.spacing = 8
        col.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(col)
        for view in [toolbar, notice, scroll] { view.translatesAutoresizingMaskIntoConstraints = false; view.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true }
        let latest = NSButton(title: "↓ 返回最新", target: self, action: #selector(returnToLatest))
        latest.bezelStyle = .rounded; latest.isHidden = true; latest.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(latest); returnLatestButton = latest
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14), col.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            col.topAnchor.constraint(equalTo: root.topAnchor, constant: 8), col.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            toolbar.heightAnchor.constraint(equalToConstant: 48), notice.heightAnchor.constraint(lessThanOrEqualToConstant: 110),
            latest.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -30), latest.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -22)
        ])
        return root
    }

    func buildFloatContent() -> NSView {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 180))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(calibratedRed: 18/255.0, green: 24/255.0, blue: 30/255.0, alpha: 44/255.0).cgColor
        root.layer?.cornerRadius = 12; root.layer?.masksToBounds = true
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 620, height: 140)); configureTextView(tv, floating: true); floatText = tv
        let scroll = NSScrollView(); scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.documentView = tv; scroll.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(scroll)
        let minus = NSButton(title: "−", target: self, action: #selector(subtitleFontMinus))
        let plus = NSButton(title: "＋", target: self, action: #selector(subtitleFontPlus))
        for button in [minus, plus] {
            button.bezelStyle = .rounded; button.controlSize = .small; button.font = .systemFont(ofSize: 16)
            button.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(button)
            button.widthAnchor.constraint(equalToConstant: 28).isActive = true; button.heightAnchor.constraint(equalToConstant: 28).isActive = true
            button.topAnchor.constraint(equalTo: root.topAnchor, constant: 8).isActive = true
        }
        minus.setAccessibilityLabel("减小字幕字号"); plus.setAccessibilityLabel("增大字幕字号")
        NSLayoutConstraint.activate([
            plus.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10), minus.trailingAnchor.constraint(equalTo: plus.leadingAnchor, constant: -6),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 38), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -6)
        ])
        return root
    }

    @objc func fontMinus() {
        fontSize = CGFloat(IndependentFontPolicy.adjusted(Double(fontSize), by: -2, scope: .main)); applyFont()
    }
    @objc func fontPlus() {
        fontSize = CGFloat(IndependentFontPolicy.adjusted(Double(fontSize), by: 2, scope: .main)); applyFont()
    }
    func applyFont() {
        fontLabel?.stringValue = "字号 \(Int(fontSize))"
        mainFontControl?.setLabel(String(Int(fontSize)), forSegment: 1)
        uiState.fontSize = fontSize
        refreshText(); recordUIAction("font", "size=\(Int(fontSize))")
    }

    @objc func showFullOnly() { applyViewMode("full", ensureWindows: true) }
    @objc func showFloatOnly() { applyViewMode("floating", ensureWindows: true) }
    @objc func showBoth() { applyViewMode("both", ensureWindows: true) }

    func applyViewMode(_ mode: String, ensureWindows: Bool) {
        viewMode = mode
        if ensureWindows {
            if mode == "full" || mode == "both" {
                _ = ensureMainWindow(orderFront: true)
            } else {
                _ = ensureMainWindow(orderFront: false)
                fullWindow?.orderOut(nil)
            }
            if mode == "floating" || mode == "both" {
                _ = ensureFloatPanel(orderFront: true)
            } else {
                _ = ensureFloatPanel(orderFront: false)
                floatPanel?.orderOut(nil)
            }
        }
        recordUIAction("view", mode)
        refreshUserFacingStatus()
        appendAppLog("view mode applied \(mode) fullVisible=\(fullWindow?.isVisible ?? false) floatVisible=\(floatPanel?.isVisible ?? false) fullNil=\(fullWindow == nil) floatNil=\(floatPanel == nil) capture_mode=\(captureMode.rawValue) started=\(CapturePath.shared.startedThisProcess)")
        refreshText()
    }

    func recordUIAction(_ kind: String, _ detail: String) {
        uiActions.append([
            "cst": Self.cstNow(),
            "kind": kind,
            "detail": detail,
            "font": String(Int(fontSize)),
            "view": viewMode,
            "full_visible_flag": String(fullWindow?.isVisible ?? false),
            "float_visible_flag": String(floatPanel?.isVisible ?? false),
            "on_screen_observed": "false"
        ])
    }

    /// Complete production start path from the UI button.
    /// Order: status/interlock (no TCC request) → configureTransport → start → prepareLiveTransport → devices → per-source pump.
    /// This round the interlock remains off, so start throws before prepare/devices. The path is wired.
    @objc func captureModeChanged() {
        let idx = captureModePopup?.indexOfSelectedItem ?? 2
        switch idx {
        case 0: captureMode = .nearendOnly
        case 1: captureMode = .systemOnly
        default: captureMode = .both
        }
        CapturePath.shared.preferredStartMode = captureMode
        recordUIAction("capture_mode", captureMode.rawValue)
        appendAppLog("capture mode selected \(captureMode.rawValue) plan=\(CapturePath.startPlan(for: captureMode).deviceAPINames)")
        refreshUserFacingStatus()
    }

    @objc func autoStopToggled() {
        shortTestAutoStopEnabled = (autoStopCheckbox?.state == .on)
        appendAppLog("short-test auto-stop \(shortTestAutoStopEnabled) limit=\(shortTestLimitS)s (checkbox; interlock unchanged)")
        if !shortTestAutoStopEnabled {
            cancelAutoStop()
        } else if CapturePath.shared.status == .running {
            armAutoStopIfEnabled()
        } else {
            refreshCountdownLabel()
        }
    }

    func refreshCountdownLabel() {
        let remaining = CapturePath.shared.sessionBudget.remainingSeconds()
        if shortTestAutoStopEnabled, CapturePath.shared.status == .running, let dl = autoStopDeadline {
            let left = remaining ?? max(0, dl.timeIntervalSinceNow)
            countdownLabel?.stringValue = String(format: "测试限时剩余 %.1f 秒后自动停止", left)
        } else if shortTestAutoStopEnabled {
            if let rem = remaining, rem < TestLimitPolicy.formalNoShortCapS - 1 {
                countdownLabel?.stringValue = String(format: "测试限时剩余 %.1f 秒（停止后不重置）", rem)
            } else {
                countdownLabel?.stringValue = String(format: "测试限时已开：开始后合计 %.0f 秒自动停止", shortTestLimitS)
            }
        } else {
            countdownLabel?.stringValue = "正式使用：请手动点「停止采集」（测试限时已关闭）"
        }
    }

    func cancelAutoStop() {
        autoStopWork?.cancel()
        autoStopWork = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
        autoStopDeadline = nil
        refreshCountdownLabel()
    }

    func armAutoStopIfEnabled() {
        guard shortTestAutoStopEnabled, shortTestLimitS > 0 else {
            refreshCountdownLabel()
            return
        }
        // Session budget / first-success deadline must not be reset by stop, hide, or a later start.
        if firstSuccessDeadline == nil {
            if let abs = CapturePath.shared.sessionBudget.absoluteDeadline() ?? CapturePath.shared.firstSuccessAbsoluteDeadline(limitS: shortTestLimitS) {
                firstSuccessDeadline = abs
            } else {
                firstSuccessDeadline = Date().addingTimeInterval(shortTestLimitS)
            }
            appendAppLog("session budget / first-success deadline set (absolute, not reset by later start, stop, or hide)")
        }
        autoStopDeadline = firstSuccessDeadline
        if autoStopWork == nil, let deadline = firstSuccessDeadline {
            let delay = max(0, deadline.timeIntervalSinceNow)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.appendAppLog("short-test auto-stop fired at session budget / first-success absolute deadline")
                self.recordUIAction("auto_stop", "limit_reached")
                _ = CapturePath.shared.finishCaptureSession(reason: "auto_stop", sendEndAll: false)
                self.textPersistArmed = true
                self.cancelAutoStop()
                let persist = self.persistSessionText(reason: "auto_stop")
                self.refreshUserFacingStatus(persist: persist, preferProcessing: !self.receivedDone)
                self.lifecycleRecords.append(contentsOf: CapturePath.shared.lifecycleLog)
                self.writeDiagnosticExport(reason: "auto_stop")
            }
            autoStopWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.refreshCountdownLabel()
            }
        }
        refreshCountdownLabel()
    }

    @objc func captureStartTapped() {
        recordUIAction("start_button", "tapped mode=\(captureMode.rawValue)")
        let plan = CapturePath.startPlan(for: captureMode)
        appendAppLog("ui_button_start: mode=\(captureMode.rawValue) would_nearend=\(plan.startNearend) would_system=\(plan.startSystem) interlock check (no TCC API)")
        setOperationalStatus("状态：许可/互锁检查，模式 \(captureMode.rawValue)（不请求系统授权）")
        let cap = CapturePath.shared
        cap.preferredStartMode = captureMode
        if !exportDir.isEmpty {
            _ = cap.configureSessionBudget(exportDir: exportDir, sessionId: sessionId, limitS: effectiveBudgetLimitS())
        }
        cap.configureTransport(host: workerHost, port: livePort, timeout: connectTimeout, sessionId: sessionId)
        let beforeDeadline = firstSuccessDeadline
        let result = cap.requestStart(mode: captureMode)
        switch result {
        case .started:
            setOperationalStatus("状态：\(UserRunStatus.capturing.label) mode=\(captureMode.rawValue)")
            appendAppLog("start(mode: \(captureMode.rawValue)) returned; arming auto-stop=\(shortTestAutoStopEnabled) without extending session budget")
            armAutoStopIfEnabled()
        case .refusedAlreadyActive(let st):
            setOperationalStatus("状态：重复开始已拒绝（会话仍在运行，截止不变）")
            appendAppLog("repeat/concurrent start refused status=\(st) deadline_unchanged=\(beforeDeadline == firstSuccessDeadline) deadline=\(String(describing: firstSuccessDeadline))")
            writeDiagnosticExport(reason: "start_refused_already_active")
        case .refusedBudgetExhausted(let reason):
            setOperationalStatus("状态：场次合计预算已用尽，已拒绝开始")
            appendAppLog("start refused, session budget exhausted reason=\(reason) deadline=\(String(describing: firstSuccessDeadline))")
            writeDiagnosticExport(reason: "start_refused_budget_exhausted")
        case .refusedNoSessionPrep(let reason):
            setOperationalStatus("状态：缺少明确新场次准备（需 --export-dir / 唯一 session），已拒绝开始")
            appendAppLog("start refused, no session prep reason=\(reason)")
            writeDiagnosticExport(reason: "start_refused_no_session_prep")
        case .refusedRunHeld(let reason):
            setOperationalStatus("状态：同场已有进程持有运行权，已拒绝开始（未进入泵/设备）")
            appendAppLog("start refused, session run held reason=\(reason)")
            writeDiagnosticExport(reason: "start_refused_run_held")
        case .failed(let err):
            if cap.status != .running && cap.status != .starting && firstSuccessDeadline == nil {
                cancelAutoStop()
            }
            setOperationalStatus("状态：采集失败，保持关闭 mode=\(captureMode.rawValue)（\(err)）")
            appendAppLog("capture start failed, no fake running state mode=\(captureMode.rawValue): \(err)")
            writeDiagnosticExport(reason: "start_failed")
        }
        lifecycleRecords.append(contentsOf: cap.lifecycleLog)
        refreshCountdownLabel()
    }

    @objc func captureStop() {
        captureRequestGeneration += 1; captureStartPending = false
        recordUIAction("stop_button", "tapped")
        cancelAutoStop()
        // Keep firstSuccessDeadline; manual stop must not reset the session budget.
        _ = CapturePath.shared.finishCaptureSession(reason: "manual_stop", sendEndAll: false)
        textPersistArmed = true
        appendAppLog("capture stop (flush, end_of_session, then connection, then devices; no END_ALL; session budget kept)")
        lifecycleRecords.append(contentsOf: CapturePath.shared.lifecycleLog)
        writeDiagnosticExport(reason: "manual_stop")
        let persist = persistSessionText(reason: "manual_stop")
        refreshUserFacingStatus(persist: persist, preferProcessing: !receivedDone)
        refreshCountdownLabel()
    }

    func finalizeCaptureForExit(reason: String) {
        captureRequestGeneration += 1; captureStartPending = false
        cancelAutoStop()
        let stats = CapturePath.shared.finalizeForAppExit()
        if CapturePath.shared.startedThisProcess || !submits.isEmpty {
            textPersistArmed = true
        }
        appendAppLog("finalize for exit reason=\(reason) end_all=false stats=\(stats); session budget kept")
        lifecycleRecords.append(contentsOf: CapturePath.shared.lifecycleLog)
        writeDiagnosticExport(reason: "app_exit")
    }

    func runPipelineSelfTestAndQuit() {
        appendAppLog("pipeline self-test begin (non-device, no SIMINT_ALLOW_CAPTURE, no playback)")
        if CapturePath.captureAllowedByInterlock {
            appendAppLog("REFUSING pipeline self-test because SIMINT_ALLOW_CAPTURE is set")
            let rec: [String: Any] = ["ok": false, "failures": ["interlock_set_refused_to_run"]]
            writeJSON(rec, to: pipelineSelfTestOut)
            NSApp.terminate(nil)
            return
        }
        var rec = PipelineSelfTest.run(limitS: shortTestLimitS)
        rec["window_capture_boundary"] = runWindowCaptureBoundarySelfTest()
        rec["sink_kind"] = "mock_live_sink_not_real_worker"
        rec["real_worker_started"] = false
        rec["uses_production_capture_path"] = true
        if let win = rec["window_capture_boundary"] as? [String: Any], let wok = win["ok"] as? Bool, wok == false {
            rec["ok"] = false
            var fails = rec["failures"] as? [String] ?? []
            if let extra = win["failures"] as? [String] { fails.append(contentsOf: extra) }
            rec["failures"] = fails
        }
        writeJSON(rec, to: pipelineSelfTestOut)
        let ok = rec["ok"] as? Bool ?? false
        appendAppLog("pipeline self-test finished ok=\(ok)")
        NSApp.terminate(nil)
    }

    /// Non-device test through the production AppDelegate window close / menu / finalize path
    /// and CapturePath.shared (not a separate toy state machine).
    func runWindowCaptureBoundarySelfTest() -> [String: Any] {
        var failures: [String] = []
        var steps: [[String: Any]] = []
        func note(_ name: String, _ rec: [String: Any] = [:]) {
            var r = rec
            r["step"] = name
            r["cst"] = CapturePath.cstNow()
            steps.append(r)
        }
        let cap = CapturePath.shared
        cap.resetForIsolatedSelfTest()
        let main = ensureMainWindow(orderFront: true)
        let panel = ensureFloatPanel(orderFront: true)
        main.orderFront(nil)
        panel.orderFront(nil)
        let startMode = captureMode
        let sink = MockLiveSink()
        do { try sink.start() } catch {
            return ["ok": false, "failures": ["window_test_sink_failed:\(error)"], "steps": steps]
        }
        defer { sink.stop() }
        cap.configureTransport(host: "127.0.0.1", port: sink.port, timeout: 2, sessionId: "sess-v9-window-boundary")
        let dirW = (NSTemporaryDirectory() as NSString).appendingPathComponent("simint-v11-selftest-window-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dirW, withIntermediateDirectories: true)
        _ = cap.configureSessionBudget(exportDir: dirW, sessionId: "sess-v9-window-boundary", limitS: 15)
        let ring = MemoryPCMRing(source: .systemAudio, maxSeconds: 30)
        do {
            try cap.beginSyntheticSession(
                rings: [ring],
                clock: UnifiedClock(),
                sessionId: "sess-v9-window-boundary",
                sourceLabels: [CaptureSource.systemAudio.rawValue: "synthetic-system"],
                silenceHoldS: 0.3,
                maxUtteranceS: 8
            )
        } catch {
            failures.append("window_test_start_failed:\(error)")
        }
        let tone = InMemoryTone.sine(seconds: 0.12, hz: 440)
        let t0 = UnifiedClock().nowHostNs()
        cap.appendFromCaptureCallback(into: ring, samples: tone, relTimeS: 0, hostTimeNs: t0, tGenerateHostNs: t0)
        Thread.sleep(forTimeInterval: 0.25)
        // Hide only the subtitle window: capture must keep running.
        _ = windowShouldClose(panel)
        if panel.isVisible { failures.append("float_still_visible_after_hide") }
        if main.isVisible != true { failures.append("main_should_stay_visible") }
        if cap.status != .running { failures.append("hide_one_window_stopped_capture:\(cap.status.rawValue)") }
        if cap.liveClientConnected != true { failures.append("hide_one_window_dropped_client") }
        note("hide_one_window", ["status": cap.status.rawValue, "main_visible": main.isVisible, "float_visible": panel.isVisible])

        // Hide the last window: production windowShouldClose must finalize (end_of_session, not END_ALL).
        _ = windowShouldClose(main)
        Thread.sleep(forTimeInterval: 0.2)
        let afterLast = sink.snapshot()
        if main.isVisible || panel.isVisible { failures.append("windows_still_visible_after_last_hide") }
        if cap.status == .running || cap.status == .starting {
            failures.append("last_hide_left_active:\(cap.status.rawValue)")
        }
        if cap.liveClientConnected { failures.append("last_hide_left_client") }
        if (afterLast["currently_open"] as? Int ?? 0) != 0 { failures.append("last_hide_left_open_connection") }
        if (afterLast["end_all"] as? Int ?? 0) != 0 { failures.append("last_hide_sent_end_all") }
        if (afterLast["end_of_session"] as? Int ?? 0) < 1 { failures.append("last_hide_missing_end_of_session") }
        if captureMode != startMode { failures.append("hide_changed_capture_mode") }
        if cap.firstSuccessfulStartAt == nil { failures.append("last_hide_cleared_session_budget_first_success") }
        _ = DiagnosticExport.write(toDir: dirW, reason: "last_window_hidden")
        if !FileManager.default.fileExists(atPath: URL(fileURLWithPath: dirW).appendingPathComponent("diagnostic_export.json").path) {
            failures.append("diagnostic_missing_after_last_window_hide")
        }
        note("hide_last_window", ["status": cap.status.rawValue, "sink": afterLast, "budget_first_success_kept": cap.firstSuccessfulStartAt != nil])

        // App stays, windows recoverable, capture stays off.
        showMainWindowFromMenu()
        if fullWindow?.isVisible != true { failures.append("menu_did_not_restore_main") }
        if cap.status == .running || cap.status == .starting { failures.append("restore_restarted_capture") }
        if captureMode != startMode { failures.append("restore_changed_capture_mode") }
        note("restore_after_finalize", ["main_visible": fullWindow?.isVisible ?? false, "status": cap.status.rawValue])

        // Idle last-window hide must not start or reopen transport.
        cap.resetForIsolatedSelfTest()
        _ = windowShouldClose(fullWindow ?? main)
        _ = windowShouldClose(floatPanel ?? panel)
        if cap.deviceApiEntered { failures.append("idle_hide_entered_device_api") }
        if cap.liveClientConnected { failures.append("idle_hide_opened_client") }
        note("idle_hide_both", cap.debugState())

        return [
            "ok": failures.isEmpty,
            "failures": failures,
            "steps": steps,
            "kind": "window_hide_capture_boundary_production_delegate",
            "app_terminated_by_window_close": false
        ]
    }

    func writeJSON(_ rec: [String: Any], to path: String) {
        if path.isEmpty { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: rec, options: [.prettyPrinted, .sortedKeys])
            let dir = (path as NSString).deletingLastPathComponent
            if !dir.isEmpty {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            appendAppLog("wrote pipeline self-test \(path)")
        } catch {
            appendAppLog("pipeline self-test write error \(error)")
        }
    }

    func connectWorker() {
        setOperationalStatus("状态：连接 worker \(workerHost):\(workerPort)（采集关闭）")
        let c = EventClient(host: workerHost, port: workerPort)
        self.client = c
        c.onEvent = { [weak self] ev in
            self?.handleEvent(ev)
        }
        c.onDisconnect = { [weak self] in
            guard let self else { return }
            self.appendAppLog("worker disconnected")
            self.workerReady = false
            self.uiState.workerReady = false
            if self.uiState.sessionEnding {
                self.uiState.sessionEnding = false
                self.uiState.sessionEnded = true
            }
            if self.quitWhenDone == true, self.receivedDone == true {
                self.finishAndMaybeQuit()
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = c.connectWithRetry(timeout: self.connectTimeout)
            DispatchQueue.main.async {
                if ok {
                    self.setOperationalStatus("状态：已连接，等待字幕（采集关闭）")
                    self.appendAppLog("connected to worker event socket (no live preconnect)")
                    if self.workerReady { self.maybeRunV6Regression() }
                } else {
                    self.setOperationalStatus("状态：无法连接 worker（文件回归仍可能由 worker 单独完成）")
                    self.appendAppLog("connect failed within timeout")
                    if self.quitWhenDone {
                        self.finishAndMaybeQuit()
                    }
                }
            }
        }
    }

    func handleEvent(_ ev: [String: Any]) {
        // Must already be on main thread (EventClient dispatches).
        assert(Thread.isMainThread)
        let typ = ev["type"] as? String ?? ""
        if typ == "ready" {
            workerReady = true
            uiState.workerReady = true
            refreshUserFacingStatus()
            appendAppLog("worker ready (real worker, not protocol sink)")
            maybeRunV6Regression()
            if let pendingMode = v31PendingNewSessionStartMode {
                v31PendingNewSessionStartMode = nil
                appendAppLog("v1.0 new-session start mode=\(pendingMode.rawValue) after worker ready")
                DispatchQueue.main.async { [weak self] in
                    self?.v31StartCapture(mode: pendingMode)
                }
            }
            return
        }
        if typ == "backend_status" {
            let backend = ev["backend"] as? String ?? ""
            let msg = ev["user_message"] as? String ?? ""
            let external = ev["external_send"] as? Bool ?? false
            let configured = ev["api_configured"] as? Bool ?? false
            let vendor = ev["api_vendor"] as? String ?? ""
            let err = ev["error_class"] as? String ?? ""
            appendAppLog("backend_status backend=\(backend) configured=\(configured) vendor=\(vendor) external_send=\(external) error_class=\(err) msg=\(msg)")
            if backend == InferenceBackend.api.rawValue {
                if !err.isEmpty {
                    setOperationalStatus("状态：\(InferenceBackend.failedAPIMessage)")
                } else if configured {
                    setOperationalStatus("状态：\(msg.isEmpty ? InferenceBackend.configuredAPIMessage : msg)")
                } else {
                    setOperationalStatus("状态：\(msg.isEmpty ? InferenceBackend.unconfiguredAPIMessage : msg)")
                }
            }
            return
        }
        if typ == "ui_control" {
            let action = ev["action"] as? String ?? ""
            if action == "set_view" {
                let v = ev["view"] as? String ?? ""
                if ["full", "floating", "both"].contains(v) {
                    applyViewMode(v, ensureWindows: true)
                }
            } else if action == "set_font" {
                if let n = ev["font_size"] as? Double { fontSize = CGFloat(IndependentFontPolicy.normalized(Double(n), scope: .main)); applyFont() }
                else if let n = ev["font_size"] as? Int { fontSize = CGFloat(IndependentFontPolicy.normalized(Double(n), scope: .main)); applyFont() }
            }
            appendAppLog("ui_control action=\(action)")
            return
        }
        if typ == "done" {
            receivedDone = true
            waitingForTail = false
            workerReady = false
            uiState.workerReady = false
            uiState.sessionEnding = false
            uiState.sessionEnded = true
            appendAppLog("received done")
            loadRegressionSidecarIfNeeded()
            writeDiagnosticExport()
            let persist = persistSessionText(reason: "worker_done")
            refreshUserFacingStatus(persist: persist, preferProcessing: false)
            // A late or repeated done only answers an outstanding, un-replied terminateLater
            // transaction, and only after the persist actually succeeded.
            if let work = terminateGraceWorkItem {
                work.cancel()
                terminateGraceWorkItem = nil
            }
            if exitTransactionActive, !exitReplySent {
                if persist.ok {
                    appendAppLog("done during active exit transaction; persist ok, answering terminate")
                    clearExitTransaction(reply: true)
                } else {
                    appendAppLog("done during active exit transaction; persist failed, not auto-approving exit")
                    _ = handleSaveFailureExitChoice(askSaveFailureExitChoice(), fromLater: true)
                }
            } else {
                appendAppLog("done with no active exit transaction; received and saved only, no terminate reply")
            }
            if quitWhenDone {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    self.finishAndMaybeQuit()
                }
            }
            return
        }
        if typ == "protocol_trace" {
            self.recordProtocolTrace(ev)
            return
        }
        if typ != "subtitle" { return }

        let eventId = ev["event_id"] as? String ?? ""
        let revision = ev["revision"] as? Int ?? Int(ev["revision"] as? Double ?? 0)
        let state = ev["state"] as? String ?? ""
        let source = ev["source"] as? String ?? ""
        let sourceLabel = ev["source_label"] as? String ?? source
        let sourceFile = ev["source_file"] as? String ?? ""
        let kind = ev["kind"] as? String ?? ""
        let asr = ev["asr_text"] as? String ?? ""
        let mt = ev["mt_text"] as? String ?? ""
        let mtTo = ev["mt_to"] as? String ?? ""
        let dir = ev["direction"] as? [String: Any]
        let reason = dir?["reason"] as? String ?? ""
        let modelUnix = ev["t_model_response_unix"] as? Double
        let modelCst = ev["t_model_response_cst"] as? String ?? ""
        let evSession = ev["session_id"] as? String ?? ""
        let pathKind = ev["path_kind"] as? String ?? kind
        let segReason = ev["segment_reason"] as? String ?? ""
        let tContent = ev["t_segment_end_content_s"] as? Double
        let tStartRel = ev["t_content_start_rel_s"] as? Double
        let tEndRel = ev["t_content_end_rel_s"] as? Double
        let tStartCst = ev["t_content_start_cst"] as? String ?? ""
        let displayVisible = ev["display_visible"] as? Bool ?? CaptionOrderPolicy.isVisibleText(asr: asr, mt: mt)
        let suppressReason = ev["suppress_reason"] as? String ?? ""

        if let existing = utterances.first(where: { $0.eventId == eventId }) {
            existing.revision = revision
            existing.state = state
            existing.source = source
            existing.sourceLabel = sourceLabel
            existing.asr = asr
            existing.mt = mt
            existing.mtTo = mtTo
            existing.kind = kind
            existing.tContentStartRelS = tStartRel
            existing.tContentEndRelS = tEndRel
            existing.displayVisible = displayVisible
            existing.suppressReason = suppressReason
        } else {
            utterances.append(Utterance(eventId: eventId, revision: revision, state: state, source: source, sourceLabel: sourceLabel, asr: asr, mt: mt, mtTo: mtTo, kind: kind, tContentStartRelS: tStartRel, tContentEndRelS: tEndRel, displayVisible: displayVisible, suppressReason: suppressReason))
        }
        refreshText()
        let submitUnix = Date().timeIntervalSince1970
        let visible = (fullWindow?.isVisible ?? false) || (floatPanel?.isVisible ?? false)
        let rec = SubmitRecord(
            event_id: eventId,
            revision: revision,
            state: state,
            source: source,
            source_label: sourceLabel,
            source_file: sourceFile,
            kind: kind,
            asr_text: asr,
            mt_text: mt,
            mt_to: mtTo,
            direction_reason: reason,
            t_model_response_unix: modelUnix,
            t_model_response_cst: modelCst,
            t_ui_submit_main_thread_unix: submitUnix,
            t_ui_submit_cst: Self.cstNow(),
            delta_model_to_submit_s: modelUnix.map { submitUnix - $0 },
            ui_submitted: true,
            ui_window_is_visible: visible,
            ui_on_screen_observed: false,
            session_id: evSession,
            path_kind: pathKind,
            segment_reason: segReason,
            t_content_s: tContent,
            t_content_start_rel_s: tStartRel,
            t_content_end_rel_s: tEndRel,
            t_content_start_cst: tStartCst,
            display_visible: displayVisible,
            suppress_reason: suppressReason,
            note: "t_ui_submit is main-thread apply time; t_model_response is worker complete; t_content_start_rel_s is energy onset on the capture content clock; t_content_s is utterance-window duration, not a session-absolute start. ui_on_screen_observed is always false in this run (no authorized screen observation; screencapture not used)"
        )
        submits.append(rec)
        refreshUserFacingStatus()
        if textPersistArmed {
            let result = persistSessionText(reason: (segReason == "stop_flush" || state == "final") ? "late_final" : "post_stop_update")
            refreshUserFacingStatus(persist: result, preferProcessing: !receivedDone)
        }
    }

    func refreshText() {
        beginPresentationUpdate()
        let ordered = SubtitleDisplay.orderedForDisplay(utterances)
        let rows = CaptionTextPolicy.visibleRows(ordered.map { CaptionUIRow(source: $0.source, original: $0.asr, translation: $0.mt) })
        uiState.rows = rows
        fullText?.string = CaptionTextPolicy.conversation(rows)
        let last = SubtitleDisplay.lastVisible(in: utterances)
        if let last {
            floatText?.string = CaptionTextPolicy.subtitle(CaptionUIRow(source: last.source, original: last.asr, translation: last.mt))
        } else { floatText?.string = "（等待字幕）" }
        styleConversation(rows, last: last)
        endPresentationUpdate(); fontLabel?.stringValue = "字号 \(Int(fontSize))"
    }

    @discardableResult
    func writeSubmitLog() -> String? {
        guard !submitLogPath.isEmpty else { return nil }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload: [String: Any] = [:]
        // Codable array wrapper
        struct Box: Codable {
            var written_cst: String
            var capture_status: String
            var capture_started_this_process: Bool
            var capture_interlock_allowed: Bool
            var font_size: Double
            var view_mode: String
            var ui_on_screen_observed: Bool
            var note: String
            var ui_actions: [[String: String]]
            var submits: [SubmitRecord]
        }
        let box = Box(
            written_cst: Self.cstNow(),
            capture_status: CapturePath.shared.status.rawValue,
            capture_started_this_process: CapturePath.shared.startedThisProcess,
            capture_interlock_allowed: CapturePath.captureAllowedByInterlock,
            font_size: Double(fontSize),
            view_mode: viewMode,
            ui_on_screen_observed: false,
            note: "No screen observation is asserted. Window visibility and capture flags are runtime metadata, not proof of pixels or real ASR/MT. Inspect each event source, kind and session for provenance; this writer does not classify all events as synthetic.",
            ui_actions: uiActions,
            submits: submits
        )
        do {
            let data = try enc.encode(box)
            try data.write(to: URL(fileURLWithPath: submitLogPath), options: .atomic)
            appendAppLog("wrote submit log \(submitLogPath) n=\(submits.count)")
        } catch {
            let message = "submit_log_write_failed [\(submitLogPath)]: \(error.localizedDescription)"
            appendAppLog(message)
            return message
        }
        _ = payload
        return nil
    }


    @objc func saveSessionClicked() {
        recordUIAction("save_session", sessionExportPath)
        let result = persistSessionText(reason: "manual_save")
        refreshUserFacingStatus(persist: result, preferProcessing: !receivedDone && textPersistArmed)
        appendAppLog("save session clicked ok=\(result.ok) error=\(result.error) → \(sessionExportPath.isEmpty ? exportDir : sessionExportPath)")
    }

    @objc func exportDiagnosticClicked() {
        writeDiagnosticExport()
        let error = writeSubmitLog()
        recordUIAction("export_diagnostic", diagnosticExportPath)
        // Diagnostic export has its own log/file contract; do not claim unverified success.
        setOperationalStatus(error.map { "状态：保存失败；\($0)；可再次点击「导出诊断」重试，内存文字仍保留" }
            ?? "状态：诊断导出已请求（请核对文件与日志，采集关闭）")
        appendAppLog("export diagnostic clicked submit_error=\(error ?? "")")
    }

    @objc func exportModeChanged() {
        let map = ["全部": "all", "活路": "live", "文件流式": "file_stream", "文件整段": "file_pipeline"]
        let title = exportModePopup?.selectedItem?.title ?? "全部"
        exportMode = map[title] ?? "all"
        recordUIAction("export_mode", exportMode)
        appendAppLog("export mode selected \(exportMode) (control exists; not a human-observed click unless noted)")
    }

    func selftestInjectJobPath() -> String {
        guard !exportDir.isEmpty else { return "" }
        return (exportDir as NSString).appendingPathComponent("run/selftest-inject-job.json")
    }

    func startSelftestInjectWatcher() {
        guard !exportDir.isEmpty, !isHeadlessSelfTest else { return }
        // Inert unless a self-test later writes run/selftest-inject-job.json.
        // Official double-click never creates that file. No device APIs.
        selftestInjectWatcher = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.maybeRunSelftestInject()
        }
    }

    func maybeRunSelftestInject() {
        guard !selftestInjectStarted else { return }
        let path = selftestInjectJobPath()
        guard !path.isEmpty, FileManager.default.isReadableFile(atPath: path) else { return }
        guard workerReady, livePort > 0 else { return }
        selftestInjectStarted = true
        selftestInjectWatcher?.invalidate()
        selftestInjectWatcher = nil
        // Same budget / auto-stop arming as the Start button, but beginSyntheticSession
        // (no AV/SCK, no speakers, no CEO devices). The feed itself does not send END_UTT.
        if !exportDir.isEmpty {
            _ = CapturePath.shared.configureSessionBudget(exportDir: exportDir, sessionId: sessionId, limitS: effectiveBudgetLimitS())
        }
        appendAppLog("selftest_inject_start auto_stop=\(shortTestAutoStopEnabled) limit_explicit=\(shortTestLimitExplicit) short_limit_s=\(shortTestLimitS) budget_limit_s=\(effectiveBudgetLimitS()) live=\(livePort) (no --short-test-limit-s on this formal open; no device capture)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runSelftestInjectJob(path)
        }
    }

    func runSelftestInjectJob(_ path: String) {
        let cap = CapturePath.shared
        do {
            guard let data = FileManager.default.contents(atPath: path),
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                self.appendAppLog("selftest inject job unreadable \(path)")
                return
            }
            let sysPath = obj["system_wav"] as? String ?? ""
            let nearPath = obj["nearend_wav"] as? String ?? ""
            if sysPath.isEmpty || nearPath.isEmpty {
                self.appendAppLog("selftest inject job missing system_wav or nearend_wav")
                return
            }
            if let raw = obj["inference_backend"] as? String {
                if raw != InferenceBackend.api.rawValue {
                    self.appendAppLog("selftest inject inference_backend=\(raw) ignored; v30 has no local model option")
                }
                if Thread.isMainThread {
                    self.applyInferenceBackend(.api, explainIfAPI: false)
                } else {
                    DispatchQueue.main.sync {
                        self.applyInferenceBackend(.api, explainIfAPI: false)
                    }
                }
            }
            let sys = try RealtimeSyntheticFeed.load(URL(fileURLWithPath: sysPath))
            let near = try RealtimeSyntheticFeed.load(URL(fileURLWithPath: nearPath))
            let clock = UnifiedClock()
            // Long enough for a multi-minute 1x feed; not a device buffer.
            let nearRing = MemoryPCMRing(sourceTag: CaptureSource.nearendMic.rawValue, maxSeconds: 600)
            let sysRing = MemoryPCMRing(sourceTag: CaptureSource.systemAudio.rawValue, maxSeconds: 600)
            cap.configureTransport(host: self.workerHost, port: self.livePort, timeout: self.connectTimeout, sessionId: self.sessionId)
            let labels: [String: String] = [
                CaptureSource.nearendMic.rawValue: "自测注入近端（非真实麦克风）",
                CaptureSource.systemAudio.rawValue: "自测注入系统声（非真实系统音频）"
            ]
            try cap.beginSyntheticSession(
                rings: [nearRing, sysRing],
                clock: clock,
                sessionId: self.sessionId,
                sourceLabels: labels,
                silenceHoldS: 0.6,
                maxUtteranceS: 12.0
            )
            DispatchQueue.main.sync {
                self.armAutoStopIfEnabled()
                self.setOperationalStatus("状态：自测注入采集中（无设备）")
                self.appendAppLog("selftest_inject_session_running status=\(cap.status.rawValue) auto_stop=\(self.shortTestAutoStopEnabled) first_success=\(cap.firstSuccessfulStartAt != nil) deviceApi=\(cap.deviceApiEntered) budget_limit_s=\(self.effectiveBudgetLimitS())")
            }
            let wall0 = Date()
            let hops = RealtimeSyntheticFeed.feedTwoRings1x(
                aSamples: near, aRing: nearRing,
                bSamples: sys, bRing: sysRing,
                into: cap,
                clock: clock,
                hopS: 0.10
            )
            let wallFeedS = Date().timeIntervalSince(wall0)
            self.appendAppLog("selftest_inject_feed_done wall=\(wallFeedS) hops=\(hops.count) deviceApi=\(cap.deviceApiEntered) status=\(cap.status.rawValue) script_sent_endOfUtterance=false")
            DispatchQueue.main.sync {
                let stillRunning = (cap.status == .running)
                self.appendAppLog("selftest_inject_before_stop still_running=\(stillRunning) auto_stop=\(self.shortTestAutoStopEnabled) deviceApi=\(cap.deviceApiEntered)")
                _ = cap.finishCaptureSession(reason: "selftest_inject_complete", sendEndAll: false)
                self.textPersistArmed = true
                let persist = self.persistSessionText(reason: "selftest_inject_complete")
                self.writeDiagnosticExport(reason: "selftest_inject_complete")
                self.appendAppLog("selftest_inject_complete persist_ok=\(persist.ok) status=\(cap.status.rawValue)")
            }
        } catch {
            self.appendAppLog("selftest inject failed: \(error)")
        }
    }

    func maybeRunV6Regression() {

        guard !injectJobPath.isEmpty, !injectionStarted else { return }
        injectionStarted = true
        DispatchQueue.global(qos: .userInitiated).async {
            self.runV6Regression()
        }
    }

    func recordProtocolTrace(_ ev: [String: Any]) {
        assert(Thread.isMainThread)
        let eventId = ev["event_id"] as? String ?? ""
        let source = ev["source"] as? String ?? ""
        let sourceLabel = ev["source_label"] as? String ?? source
        let reason = ev["segment_reason"] as? String ?? ""
        let tContent = ev["t_content_s"] as? Double
        let n = ev["n_samples"] as? Int ?? Int(ev["n_samples"] as? Double ?? 0)
        let rec = SubmitRecord(
            event_id: eventId,
            revision: ev["revision"] as? Int ?? 1,
            state: ev["state"] as? String ?? "final",
            source: source,
            source_label: sourceLabel,
            source_file: ev["source_file"] as? String ?? "",
            kind: "protocol_sink",
            asr_text: ev["asr_text"] as? String ?? "(协议接收端，非真实ASR)",
            mt_text: ev["mt_text"] as? String ?? "",
            mt_to: "",
            direction_reason: reason,
            t_model_response_unix: ev["t_recv_unix"] as? Double,
            t_model_response_cst: ev["t_recv_cst"] as? String ?? "",
            t_ui_submit_main_thread_unix: Date().timeIntervalSince1970,
            t_ui_submit_cst: Self.cstNow(),
            delta_model_to_submit_s: nil,
            ui_submitted: true,
            ui_window_is_visible: (fullWindow?.isVisible ?? false) || (floatPanel?.isVisible ?? false),
            ui_on_screen_observed: false,
            session_id: ev["session_id"] as? String ?? sessionId,
            path_kind: "live",
            segment_reason: reason,
            t_content_s: tContent,
            note: "protocol-sink event, NOT real ASR or translation. n_samples=\(n)"
        )
        submits.append(rec)
        protocolTraces.append(rec)
        if utterances.first(where: { $0.eventId == eventId }) == nil {
            utterances.append(Utterance(eventId: eventId, revision: rec.revision, state: rec.state, source: source, sourceLabel: sourceLabel, asr: rec.asr_text, mt: rec.mt_text, mtTo: "", kind: "protocol_sink"))
        }
        refreshText()
        refreshUserFacingStatus()
    }

    func regressionSidecarURL() -> URL? {
        let dir = sessionDir()
        guard !dir.isEmpty else { return nil }
        return URL(fileURLWithPath: dir).appendingPathComponent("v5_regression_records.json")
    }

    @discardableResult
    func persistRegressionRecords(_ records: [[String: Any]], extra: [String: Any] = [:]) -> Bool {
        guard let url = regressionSidecarURL() else { return false }
        var box: [String: Any] = [
            "written_cst": Self.cstNow(),
            "n_records": records.count,
            "records": records,
            "note": "Written from the regression thread before quit-on-done. Call path and failure-injection facts. Not PCM."
        ]
        for (k, v) in extra { box[k] = v }
        do {
            let data = try JSONSerialization.data(withJSONObject: box, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
            appendAppLog("wrote regression sidecar \(url.path)")
            return true
        } catch {
            appendAppLog("regression sidecar error \(error)")
            return false
        }
    }

    func loadRegressionSidecarIfNeeded() {
        if !injectRecords.isEmpty { return }
        guard let url = regressionSidecarURL() else { return }
        guard let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let recs = raw["records"] as? [[String: Any]] else { return }
        injectRecords = recs
        if let life = raw["lifecycle"] as? [[String: Any]], lifecycleRecords.isEmpty {
            lifecycleRecords = life
        }
        appendAppLog("loaded regression sidecar n=\(recs.count)")
    }

    func runV6Regression() {
        let path = injectJobPath
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let job = raw as? [[String: Any]] else {
            self.appendAppLog("inject job unreadable \(path)")
            return
        }
        var wavs: [String: URL] = [:]
        for item in job {
            if item["mt_to"] != nil {
                self.appendAppLog("REFUSING inject item with mt_to")
                continue
            }
            let sid = item["id"] as? String ?? ""
            wavs[sid] = URL(fileURLWithPath: item["wav"] as? String ?? "")
        }
        guard let zhURL = wavs["zh_plain"], let enURL = wavs["en_plain"] else {
            self.appendAppLog("inject job missing zh_plain or en_plain")
            return
        }
        var records: [[String: Any]] = []
        let cap = CapturePath.shared

        // 0) Three-mode plans must actually differ, and start(mode:) must use the selected mode.
        // Interlock is off: start must throw before prepare/devices/pump for every mode.
        let modes: [CaptureStartMode] = [.nearendOnly, .systemOnly, .both]
        var plans: [[String: Any]] = []
        for mode in modes {
            let plan = CapturePath.startPlan(for: mode)
            var rec = plan.asRecord()
            rec["kind"] = "capture_mode_plan"
            plans.append(rec)
            records.append(rec)
        }
        let near = plans[0], sys = plans[1], both = plans[2]
        let plansDistinct = (near["would_start_nearend"] as? Bool == true && near["would_start_system"] as? Bool == false)
            && (sys["would_start_nearend"] as? Bool == false && sys["would_start_system"] as? Bool == true)
            && (both["would_start_nearend"] as? Bool == true && both["would_start_system"] as? Bool == true)
        records.append([
            "kind": "capture_mode_plan_cross_check",
            "plans_distinct_and_correct": plansDistinct,
            "note": "nearend_only must not start system; system_only must not start nearend; both starts both. Shared with performStart."
        ])
        for mode in modes {
            var rec: [String: Any] = [
                "kind": "interlock_start_uses_selected_mode",
                "mode": mode.rawValue,
                "used_function": "start(mode:)",
                "plan": CapturePath.startPlan(for: mode).asRecord(),
                "device_api_entered_before": cap.deviceApiEntered,
                "pump_started_before": cap.pumpStarted,
                "interlock_allowed": CapturePath.captureAllowedByInterlock
            ]
            do {
                try cap.start(mode: mode)
                rec["ok"] = false
                rec["unexpected"] = "start succeeded while interlock is off"
            } catch {
                rec["ok"] = true
                rec["error"] = String(describing: error)
            }
            rec["device_api_entered_after"] = cap.deviceApiEntered
            rec["pump_started_after"] = cap.pumpStarted
            rec["started_this_process"] = cap.startedThisProcess
            records.append(rec)
            self.appendAppLog("mode start(\(mode.rawValue)) deviceApi=\(cap.deviceApiEntered) pump=\(cap.pumpStarted) rec_ok=\(rec["ok"] ?? "?")")
        }
        _ = self.persistRegressionRecords(records, extra: ["phase": "after_mode_plans", "lifecycle": cap.lifecycleLog])

        // 1) Controllable connect failure through the SAME prepareLiveTransport. Must not enter device APIs or start pump.
        cap.configureTransport(host: "127.0.0.1", port: 30111, timeout: 1.0, sessionId: "sess-v6-fail")
        var failRec: [String: Any] = [
            "kind": "connect_failure_injection",
            "used_function": "prepareLiveTransport",
            "bypassed_with_separate_attach": false,
            "target": "127.0.0.1:30111",
            "device_api_entered_before": cap.deviceApiEntered,
            "pump_started_before": cap.pumpStarted
        ]
        do {
            _ = try cap.prepareLiveTransport()
            failRec["ok"] = false
            failRec["unexpected"] = "prepare succeeded against a closed port"
        } catch {
            failRec["ok"] = true
            failRec["error"] = String(describing: error)
        }
        failRec["device_api_entered_after"] = cap.deviceApiEntered
        failRec["pump_started_after"] = cap.pumpStarted
        failRec["started_this_process"] = cap.startedThisProcess
        failRec["lifecycle"] = cap.lifecycleLog
        failRec["note"] = "Failure must not start AV/SCK or pump or silently drop frames."
        records.append(failRec)
        self.appendAppLog("connect failure test deviceApi=\(cap.deviceApiEntered) pump=\(cap.pumpStarted) rec_ok=\(failRec["ok"] ?? "?")")
        _ = self.persistRegressionRecords(records, extra: ["phase": "after_connect_failure", "lifecycle": cap.lifecycleLog])

        // 2) Parallel dual-ring 1x through beginSyntheticSession → prepareLiveTransport (same prepare), no device APIs.
        do {
            let zh = try RealtimeSyntheticFeed.load(zhURL)
            let en = try RealtimeSyntheticFeed.load(enURL)
            let zhFeed = RealtimeSyntheticFeed.concat([zh, RealtimeSyntheticFeed.silence(seconds: 0.8)])
            let enFeed = RealtimeSyntheticFeed.concat([en, RealtimeSyntheticFeed.silence(seconds: 0.8)])
            let clock = UnifiedClock()
            let near = MemoryPCMRing(sourceTag: CaptureSource.nearendMic.rawValue, maxSeconds: 60)
            let sys = MemoryPCMRing(sourceTag: CaptureSource.systemAudio.rawValue, maxSeconds: 60)
            cap.configureTransport(host: self.workerHost, port: self.livePort, timeout: self.connectTimeout, sessionId: "sess-v6-dual")
            let labels: [String: String] = [
                CaptureSource.nearendMic.rawValue: "合成近端（非真实麦克风，并行双环1x）",
                CaptureSource.systemAudio.rawValue: "合成系统音（非真实系统音频，并行双环1x）"
            ]
            try cap.beginSyntheticSession(
                rings: [near, sys],
                clock: clock,
                sessionId: "sess-v6-dual",
                sourceLabels: labels,
                silenceHoldS: 0.6,
                maxUtteranceS: 12.0
            )
            let wall0 = Date()
            let hops = RealtimeSyntheticFeed.feedTwoRings1x(
                aSamples: zhFeed, aRing: near,
                bSamples: enFeed, bRing: sys,
                into: cap, clock: clock
            )
            let wallFeedS = Date().timeIntervalSince(wall0)
            Thread.sleep(forTimeInterval: 0.25)
            let stats = cap.finishSession(endFlags: LiveFlags.endOfSession | LiveFlags.endAll)
            var rec: [String: Any] = [
                "kind": "parallel_dual_ring_1x",
                "used_function": "beginSyntheticSession→prepareLiveTransport",
                "bypassed_with_separate_attach": false,
                "device_api_entered": cap.deviceApiEntered,
                "real_capture_started": cap.startedThisProcess,
                "live_dual_capture": false,
                "note": "Simulated parallel dual-ring 1x into the SAME production prepare/pump; real local Qwen/Hy-MT2 worker, not protocol sink. Not device dual-path.",
                "nearend_tag": CaptureSource.nearendMic.rawValue,
                "system_tag": CaptureSource.systemAudio.rawValue,
                "nearend_samples": zhFeed.count,
                "system_samples": enFeed.count,
                "nearend_duration_s": Double(zhFeed.count) / 16000.0,
                "system_duration_s": Double(enFeed.count) / 16000.0,
                "wall_feed_s": wallFeedS,
                "n_feed_hops": hops.count,
                "hop_s_target": 0.10,
                "used_readAllChunks_dump": false,
                "script_sent_endOfUtterance": false,
                "pump_stats": stats,
                "feed_hops_head": Array(hops.prefix(6)),
                "feed_hops_tail": Array(hops.suffix(6)),
                "feeds_by_source": [
                    CaptureSource.nearendMic.rawValue: hops.filter { ($0["source"] as? String) == CaptureSource.nearendMic.rawValue }.count,
                    CaptureSource.systemAudio.rawValue: hops.filter { ($0["source"] as? String) == CaptureSource.systemAudio.rawValue }.count
                ],
                "lifecycle": cap.lifecycleLog,
                "pcm_logged": false
            ]
            records.append(rec)
            self.appendAppLog("dual-ring 1x done wall=\(wallFeedS) hops=\(hops.count) deviceApi=\(cap.deviceApiEntered)")
        } catch {
            records.append(["kind": "parallel_dual_ring_1x", "ok": false, "error": String(describing: error)])
            self.appendAppLog("dual-ring failed \(error)")
        }

        // Persist on this thread BEFORE touching the main queue. The worker's done event
        // can trigger quit-when-done on main and would otherwise deadlock main.sync.
        _ = self.persistRegressionRecords(records, extra: ["phase": "after_dual_ring", "lifecycle": cap.lifecycleLog, "n_protocol_traces_hint": "see diagnostic after main merge"])
        DispatchQueue.main.async {
            self.injectRecords = records
            self.lifecycleRecords.append(contentsOf: cap.lifecycleLog)
            self.writeDiagnosticExport()
            self.appendAppLog("v6 regression complete records=\(records.count)")
        }
    }

    func sessionDir() -> String {
        if !exportDir.isEmpty { return exportDir }
        if !sessionExportPath.isEmpty { return URL(fileURLWithPath: sessionExportPath).deletingLastPathComponent().path }
        if !submitLogPath.isEmpty { return URL(fileURLWithPath: submitLogPath).deletingLastPathComponent().path }
        return ""
    }

    @discardableResult
    func writeSessionTranscriptVariants() -> String? {
        let dir = sessionDir()
        guard !dir.isEmpty else { return "transcript_variants_failed: empty_session_dir" }
        var errors: [String] = []
        if let error = writeSessionTranscript(filterMode: "all", toPath: sessionExportPath.isEmpty ? URL(fileURLWithPath: dir).appendingPathComponent("session_transcript.txt").path : sessionExportPath) { errors.append(error) }
        if let error = writeSessionTranscript(filterMode: "live", toPath: URL(fileURLWithPath: dir).appendingPathComponent("session_transcript_live.txt").path) { errors.append(error) }
        if let error = writeSessionTranscript(filterMode: "file_stream", toPath: URL(fileURLWithPath: dir).appendingPathComponent("session_transcript_file_stream.txt").path) { errors.append(error) }
        if let error = writeSessionTranscript(filterMode: "file_pipeline", toPath: URL(fileURLWithPath: dir).appendingPathComponent("session_transcript_file_pipeline.txt").path) { errors.append(error) }
        return errors.isEmpty ? nil : errors.joined(separator: "; ")
    }

    @discardableResult
    func writeSessionTranscript(filterMode: String = "all", toPath: String? = nil) -> String? {
        let dir = sessionDir()
        guard !dir.isEmpty else { return "transcript_write_failed: empty_session_dir" }
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            return "transcript_mkdir_failed [\(dir)]: \(error.localizedDescription)"
        }
        let defaultName = filterMode == "all" ? "session_transcript.txt" : "session_transcript_\(filterMode).txt"
        let txtPath = (toPath?.isEmpty == false ? toPath! : URL(fileURLWithPath: dir).appendingPathComponent(defaultName).path)
        let jsonPath = URL(fileURLWithPath: txtPath).deletingPathExtension().appendingPathExtension("json")
        // One final row per event_id (last final wins). Never dedupe by identical text.
        func matches(_ s: SubmitRecord) -> Bool {
            if filterMode == "all" { return true }
            if filterMode == "live" { return s.path_kind == "live" || s.kind == "live_stream" || s.session_id.hasPrefix("sess-v4-live") || s.session_id.hasPrefix("sess-v6") }
            if filterMode == "file_stream" { return s.path_kind == "file_stream" || s.kind == "file_stream" }
            if filterMode == "file_pipeline" { return s.path_kind == "file_pipeline" || s.kind == "file_pipeline" }
            return s.path_kind == filterMode || s.session_id == filterMode
        }
        var finals: [String: SubmitRecord] = [:]
        var seen: [String: SubmitRecord] = [:]
        for s in submits where matches(s) {
            seen[s.event_id] = s
            if s.state == "final" { finals[s.event_id] = s }
        }
        func contentOrder(_ a: SubmitRecord, _ b: SubmitRecord) -> Bool {
            let ka = CaptionOrderPolicy.startKey(a.t_content_start_rel_s, arrivalIndex: Int(a.t_ui_submit_main_thread_unix))
            let kb = CaptionOrderPolicy.startKey(b.t_content_start_rel_s, arrivalIndex: Int(b.t_ui_submit_main_thread_unix))
            if ka != kb { return ka < kb }
            return a.t_ui_submit_main_thread_unix < b.t_ui_submit_main_thread_unix
        }
        let finalList = finals.values.filter { CaptionOrderPolicy.shouldDisplay(textVisible: CaptionOrderPolicy.isVisibleText(asr: $0.asr_text, mt: $0.mt_text), flaggedVisible: $0.display_visible) }.sorted(by: contentOrder)
        let unfinal = seen.values.filter { finals[$0.event_id] == nil && CaptionOrderPolicy.shouldDisplay(textVisible: CaptionOrderPolicy.isVisibleText(asr: $0.asr_text, mt: $0.mt_text), flaggedVisible: $0.display_visible) }.sorted(by: contentOrder)
        let written = Self.cstNow()
        let hasProtocol = finalList.contains(where: { $0.kind == "protocol_sink" }) || unfinal.contains(where: { $0.kind == "protocol_sink" })
        var textLines: [String] = [
            "SimIntMin 会话稿（仅终稿；与诊断日志分开；按会话/模式筛选=\(filterMode)）",
            "导出时间 \(written)  筛选=\(filterMode)",
            "时间口径：排序用 t_content_start_rel_s（能量起点，采集内容时钟），不是模型完成或 UI 提交时间。t_content_s 仅为句窗时长，不是会话绝对起点。空文本与同源晚到重复句不进入可见稿。",
            hasProtocol ? "【本稿含协议接收端事件，不是真实ASR或翻译结果。】" : "【本稿来源未混入协议接收端占位。】",
            "内容起点rel_s\t内容终点rel_s\t模型完成\t提交\t来源\t会话\t句ID\t切分\t原文\t译文"
        ]
        var jsonRows: [[String: Any]] = []
        for s in finalList {
            let label = s.source_label.isEmpty ? s.source : s.source_label
            let startRel = s.t_content_start_rel_s.map { String($0) } ?? ""
            let endRel = s.t_content_end_rel_s.map { String($0) } ?? ""
            textLines.append("\(startRel)\t\(endRel)\t\(s.t_model_response_cst)\t\(s.t_ui_submit_cst)\t\(label)\t\(s.session_id)\t\(s.event_id)\t\(s.segment_reason)\t\(s.asr_text)\t\(s.mt_text)")
            jsonRows.append([
                "event_id": s.event_id,
                "session_id": s.session_id,
                "path_kind": s.path_kind,
                "source": s.source,
                "source_label": label,
                "t_content_s": s.t_content_s as Any,
                "t_content_start_rel_s": s.t_content_start_rel_s as Any,
                "t_content_end_rel_s": s.t_content_end_rel_s as Any,
                "t_content_start_cst": s.t_content_start_cst,
                "t_model_response_cst": s.t_model_response_cst,
                "t_ui_submit_cst": s.t_ui_submit_cst,
                "export_written_cst": written,
                "segment_reason": s.segment_reason,
                "original": s.asr_text,
                "translation": s.mt_text,
                "mt_to": s.mt_to,
                "state": "final",
                "kind": s.kind
            ])
        }
        if !unfinal.isEmpty {
            textLines.append("")
            textLines.append("未定稿（会话结束时该句尚无 final）")
            for s in unfinal {
                let label = s.source_label.isEmpty ? s.source : s.source_label
                textLines.append("\(s.t_model_response_cst)\t\(s.session_id)\t\(s.event_id)#\(s.revision)\t\(s.asr_text)\t\(s.mt_text)\tstate=\(s.state)")
            }
        }
        do {
            try textLines.joined(separator: "\n").appending("\n").write(to: URL(fileURLWithPath: txtPath), atomically: true, encoding: .utf8)
            let box: [String: Any] = [
                "written_cst": written,
                "export_mode": filterMode,
                "n_final": finalList.count,
                "n_unfinalized": unfinal.count,
                "finals": jsonRows,
                "note": "User-facing session transcript filtered by session/mode. Not a diagnostic dump. Same text different IDs kept. No PCM. written_cst is export time, not model-complete. protocol_sink events are NOT real ASR or translation.",
                "contains_protocol_sink": hasProtocol
            ]
            let data = try JSONSerialization.data(withJSONObject: box, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: jsonPath, options: .atomic)
            appendAppLog("wrote session transcript \(txtPath) mode=\(filterMode) finals=\(finalList.count) unfinal=\(unfinal.count)")
        } catch {
            let message = "transcript_write_failed [\(txtPath), \(jsonPath.path)]: \(error.localizedDescription)"
            appendAppLog(message)
            return message
        }
        return nil
    }

    func writeDiagnosticExport() {
        writeDiagnosticExport(reason: "periodic_or_legacy")
    }

    func writeDiagnosticExport(reason: String) {
        let dir = sessionDir()
        guard !dir.isEmpty else { return }
        loadRegressionSidecarIfNeeded()
        DiagnosticExport.write(
            toDir: dir,
            reason: reason,
            extra: [
                "ui_on_screen_observed": false,
                "font_size": Double(fontSize),
                "view_mode": viewMode,
                "ui_actions": uiActions,
                "inject_records": injectRecords,
                "pump_stats_ui": pumpStats,
                "feed_records_ui": feedRecords,
                "lifecycle_ui": lifecycleRecords,
                "n_submits": submits.count,
                "n_protocol_traces": protocolTraces.count,
                "diagnostic_export_path_override": diagnosticExportPath
            ]
        )
        if !diagnosticExportPath.isEmpty {
            let src = URL(fileURLWithPath: dir).appendingPathComponent("diagnostic_export.json")
            try? FileManager.default.copyItem(at: src, to: URL(fileURLWithPath: diagnosticExportPath))
        }
        appendAppLog("wrote diagnostic export reason=\(reason) dir=\(dir)")
    }

    func persistSessionText(reason: String, extra: [String: Any] = [:]) -> SessionTextPersistResult {
        let dir = sessionDir()
        var rows: [[String: Any]] = []
        let orderedSubmits = submits.enumerated().sorted { a, b in
            let ka = CaptionOrderPolicy.startKey(a.element.t_content_start_rel_s, arrivalIndex: a.offset)
            let kb = CaptionOrderPolicy.startKey(b.element.t_content_start_rel_s, arrivalIndex: b.offset)
            if ka != kb { return ka < kb }
            return a.offset < b.offset
        }.map(\.element)
        for s in orderedSubmits {
            rows.append([
                "time_cst": s.t_content_start_cst.isEmpty ? s.t_ui_submit_cst : s.t_content_start_cst,
                "t_model_response_cst": s.t_model_response_cst,
                "t_content_start_rel_s": s.t_content_start_rel_s as Any,
                "t_content_end_rel_s": s.t_content_end_rel_s as Any,
                "t_ui_submit_cst": s.t_ui_submit_cst,
                "source": s.source,
                "source_label": s.source_label,
                "event_id": s.event_id,
                "revision": s.revision,
                "state": s.state,
                "original": s.asr_text,
                "translation": s.mt_text,
                "mt_to": s.mt_to,
                "segment_reason": s.segment_reason,
                "kind": s.kind,
                "display_visible": s.display_visible
            ])
        }
        var info = extra
        info["received_done"] = receivedDone
        info["text_persist_armed"] = textPersistArmed
        info["persist_grace_s"] = persistGraceS
        info["send_end_all"] = false
        let completeness = ExitAndSavePolicy.completeness(persistOk: true, receivedDone: receivedDone, armed: textPersistArmed, nFinals: rows.filter { ($0["state"] as? String) == "final" }.count)
        // Completeness is finalized after the write attempt below; placeholder assumes success then corrected if write fails.
        info["save_completeness_if_write_ok"] = completeness.rawValue
        info["note_completeness"] = "Writing some subtitle rows is not sufficient to claim the last translation is complete. complete requires received_done."
        info["save_scope"] = "core_text_only_pending_requested_exports"
        var r = SessionTextPersist.write(dir: dir, reason: reason, rows: rows, cst: Self.cstNow(), extra: info)
        if r.ok {
            var errors: [String] = []
            if let error = writeSubmitLog() { errors.append(error) }
            if let error = writeSessionTranscriptVariants() { errors.append(error) }
            if !errors.isEmpty {
                r.ok = false
                r.error = errors.joined(separator: "; ")
            }
        }
        info["save_scope"] = "all_requested_text_exports"
        info["save_completeness"] = ExitAndSavePolicy.completeness(persistOk: r.ok, receivedDone: receivedDone, armed: textPersistArmed, nFinals: r.nFinals).rawValue
        if !r.recordPath.isEmpty {
            r = SessionTextPersist.finalizeRecord(result: r, extra: info)
        }
        let actual = ExitAndSavePolicy.completeness(persistOk: r.ok, receivedDone: receivedDone, armed: textPersistArmed, nFinals: r.nFinals)
        lastSaveCompleteness = actual
        if r.ok {
            appendAppLog("persist reason=\(reason) ok=true n=\(r.nRows) finals=\(r.nFinals) completeness=\(actual.rawValue) received_done=\(receivedDone) dir=\(dir)")
        } else {
            appendAppLog("persist reason=\(reason) ok=false error=\(r.error) n=\(r.nRows) completeness=\(actual.rawValue) dir=\(dir)")
        }
        return r
    }

    @discardableResult
    func writeBilingualExport() -> SessionTextPersistResult {
        // Legacy entry uses the same checked save chain; no separate swallowing serializer.
        return persistSessionText(reason: "bilingual_export")
    }

    func finishAndMaybeQuit() {
        loadRegressionSidecarIfNeeded()
        let result = persistSessionText(reason: "finish_and_maybe_quit")
        refreshUserFacingStatus(persist: result, preferProcessing: !receivedDone && textPersistArmed)
        guard result.ok else {
            appendAppLog("finish-and-quit held: save failed; memory and connections retained error=\(result.error)")
            return
        }
        writeDiagnosticExport()
        liveClient?.close()
        client?.close()
        appendAppLog("quit; capture still \(CapturePath.shared.status.rawValue) started=\(CapturePath.shared.startedThisProcess)")
        NSApp.terminate(nil)
    }

    func appendAppLog(_ s: String) {
        let line = "[\(Self.cstNow())] \(s)\n"
        if let path = ProcessInfo.processInfo.environment["SIMINT_APP_LOG"] , !path.isEmpty {
            if let h = FileHandle(forWritingAtPath: path) {
                defer { try? h.close() }
                h.seekToEndOfFile()
                if let d = line.data(using: .utf8) { h.write(d) }
            } else {
                FileManager.default.createFile(atPath: path, contents: line.data(using: .utf8))
            }
        } else {
            fputs(line, stderr)
        }
    }

    static func cstNow() -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss 'CST'"
        return f.string(from: Date())
    }

    func configureTextView(_ tv: NSTextView, floating: Bool) {
        tv.isEditable = false; tv.isRichText = true; tv.isSelectable = true
        tv.drawsBackground = !floating; tv.backgroundColor = floating ? .clear : .white
        tv.minSize = NSSize(width: 0, height: 0); tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true; tv.isHorizontallyResizable = false; tv.autoresizingMask = [.width]
        tv.textContainerInset = NSSize(width: floating ? 12 : 24, height: floating ? 8 : 22)
        tv.textContainer?.widthTracksTextView = true; tv.textContainer?.heightTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: max(1, tv.frame.width - tv.textContainerInset.width * 2), height: CGFloat.greatestFiniteMagnitude)
    }

    func syncCaptureControl() {
        let state = CaptureControlPresentation.resolve(status: CapturePath.shared.status.rawValue, pending: captureStartPending)
        captureSwitch?.showsRunning = state.isOn; captureSwitch?.isEnabled = state.enabled
        captureSwitch?.setAccessibilityLabel("采集开关，\(state.label)")
        captureStateLabel?.stringValue = state.label
        captureStateLabel?.textColor = state.isOn ? NSColor(calibratedRed: 0.28, green: 0.43, blue: 0.60, alpha: 1) : .secondaryLabelColor
        captureModePopup?.isEnabled = !state.isOn && state.enabled
        let capStatus = CapturePath.shared.status
        let isRunning = capStatus == .running
        if uiState.running != isRunning { uiState.running = isRunning }
        let isPending = captureStartPending || capStatus == .starting || capStatus == .stopping
        if uiState.pending != isPending { uiState.pending = isPending }
        if uiState.statusLabel != state.label { uiState.statusLabel = state.label }
        if uiState.captureMode != captureMode { uiState.captureMode = captureMode }
        let floatingVisible = floatPanel?.isVisible ?? false
        if uiState.showFloating != floatingVisible { uiState.showFloating = floatingVisible }
        if isRunning {
            if uiState.sessionStartedAt == nil { uiState.sessionStartedAt = Date() }
        } else if capStatus != .starting && capStatus != .stopping && !captureStartPending {
            if uiState.sessionStartedAt != nil { uiState.sessionStartedAt = nil }
        }
    }

    @objc func captureToggleTapped() {
        if CapturePath.shared.status == .running { captureStop(); syncCaptureControl(); return }
        guard !captureStartPending, CapturePath.shared.status != .starting, CapturePath.shared.status != .stopping else { return }
        guard !exitTransactionActive, (fullWindow?.isVisible ?? false) || (floatPanel?.isVisible ?? false) else {
            captureRequestGeneration += 1; captureStartPending = false
            appendAppLog("start not queued: no visible window or exit transaction active")
            syncCaptureControl(); return
        }
        captureStartPending = true; captureRequestGeneration += 1
        let generation = captureRequestGeneration
        syncCaptureControl()
        // Same main queue and original controller; recheck the visibility boundary at execution.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.captureStartPending, generation == self.captureRequestGeneration else { return }
            guard !self.exitTransactionActive, (self.fullWindow?.isVisible ?? false) || (self.floatPanel?.isVisible ?? false) else {
                self.captureRequestGeneration += 1; self.captureStartPending = false
                self.appendAppLog("queued start cancelled: no visible window or exit transaction active")
                self.syncCaptureControl(); return
            }
            self.captureStartTapped()
            // A stop/exit/reentrant request may have created a newer generation during the call.
            if generation == self.captureRequestGeneration { self.captureStartPending = false }
            self.syncCaptureControl()
        }
    }

    @objc func mainFontSegment(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 { fontMinus() }
        if sender.selectedSegment == 2 { fontPlus() }
    }

    @objc func subtitleFontMinus() {
        subtitleFontSize = CGFloat(IndependentFontPolicy.adjusted(Double(subtitleFontSize), by: -2, scope: .subtitle))
        refreshText(); recordUIAction("subtitle_font", "size=\(Int(subtitleFontSize))")
    }

    @objc func subtitleFontPlus() {
        subtitleFontSize = CGFloat(IndependentFontPolicy.adjusted(Double(subtitleFontSize), by: 2, scope: .subtitle))
        refreshText(); recordUIAction("subtitle_font", "size=\(Int(subtitleFontSize))")
    }

    func beginPresentationUpdate() {
        presentationUpdating = true; savedViewport = mainScroll?.contentView.bounds.origin ?? .zero
    }

    func styleConversation(_ rows: [CaptionUIRow], last: Utterance?) {
        if let view = fullText { CaptionStyling.apply(to: view, rows: rows, base: fontSize, floating: false) }
        if let view = floatText {
            let rows = last.map { [CaptionUIRow(source: $0.source, original: $0.asr, translation: $0.mt)] } ?? []
            CaptionStyling.apply(to: view, rows: rows, base: subtitleFontSize, floating: true)
        }
    }

    func endPresentationUpdate() {
        if let scroll = mainScroll, let doc = scroll.documentView {
            let target = followPolicy.following ? NSPoint(x: 0, y: max(0, doc.frame.height - scroll.contentView.bounds.height)) : savedViewport
            scroll.contentView.scroll(to: target); scroll.reflectScrolledClipView(scroll.contentView)
        }
        returnLatestButton?.isHidden = followPolicy.following; presentationUpdating = false
    }

    @objc func mainBoundsChanged(_ note: Notification) {
        guard !presentationUpdating, let scroll = mainScroll, let doc = scroll.documentView else { return }
        followPolicy.observeUserPosition(bottomGap: Double(max(0, doc.frame.height - scroll.contentView.bounds.maxY)))
        returnLatestButton?.isHidden = followPolicy.following
    }

    @objc func returnToLatest() {
        followPolicy.returnToLatest(); beginPresentationUpdate(); endPresentationUpdate()
    }

    @objc func exportScopeSelected(_ sender: NSMenuItem) {
        if let value = sender.representedObject as? String, ["all", "live", "file_stream", "file_pipeline"].contains(value) {
            exportMode = value; recordUIAction("export_mode", exportMode)
        }
    }

    @objc func testLimitMenuSelected(_ sender: NSMenuItem) {
        guard !shortTestLimitExplicit else { return }
        shortTestAutoStopEnabled.toggle()
        if shortTestAutoStopEnabled && CapturePath.shared.status == .running { armAutoStopIfEnabled() } else { cancelAutoStop() }
        sender.state = shortTestAutoStopEnabled ? .on : .off; recordUIAction("test_limit", String(shortTestAutoStopEnabled))
    }

    @objc func inferenceBackendSelected(_ sender: NSMenuItem) {
        applyInferenceBackend(.api, explainIfAPI: true)
    }

    @objc func showAPIConfigStatus(_ sender: NSMenuItem) {
        let configured = InferenceBackend.dashscopeKeyConfigured
        let alert = NSAlert()
        alert.messageText = "本机 API 配置"
        if configured {
            alert.informativeText = InferenceBackend.configHelpMessage + "\n\n当前状态：已配置。会议音频将发送到阿里云北京。钥匙内容不会显示。"
        } else {
            alert.informativeText = InferenceBackend.configHelpMessage + "\n\n当前状态：未配置。不会出假字，也不会改用本机模型。"
        }
        alert.alertStyle = .informational
        alert.addButton(withTitle: "知道了")
        alert.runModal()
        appendAppLog("api config status shown configured=\(configured) (key value is not logged or shown)")
    }

    func applyInferenceBackend(_ chosen: InferenceBackend, explainIfAPI: Bool) {
        inferenceBackend = .api
        if !exportDir.isEmpty {
            InferenceBackendIO.write(backend: .api, sessionDir: exportDir)
        }
        recordUIAction("inference_backend", InferenceBackend.api.rawValue)
        let configured = InferenceBackend.dashscopeKeyConfigured
        if configured {
            appendAppLog("inference backend selected api vendor=bailian configured=true external_send=true (key is read from the process environment only; value is not logged)")
            setOperationalStatus("状态：\(InferenceBackend.configuredAPIMessage)")
        } else {
            appendAppLog("inference backend selected api vendor=bailian configured=false external_send=false")
            setOperationalStatus("状态：\(InferenceBackend.unconfiguredAPIMessage)")
            if explainIfAPI {
                let alert = NSAlert()
                alert.messageText = "API 未接通"
                alert.informativeText = InferenceBackend.unconfiguredAPIMessage
                alert.alertStyle = .informational
                alert.addButton(withTitle: "知道了")
                _ = alert.runModal()
            }
        }
    }

}

@main
enum SimIntMain {
    static func main() {
        // Bundled product may start capture immediately; interlock stays off for unsigned loose binaries.
        if Bundle.main.bundleIdentifier == "com.simint.app" {
            ProductSession.enableBundledCaptureInterlock()
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
