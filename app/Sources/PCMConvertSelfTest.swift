import Foundation
import CoreMedia
import CoreAudio
import AVFoundation
import AppKit
import Darwin
import CryptoKit

/// Non-device CMSampleBuffer convert acceptance and v13 baseline.
/// Does not set SIMINT_ALLOW_CAPTURE, does not start SCK/mic/worker/llama, and does not play audio.
enum PCMConvertSelfTest {
    /// Optional local baseline source. It is not part of this repository, so the
    /// check is skipped unless SIMINT_V13_CAPTURE_PATH points at a copy.
    static var v13CapturePath: String {
        ProcessInfo.processInfo.environment["SIMINT_V13_CAPTURE_PATH"] ?? ""
    }
    static let v13CapturePathSHA256 = "31bb7f2e07f3525d80786e720e131c086b9bc5b83322fd672aa1b95e7a79d4a6"
    static let frames48k = 960
    static let srcRate = 48000.0
    static let dstRate = 16000.0
    static let expectedOut48k = 320 // Int(round(960 * 16000/48000))
    static let peak: Float = 0.25
    // Matches PCMConvert.resample's Int16(max(-1,min(1,x))*32767.0) truncation toward zero.
    static let expectedI16 = Int16(max(-1.0, min(1.0, Double(peak))) * 32767.0)
    /// Encode a unit float as signed Int16 using /32768.0 on decode (as PCMConvert does).
    /// 1.0 is clamped to 32767 to avoid overflowing Int16.
    static func int16FromUnit(_ x: Float) -> Int16 {
        let y = max(-1.0, min(1.0, Double(x)))
        if y >= 1.0 { return 32767 }
        if y <= -1.0 { return -32768 }
        return Int16(y * 32768.0)
    }

    static func runAndQuit(outPath: String) {
        let rec = run()
        writeJSON(rec, to: outPath)
        let passed = (rec["passed"] as? Bool) ?? false
        Darwin.exit(passed ? 0 : 1)
    }

    static func run() -> [String: Any] {
        var failures: [String] = []
        var notes: [String] = []
        var cases: [[String: Any]] = []

        func fail(_ id: String, _ msg: String) {
            failures.append("\(id): \(msg)")
        }
        func add(_ rec: [String: Any]) { cases.append(rec) }

        let sourceCheck = verifyV13SourcePreserved()
        if let err = sourceCheck["error"] as? String { fail("v13_source", err) }
        notes.append((sourceCheck["note"] as? String) ?? "v13 source check ran")

        let sdk = sdkContractAndAlignmentEmpirics()
        if let err = sdk["error"] as? String { fail("sdk_empirics", err) }

        // --- v13 baseline on well-formed fixtures (verbatim snapshot of v13 convert) ---
        PCMConvertV13Snapshot.resetCounters()
        runWellFormedSuite(engine: "v13_snapshot", convert: { PCMConvertV13Snapshot.monoInt16(from: $0) }, fail: fail, add: add, notes: &notes, expectLegacyNonInterleavedFirstBufferOnly: true, expectLegacyBlindInt32: true)

        // --- v14 real PCMConvert ---
        PCMConvert.resetCounters()
        PCMConvertTestHook.reset()
        runWellFormedSuite(engine: "v14", convert: { PCMConvert.monoInt16(from: $0) }, fail: fail, add: add, notes: &notes, expectLegacyNonInterleavedFirstBufferOnly: false, expectLegacyBlindInt32: false)
        runV14BoundarySuite(fail: fail, add: add, notes: &notes)

        let classify = PCMConvert.classificationRecord()
        if let errs = classify["convert_errors"] as? Int, errs < 1 {
            // boundary suite injects/records at least one API-failure style error (copy status or bounds).
            // If construction of those paths used hooks, errors should have incremented.
            notes.append("post_boundary convert_errors=\(errs) (see cases)")
        }

        var rec: [String: Any] = [
            "schema": "simint_pcmconvert_self_test_v1",
            "cst": CapturePath.cstDate(Date()),
            "passed": failures.isEmpty,
            "failures": failures,
            "notes": notes,
            "cases": cases,
            "v13_source": sourceCheck,
            "sdk_contract": sdk,
            "v14_classification_after_tests": classify,
            "expected_i16_for_peak_0_25": Int(expectedI16),
            "expected_out_960_at_48k_to_16k": expectedOut48k,
            "note": "Non-device only. No SIMINT_ALLOW_CAPTURE, no SCK, no microphone, no worker/llama, no playback, no raw PCM saved.",
            "real_system_audio_tested": false
        ]
        rec["passed"] = failures.isEmpty
        return rec
    }

    private static func verifyV13SourcePreserved() -> [String: Any] {
        var rec: [String: Any] = ["path": v13CapturePath, "expected_sha256": v13CapturePathSHA256]
        guard !v13CapturePath.isEmpty else {
            rec["skipped"] = true
            rec["note"] = "v13 baseline source not configured; set SIMINT_V13_CAPTURE_PATH to run this historical check"
            return rec
        }
        let url = URL(fileURLWithPath: v13CapturePath)
        guard let data = try? Data(contentsOf: url) else {
            rec["error"] = "cannot_read_preserved_v13_capturepath"
            return rec
        }
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        rec["actual_sha256"] = hex
        rec["bytes"] = data.count
        if hex != v13CapturePathSHA256 {
            rec["error"] = "v13_capturepath_hash_mismatch"
        } else {
            rec["note"] = "Preserved v13 CapturePath.swift hash matches the v27/v13 delivery. Baseline uses a verbatim snapshot of v13 PCMConvert.monoInt16(from: CMSampleBuffer) compiled into this test; the v13 app itself has no convert self-test entry and was not launched."
        }
        return rec
    }

    private static func expectedLength(frames: Int, src: Double, dst: Double) -> Int {
        if abs(src - dst) < 0.5 { return frames }
        return max(1, Int(round(Double(frames) * dst / src)))
    }

    private static func runWellFormedSuite(
        engine: String,
        convert: (CMSampleBuffer) -> [Int16],
        fail: (String, String) -> Void,
        add: ([String: Any]) -> Void,
        notes: inout [String],
        expectLegacyNonInterleavedFirstBufferOnly: Bool,
        expectLegacyBlindInt32: Bool
    ) {
        // Constant 0.25 both channels, stereo 48 kHz, 960 frames → 320 × expectedI16
        let fixtures: [(String, FixtureKind, Float, Float)] = [
            ("f32_interleaved_48k_960", .f32Interleaved, peak, peak),
            ("i16_interleaved_48k_960", .i16Interleaved, peak, peak),
            ("f32_noninterleaved_48k_960", .f32NonInterleaved, 0.5, 0.0), // mono 0.25 if both channels averaged
            ("i16_noninterleaved_48k_960", .i16NonInterleaved, 0.5, 0.0)
        ]
        for (id, kind, left, right) in fixtures {
            let caseId = "\(engine).\(id)"
            switch makeAudioSampleBuffer(kind: kind, frames: frames48k, sampleRate: srcRate, left: left, right: right) {
            case .failure(let ferr): let err = ferr.description;
                fail(caseId, "construct_failed:\(err)")
                add(["id": caseId, "ok": false, "construct_error": err, "engine": engine])
            case .success(let fixture):
                let samples = convert(fixture.sbuf)
                let wantLen = expectedOut48k
                let wantVal = expectedI16
                var rec: [String: Any] = [
                    "id": caseId,
                    "engine": engine,
                    "kind": String(describing: kind),
                    "frames": frames48k,
                    "out_count": samples.count,
                    "expected_count": wantLen,
                    "construct_ok": true
                ]
                rec["first4"] = samples.prefix(4).map { Int($0) }
                rec["energy_abs_sum"] = samples.reduce(0) { $0 + Int(abs($1)) }
                if engine.hasPrefix("v13") {
                    rec["role"] = "baseline_measurement"
                    rec["v13_diagnose"] = PCMConvertV13Snapshot.diagnose(fixture.sbuf)
                    rec["ok"] = true
                    rec["v13_produced_empty"] = samples.isEmpty
                    rec["note"] = "v13 baseline is a measurement, not a pass/fail of the v14 convert. Empty output on a well-formed in-memory buffer is recorded as a fact."
                    notes.append("\(caseId) baseline out=\(samples.count) diagnose=\(rec["v13_diagnose"] ?? [:])")
                    add(rec)
                    fixture.release()
                    continue
                }
                if expectLegacyNonInterleavedFirstBufferOnly && (kind == .f32NonInterleaved || kind == .i16NonInterleaved) {
                    // v13 reads only mBuffers[0]. With L=0.5, R=0, first buffer alone
                    // yields mono 0.5 → Int16(0.5*32767)=16383, not the two-channel mean.
                    let legacyVal = Int16(max(-1.0, min(1.0, Double(left))) * 32767.0)
                    rec["legacy_first_buffer_only"] = true
                    rec["expected_legacy_value"] = Int(legacyVal)
                    if samples.count != wantLen {
                        fail(caseId, "legacy_length \(samples.count) != \(wantLen)")
                        rec["ok"] = false
                    } else if samples.contains(where: { $0 != legacyVal }) {
                        // If v13 already averaged (unexpected), record it; still a baseline fact.
                        let uniq = Set(samples)
                        rec["unique_values"] = uniq.sorted().map { Int($0) }
                        rec["ok"] = true
                        rec["note"] = "v13 non-interleaved output was not a single first-channel constant; recorded as baseline"
                        notes.append("\(caseId) v13 non-interleaved unique=\(uniq)")
                    } else {
                        rec["ok"] = true
                    }
                } else {
                    if samples.count != wantLen {
                        fail(caseId, "length \(samples.count) != \(wantLen)")
                        rec["ok"] = false
                    } else if samples.contains(where: { $0 != wantVal }) {
                        let uniq = Array(Set(samples)).sorted()
                        fail(caseId, "numeric mismatch unique=\(uniq.prefix(6)) expected=\(wantVal)")
                        rec["ok"] = false
                        rec["unique_values"] = uniq.prefix(8).map { Int($0) }
                    } else {
                        rec["ok"] = true
                    }
                }
                add(rec)
                fixture.release()
            }
        }
    }

    private static func runV14BoundarySuite(
        fail: (String, String) -> Void,
        add: ([String: Any]) -> Void,
        notes: inout [String]
    ) {
        func expectEmpty(_ id: String, _ sbuf: CMSampleBuffer?, hook: () -> Void, reason: String, constructNote: String, injected: Bool) {
            PCMConvertTestHook.reset()
            hook()
            var rec: [String: Any] = [
                "id": "v14.\(id)",
                "engine": "v14",
                "injected": injected,
                "expected_reason": reason,
                "construct_note": constructNote
            ]
            guard let sbuf else {
                rec["ok"] = false
                rec["construct_error"] = "missing_sbuf"
                fail("v14.\(id)", "missing_sbuf")
                add(rec)
                PCMConvertTestHook.reset()
                return
            }
            PCMConvert.resetCounters()
            // re-apply hook after resetCounters (reset also clears hooks)
            hook()
            let samples = PCMConvert.monoInt16(from: sbuf)
            let classif = PCMConvert.classificationRecord()
            let last = classif["last_empty_reason"] as? String ?? ""
            let errors = classif["convert_errors"] as? Int ?? -1
            rec["out_count"] = samples.count
            rec["last_empty_reason"] = last
            rec["convert_errors"] = errors
            rec["empty"] = classif["convert_empty_output"] as? Int ?? -1
            rec["real_device"] = false
            if !samples.isEmpty {
                rec["ok"] = false
                fail("v14.\(id)", "expected empty reason=\(reason), got \(samples.count) samples")
            } else if last != reason {
                rec["ok"] = false
                fail("v14.\(id)", "reason \(last) != \(reason)")
            } else {
                rec["ok"] = true
            }
            add(rec)
            PCMConvertTestHook.reset()
        }

        // Zero frames: try real construction first.
        let zeroTried = makeAudioSampleBufferAllowingZero(kind: .f32Interleaved, frames: 0, sampleRate: srcRate, left: peak, right: peak)
        switch zeroTried {
        case .success(let fx):
            notes.append("zero_frames: public constructor produced a buffer; testing real path")
            expectEmpty("zero_frames_constructed", fx.sbuf, hook: {}, reason: PCMConvertEmptyReason.frames_le_0.rawValue, constructNote: "CMSampleBuffer constructed with numSamples=0", injected: false)
            fx.release()
        case .failure(let ferr): let err = ferr.description;
            notes.append("zero_frames: cannot construct via public APIs (\(err)); injecting forceFrames=0 on a valid 960-frame buffer. Not real-device evidence.")
            switch makeAudioSampleBuffer(kind: .f32Interleaved, frames: frames48k, sampleRate: srcRate, left: peak, right: peak) {
            case .failure(let fe2): let e2 = fe2.description;
                fail("v14.zero_frames_injected", "cannot_build_carrier:\(e2)")
                add(["id": "v14.zero_frames_injected", "ok": false, "construct_error": e2, "injected": true])
            case .success(let fx):
                expectEmpty("zero_frames_injected", fx.sbuf, hook: {
                    PCMConvertTestHook.enabled = true
                    PCMConvertTestHook.forceFrames = 0
                }, reason: PCMConvertEmptyReason.frames_le_0.rawValue, constructNote: "unconstructable_numSamples_0; injected forceFrames=0", injected: true)
                fx.release()
            }
        }

        // Invalid sample rate: try ASBD mSampleRate=0
        switch makeAudioSampleBuffer(kind: .f32Interleaved, frames: 160, sampleRate: 0, left: peak, right: peak) {
        case .success(let fx):
            notes.append("rate0: format+buffer constructed with mSampleRate=0")
            expectEmpty("rate0_constructed", fx.sbuf, hook: {}, reason: PCMConvertEmptyReason.bad_src_rate.rawValue, constructNote: "ASBD mSampleRate=0 accepted by constructor", injected: false)
            fx.release()
        case .failure(let ferr): let err = ferr.description;
            notes.append("rate0: constructor refused (\(err)); cannot exercise convert on a live 0-rate buffer without injection. Marked untested-by-construction.")
            add(["id": "v14.rate0_constructed", "ok": true, "skipped": true, "construct_error": err, "note": "cannot_construct_zero_rate_buffer; not claimed tested on a real CMSampleBuffer", "engine": "v14"])
        }

        // Unsupported Int32 packed signed — must refuse, must not blind-decode as Int16.
        switch makeAudioSampleBuffer(kind: .i32Interleaved, frames: 160, sampleRate: srcRate, left: peak, right: peak) {
        case .failure(let ferr): let err = ferr.description;
            fail("v14.i32_interleaved", "construct_failed:\(err)")
            add(["id": "v14.i32_interleaved", "ok": false, "construct_error": err])
        case .success(let fx):
            PCMConvert.resetCounters()
            let samples = PCMConvert.monoInt16(from: fx.sbuf)
            let last = (PCMConvert.classificationRecord()["last_empty_reason"] as? String) ?? ""
            var rec: [String: Any] = [
                "id": "v14.i32_interleaved",
                "engine": "v14",
                "out_count": samples.count,
                "last_empty_reason": last,
                "expected_reason": PCMConvertEmptyReason.unsupported_format.rawValue
            ]
            if samples.isEmpty && last == PCMConvertEmptyReason.unsupported_format.rawValue {
                rec["ok"] = true
            } else {
                rec["ok"] = false
                fail("v14.i32_interleaved", "must reject Int32, got count=\(samples.count) reason=\(last)")
            }
            add(rec)
            // v13 snapshot baseline: may blindly decode. Record, do not require rejection.
            PCMConvertV13Snapshot.resetCounters()
            let legacy = PCMConvertV13Snapshot.monoInt16(from: fx.sbuf)
            add([
                "id": "v13_snapshot.i32_interleaved",
                "engine": "v13_snapshot",
                "out_count": legacy.count,
                "note": "Baseline only. v13 treats non-float as Int16; a non-empty result is mis-decode, not a pass criterion for v14.",
                "ok": true,
                "legacy_blind_decode_nonempty": !legacy.isEmpty
            ])
            fx.release()
        }

        // Injected API / nil paths (cannot naturally construct a buffer with no format via the audio create APIs, which require a format description).
        switch makeAudioSampleBuffer(kind: .f32Interleaved, frames: 160, sampleRate: srcRate, left: peak, right: peak) {
        case .failure(let ferr): let err = ferr.description;
            fail("v14.injected_carrier", err)
        case .success(let fx):
            expectEmpty("injected_no_format", fx.sbuf, hook: {
                PCMConvertTestHook.enabled = true
                PCMConvertTestHook.forceNoFormat = true
            }, reason: PCMConvertEmptyReason.no_format.rawValue, constructNote: "CMAudioSampleBufferCreateReadyWithPacketDescriptions requires a format; path injected", injected: true)
            expectEmpty("injected_no_asbd", fx.sbuf, hook: {
                PCMConvertTestHook.enabled = true
                PCMConvertTestHook.forceNoASBD = true
            }, reason: PCMConvertEmptyReason.no_asbd.rawValue, constructNote: "ASBD is present on a well-formed audio format; path injected", injected: true)
            expectEmpty("injected_abl_size_status", fx.sbuf, hook: {
                PCMConvertTestHook.enabled = true
                PCMConvertTestHook.forceSizingStatus = kCMSampleBufferError_ArrayTooSmall
                PCMConvertTestHook.forceSizingNeeded = 0
            }, reason: PCMConvertEmptyReason.abl_size_status.rawValue, constructNote: "injected sizing status+needed=0", injected: true)
            expectEmpty("injected_abl_copy_status", fx.sbuf, hook: {
                PCMConvertTestHook.enabled = true
                PCMConvertTestHook.forceCopyStatus = kCMSampleBufferError_RequiredParameterMissing
            }, reason: PCMConvertEmptyReason.abl_copy_status.rawValue, constructNote: "injected second GetABL OSStatus", injected: true)
            expectEmpty("injected_no_block_buf", fx.sbuf, hook: {
                PCMConvertTestHook.enabled = true
                PCMConvertTestHook.forceNilBlockBuffer = true
            }, reason: PCMConvertEmptyReason.no_block_buf.rawValue, constructNote: "injected nil block buffer after a successful GetABL", injected: true)
            expectEmpty("injected_nil_mdata", fx.sbuf, hook: {
                PCMConvertTestHook.enabled = true
                PCMConvertTestHook.forceNilMData = true
            }, reason: PCMConvertEmptyReason.nil_mdata.rawValue, constructNote: "injected nil mData after successful unpack setup", injected: true)
            fx.release()
        }

        // Same-rate length (16 kHz, 160 frames, no resample): count stays 160.
        switch makeAudioSampleBuffer(kind: .f32Interleaved, frames: 160, sampleRate: 16000, left: peak, right: peak) {
        case .failure(let ferr): let err = ferr.description;
            fail("v14.f32_16k_160", err)
            add(["id": "v14.f32_16k_160", "ok": false, "construct_error": err])
        case .success(let fx):
            PCMConvert.resetCounters()
            let samples = PCMConvert.monoInt16(from: fx.sbuf)
            var rec: [String: Any] = ["id": "v14.f32_16k_160", "engine": "v14", "out_count": samples.count, "expected_count": 160]
            if samples.count == 160 && samples.allSatisfy({ $0 == expectedI16 }) {
                rec["ok"] = true
            } else {
                rec["ok"] = false
                fail("v14.f32_16k_160", "count=\(samples.count) unique=\(Set(samples))")
            }
            add(rec)
            fx.release()
        }
    }

    // MARK: - SDK contract empirics (local header + measured)

    private static func sdkContractAndAlignmentEmpirics() -> [String: Any] {
        var rec: [String: Any] = [
            "sdk_path": "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk",
            "sdk_canonical_name": "macosx27.2",
            "header": "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/System/Library/Frameworks/CoreMedia.framework/Versions/A/Headers/CMSampleBuffer.h",
            "flag_header_constant": "kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment = (1L<<0)",
            "flag_header_discussion": "Make sure memory involved in audio buffer lists is 16-byte aligned",
            "getabl_header_abstract": "Creates an AudioBufferList containing the data from the CMSampleBuffer, and a CMBlockBuffer which references (and manages the lifetime of) the data in that AudioBufferList. The data may or may not be copied, depending on the contiguity and 16-byte alignment of the CMSampleBuffer's data. The buffers placed in the AudioBufferList are guaranteed to be contiguous. The buffers in the AudioBufferList will be 16-byte-aligned if kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment is passed in.",
            "getabl_bufferListOut": "Allocated by the caller, sized as specified by bufferListSizeNeededOut. It is filled in with pointers into the retained blockBufferOut. May be NULL.",
            "getabl_array_too_small": "If bufferListOut is not NULL and bufferListSize is insufficient, kCMSampleBufferError_ArrayTooSmall is returned.",
            "interpretation": "The flag refers to alignment of the audio sample data the API places in the retained CMBlockBuffer / AudioBufferList mData pointers, not a documented requirement that the caller-allocated AudioBufferList struct pointer be 16-byte aligned. Swift UnsafeMutablePointer<UInt8>.allocate alignment is 1 as a type constraint; that is not proof the returned address is unaligned. This is not a field-proven unique root cause of the 753 empty returns.",
            "no_blind_flags0_retry": true
        ]

        // Measure actual malloc/allocate alignment.
        var u8Aligned16 = 0
        var raw16Aligned16 = 0
        let n = 64
        var u8Addresses: [String] = []
        for i in 0..<n {
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
            let addr = UInt(bitPattern: p)
            if addr % 16 == 0 { u8Aligned16 += 1 }
            if i < 4 { u8Addresses.append(String(addr, radix: 16)) }
            p.deallocate()
            let r = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 16)
            let addr2 = UInt(bitPattern: r)
            if addr2 % 16 == 0 { raw16Aligned16 += 1 }
            r.deallocate()
        }
        rec["uint8_allocate_align16_count"] = u8Aligned16
        rec["uint8_allocate_trials"] = n
        rec["uint8_allocate_sample_addresses"] = u8Addresses
        rec["raw_allocate_align16_count"] = raw16Aligned16
        rec["uint8_allocate_declared_alignment_bytes"] = MemoryLayout<UInt8>.alignment
        if u8Aligned16 == n {
            rec["uint8_allocate_actual_alignment_note"] = "All \(n) UnsafeMutablePointer<UInt8>.allocate pointers were 16-byte aligned on this process, despite declared alignment 1. Declared alignment is not evidence of an unaligned ABL in the v13 field run."
        } else {
            rec["uint8_allocate_actual_alignment_note"] = "\(u8Aligned16)/\(n) UInt8.allocate pointers were 16-byte aligned. Declared alignment 1 still does not imply any particular v13 field-run address was unaligned."
        }

        // GetABL sizing/copy on a well-formed fixture, plus a deliberately misaligned ABL struct pointer.
        switch makeAudioSampleBuffer(kind: .f32Interleaved, frames: 960, sampleRate: 48000, left: 0.25, right: 0.25) {
        case .failure(let ferr): let err = ferr.description;
            rec["error"] = "empirics_fixture_failed:\(err)"
            return rec
        case .success(let fx):
            var needed: Int = 0
            let pre = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                fx.sbuf,
                bufferListSizeNeededOut: &needed,
                bufferListOut: nil,
                bufferListSize: 0,
                blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil,
                flags: 0,
                blockBufferOut: nil
            )
            rec["sizing_osstatus"] = Int(pre)
            rec["sizing_needed"] = needed
            rec["sizing_osstatus_name"] = pre == noErr ? "noErr" : "st=\(pre)"
            if needed <= 0 {
                rec["error"] = "sizing_needed_not_positive"
                fx.release()
                return rec
            }
            // Aligned ABL + Assure16ByteAlignment
            let raw = UnsafeMutableRawPointer.allocate(byteCount: needed + 32, alignment: 16)
            raw.initializeMemory(as: UInt8.self, repeating: 0, count: needed + 32)
            defer { raw.deallocate() }
            let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
            var block: CMBlockBuffer?
            let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                fx.sbuf,
                bufferListSizeNeededOut: nil,
                bufferListOut: abl,
                bufferListSize: needed,
                blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
                blockBufferOut: &block
            )
            rec["copy_aligned_abl_osstatus"] = Int(st)
            rec["copy_aligned_abl_ok"] = st == noErr && block != nil
            if let b = block {
                let ptrs = UnsafeMutableAudioBufferListPointer(abl)
                rec["copy_aligned_mNumberBuffers"] = ptrs.count
                rec["copy_aligned_first_mDataByteSize"] = ptrs.count > 0 ? Int(ptrs[0].mDataByteSize) : -1
                if let m = (ptrs.count > 0 ? ptrs[0].mData : nil) {
                    rec["copy_aligned_mData_align16"] = (UInt(bitPattern: m) % 16 == 0)
                }
                _ = b
            }

            // Deliberately unaligned ABL *struct* pointer (offset +1), same flag.
            // This tests whether the flag/API requires the ABL struct itself to be
            // 16-byte aligned — a hypothesis, not a documented contract.
            let mis = raw.advanced(by: 1)
            // Ensure we still have `needed` bytes from mis if raw has needed+32
            let misAbl = mis.bindMemory(to: AudioBufferList.self, capacity: 1)
            for i in 0..<needed { mis.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self) }
            var block2: CMBlockBuffer?
            let st2 = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                fx.sbuf,
                bufferListSizeNeededOut: nil,
                bufferListOut: misAbl,
                bufferListSize: needed,
                blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
                blockBufferOut: &block2
            )
            rec["copy_unaligned_abl_struct_osstatus"] = Int(st2)
            rec["copy_unaligned_abl_struct_ok"] = st2 == noErr && block2 != nil
            rec["copy_unaligned_abl_struct_note"] = "Empirical only. If this succeeds, an unaligned AudioBufferList struct pointer does not by itself cause GetABL to fail with the Assure16ByteAlignment flag on a well-formed buffer in this process. That undercuts treating ABL struct alignment as a unique field root cause. If it fails, it is still not proof the v13 field run used an unaligned address."
            _ = block2

            // Isolate listSize: same v13 UInt8.allocate + OpaquePointer style, only bufferListSize changes.
            func probeSize(_ sz: Int) -> [String: Any] {
                var r: [String: Any] = ["bufferListSize": sz]
                let rawp = UnsafeMutablePointer<UInt8>.allocate(capacity: max(sz, 8))
                defer { rawp.deallocate() }
                rawp.initialize(repeating: 0, count: max(sz, 8))
                r["pointer_align16"] = (UInt(bitPattern: rawp) % 16 == 0)
                let ablp = UnsafeMutablePointer<AudioBufferList>(OpaquePointer(rawp))
                var blk: CMBlockBuffer?
                var neededOut = sz
                let pst = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                    fx.sbuf,
                    bufferListSizeNeededOut: &neededOut,
                    bufferListOut: ablp,
                    bufferListSize: sz,
                    blockBufferAllocator: kCFAllocatorDefault,
                    blockBufferMemoryAllocator: kCFAllocatorDefault,
                    flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
                    blockBufferOut: &blk
                )
                r["osstatus"] = Int(pst)
                r["osstatus_is_array_too_small"] = pst == kCMSampleBufferError_ArrayTooSmall
                r["has_blockBuf"] = blk != nil
                r["neededOut"] = neededOut
                _ = blk
                return r
            }
            rec["probe_bufferListSize_exact_needed"] = probeSize(needed)
            rec["probe_bufferListSize_sizeInBytes8"] = probeSize(AudioBufferList.sizeInBytes(maximumBuffers: 8))
            rec["array_too_small_code"] = Int(kCMSampleBufferError_ArrayTooSmall)
            rec["array_too_small_symbol"] = "kCMSampleBufferError_ArrayTooSmall"
            fx.release()
        }
        return rec
    }

    // MARK: - Fixture construction

    enum FixtureKind {
        case f32Interleaved, f32NonInterleaved, i16Interleaved, i16NonInterleaved, i32Interleaved
    }

    struct Fixture {
        let sbuf: CMSampleBuffer
        let format: CMFormatDescription
        let block: CMBlockBuffer
        func release() {
            // ARC-managed CF types; explicit no-op to document lifetime held by the test case.
            _ = sbuf
            _ = format
            _ = block
        }
    }

    struct FixtureFail: Error, CustomStringConvertible {
        let description: String
        init(_ s: String) { description = s }
    }

    private static func makeASBD(kind: FixtureKind, sampleRate: Double) -> AudioStreamBasicDescription {
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = sampleRate
        asbd.mFormatID = kAudioFormatLinearPCM
        asbd.mFramesPerPacket = 1
        asbd.mChannelsPerFrame = 2
        asbd.mReserved = 0
        switch kind {
        case .f32Interleaved:
            asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
            asbd.mBitsPerChannel = 32
            asbd.mBytesPerFrame = 8
            asbd.mBytesPerPacket = 8
        case .f32NonInterleaved:
            asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved
            asbd.mBitsPerChannel = 32
            asbd.mBytesPerFrame = 4
            asbd.mBytesPerPacket = 4
        case .i16Interleaved:
            asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
            asbd.mBitsPerChannel = 16
            asbd.mBytesPerFrame = 4
            asbd.mBytesPerPacket = 4
        case .i16NonInterleaved:
            asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved
            asbd.mBitsPerChannel = 16
            asbd.mBytesPerFrame = 2
            asbd.mBytesPerPacket = 2
        case .i32Interleaved:
            asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
            asbd.mBitsPerChannel = 32
            asbd.mBytesPerFrame = 8
            asbd.mBytesPerPacket = 8
        }
        return asbd
    }

    private static func makeAudioSampleBuffer(kind: FixtureKind, frames: Int, sampleRate: Double, left: Float, right: Float) -> Result<Fixture, FixtureFail> {
        guard frames > 0 else { return .failure(FixtureFail("makeAudioSampleBuffer requires frames>0; use allow-zero helper")) }
        return constructAudioSampleBuffer(kind: kind, frames: frames, sampleRate: sampleRate, left: left, right: right, allowZero: false)
    }

    private static func makeAudioSampleBufferAllowingZero(kind: FixtureKind, frames: Int, sampleRate: Double, left: Float, right: Float) -> Result<Fixture, FixtureFail> {
        return constructAudioSampleBuffer(kind: kind, frames: frames, sampleRate: sampleRate, left: left, right: right, allowZero: true)
    }

    private static func constructAudioSampleBuffer(kind: FixtureKind, frames: Int, sampleRate: Double, left: Float, right: Float, allowZero: Bool) -> Result<Fixture, FixtureFail> {
        var asbd = makeASBD(kind: kind, sampleRate: sampleRate)
        var fmt: CMAudioFormatDescription?
        let fst = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &fmt
        )
        guard fst == noErr, let format = fmt else {
            return .failure(FixtureFail("CMAudioFormatDescriptionCreate st=\(fst)"))
        }

        let interleaved: Bool
        let bytesPerSample: Int
        switch kind {
        case .f32Interleaved: interleaved = true; bytesPerSample = 4
        case .f32NonInterleaved: interleaved = false; bytesPerSample = 4
        case .i16Interleaved: interleaved = true; bytesPerSample = 2
        case .i16NonInterleaved: interleaved = false; bytesPerSample = 2
        case .i32Interleaved: interleaved = true; bytesPerSample = 4
        }
        let frameCount = max(frames, 0)
        let channels = 2
        let byteLen: Int
        if frameCount == 0 {
            byteLen = max(bytesPerSample * channels, 8)
        } else if interleaved {
            byteLen = frameCount * channels * bytesPerSample
        } else {
            byteLen = frameCount * channels * bytesPerSample
        }

        var block: CMBlockBuffer?
        let bst = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLen,
            flags: 0,
            blockBufferOut: &block
        )
        guard bst == noErr, let blockBuf = block else {
            return .failure(FixtureFail("CMBlockBufferCreateWithMemoryBlock st=\(bst)"))
        }
        let ast = CMBlockBufferAssureBlockMemory(blockBuf)
        guard ast == noErr else { return .failure(FixtureFail("CMBlockBufferAssureBlockMemory st=\(ast)")) }
        var atOffset = 0
        var total = 0
        var ptr: UnsafeMutablePointer<Int8>?
        let gst = CMBlockBufferGetDataPointer(blockBuf, atOffset: 0, lengthAtOffsetOut: &atOffset, totalLengthOut: &total, dataPointerOut: &ptr)
        guard gst == noErr, let base = ptr else {
            return .failure(FixtureFail("CMBlockBufferGetDataPointer st=\(gst)"))
        }
        let raw = UnsafeMutableRawPointer(base)
        memset(raw, 0, byteLen)
        if frameCount > 0 {
            fillPCM(raw, kind: kind, frames: frameCount, left: left, right: right)
        }

        var sbuf: CMSampleBuffer?
        if allowZero && frameCount == 0 {
            // CMAudioSampleBufferCreateReadyWithPacketDescriptions documents numSamples Must not be 0.
            // Try CMSampleBufferCreateReady instead; if it fails, the caller will inject.
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 16000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
            var sizes: [Int] = [0]
            let sst = CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuf,
                formatDescription: format,
                sampleCount: 0,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sizes,
                sampleBufferOut: &sbuf
            )
            // The Swift overlay for sampleSizeArray may not match; handle failure honestly.
            guard sst == noErr, let sample = sbuf else {
                return .failure(FixtureFail("CMSampleBufferCreateReady(numSamples=0) st=\(sst)"))
            }
            return .success(Fixture(sbuf: sample, format: format, block: blockBuf))
        }

        let sst = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuf,
            formatDescription: format,
            sampleCount: frameCount,
            presentationTimeStamp: CMTime(value: 0, timescale: 48000),
            packetDescriptions: nil,
            sampleBufferOut: &sbuf
        )
        guard sst == noErr, let sample = sbuf else {
            return .failure(FixtureFail("CMAudioSampleBufferCreateReadyWithPacketDescriptions st=\(sst)"))
        }
        return .success(Fixture(sbuf: sample, format: format, block: blockBuf))
    }

    private static func fillPCM(_ raw: UnsafeMutableRawPointer, kind: FixtureKind, frames: Int, left: Float, right: Float) {
        switch kind {
        case .f32Interleaved:
            let p = raw.bindMemory(to: Float.self, capacity: frames * 2)
            for i in 0..<frames { p[i * 2] = left; p[i * 2 + 1] = right }
        case .f32NonInterleaved:
            let p = raw.bindMemory(to: Float.self, capacity: frames * 2)
            for i in 0..<frames { p[i] = left; p[frames + i] = right }
        case .i16Interleaved:
            let l = Self.int16FromUnit(left)
            let r = Self.int16FromUnit(right)
            let p = raw.bindMemory(to: Int16.self, capacity: frames * 2)
            for i in 0..<frames { p[i * 2] = l; p[i * 2 + 1] = r }
        case .i16NonInterleaved:
            let l = Self.int16FromUnit(left)
            let r = Self.int16FromUnit(right)
            let p = raw.bindMemory(to: Int16.self, capacity: frames * 2)
            for i in 0..<frames { p[i] = l; p[frames + i] = r }
        case .i32Interleaved:
            let l = Int32(max(-1.0, min(1.0, Double(left))) * 2147483647.0)
            let r = Int32(max(-1.0, min(1.0, Double(right))) * 2147483647.0)
            let p = raw.bindMemory(to: Int32.self, capacity: frames * 2)
            for i in 0..<frames { p[i * 2] = l; p[i * 2 + 1] = r }
        }
    }

    private static func writeJSON(_ rec: [String: Any], to path: String) {
        let dest = path.isEmpty
            ? FileManager.default.temporaryDirectory.appendingPathComponent("pcmconvert_self_test.json").path
            : path
        do {
            try FileManager.default.createDirectory(atPath: URL(fileURLWithPath: dest).deletingLastPathComponent().path, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: rec, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: dest), options: .atomic)
        } catch {
            fputs("pcmconvert self-test write failed: \(error)\n", stderr)
        }
    }
}

// MARK: - Verbatim v13 PCMConvert.monoInt16(from: CMSampleBuffer) snapshot
// Source: preserved v13 CapturePath.swift lines 205–330. Not a reimplementation.

enum PCMConvertV13Snapshot {
    private static let lock = NSLock()
    private static var _calls = 0
    private static var _outSamples = 0
    private static var _empty = 0
    private static var _errors = 0
    static func resetCounters() {
        lock.lock(); _calls = 0; _outSamples = 0; _empty = 0; _errors = 0; lock.unlock()
    }
    static func counters() -> (calls: Int, out: Int, empty: Int, errors: Int) {
        lock.lock(); defer { lock.unlock() }
        return (_calls, _outSamples, _empty, _errors)
    }
    private static func noteResult(_ samples: [Int16]) -> [Int16] {
        lock.lock()
        _calls += 1
        if samples.isEmpty { _empty += 1 } else { _outSamples += samples.count }
        lock.unlock()
        return samples
    }

    static func monoInt16(from sampleBuffer: CMSampleBuffer, targetRate: Double = 16000) -> [Int16] {
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) else { return noteResult([]) }
        guard let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return noteResult([]) }
        let asbd = asbdPtr.pointee
        var needed: Int = 0
        let pre = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &needed,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        _ = pre
        let listSize = max(needed, AudioBufferList.sizeInBytes(maximumBuffers: 8))
        let raw = UnsafeMutablePointer<UInt8>.allocate(capacity: listSize)
        defer { raw.deallocate() }
        let abl = UnsafeMutablePointer<AudioBufferList>(OpaquePointer(raw))
        var blockBuf: CMBlockBuffer?
        var sz = listSize
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sz,
            bufferListOut: abl,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &blockBuf
        )
        guard st == noErr, let blockBuf else { return noteResult([]) }
        _ = blockBuf
        let srcRate = asbd.mSampleRate
        let ch = Int(max(asbd.mChannelsPerFrame, 1))
        let frames = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let mData = abl.pointee.mBuffers.mData else { return noteResult([]) }
        var mono = [Float](repeating: 0, count: frames)
        if asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
            let p = mData.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                var s: Float = 0
                for c in 0..<ch { s += p[i * ch + c] }
                mono[i] = s / Float(ch)
            }
        } else {
            let p = mData.assumingMemoryBound(to: Int16.self)
            for i in 0..<frames {
                var s: Float = 0
                for c in 0..<ch { s += Float(p[i * ch + c]) / 32768.0 }
                mono[i] = s / Float(ch)
            }
        }
        return noteResult(resample(mono, src: srcRate, dst: targetRate))
    }

    /// Parallel probe of the same GetABL sequence as v13. Does not change convert control flow.
    static func diagnose(_ sampleBuffer: CMSampleBuffer) -> [String: Any] {
        var rec: [String: Any] = [:]
        let fmt = CMSampleBufferGetFormatDescription(sampleBuffer)
        rec["has_format"] = fmt != nil
        guard let fmt else { rec["stop"] = "no_format"; return rec }
        let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)
        rec["has_asbd"] = asbdPtr != nil
        guard let asbdPtr else { rec["stop"] = "no_asbd"; return rec }
        let asbd = asbdPtr.pointee
        rec["mSampleRate"] = asbd.mSampleRate
        rec["mChannelsPerFrame"] = Int(asbd.mChannelsPerFrame)
        rec["mFormatFlags"] = Int(asbd.mFormatFlags)
        rec["mBitsPerChannel"] = Int(asbd.mBitsPerChannel)
        rec["sizeInBytes_max8"] = AudioBufferList.sizeInBytes(maximumBuffers: 8)
        var needed: Int = 0
        let pre = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &needed,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        rec["pre_osstatus"] = Int(pre)
        rec["needed"] = needed
        let listSize = max(needed, AudioBufferList.sizeInBytes(maximumBuffers: 8))
        rec["listSize"] = listSize
        let raw = UnsafeMutablePointer<UInt8>.allocate(capacity: listSize)
        defer { raw.deallocate() }
        rec["u8_pointer_align16"] = (UInt(bitPattern: raw) % 16 == 0)
        let abl = UnsafeMutablePointer<AudioBufferList>(OpaquePointer(raw))
        var blockBuf: CMBlockBuffer?
        var sz = listSize
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sz,
            bufferListOut: abl,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &blockBuf
        )
        rec["copy_osstatus"] = Int(st)
        rec["has_blockBuf"] = blockBuf != nil
        rec["frames"] = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        rec["mNumberBuffers_pointee"] = Int(abl.pointee.mNumberBuffers)
        rec["mData_nil"] = abl.pointee.mBuffers.mData == nil
        rec["mDataByteSize"] = Int(abl.pointee.mBuffers.mDataByteSize)
        if st != noErr { rec["stop"] = "abl_copy_or_status" }
        else if blockBuf == nil { rec["stop"] = "no_block_buf" }
        else if Int(CMSampleBufferGetNumSamples(sampleBuffer)) <= 0 { rec["stop"] = "frames_le_0" }
        else if abl.pointee.mBuffers.mData == nil { rec["stop"] = "nil_mdata" }
        else { rec["stop"] = "would_unpack" }
        _ = blockBuf
        return rec
    }

    static func resample(_ mono: [Float], src: Double, dst: Double) -> [Int16] {
        if mono.isEmpty { return [] }
        if abs(src - dst) < 0.5 {
            return mono.map { Int16(max(-1, min(1, $0)) * 32767.0) }
        }
        let outCount = max(1, Int(round(Double(mono.count) * dst / src)))
        var out = [Int16](repeating: 0, count: outCount)
        let ratio = src / dst
        let last = mono.count - 1
        for i in 0..<outCount {
            let x = Double(i) * ratio
            let i0 = Int(x)
            let i1 = min(i0 + 1, last)
            let frac = Float(x - Double(i0))
            let s = mono[min(i0, last)] * (1 - frac) + mono[i1] * frac
            out[i] = Int16(max(-1, min(1, s)) * 32767.0)
        }
        return out
    }
}
