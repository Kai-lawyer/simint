import Foundation

/// Counts and lifecycle only. Never stores PCM, base64, or raw audio.
struct PipelineCounters: Equatable {
    var callbackInvocations: Int = 0
    var callbackSamplesAppended: Int = 0
    var callbackEmpty: Int = 0
    var callbackBySource: [String: Int] = [:]
    var convertCalls: Int = 0
    var convertOutputSamples: Int = 0
    var convertEmptyOutput: Int = 0
    var convertErrors: Int = 0
    var ringAppendedSamplesBySource: [String: Int] = [:]
    var transportFramesSent: Int = 0
    var transportSamplesSent: Int = 0
    var transportSamplesSentBySource: [String: Int] = [:]
    var transportSendFailures: Int = 0
    var transportConnected: Bool = false
    var pumpFramesSent: Int = 0
    var pumpSamplesSent: Int = 0
    var pumpDropped: Int = 0
    var pumpSendsAfterStop: Int = 0
    var pumpBlockedNoClient: Int = 0
    var pumpSamplesSentBySource: [String: Int] = [:]
    var lateCallbackSamplesIgnored: Int = 0
    var lateCallbackSamplesIgnoredBySource: [String: Int] = [:]
    var nearSuppressedSamplesForSpeakerGuard: Int = 0
    var ringUnreadSamplesAtFlushBySource: [String: Int] = [:]
    var transportPersistedThisSession: Bool = false
    var ingestStoppedAtCst: String = ""

    func asRecord() -> [String: Any] {
        [
            "callback_invocations": callbackInvocations,
            "callback_samples_appended": callbackSamplesAppended,
            "callback_empty": callbackEmpty,
            "callback_by_source": callbackBySource,
            "convert_calls": convertCalls,
            "convert_output_samples": convertOutputSamples,
            "convert_empty_output": convertEmptyOutput,
            "convert_errors": convertErrors,
            "ring_appended_samples_by_source": ringAppendedSamplesBySource,
            "transport_frames_sent": transportFramesSent,
            "transport_samples_sent": transportSamplesSent,
            "transport_samples_sent_by_source": transportSamplesSentBySource,
            "transport_send_failures": transportSendFailures,
            "transport_connected": transportConnected,
            "pump_frames_sent": pumpFramesSent,
            "pump_samples_sent": pumpSamplesSent,
            "pump_dropped": pumpDropped,
            "pump_sends_after_stop": pumpSendsAfterStop,
            "pump_blocked_no_client": pumpBlockedNoClient,
            "pump_samples_sent_by_source": pumpSamplesSentBySource,
            "late_callback_samples_ignored": lateCallbackSamplesIgnored,
            "late_callback_samples_ignored_by_source": lateCallbackSamplesIgnoredBySource,
            "near_suppressed_samples_for_speaker_guard": nearSuppressedSamplesForSpeakerGuard,
            "ring_unread_samples_at_flush_by_source": ringUnreadSamplesAtFlushBySource,
            "transport_persisted_this_session": transportPersistedThisSession,
            "ingest_stopped_at_cst": ingestStoppedAtCst,
            "note": "Counts and clocks only. No PCM or base64. Transport totals may be persisted before the live client is closed."
        ]
    }
}

enum StartRequestResult: Equatable {
    case started
    case refusedAlreadyActive(status: String)
    case refusedBudgetExhausted(reason: String)
    case refusedNoSessionPrep(reason: String)
    case refusedRunHeld(reason: String)
    case failed(String)

    var isRefused: Bool {
        switch self {
        case .refusedAlreadyActive, .refusedBudgetExhausted, .refusedNoSessionPrep, .refusedRunHeld:
            return true
        default:
            return false
        }
    }
}
