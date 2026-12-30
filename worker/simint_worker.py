#!/usr/bin/env python3
"""SimIntMin worker v9.7 — live PCM entry + isolated ingress accounting. No preset mt_to.

Does not play audio, does not capture, does not request permission.
Live path consumes in-memory PCM from the App; never writes PCM to disk or logs.
"""
from __future__ import annotations

import argparse
import array
import queue
import struct
import hashlib
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time
import traceback
import urllib.error
import urllib.request
from datetime import datetime, timezone, timedelta
from pathlib import Path

SCRIPT_VERSION = "simint_worker-v9.7"
CST = timezone(timedelta(hours=8), name="CST")

# Local-model fallback paths are optional and never started by v32's API-only
# live path. Users can override them if a future build restores local mode.
ASR_MODEL = Path(os.environ.get("SIMINT_ASR_MODEL", str(Path.home() / ".codex/models/Qwen3-ASR-1.7B")))
MT_MODEL = Path(os.environ.get("SIMINT_MT_MODEL", str(Path.home() / ".codex/models/Hy-MT2-1.8B-1.25Bit-GGUF/Hy-MT2-1.8B-1.25Bit-stq43.gguf")))
MT_BIN = Path(os.environ.get("SIMINT_MT_BIN", str(Path.home() / ".codex/src/llama-stq/build/bin/llama-server")))

FORBIDDEN_PORTS = {18083, 18084}
PREFERRED_MT_PORT = 29883
PREFERRED_EVT_PORT = 29783
PREFERRED_LIVE_PORT = 29983
ASR_LOAD_TIMEOUT_SEC = 180
ASR_GENERATE_TIMEOUT_SEC = 120
MT_START_TIMEOUT_SEC = 60
MT_HTTP_TIMEOUT_SEC = 60
STOP_WAIT_SEC = 15
STOP_KILL_WAIT_SEC = 10
ENERGY_ABS_THRESHOLD = 0.01
UTTERANCE_END_HANGOVER_SEC = 0.15
SIM_STEP_SEC = 1.0
# Safety cap matching the App max utterance (12 s). Prevents a missed END_UTT or
# pre-speechSeen window from growing to tens of seconds and flooding the chain.
WORKER_HARD_CAP_S = 12.5
INFERENCE_BACKEND = "api"
BACKEND_STATUS_EMITTED = ""
API_UNCONFIGURED_MESSAGE = (
    "已选阿里云百炼，但本机未配置或未接通。会议音频不会发送到外部地址。不会出假字，也不会改用本机模型。请检查本机环境中的 API 配置。不会改用本机模型。"
)
API_CONFIGURED_MESSAGE = (
    "已选择阿里云百炼。会议音频将发送到阿里云北京。"
)
API_FAILED_MESSAGE = (
    "已选阿里云百炼，但接通失败。不会出假字，也不会改用本机模型。"
)
BAILIAN_CFG = None
BAILIAN_CFG_LOADED = False
API_LAST_ERROR_CLASS = ""

LOG_FH = None
OWN_PIDS: list[int] = []
MT_PORT = None
MT_PROC = None
ASR_MODEL_OBJ = None
ASR_PROC = None
ASR_DEVICE = "unknown"
ASR_DTYPE = "unknown"
CLIENTS: list[socket.socket] = []
CLIENTS_LOCK = threading.Lock()
EVENT_FH = None
EVENT_PATH = None


class AlarmTimeout(Exception):
    pass


def now_cst() -> str:
    return datetime.now(CST).strftime("%Y-%m-%d %H:%M:%S %Z")


def log(msg: str) -> None:
    line = f"[{now_cst()}] {msg}"
    print(line, flush=True)
    if LOG_FH:
        LOG_FH.write(line + "\n")
        LOG_FH.flush()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _alarm_handler(signum, frame):
    raise AlarmTimeout()


def run_with_timeout(seconds, fn, *args, **kwargs):
    old = signal.signal(signal.SIGALRM, _alarm_handler)
    signal.alarm(int(seconds))
    try:
        return fn(*args, **kwargs)
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, old)


def proc_stats(pid: int) -> dict:
    if not pid:
        return {"pid": None, "pcpu": "unknown", "rss_kb": "unknown", "error": "no pid"}
    try:
        out = subprocess.run(
            ["ps", "-o", "pid=,pcpu=,rss=", "-p", str(pid)],
            capture_output=True, text=True, timeout=5,
        )
        if out.returncode != 0 or not out.stdout.strip():
            return {"pid": pid, "pcpu": "unknown", "rss_kb": "unknown", "error": out.stderr.strip() or "ps empty"}
        parts = out.stdout.split()
        return {"pid": int(parts[0]), "pcpu": float(parts[1]), "rss_kb": int(parts[2])}
    except Exception as e:
        return {"pid": pid, "pcpu": "unknown", "rss_kb": "unknown", "error": repr(e)}


def raw_ps(pid: int) -> dict:
    cmd = ["ps", "-p", str(pid), "-o", "pid,ppid,stat,lstart,etime,rss,pcpu,command"]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
    return {"cmd": cmd, "returncode": r.returncode, "stdout": r.stdout, "stderr": r.stderr, "cst": now_cst()}


def raw_lsof(port: int) -> dict:
    cmd = ["lsof", "-nP", f"-iTCP:{port}", "-sTCP:LISTEN"]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
    return {
        "cmd": cmd, "returncode": r.returncode, "stdout": r.stdout, "stderr": r.stderr,
        "cst": now_cst(), "in_use": r.returncode == 0 and bool(r.stdout.strip()),
    }


def write_snapshot(tag: str, pid: int | None, ports: list[int], end_dir: Path) -> dict:
    end_dir.mkdir(parents=True, exist_ok=True)
    safe = re.sub(r"[^A-Za-z0-9._-]+", "_", tag)
    stamp = datetime.now(CST).strftime("%Y%m%d-%H%M%S")
    rec = {"tag": tag, "cst": now_cst(), "pid": pid, "ports": {}}
    if pid:
        psr = raw_ps(pid)
        rec["ps"] = psr
        p = end_dir / f"{stamp}_{safe}_pid{pid}_ps.txt"
        p.write_text(
            f"# tag={tag}\n# cst={psr['cst']}\n# cmd={' '.join(psr['cmd'])}\n# returncode={psr['returncode']}\n"
            f"{psr['stdout']}\n--- stderr ---\n{psr['stderr']}\n",
            encoding="utf-8",
        )
        rec["ps_file"] = str(p)
    for port in ports:
        lr = raw_lsof(port)
        rec["ports"][str(port)] = {k: lr[k] for k in ("returncode", "stdout", "stderr", "cst", "in_use")}
        rec["ports"][str(port)]["cmd"] = lr["cmd"]
        p = end_dir / f"{stamp}_{safe}_port{port}_lsof.txt"
        p.write_text(
            f"# tag={tag}\n# cst={lr['cst']}\n# cmd={' '.join(lr['cmd'])}\n# returncode={lr['returncode']}\n"
            f"{lr['stdout']}\n--- stderr ---\n{lr['stderr']}\n",
            encoding="utf-8",
        )
        rec["ports"][str(port)]["lsof_file"] = str(p)
    return rec


def find_free_port(preferred: int) -> int:
    if preferred not in FORBIDDEN_PORTS:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("127.0.0.1", preferred))
            s.close()
            return preferred
        except OSError:
            s.close()
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    if port in FORBIDDEN_PORTS:
        raise RuntimeError(f"kernel assigned forbidden port {port}")
    return port


def port_in_use(port: int) -> dict:
    r = raw_lsof(port)
    return {"port": port, "in_use": r["in_use"], "lsof": (r["stdout"] or "").strip()}


def analyze_wav(wav: Path) -> dict:
    import soundfile as sf
    data, sr = sf.read(str(wav), dtype="float32", always_2d=True)
    mono = data.mean(axis=1)
    n = len(mono)
    dur = n / float(sr) if sr else 0.0
    absx = abs(mono)
    onset_idx = end_idx = None
    for i, v in enumerate(absx):
        if v > ENERGY_ABS_THRESHOLD:
            onset_idx = i
            break
    for i in range(n - 1, -1, -1):
        if absx[i] > ENERGY_ABS_THRESHOLD:
            end_idx = i
            break
    if onset_idx is None:
        t_onset, t_utt_end, note = 0.0, dur, "no_sample_above_threshold"
    else:
        t_onset = onset_idx / float(sr)
        t_utt_end = min(dur, end_idx / float(sr) + UTTERANCE_END_HANGOVER_SEC)
        note = "energy_clock_only_not_pronunciation_proof"
    return {
        "sr": int(sr), "n_samples": n, "channels_in_file": int(data.shape[1]),
        "duration_s": dur, "t_onset_s": t_onset, "t_utterance_end_s": t_utt_end,
        "peak_abs": float(absx.max()) if n else 0.0,
        "energy_threshold": ENERGY_ABS_THRESHOLD, "hangover_s": UTTERANCE_END_HANGOVER_SEC,
        "onset_note": note,
    }


def load_audio(wav: Path):
    import soundfile as sf
    data, sr = sf.read(str(wav), dtype="float32", always_2d=True)
    return data.mean(axis=1), int(sr)


def script_counts(text: str) -> dict:
    t = text or ""
    cjk_runs = re.findall(r"[\u4e00-\u9fff]+", t)
    latin_runs = re.findall(r"[A-Za-z]+", t)
    return {
        "n_cjk": sum(len(x) for x in cjk_runs),
        "n_latin_letters": sum(len(x) for x in latin_runs),
        "n_latin": sum(len(x) for x in latin_runs),  # kept for continuity; not used as the decision unit
        "n_cjk_runs": len(cjk_runs),
        "n_latin_words": len(latin_runs),
    }


def first_significant_run(text: str, min_len: int = 2) -> dict | None:
    for m in re.finditer(r"[\u4e00-\u9fff]+|[A-Za-z]+", text or ""):
        s = m.group(0)
        if len(s) >= min_len:
            if re.match(r"[\u4e00-\u9fff]", s):
                return {"script": "zh", "text": s, "length": len(s), "start": m.start()}
            return {"script": "en", "text": s, "length": len(s), "start": m.start()}
    return None


# Stickiness is isolated by session + path kind + source + event_id.
STICKY: dict[str, dict] = {}
LIVE_Q: queue.Queue = queue.Queue()
LIVE_FLAG_END_UTT = 1
LIVE_FLAG_END_SESSION = 2
LIVE_FLAG_RESET = 4
LIVE_FLAG_END_ALL = 8


def make_sticky_key(session_id: str, path_kind: str, source: str, event_id: str) -> str:
    return f"{session_id}|{path_kind}|{source}|{event_id}"


def infer_direction_instant(asr_text: str, asr_language: str | None) -> dict:
    """One pre-registered rule: first significant script run, then language tag.
    Never uses a test-preset mt_to. Letter counts are recorded but not decisive.
    """
    counts = script_counts(asr_text)
    lang = (asr_language or "").strip()
    lang_l = lang.lower()
    run = first_significant_run(asr_text)
    rec = {
        "rule": "first_significant_script_run_then_tag",
        "counts": counts,
        "first_significant_run": run,
        "asr_language_tag": asr_language,
        "mixed_scripts": counts["n_cjk"] > 0 and counts["n_latin_letters"] >= 2,
        "dominant": None,
        "mt_to": None,
        "reason": "",
        "preset": False,
    }

    def from_tag() -> tuple[str | None, str | None]:
        if lang_l in {"zh", "chinese", "yue", "cantonese"} or "chinese" in lang_l:
            return "zh", "en"
        if lang_l in {"en", "english"} or "english" in lang_l:
            return "en", "zh"
        return None, None

    if run:
        if run["script"] == "zh":
            rec["dominant"] = "zh"
            rec["mt_to"] = "en"
            rec["reason"] = "first_significant_run_zh"
        else:
            rec["dominant"] = "en"
            rec["mt_to"] = "zh"
            rec["reason"] = "first_significant_run_en"
        return rec
    if counts["n_cjk"] == 0 and counts["n_latin_letters"] == 0:
        dom, mt = from_tag()
        rec["dominant"] = dom
        rec["mt_to"] = mt
        rec["reason"] = "empty_scripts_fallback_language_tag" if mt else "empty_scripts_and_no_tag"
        return rec
    dom, mt = from_tag()
    rec["dominant"] = dom
    rec["mt_to"] = mt
    rec["reason"] = "no_significant_run_fallback_language_tag" if mt else "no_significant_run_unresolved"
    return rec


def apply_direction(key: str, state: str, kind: str, instant: dict) -> dict:
    """Temporary windows stick to the first resolved mt_to of this sticky key.
    File-pipeline and final windows use the instant result of the complete text.
    Instant is always preserved. Conflict with sticky is recorded, not hidden.
    Keys must isolate file vs live and sources/sessions.
    """
    applied = dict(instant)
    applied["sticky_key"] = key
    applied["direction_instant"] = {
        "mt_to": instant.get("mt_to"),
        "dominant": instant.get("dominant"),
        "reason": instant.get("reason"),
        "first_significant_run": instant.get("first_significant_run"),
    }
    sticky = STICKY.get(key)
    use_sticky = kind in {"simulated_stream", "file_stream", "live_stream"} and state == "temporary"
    if use_sticky and sticky and sticky.get("mt_to"):
        applied["mt_to"] = sticky["mt_to"]
        applied["dominant"] = sticky.get("dominant")
        applied["reason"] = f"sticky_hold:{sticky.get('reason')}"
        applied["sticky_applied"] = True
        applied["sticky_conflict_with_instant"] = (sticky.get("mt_to") != instant.get("mt_to"))
    else:
        applied["sticky_applied"] = False
        applied["sticky_conflict_with_instant"] = bool(
            sticky and sticky.get("mt_to") and sticky.get("mt_to") != instant.get("mt_to")
        )
        if instant.get("mt_to") and key not in STICKY:
            STICKY[key] = {
                "mt_to": instant.get("mt_to"),
                "dominant": instant.get("dominant"),
                "reason": instant.get("reason"),
            }
    applied["sticky_existing"] = {
        "mt_to": (sticky or STICKY.get(key) or {}).get("mt_to"),
        "reason": (sticky or STICKY.get(key) or {}).get("reason"),
    }
    return applied


def infer_direction(asr_text: str, asr_language: str | None) -> dict:
    """Back-compat name: instant rule only (no stickiness)."""
    return infer_direction_instant(asr_text, asr_language)


def low_level_checks(asr_text: str, mt_text: str, mt_to: str | None) -> dict:
    """Low-level only: not a quality pass."""
    def norm(s: str) -> str:
        return re.sub(r"\s+", " ", (s or "").strip())
    a, m = norm(asr_text), norm(mt_text)
    rec = {
        "nonempty_mt": bool(m),
        "nonempty_asr": bool(a),
        "verbatim_copy": bool(a) and a == m,
        "has_cjk_in_mt": bool(re.search(r"[\u4e00-\u9fff]", m)),
        "has_latin_word_in_mt": bool(re.search(r"[A-Za-z]{2,}", m)),
        "direction_form_ok": None,
        "quality_pass": False,
        "note": "low-level checks only; nonempty/has_cjk/not_copy is not a quality pass",
    }
    if not mt_to or not m or not a or rec["verbatim_copy"]:
        rec["direction_form_ok"] = False if (mt_to and m and a) or rec["verbatim_copy"] else False
        if rec["verbatim_copy"]:
            rec["direction_form_ok"] = False
        return rec
    if mt_to == "zh":
        rec["direction_form_ok"] = rec["has_cjk_in_mt"]
    elif mt_to == "en":
        rec["direction_form_ok"] = rec["has_latin_word_in_mt"]
    else:
        rec["direction_form_ok"] = False
    return rec


def start_mt_server(port: int, exp: Path) -> dict:
    global MT_PROC
    info = {"ok": False, "port": port, "pid": None}
    if port in FORBIDDEN_PORTS:
        info["error"] = f"refusing forbidden port {port}"
        return info
    occ = port_in_use(port)
    if occ["in_use"]:
        info["error"] = f"port {port} in use; will not take over. lsof={occ['lsof']}"
        return info
    logf = exp / "logs" / "llama-server.stdout.log"
    cmd = [
        str(MT_BIN), "-m", str(MT_MODEL),
        "--host", "127.0.0.1", "--port", str(port),
        "-c", "8192", "-ngl", "0", "-np", "1",
        "--no-webui", "--jinja", "--alias", "hymt-simint-min-v6",
    ]
    info["cmd"] = cmd
    info["started_at"] = now_cst()
    with logf.open("ab") as f:
        proc = subprocess.Popen(
            cmd, stdout=f, stderr=subprocess.STDOUT, cwd=str(exp), start_new_session=True,
        )
    MT_PROC = proc
    OWN_PIDS.append(proc.pid)
    (exp / "run" / "llama-server.pid").write_text(str(proc.pid) + "\n", encoding="utf-8")
    info["pid"] = proc.pid
    log(f"started llama-server pid={proc.pid} port={port}")
    t0 = time.time()
    last_err = ""
    while time.time() - t0 < MT_START_TIMEOUT_SEC:
        if proc.poll() is not None:
            info["error"] = f"llama-server exited early code={proc.returncode}"
            return info
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=2) as r:
                if r.status == 200:
                    info["ok"] = True
                    info["ready_s"] = round(time.time() - t0, 3)
                    info["health_note"] = "health 200 is readiness only, not quality or speed"
                    return info
        except Exception as e:
            last_err = repr(e)
        time.sleep(0.5)
    info["error"] = f"start timeout {MT_START_TIMEOUT_SEC}s last={last_err}"
    return info


def translate_one(port: int, text: str, to_lang: str) -> dict:
    lang_name = {"zh": "中文", "en": "英语"}.get(to_lang, to_lang)
    prompt = f"将以下文本翻译为{lang_name}，注意只需要输出翻译后的结果，不要额外解释：\n\n{text}"
    payload = json.dumps({
        "messages": [{"role": "user", "content": prompt}],
        "temperature": 0, "stream": False,
    }).encode("utf-8")
    rec = {"ok": False, "to": to_lang, "source_text": text, "stream": False}
    t0 = time.time()
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/chat/completions",
        data=payload, headers={"Content-Type": "application/json"}, method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=MT_HTTP_TIMEOUT_SEC) as r:
            rec["http_status"] = r.status
            data = json.loads(r.read().decode())
            rec["ok"] = r.status == 200
            rec["text"] = (((data.get("choices") or [{}])[0].get("message") or {}).get("content") or "").strip()
            rec["usage"] = data.get("usage")
    except Exception as e:
        rec["error"] = repr(e)
        if isinstance(e, urllib.error.HTTPError):
            rec["http_status"] = e.code
    rec["wall_s"] = round(time.time() - t0, 3)
    return rec


def stop_own_processes(end_dir: Path, extra_ports: list[int] | None = None) -> dict:
    global MT_PROC
    ports = [18083, 18084] + ([MT_PORT] if MT_PORT else []) + (extra_ports or [])
    # unique keep order
    seen = set()
    ports = [p for p in ports if not (p in seen or seen.add(p))]
    result = {"ok": True, "steps": [], "note": "snapshots prove the sample instant only"}
    pid = MT_PROC.pid if MT_PROC is not None else None
    result["steps"].append({"action": "snapshot_before_stop", "snapshot": write_snapshot("before_stop", pid, ports, end_dir)})
    if MT_PROC is None:
        result["steps"].append({"action": "no_popen", "ended": True, "note": "fail-closed: no owned MT process to stop"})
        result["steps"].append({"action": "snapshot_after", "snapshot": write_snapshot("after_stop_no_proc", pid, ports, end_dir)})
        return result
    proc = MT_PROC
    pid = proc.pid
    if pid is None or pid not in OWN_PIDS:
        result["ok"] = False
        result["steps"].append({
            "action": "refused_identity_unclear",
            "pid": pid,
            "own_pids": list(OWN_PIDS),
            "ended": False,
            "reaped": False,
            "error": "fail-closed: pid is not a recorded child of this worker; not sending signals",
        })
        result["steps"].append({"action": "snapshot_after_identity_refuse", "snapshot": write_snapshot("after_identity_refuse", pid, ports, end_dir)})
        return result
    if proc.poll() is not None:
        result["steps"].append({"action": "already_exited", "pid": pid, "returncode": proc.returncode, "ended": True, "reaped": True})
    else:
        term_how = "SIGTERM_pid"
        try:
            os.killpg(pid, signal.SIGTERM)
            term_how = "SIGTERM_killpg"
        except ProcessLookupError:
            proc.terminate()
            term_how = "Popen.terminate"
        except OSError:
            proc.terminate()
            term_how = "Popen.terminate_after_killpg_error"
        try:
            rc = proc.wait(timeout=STOP_WAIT_SEC)
            result["steps"].append({"action": term_how, "wait": "Popen.wait", "pid": pid, "returncode": rc, "ended": True, "reaped": True})
        except subprocess.TimeoutExpired:
            try:
                os.killpg(pid, signal.SIGKILL)
                kill_how = "SIGKILL_killpg"
            except Exception:
                proc.kill()
                kill_how = "Popen.kill"
            try:
                rc = proc.wait(timeout=STOP_KILL_WAIT_SEC)
                result["steps"].append({"action": f"{term_how}_then_{kill_how}", "wait": "Popen.wait_after_kill", "pid": pid, "returncode": rc, "ended": True, "reaped": True})
            except subprocess.TimeoutExpired:
                result["ok"] = False
                result["steps"].append({"action": f"{term_how}_then_{kill_how}", "ended": False, "reaped": False, "error": "still not reaped", "poll": proc.poll()})
    result["steps"].append({"action": "snapshot_after_wait_reap", "snapshot": write_snapshot("after_wait_reap", pid, ports, end_dir)})
    return result


def load_asr():
    global ASR_MODEL_OBJ, ASR_PROC, ASR_DEVICE, ASR_DTYPE
    t0 = time.time()
    rec = {"ok": False}
    from transformers import AutoProcessor, AutoModelForMultimodalLM
    rec["import_s"] = round(time.time() - t0, 3)
    t1 = time.time()

    def _load():
        processor = AutoProcessor.from_pretrained(str(ASR_MODEL), local_files_only=True)
        model = AutoModelForMultimodalLM.from_pretrained(
            str(ASR_MODEL), local_files_only=True, dtype="auto", device_map="auto"
        )
        model.eval()
        return processor, model

    processor, model = run_with_timeout(ASR_LOAD_TIMEOUT_SEC, _load)
    ASR_PROC, ASR_MODEL_OBJ = processor, model
    ASR_DEVICE = str(getattr(model, "device", "unknown"))
    ASR_DTYPE = str(getattr(model, "dtype", "unknown"))
    rec.update({
        "ok": True, "device": ASR_DEVICE, "dtype": ASR_DTYPE,
        "load_s": round(time.time() - t1, 3), "total_s": round(time.time() - t0, 3),
        "hf_offline": os.environ.get("HF_HUB_OFFLINE"),
        "transformers_offline": os.environ.get("TRANSFORMERS_OFFLINE"),
    })
    try:
        import torch
        rec["torch_version"] = torch.__version__
        rec["mps_available"] = bool(torch.backends.mps.is_available())
        rec["mps_built"] = bool(getattr(torch.backends.mps, "is_built", lambda: "unknown")())
    except Exception as e:
        rec["torch_meta_error"] = repr(e)
    return rec


def asr_generate(audio, sr: int | None) -> dict:
    """Always auto language: do not pass language or prompt."""
    processor, model = ASR_PROC, ASR_MODEL_OBJ
    t0 = time.time()
    rec = {"ok": False, "asr_call": "auto_no_language_no_prompt"}

    def _run():
        if sr is None:
            inputs = processor.apply_transcription_request(audio=audio)
        else:
            inputs = processor.apply_transcription_request(audio=audio, sampling_rate=sr)
        inputs = inputs.to(model.device, model.dtype)
        ids = model.generate(**inputs, max_new_tokens=256)
        gen = ids[:, inputs["input_ids"].shape[1]:]
        raw = processor.decode(gen, return_format="raw")[0]
        parsed = processor.decode(gen, return_format="parsed")[0]
        return raw, parsed

    try:
        raw, parsed = run_with_timeout(ASR_GENERATE_TIMEOUT_SEC, _run)
        rec["raw"] = raw if isinstance(raw, str) else str(raw)
        if isinstance(parsed, dict):
            rec["text"] = (parsed.get("transcription") or "").strip()
            rec["language"] = parsed.get("language")
        else:
            rec["text"] = str(parsed).strip()
            rec["language"] = None
        rec["ok"] = True
    except AlarmTimeout:
        rec["error"] = f"ASR generate timeout {ASR_GENERATE_TIMEOUT_SEC}s"
    except Exception as e:
        rec["error"] = repr(e)
        rec["traceback"] = traceback.format_exc()[-2000:]
    rec["wall_s"] = round(time.time() - t0, 3)
    rec["device"] = ASR_DEVICE
    rec["t_model_response_unix"] = time.time()
    rec["t_model_response_cst"] = now_cst()
    return rec


def emit(event: dict) -> None:
    event.setdefault("emitted_cst", now_cst())
    line = json.dumps(event, ensure_ascii=False)
    if EVENT_FH:
        EVENT_FH.write(line + "\n")
        EVENT_FH.flush()
    payload = (line + "\n").encode("utf-8")
    dead = []
    with CLIENTS_LOCK:
        for c in CLIENTS:
            try:
                c.sendall(payload)
            except Exception:
                dead.append(c)
        for c in dead:
            try:
                c.close()
            except Exception:
                pass
            if c in CLIENTS:
                CLIENTS.remove(c)


def accept_loop(sock: socket.socket, stop_ev: threading.Event) -> None:
    sock.settimeout(0.5)
    while not stop_ev.is_set():
        try:
            conn, addr = sock.accept()
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            with CLIENTS_LOCK:
                CLIENTS.append(conn)
            log(f"event client connected {addr}")
        except socket.timeout:
            continue
        except OSError:
            if stop_ev.is_set():
                break


def process_sample(sample: dict, utter_i: int) -> dict:
    wav = Path(sample["wav"])
    sid = sample["id"]
    wav_info = analyze_wav(wav)
    audio, sr = load_audio(wav)
    out = {
        "id": sid,
        "wav": str(wav),
        "wav_sha256": sha256_file(wav),
        "wav_info": wav_info,
        "original_text_for_eval_only": sample.get("original_text"),
        "note": "file_pipeline and file_stream use independent session/utterance/sticky keys",
    }

    def one_asr_mt(piece, t_seg, state: str, revision: int, kind: str) -> dict:
        if kind == "file_pipeline":
            session, path, eid, src, source_label = (
                "sess-v4-file-pipeline",
                "file_pipeline",
                f"fpipeline-{sid}",
                "synthetic-file-pipeline",
                "合成文件整段（非真实采集）",
            )
        else:
            session, path, eid, src, source_label = (
                "sess-v4-file-stream",
                "file_stream",
                f"fstream-{sid}",
                "synthetic-file-stream",
                "合成文件流式（非真实采集）",
            )
        asr = asr_generate(piece, sr)
        instant = infer_direction_instant(asr.get("text") or "", asr.get("language"))
        key = make_sticky_key(session, path, src, eid)
        direction = apply_direction(key, state, kind, instant)
        mt = None
        if asr.get("ok") and direction.get("mt_to") and MT_PORT:
            mt = translate_one(MT_PORT, asr.get("text") or "", direction["mt_to"])
        elif asr.get("ok") and not direction.get("mt_to"):
            mt = {"ok": False, "to": None, "text": "", "error": "direction_unresolved_no_translation", "wall_s": 0}
        else:
            mt = {"ok": False, "to": direction.get("mt_to"), "text": "", "error": asr.get("error") or "asr_failed", "wall_s": 0}
        checks = low_level_checks(asr.get("text") or "", (mt or {}).get("text") or "", direction.get("mt_to"))
        rec = {
            "kind": kind,
            "state": state,
            "revision": revision,
            "event_id": eid,
            "session_id": session,
            "path_kind": path,
            "source": src,
            "t_segment_end_content_s": t_seg,
            "asr": asr,
            "direction": direction,
            "mt": mt,
            "low_level_checks": checks,
            "sticky_key": key,
        }
        emit({
            "type": "subtitle",
            "event_id": eid,
            "revision": revision,
            "state": state,
            "source": src,
            "source_label": source_label,
            "source_file": sid,
            "session_id": session,
            "path_kind": path,
            "kind": kind,
            "asr_text": asr.get("text") or "",
            "asr_language_tag": asr.get("language"),
            "asr_raw": asr.get("raw"),
            "direction": direction,
            "mt_to": direction.get("mt_to"),
            "mt_text": (mt or {}).get("text") or "",
            "mt_ok": bool((mt or {}).get("ok")),
            "t_model_response_unix": asr.get("t_model_response_unix") if not (mt or {}).get("ok") else time.time(),
            "t_model_response_cst": now_cst(),
            "t_asr_wall_s": asr.get("wall_s"),
            "t_mt_wall_s": (mt or {}).get("wall_s"),
            "low_level_checks": checks,
            "t_segment_end_content_s": t_seg,
        })
        return rec

    # file pipeline (final of complete file) — also emit as a separate kind
    t_file0 = time.perf_counter()
    file_rec = one_asr_mt(audio, wav_info["duration_s"], "final", 1000, "file_pipeline")
    file_rec["chain_wall_s"] = round(time.perf_counter() - t_file0, 3)
    file_rec["not_realtime"] = True
    out["file_pipeline"] = file_rec

    # simulated stream
    t0_wall = time.time()
    dur = wav_info["duration_s"]
    ends = []
    t = SIM_STEP_SEC
    while t < dur - 1e-6:
        ends.append(t)
        t += SIM_STEP_SEC
    ends.append(dur)
    windows = []
    for i, t_seg in enumerate(ends, 1):
        elapsed = time.time() - t0_wall
        if elapsed < t_seg:
            time.sleep(t_seg - elapsed)
        end_idx = min(len(audio), int(round(t_seg * sr)))
        state = "final" if i == len(ends) else "temporary"
        rec = one_asr_mt(audio[:end_idx], t_seg, state, i, "file_stream")
        rec["t_asr_wall_since_t0"] = round(time.time() - t0_wall, 3)
        windows.append(rec)
    out["file_stream"] = {
        "step_s": SIM_STEP_SEC,
        "t0_cst": datetime.fromtimestamp(t0_wall, CST).strftime("%Y-%m-%d %H:%M:%S %Z"),
        "elapsed_wall_s": round(time.time() - t0_wall, 3),
        "windows": windows,
    }
    return out


SOURCE_REPLAY = {
    "synthetic-nearend": "合成近端（非真实麦克风）",
    "synthetic-system": "合成系统音（非真实系统音频）",
}



def recvall(conn: socket.socket, n: int) -> bytes | None:
    buf = b""
    while len(buf) < n:
        try:
            chunk = conn.recv(n - len(buf))
        except socket.timeout:
            continue
        if not chunk:
            return None
        buf += chunk
    return buf


def read_live_frame(conn: socket.socket):
    """Return (meta, int16 ndarray). PCM is not logged. Production wrapper around recv_live_frame."""
    fr = recv_live_frame(conn)
    if fr is None:
        return None
    meta, pcm = fr
    return meta, pcm_bytes_to_samples(pcm)


def live_reader(conn: socket.socket, stop_ev: threading.Event) -> None:
    conn.settimeout(0.5)
    try:
        while not stop_ev.is_set():
            try:
                fr = read_live_frame(conn)
            except socket.timeout:
                continue
            except Exception as e:
                log(f"live frame error {e!r}")
                LIVE_Q.put(("error", {"error": repr(e)}, None))
                break
            if fr is None:
                LIVE_Q.put(("eof", None, None))
                break
            LIVE_Q.put(("frame", fr[0], fr[1]))
    finally:
        try:
            conn.close()
        except Exception:
            pass


def live_accept_loop(sock: socket.socket, stop_ev: threading.Event) -> None:
    sock.settimeout(0.5)
    while not stop_ev.is_set():
        try:
            conn, addr = sock.accept()
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            log(f"live pcm client {addr}")
            threading.Thread(target=live_reader, args=(conn, stop_ev), daemon=True).start()
        except socket.timeout:
            continue
        except OSError:
            if stop_ev.is_set():
                break


class LiveAcc:
    def __init__(self, meta: dict):
        self.session_id = str(meta.get("session_id") or "sess-v3")
        self.source = str(meta.get("source") or "synthetic-inject")
        self.source_label = str(meta.get("source_label") or self.source)
        self.sample_id = str(meta.get("sample_id") or "unknown")
        self.utterance_id = str(meta.get("utterance_id") or self.sample_id)
        self.event_id = f"live-{self.session_id}-{self.source}-{self.utterance_id}"
        self.segment_reason = str(meta.get("segment_reason") or "")
        self.sr = int(meta.get("sample_rate") or 16000)
        self.parts = []
        self.chunk_metas = []
        self.windows = []
        self.revision = 0
        self.n_received = 0

    def add(self, samples, meta: dict) -> None:
        if samples is None or len(samples) == 0:
            return
        self.parts.append(samples)
        self.n_received += int(len(samples))
        self.chunk_metas.append({
            "n_samples": int(len(samples)),
            "rel_time_s": meta.get("rel_time_s"),
            "host_time_ns": meta.get("host_time_ns"),
            "duration_s": meta.get("duration_s"),
            "flags": meta.get("flags"),
            "utterance_id": meta.get("utterance_id"),
            "t_generate_host_ns": meta.get("t_generate_host_ns"),
            "t_enter_ring_host_ns": meta.get("t_enter_ring_host_ns"),
            "t_exit_ring_host_ns": meta.get("t_exit_ring_host_ns"),
            "t_send_host_ns": meta.get("t_send_host_ns"),
            "t_send_wall_unix": meta.get("t_send_wall_unix"),
            "t_recv_unix": time.time(),
            "t_recv_cst": now_cst(),
        })

    def duration_s(self) -> float:
        return self.n_received / float(self.sr) if self.sr else 0.0

    def audio_f32(self, end_s=None):
        import numpy as np
        if not self.parts:
            return np.zeros(0, dtype="float32")
        alls = np.concatenate(self.parts)
        if end_s is not None:
            n = min(len(alls), int(round(end_s * self.sr)))
            alls = alls[:n]
        return alls.astype("float32") / 32768.0

    def input_summary(self) -> dict:
        return {
            "event_id": self.event_id,
            "sample_id": self.sample_id,
            "source": self.source,
            "source_label": self.source_label,
            "session_id": self.session_id,
            "sample_rate": self.sr,
            "n_samples_received": self.n_received,
            "duration_s": round(self.duration_s(), 3),
            "n_chunks": len(self.chunk_metas),
            "first_rel_s": self.chunk_metas[0]["rel_time_s"] if self.chunk_metas else None,
            "last_rel_s": (
                (self.chunk_metas[-1]["rel_time_s"] or 0) + (self.chunk_metas[-1]["duration_s"] or 0)
                if self.chunk_metas else None
            ),
            "input_origin": "live_pcm_socket",
            "pcm_logged": False,
            "utterance_id": self.utterance_id,
            "segment_reason": self.segment_reason,
        }

    def content_clock(self, end_s=None) -> dict:
        """Absolute content clock on the capture rel-time axis, using energy onset.

        first_rel_s is the utterance-window start, not speech onset. The start used
        for cross-source ordering is first_rel_s + energy onset in this window.
        t_segment_end_content_s (window duration) is not a session-absolute start.
        """
        import numpy as np
        first_rel = None
        first_wall = None
        if self.chunk_metas:
            first_rel = self.chunk_metas[0].get("rel_time_s")
            first_wall = self.chunk_metas[0].get("t_send_wall_unix") or self.chunk_metas[0].get("t_recv_unix")
        audio = self.audio_f32(end_s)
        onset_s = None
        end_energy_s = None
        note = "no_sample_above_threshold"
        if len(audio):
            absx = np.abs(audio)
            onset_idx = end_idx = None
            for i, v in enumerate(absx):
                if v > ENERGY_ABS_THRESHOLD:
                    onset_idx = i
                    break
            for i in range(len(absx) - 1, -1, -1):
                if absx[i] > ENERGY_ABS_THRESHOLD:
                    end_idx = i
                    break
            if onset_idx is not None:
                onset_s = onset_idx / float(self.sr)
                end_energy_s = min(len(audio) / float(self.sr), end_idx / float(self.sr) + UTTERANCE_END_HANGOVER_SEC)
                note = "energy_clock_only_not_pronunciation_proof"
        start_rel = None
        end_rel = None
        start_unix = None
        if first_rel is not None:
            start_rel = float(first_rel) + float(onset_s or 0.0)
            dur = end_energy_s if end_energy_s is not None else (end_s if end_s is not None else self.duration_s())
            end_rel = float(first_rel) + float(dur or 0.0)
        if first_wall is not None:
            start_unix = float(first_wall) + float(onset_s or 0.0)
        return {
            "t_content_start_rel_s": None if start_rel is None else round(start_rel, 6),
            "t_content_end_rel_s": None if end_rel is None else round(end_rel, 6),
            "t_content_onset_in_window_s": None if onset_s is None else round(onset_s, 6),
            "t_content_start_unix": start_unix,
            "t_content_start_cst": unix_to_cst(start_unix) if start_unix is not None else "",
            "t_window_first_rel_s": None if first_rel is None else round(float(first_rel), 6),
            "has_energy_onset": onset_s is not None,
            "onset_note": note,
        }


def unix_to_cst(t) -> str:
    if t is None:
        return ""
    return datetime.fromtimestamp(float(t), CST).strftime("%Y-%m-%d %H:%M:%S %Z")


def _norm_caption_text(text: str) -> str:
    t = (text or "").strip().lower()
    t = re.sub(r"[\s]+", " ", t)
    t = re.sub(r"[\.,!?;:，。！？、；：“”\"']+", " ", t)
    return re.sub(r"\s+", " ", t).strip()


def is_duplicate_caption(new_text: str, old_text: str) -> bool:
    """Same-source delayed split/repeat of a sentence already finalized (e.g. WAV replayed as u03/u04)."""
    a, b = _norm_caption_text(new_text), _norm_caption_text(old_text)
    if not a or not b:
        return False
    if a == b:
        return True
    if len(a) >= 8 and (a in b or b in a):
        return True
    aw, bw = a.split(), b.split()
    if len(aw) >= 3 and len(bw) >= 3:
        aset, bset = set(aw), set(bw)
        inter = len(aset & bset)
        if inter >= 3 and inter / max(1, min(len(aset), len(bset))) >= 0.6:
            return True
    return False


# Accepted visible finals on each source, for late-duplicate suppression.
ACCEPTED_SOURCE_FINALS: dict[str, list[dict]] = {}


def consider_duplicate(source: str, text: str, start_rel) -> tuple[bool, str]:
    if not (text or "").strip():
        return False, ""
    recs = ACCEPTED_SOURCE_FINALS.get(source) or []
    for rec in recs:
        if is_duplicate_caption(text, rec.get("text") or ""):
            return True, "duplicate_same_source_text"
    return False, ""


def remember_accepted_final(source: str, text: str, start_rel) -> None:
    if not (text or "").strip():
        return
    ACCEPTED_SOURCE_FINALS.setdefault(source, []).append({"text": text, "start_rel": start_rel})



LIVE_FINALS_ONLY = False

def empty_live_account() -> dict:
    """Independent live-ingress bookkeeping. Counts and lifecycle only; never stores or logs PCM."""
    return {
        "utterances": [],
        "frames_meta": 0,
        "samples_received": 0,
        "samples_by_source": {},
        "ended_how": None,
        "error": None,
        "pcm_logged": False,
        "n_eof": 0,
        "n_error": 0,
        "n_reset": 0,
        "n_end_session": 0,
        "n_end_all": 0,
        "n_end_utt": 0,
        "n_frames_ok": 0,
        "n_empty_payload": 0,
        "n_parse_error": 0,
        "lifecycle": [],
        "open_utterances": 0,
    }


def _account_life(out: dict, event: str, extra: dict | None = None) -> None:
    rec = {"event": event, "t_unix": time.time(), "t_cst": now_cst()}
    if extra:
        for k, v in extra.items():
            if k in ("pcm", "samples", "audio", "payload", "base64"):
                continue
            rec[k] = v
    out.setdefault("lifecycle", []).append(rec)


def recv_live_frame(conn: socket.socket):
    """Production live-frame receiver. Returns (meta, pcm_bytes) or None on EOF.

    Counts length only on the caller side. Does not import numpy, does not load ASR,
    and does not write PCM to disk or logs.
    """
    h = recvall(conn, 4)
    if not h:
        return None
    meta_len = struct.unpack(">I", h)[0]
    if meta_len > 65536:
        raise ValueError(f"live meta too large: {meta_len}")
    raw = recvall(conn, meta_len)
    if raw is None:
        return None
    meta = json.loads(raw.decode("utf-8"))
    p = recvall(conn, 4)
    if p is None:
        return None
    plen = struct.unpack(">I", p)[0]
    if plen > 2_000_000:
        raise ValueError(f"live pcm too large: {plen}")
    pcm = recvall(conn, plen) if plen else b""
    if plen and pcm is None:
        return None
    if pcm is None:
        pcm = b""
    return meta, pcm


def pcm_byte_sample_count(pcm: bytes) -> int:
    """Int16 LE sample count from payload length. Does not keep or log the bytes."""
    if not pcm:
        return 0
    if len(pcm) % 2 != 0:
        raise ValueError(f"live pcm odd length: {len(pcm)}")
    return len(pcm) // 2


def pcm_bytes_to_samples(pcm: bytes):
    import numpy as np
    return np.frombuffer(pcm, dtype="<i2").copy() if pcm else np.zeros(0, dtype="<i2")



def backend_file_path(root=None) -> Path | None:
    if root is None:
        root = globals().get("EXP_ROOT")
    if not root:
        return None
    return Path(root) / "run" / "inference_backend.txt"


def read_backend_file() -> str | None:
    p = backend_file_path()
    if p is None or not p.exists():
        return None
    try:
        raw = p.read_text(encoding="utf-8").strip().lower()
    except Exception:
        return None
    if raw in ("local", "api"):
        return raw
    return None


def api_key_status() -> dict:
    # Import only for status. Does not open a network connection.
    from bailian_client import key_status
    return key_status()


def bailian_config() -> dict:
    global BAILIAN_CFG, BAILIAN_CFG_LOADED
    if not BAILIAN_CFG_LOADED:
        from bailian_client import load_local_config
        BAILIAN_CFG = load_local_config()
        BAILIAN_CFG_LOADED = True
    return BAILIAN_CFG


def api_is_configured() -> bool:
    return bool(api_key_status().get("configured"))


def emit_backend_status(reason: str = "", error_class: str = "") -> None:
    global BACKEND_STATUS_EMITTED, API_LAST_ERROR_CLASS
    if error_class:
        API_LAST_ERROR_CLASS = error_class
    configured = api_is_configured()
    external = bool(INFERENCE_BACKEND == "api" and configured and not error_class)
    msg = ""
    note = "local path; no audio leaves this machine"
    vendor = None
    vendor_label = None
    domain_type = None
    if INFERENCE_BACKEND == "api":
        vendor = "bailian"
        vendor_label = "阿里云百炼"
        cfg = bailian_config() if configured else {}
        domain_type = (cfg or {}).get("domain_type") if configured else None
        if not configured:
            msg = API_UNCONFIGURED_MESSAGE
            note = "API selected but key is not configured in the process environment; no audio leaves this machine"
            external = False
        elif error_class:
            msg = API_FAILED_MESSAGE
            note = "API selected (Bailian) but connect or recognize failed; no fake captions; no silent fallback to local"
            external = True  # intent is external; a failed send may still have occurred or been attempted
        else:
            msg = API_CONFIGURED_MESSAGE
            note = "API selected; vendor=bailian; audio is sent to Aliyun Beijing when captions are produced"
            external = True
    rec = {
        "type": "backend_status",
        "backend": INFERENCE_BACKEND,
        "api_configured": bool(configured) if INFERENCE_BACKEND == "api" else False,
        "api_vendor": vendor,
        "api_vendor_label": vendor_label,
        "external_send": external,
        "domain_type": domain_type,
        "asr_model": (bailian_config().get("asr_model") if INFERENCE_BACKEND == "api" and configured else None),
        "mt_model": (bailian_config().get("mt_model") if INFERENCE_BACKEND == "api" and configured else None),
        "region": "cn-beijing" if INFERENCE_BACKEND == "api" and configured else None,
        "error_class": error_class or "",
        "note": note,
        "user_message": msg,
        "reason": reason,
        "cst": now_cst(),
    }
    # Never include key material or a full workspace host.
    rec.pop("workspace_id", None)
    emit(rec)
    configured_marker = bool(INFERENCE_BACKEND == "api" and configured)
    BACKEND_STATUS_EMITTED = INFERENCE_BACKEND + (":err:" + error_class if error_class else (":cfg" if configured_marker else ":uncfg"))
    ks = api_key_status() if INFERENCE_BACKEND == "api" else {}
    log(
        f"inference backend={INFERENCE_BACKEND} configured={bool(configured) if INFERENCE_BACKEND=='api' else False} "
        f"external_send={external} vendor={vendor or '-'} domain_type={domain_type or '-'} "
        f"key_present={ks.get('present')} key_len={ks.get('len')} starts_sk={ks.get('starts_sk')} "
        f"reason={reason or '-'} error_class={error_class or '-'}"
    )


def apply_inference_backend(requested, reason: str = "control") -> bool:
    """Switch ASR/MT backend. Local never contacts Bailian. Returns True if changed."""
    global INFERENCE_BACKEND
    name = (requested or "").strip().lower()
    if name == "local":
        log("refusing inference backend=local; v30 has no local model option")
        name = "api"
    if name != "api":
        return False
    configured = api_is_configured()
    marker = name + (":cfg" if configured else ":uncfg")
    if name == INFERENCE_BACKEND and BACKEND_STATUS_EMITTED == marker:
        return False
    INFERENCE_BACKEND = name
    emit_backend_status(reason)
    return True


def feed_api_audio(acc, samples) -> None:
    if INFERENCE_BACKEND != "api" or not api_is_configured():
        return
    if getattr(acc, "api_failed", False):
        return
    sess = getattr(acc, "api_asr", None)
    if sess is None:
        try:
            from bailian_client import BailianASRStream
            sess = BailianASRStream(bailian_config(), source=acc.source, sample_rate=acc.sr, log=log)
            sess.start()
            acc.api_asr = sess
        except Exception as e:
            acc.api_failed = True
            acc.api_error_class = getattr(e, "cls", type(e).__name__)
            log(f"bailian asr start failed class={acc.api_error_class}")
            emit_backend_status("asr_start_failed", error_class=str(acc.api_error_class))
            return
    if samples is not None:
        try:
            if len(samples) > 0:
                sess.send_int16(samples)
        except Exception as e:
            log(f"bailian asr send typ={type(e).__name__}")


def api_collect_asr(acc, state: str) -> dict:
    rec = {
        "ok": False,
        "text": "",
        "language": None,
        "wall_s": 0,
        "backend": "api",
        "vendor": "bailian",
        "model": (bailian_config() or {}).get("asr_model"),
        "external_send": True,
    }
    t0 = time.time()
    sess = getattr(acc, "api_asr", None)
    if sess is None and not getattr(acc, "api_failed", False):
        feed_api_audio(acc, None)
        sess = getattr(acc, "api_asr", None)
        if sess is not None and acc.parts and getattr(sess, "n_bytes_sent", 0) == 0 and not getattr(sess, "_pending_pcm", None):
            try:
                import numpy as np
                sess.send_int16(np.concatenate(acc.parts))
            except Exception:
                pass
    if getattr(acc, "api_failed", False) and sess is None:
        rec["error"] = "api_asr_failed"
        rec["error_class"] = getattr(acc, "api_error_class", "api_asr_failed")
        rec["skipped"] = rec["error_class"]
        rec["wall_s"] = round(time.time() - t0, 3)
        rec["t_model_response_unix"] = time.time()
        rec["t_model_response_cst"] = now_cst()
        return rec
    if state == "final":
        if sess is not None:
            fin = sess.finish(timeout=15.0)
            rec["ok"] = bool(fin.get("text"))
            rec["text"] = fin.get("text") or ""
            rec["error"] = fin.get("error_class") or ""
            rec["error_class"] = fin.get("error_class") or ""
            rec["n_result_events"] = fin.get("n_result_events")
            rec["finished"] = fin.get("finished")
        else:
            rec["error"] = "api_asr_not_started"
            rec["skipped"] = "api_asr_not_started"
    else:
        if sess is not None:
            text, gen = sess.latest_if_new()
            rec["text"] = text or ""
            rec["ok"] = bool(rec["text"])
            rec["api_generation"] = gen
            if not rec["ok"]:
                rec["skipped"] = "api_waiting_text"
        else:
            rec["skipped"] = "api_asr_not_started"
    rec["wall_s"] = round(time.time() - t0, 3)
    rec["t_model_response_unix"] = time.time()
    rec["t_model_response_cst"] = now_cst()
    return rec


_API_MT_LOCK = threading.Lock()
_API_MT_LAST_UNIX = 0.0
_API_MT_MIN_INTERVAL_S = 1.05  # stay under official 60 RPM

def api_translate(text: str, to_lang: str) -> dict:
    global _API_MT_LAST_UNIX
    from bailian_client import translate_text
    with _API_MT_LOCK:
        now = time.time()
        wait = _API_MT_MIN_INTERVAL_S - (now - _API_MT_LAST_UNIX)
        if wait > 0:
            time.sleep(wait)
        rec = translate_text(text, to_lang, bailian_config(), log=log)
        _API_MT_LAST_UNIX = time.time()
    rec.setdefault("backend", "api")
    rec.setdefault("vendor", "bailian")
    return rec


def maybe_refresh_backend_from_file() -> None:
    name = read_backend_file()
    if name:
        apply_inference_backend(name, reason="backend_file")


def account_live_event(out: dict, accs: dict, typ, meta, samples) -> dict:
    """Production ingress accounting used by process_live_session.

    No ASR, no MT, no disk writes. `samples` may be any sized sequence (or None).
    Returns a decision the session loop uses to optionally run models later.
    """
    typ = typ or ""
    meta = meta or {}
    if typ == "frame" and isinstance(meta, dict) and meta.get("control") == "set_backend":
        apply_inference_backend(meta.get("backend") or meta.get("inference_backend"), reason="live_control")
        return {"action": "backend_control"}
    if typ == "eof":
        out["n_eof"] = int(out.get("n_eof") or 0) + 1
        _account_life(out, "eof", {"note": "socket_eof_wait_for_reconnect_or_end_all"})
        return {"action": "ignore_eof"}
    if typ == "error":
        out["n_error"] = int(out.get("n_error") or 0) + 1
        out["ended_how"] = "frame_error"
        out["error"] = (meta or {}).get("error") if isinstance(meta, dict) else repr(meta)
        _account_life(out, "frame_error", {"error": out["error"]})
        return {"action": "stop_error"}
    if typ == "parse_error":
        out["n_parse_error"] = int(out.get("n_parse_error") or 0) + 1
        out["n_error"] = int(out.get("n_error") or 0) + 1
        out["ended_how"] = "parse_error"
        out["error"] = (meta or {}).get("error") if isinstance(meta, dict) else repr(meta)
        _account_life(out, "parse_error", {"error": out["error"]})
        return {"action": "stop_error"}

    flags = int((meta or {}).get("flags") or 0)
    out["frames_meta"] = int(out.get("frames_meta") or 0) + 1
    source = str((meta or {}).get("source") or "synthetic-callback")
    session = str((meta or {}).get("session_id") or "sess-v4-live")
    sid = str((meta or {}).get("sample_id") or "")
    utt = str((meta or {}).get("utterance_id") or sid)
    n = int(len(samples)) if samples is not None else 0

    if flags & LIVE_FLAG_RESET:
        accs.clear()
        out["n_reset"] = int(out.get("n_reset") or 0) + 1
        out["open_utterances"] = 0
        _account_life(out, "reset", {"flags": flags, "source": source, "session_id": session})
        return {"action": "reset"}

    if flags & LIVE_FLAG_END_ALL:
        out["n_end_all"] = int(out.get("n_end_all") or 0) + 1
        out["ended_how"] = "end_all"
        _account_life(out, "end_all", {"flags": flags, "open_before_flush": len(accs)})
        out["open_utterances"] = 0
        return {"action": "flush_end_all"}

    if flags & LIVE_FLAG_END_SESSION:
        out["n_end_session"] = int(out.get("n_end_session") or 0) + 1
        out["ended_how"] = "end_of_session"
        _account_life(out, "end_of_session", {"flags": flags, "open_before_flush": len(accs)})
        return {"action": "flush_end_session"}

    key = (session, source, utt)
    if key not in accs:
        accs[key] = LiveAcc(meta or {})
    acc = accs[key]
    if (meta or {}).get("segment_reason"):
        acc.segment_reason = str(meta.get("segment_reason"))
    if n > 0:
        acc.add(samples, meta or {})
        feed_api_audio(acc, samples)
        out["samples_received"] = int(out.get("samples_received") or 0) + n
        by = out.setdefault("samples_by_source", {})
        by[source] = int(by.get(source) or 0) + n
        out["n_frames_ok"] = int(out.get("n_frames_ok") or 0) + 1
        _account_life(out, "frame", {"source": source, "n_samples": n, "flags": flags, "session_id": session})
    else:
        out["n_empty_payload"] = int(out.get("n_empty_payload") or 0) + 1
        _account_life(out, "empty_payload", {"source": source, "flags": flags, "session_id": session})

    out["open_utterances"] = len(accs)
    if flags & LIVE_FLAG_END_UTT:
        out["n_end_utt"] = int(out.get("n_end_utt") or 0) + 1
        _account_life(out, "end_utt", {"source": source, "n_samples_utt": acc.n_received, "session_id": session})
        return {"action": "flush_end_utt", "key": key}
    return {"action": "continue", "key": key}


def run_live_window(acc: LiveAcc, state: str, t_seg: float) -> dict:
    if LIVE_FINALS_ONLY and state != "final":
        return {"kind": "live_stream", "state": state, "skipped": "live_finals_only", "t_segment_end_content_s": round(t_seg, 3)}
    clock_ahead = acc.content_clock(end_s=None if state == "final" else t_seg)
    skip_models = False
    skip_reason = ""
    api_asr_rec = None
    if INFERENCE_BACKEND == "api":
        if not api_is_configured():
            skip_models = True
            skip_reason = "api_backend_unconfigured"
            if state != "final":
                return {"kind": "live_stream", "state": state, "skipped": skip_reason, "display_visible": False}
        else:
            if state != "final" and not clock_ahead.get("has_energy_onset"):
                return {"kind": "live_stream", "state": state, "skipped": "no_energy_onset", "display_visible": False}
            api_asr_rec = api_collect_asr(acc, state)
            if state != "final" and not (api_asr_rec.get("text") or "").strip():
                return {"kind": "live_stream", "state": state, "skipped": api_asr_rec.get("skipped") or "api_waiting_text", "display_visible": False}
    elif state != "final" and not clock_ahead.get("has_energy_onset"):
        return {"kind": "live_stream", "state": state, "skipped": "no_energy_onset", "display_visible": False}
    acc.revision += 1
    audio = acc.audio_f32(end_s=None if state == "final" else t_seg)
    if INFERENCE_BACKEND == "api" and api_is_configured() and api_asr_rec is not None:
        asr = api_asr_rec
    elif skip_models or (state == "final" and not clock_ahead.get("has_energy_onset") and INFERENCE_BACKEND == "local"):
        # Empty / unconfigured-API finals do not occupy the ASR/MT chain.
        asr = {"ok": False, "text": "", "language": None, "wall_s": 0, "skipped": skip_reason or "no_energy_onset", "error": skip_reason or "no_energy_onset"}
    else:
        asr = asr_generate(audio, acc.sr)
    instant = infer_direction_instant(asr.get("text") or "", asr.get("language"))
    key = make_sticky_key(acc.session_id, "live", acc.source, acc.event_id)
    direction = apply_direction(key, state, "live_stream", instant)
    if asr.get("ok") and direction.get("mt_to") and INFERENCE_BACKEND == "api" and api_is_configured():
        asr_text_now = (asr.get("text") or "").strip()
        reuse = None
        if state != "final" and acc.windows:
            for prev in reversed(acc.windows):
                if (prev.get("asr") or {}).get("text", "").strip() == asr_text_now and (prev.get("mt") or {}).get("ok"):
                    reuse = prev.get("mt")
                    break
        already_visible = any(bool(w.get("display_visible")) for w in (acc.windows or []))
        if reuse and already_visible:
            mt = dict(reuse)
            mt["reused_previous"] = True
        elif already_visible and state != "final":
            # Keep first-visible MT; skip extra RPM on later partials.
            last_mt = None
            for prev in reversed(acc.windows):
                if prev.get("mt"):
                    last_mt = prev.get("mt")
                    break
            mt = dict(last_mt) if last_mt else {"ok": False, "to": direction.get("mt_to"), "text": "", "error": "mt_deferred_partial", "wall_s": 0}
            mt["deferred_partial"] = True
        else:
            mt = api_translate(asr.get("text") or "", direction["mt_to"])
    elif asr.get("ok") and direction.get("mt_to") and MT_PORT:
        mt = translate_one(MT_PORT, asr.get("text") or "", direction["mt_to"])
    elif asr.get("ok") and not direction.get("mt_to"):
        mt = {"ok": False, "to": None, "text": "", "error": "direction_unresolved_no_translation", "wall_s": 0}
    else:
        mt = {"ok": False, "to": direction.get("mt_to"), "text": "", "error": asr.get("error") or "asr_failed", "wall_s": 0}
    checks = low_level_checks(asr.get("text") or "", (mt or {}).get("text") or "", direction.get("mt_to"))
    clock = acc.content_clock(end_s=None if state == "final" else t_seg)
    asr_text = asr.get("text") or ""
    mt_text = (mt or {}).get("text") or ""
    has_text = bool(asr_text.strip() or mt_text.strip())
    dup, suppress_reason = consider_duplicate(acc.source, asr_text, clock.get("t_content_start_rel_s"))
    display_visible = bool(has_text and clock.get("has_energy_onset") and not dup)
    if (not has_text) or not clock.get("has_energy_onset"):
        suppress_reason = suppress_reason or ("empty_text" if not has_text else "no_energy_onset")
    rec = {
        "kind": "live_stream",
        "state": state,
        "revision": acc.revision,
        "t_segment_end_content_s": round(t_seg, 3),
        "asr": asr,
        "direction": direction,
        "mt": mt,
        "low_level_checks": checks,
        "n_samples_used": int(round(len(audio))),
        "display_visible": display_visible,
        "suppress_reason": suppress_reason,
    }
    rec.update(clock)
    emit({
        "type": "subtitle",
        "event_id": acc.event_id,
        "revision": acc.revision,
        "state": state,
        "source": acc.source,
        "source_label": acc.source_label,
        "source_file": acc.sample_id,
        "kind": "live_stream",
        "session_id": acc.session_id,
        "path_kind": "live",
        "asr_text": asr_text,
        "asr_language_tag": asr.get("language"),
        "asr_raw": asr.get("raw"),
        "direction": direction,
        "mt_to": direction.get("mt_to"),
        "mt_text": mt_text,
        "mt_ok": bool((mt or {}).get("ok")),
        "t_model_response_unix": time.time(),
        "t_model_response_cst": now_cst(),
        "t_asr_wall_s": asr.get("wall_s"),
        "t_mt_wall_s": (mt or {}).get("wall_s"),
        "t_segment_end_content_s": rec["t_segment_end_content_s"],
        "t_content_start_rel_s": clock.get("t_content_start_rel_s"),
        "t_content_end_rel_s": clock.get("t_content_end_rel_s"),
        "t_content_onset_in_window_s": clock.get("t_content_onset_in_window_s"),
        "t_content_start_unix": clock.get("t_content_start_unix"),
        "t_content_start_cst": clock.get("t_content_start_cst"),
        "t_window_first_rel_s": clock.get("t_window_first_rel_s"),
        "has_energy_onset": clock.get("has_energy_onset"),
        "display_visible": display_visible,
        "suppress_reason": suppress_reason,
        "low_level_checks": checks,
        "segment_reason": acc.segment_reason or "",
        "utterance_id": acc.utterance_id,
        "inference_backend": INFERENCE_BACKEND,
        "api_vendor": "bailian" if INFERENCE_BACKEND == "api" and api_is_configured() else None,
        "external_send": bool(INFERENCE_BACKEND == "api" and api_is_configured()),
        "asr_model": (asr.get("model") if INFERENCE_BACKEND == "api" else "local_qwen3_asr"),
        "mt_model": ((mt or {}).get("model") if INFERENCE_BACKEND == "api" else "local_hy_mt"),
        "clock_note": "t_content_start_rel_s is energy onset on the shared capture rel-time axis (window first_rel_s + onset). t_segment_end_content_s is utterance-window duration, not a session-absolute start. t_model_response is worker MT-complete time, not content clock.",
    })
    if INFERENCE_BACKEND == "api":
        sess = getattr(acc, "api_asr", None)
        gen = (asr or {}).get("api_generation") or 0
        if sess is not None and gen:
            try:
                sess.mark_emitted(int(gen))
            except Exception:
                pass
    if state == "final" and display_visible:
        remember_accepted_final(acc.source, asr_text, clock.get("t_content_start_rel_s"))
    rec["segment_reason"] = acc.segment_reason or ""
    acc.windows.append(rec)
    return rec


def _has_event_client() -> bool:
    try:
        with CLIENTS_LOCK:
            return len(CLIENTS) > 0
    except Exception:
        return False


def process_live_session(timeout_s: float = 300.0, run_models: bool = True) -> dict:
    """Consume live PCM until end_of_session, end_all, diagnosable eof, or *idle orphan* timeout.

    The timeout_s default (300) is only an idle wait for a first live session when no
    event client is connected. It is not a formal meeting cap: an App-connected or
    already-started live session is not cut off at 300 seconds. Official use stops
    by end_of_session (manual stop) or a diagnosable disconnect.

    Accounting always goes through account_live_event (no ASR). Model windows run only
    when run_models is True (production default). Unit tests pass run_models=False so
    ASR/MT are never loaded.

    Scheduling: drain the live queue first, then run at most one model call. Stale
    intermediate temporaries yield when the same utterance has already fallen behind
    (catch_up_behind) or when new content on another utterance is waiting for a first
    inference (yield_to_new_content). Those skips are counted and emitted as events.
    """
    accs: dict[tuple, LiveAcc] = {}
    next_win: dict[tuple, float] = {}
    pending_finals: set[tuple] = set()
    out = empty_live_account()
    out["ended_how"] = "timeout"
    out["idle_timeout_is_not_meeting_cap"] = True
    out["n_stale_temporaries_skipped"] = 0
    out["n_stale_temporaries_skipped_by_reason"] = {"catch_up_behind": 0, "yield_to_new_content": 0}
    out["n_empty_temporaries_skipped"] = 0
    out["n_worker_hard_cap_flush"] = 0
    out["inference_backend"] = INFERENCE_BACKEND
    idle_deadline = time.time() + timeout_s
    session_started = False
    pending_end_action = None
    ACCEPTED_SOURCE_FINALS.clear()
    maybe_refresh_backend_from_file()
    if not BACKEND_STATUS_EMITTED:
        emit_backend_status("live_session_start")

    def flush_open(how: str) -> None:
        for k, acc in list(accs.items()):
            if acc.n_received and (not acc.windows or acc.windows[-1].get("state") != "final"):
                if not acc.segment_reason:
                    acc.segment_reason = "stop_flush_on_" + how
                if run_models:
                    run_live_window(acc, "final", acc.duration_s())
            sess = getattr(acc, "api_asr", None)
            if sess is not None:
                try:
                    sess.abort()
                except Exception:
                    pass
            out["utterances"].append({"input": acc.input_summary(), "windows": acc.windows})
        accs.clear()
        next_win.clear()
        pending_finals.clear()
        out["ended_how"] = how
        out["open_utterances"] = 0
        log(f"live {how}")

    def record_stale_skip(acc: LiveAcc, skipped: int, from_s: float, to_s: float, reason: str, waiting: LiveAcc | None = None, waiting_energy: bool = False, waiting_kind: str = "") -> None:
        skipped = int(skipped)
        if skipped <= 0:
            return
        out["n_stale_temporaries_skipped"] = int(out.get("n_stale_temporaries_skipped") or 0) + skipped
        by = out.setdefault("n_stale_temporaries_skipped_by_reason", {})
        by[reason] = int(by.get(reason) or 0) + skipped
        ev = {
            "type": "stale_temporary_skipped",
            "source": acc.source,
            "source_label": acc.source_label,
            "utterance_id": acc.utterance_id,
            "session_id": acc.session_id,
            "skipped": skipped,
            "from_s": round(float(from_s), 3),
            "to_s": round(float(to_s), 3),
            "reason": reason,
        }
        if waiting is not None:
            ev["waiting_source"] = waiting.source
            ev["waiting_utterance_id"] = waiting.utterance_id
            ev["waiting_has_energy_onset"] = bool(waiting_energy)
            ev["waiting_kind"] = waiting_kind or ""
        emit(ev)
        log(f"stale skip {acc.source} {acc.utterance_id} n={skipped} {from_s}->{to_s} reason={reason}")

    def apply_item(typ, meta, samples):
        nonlocal pending_end_action, session_started
        maybe_refresh_backend_from_file()
        out["inference_backend"] = INFERENCE_BACKEND
        decision = account_live_event(out, accs, typ, meta, samples)
        action = decision.get("action")
        key = decision.get("key")
        if int(out.get("samples_received") or 0) > 0 or int(out.get("n_end_session") or 0) > 0 or int(out.get("n_end_all") or 0) > 0:
            session_started = True
        if action == "backend_control":
            return action
        if action == "ignore_eof":
            if int(out.get("n_end_session") or 0) > 0:
                pending_end_action = "eof_after_end_of_session"
            elif int(out.get("samples_received") or 0) > 0:
                pending_end_action = "eof_without_end_of_session"
            return action
        if action == "stop_error":
            pending_end_action = "stop_error"
            return action
        if action == "reset":
            next_win.clear()
            pending_finals.clear()
            log("live accumulators reset")
            return action
        if action == "flush_end_all":
            pending_end_action = "end_all"
            return action
        if action == "flush_end_session":
            pending_end_action = "end_of_session"
            return action
        if key is not None and key not in next_win:
            next_win[key] = SIM_STEP_SEC
        if key is not None and key in accs:
            acc = accs[key]
            if action == "continue" and acc.duration_s() >= WORKER_HARD_CAP_S:
                acc.segment_reason = acc.segment_reason or "max_duration_worker_cap"
                action = "flush_end_utt"
                out["n_worker_hard_cap_flush"] = int(out.get("n_worker_hard_cap_flush") or 0) + 1
            if action == "flush_end_utt":
                pending_finals.add(key)
        return action

    def drain_available() -> None:
        while True:
            try:
                typ, meta, samples = LIVE_Q.get_nowait()
            except queue.Empty:
                return
            apply_item(typ, meta, samples)
            if pending_end_action in ("end_all", "end_of_session", "stop_error"):
                # Keep draining? Not required for end flags; stop to flush promptly.
                return

    def latest_step(acc: LiveAcc) -> float:
        dur = acc.duration_s()
        return (int(dur / SIM_STEP_SEC) * SIM_STEP_SEC) if dur >= SIM_STEP_SEC else 0.0

    def catch_up_and_yield() -> None:
        for key, acc in list(accs.items()):
            if key not in next_win:
                next_win[key] = SIM_STEP_SEC
            due = next_win[key]
            latest = latest_step(acc)
            if latest >= due + SIM_STEP_SEC:
                skipped = int(round((latest - due) / SIM_STEP_SEC))
                record_stale_skip(acc, skipped, due, latest, "catch_up_behind")
                next_win[key] = latest
        def is_spoken_unseen_waiting(key, acc) -> bool:
            """Only spoken / energy-onset content that has not yet had a first visible caption.

            Empty or no-energy windows (including inter-sentence digital zero that the
            App segmenter may open) must not trigger yield_to_new_content.
            """
            already_visible = any(bool(w.get("display_visible")) for w in (acc.windows or []))
            if already_visible:
                return False
            due = next_win.get(key, SIM_STEP_SEC)
            if key in pending_finals:
                clock = acc.content_clock(end_s=None)
            elif due > 0 and acc.duration_s() + 1e-6 >= due:
                clock = acc.content_clock(end_s=due)
            else:
                return False
            return bool(clock.get("has_energy_onset"))

        waiting_list = []
        for key, acc in accs.items():
            if is_spoken_unseen_waiting(key, acc):
                waiting_list.append((key, acc))
        if not waiting_list:
            return
        waiting_acc = waiting_list[0][1]
        waiting_keys = {k for k, _ in waiting_list}
        for key, acc in list(accs.items()):
            if key in waiting_keys or key in pending_finals:
                continue
            if not acc.windows:
                continue
            due = next_win.get(key, SIM_STEP_SEC)
            dur = acc.duration_s()
            if due > 0 and dur + 1e-6 >= due:
                # Defer this intermediate revision so spoken new content can use the shared slot.
                record_stale_skip(
                    acc, 1, due, due + SIM_STEP_SEC, "yield_to_new_content",
                    waiting=waiting_acc, waiting_energy=True, waiting_kind="spoken_unseen",
                )
                next_win[key] = due + SIM_STEP_SEC

    def run_one_temporary(key, acc) -> bool:
        if not run_models or INFERENCE_BACKEND != "local":
            return False
        if key not in next_win:
            return False
        due = next_win[key]
        dur = acc.duration_s()
        if due <= 0 or dur + 1e-6 < due:
            return False
        clock = acc.content_clock(end_s=due)
        if clock.get("has_energy_onset"):
            run_live_window(acc, "temporary", due)
            next_win[key] = due + SIM_STEP_SEC
            return True
        out["n_empty_temporaries_skipped"] = int(out.get("n_empty_temporaries_skipped") or 0) + 1
        next_win[key] = due + SIM_STEP_SEC
        return False

    def run_one_final(key) -> bool:
        if key not in accs:
            pending_finals.discard(key)
            return False
        acc = accs[key]
        t_seg = acc.duration_s()
        if run_models:
            run_live_window(acc, "final", t_seg)
        out["utterances"].append({"input": acc.input_summary(), "windows": acc.windows})
        del accs[key]
        next_win.pop(key, None)
        pending_finals.discard(key)
        out["open_utterances"] = len(accs)
        log(f"live final {acc.event_id} n={acc.n_received} reason={acc.segment_reason or '?'}")
        return True

    def pump_api_partials() -> bool:
        """Emit at most one API partial per loop when new streaming text is available."""
        if not run_models or INFERENCE_BACKEND != "api" or not api_is_configured():
            return False
        now = time.time()
        for key, acc in list(accs.items()):
            if key in pending_finals:
                continue
            sess = getattr(acc, "api_asr", None)
            if sess is None:
                continue
            text, gen = sess.latest_if_new()
            if not text or not gen:
                continue
            last = float(getattr(acc, "api_last_partial_unix", 0) or 0)
            if last and (now - last) < 0.85 and not getattr(sess, "sentence_end", False):
                continue
            clock = acc.content_clock(end_s=acc.duration_s())
            if not clock.get("has_energy_onset"):
                continue
            run_live_window(acc, "temporary", acc.duration_s())
            acc.api_last_partial_unix = time.time()
            return True
        return False

    def pick_and_run_one() -> bool:
        # Prefer a first temporary of new content, then a final, then any other due temporary.
        if pump_api_partials():
            return True
        new_keys = [k for k, a in accs.items() if not a.windows]
        for key in new_keys:
            if run_one_temporary(key, accs[key]):
                return True
        for key in list(pending_finals):
            if run_one_final(key):
                return True
        for key, acc in list(accs.items()):
            if run_one_temporary(key, acc):
                return True
        # Empty-skip may have advanced next_win; try once more for a model-occupied slot.
        for key in new_keys:
            if key in accs and run_one_temporary(key, accs[key]):
                return True
        for key, acc in list(accs.items()):
            if run_one_temporary(key, acc):
                return True
        return False

    while True:
        now = time.time()
        if not session_started and (not _has_event_client()) and now >= idle_deadline:
            out["ended_how"] = "timeout"
            log("live idle timeout (no event client and no live session; not a formal meeting cap)")
            break
        if pending_end_action is None:
            if not session_started and (not _has_event_client()):
                remain = max(0.1, idle_deadline - now)
            else:
                remain = 0.15
            try:
                typ, meta, samples = LIVE_Q.get(timeout=min(0.15, remain))
                apply_item(typ, meta, samples)
            except queue.Empty:
                pass
        drain_available()
        # Hard cap in case a long utterance grew only via already-accounted frames.
        for key, acc in list(accs.items()):
            if key not in pending_finals and acc.duration_s() >= WORKER_HARD_CAP_S:
                acc.segment_reason = acc.segment_reason or "max_duration_worker_cap"
                pending_finals.add(key)
                out["n_worker_hard_cap_flush"] = int(out.get("n_worker_hard_cap_flush") or 0) + 1
        if pending_end_action == "end_all":
            flush_open("end_all")
            break
        if pending_end_action == "end_of_session":
            flush_open("end_of_session")
            log("live end_of_session: ending this worker session without waiting for timeout")
            break
        if pending_end_action == "eof_after_end_of_session":
            log("live socket eof after end_of_session; ending this worker session")
            break
        if pending_end_action == "eof_without_end_of_session":
            log("live socket eof before end_of_session; flushing and ending this session (diagnosable)")
            flush_open("eof_without_end_of_session")
            break
        if pending_end_action == "stop_error":
            break
        catch_up_and_yield()
        pick_and_run_one()

    # leftover
    for acc in list(accs.values()):
        if acc.n_received:
            if run_models and (not acc.windows or acc.windows[-1].get("state") != "final"):
                run_live_window(acc, "final", acc.duration_s())
            out["utterances"].append({"input": acc.input_summary(), "windows": acc.windows})
    out["open_utterances"] = len(accs)
    if out["ended_how"] == "timeout":
        log("live session timeout")
    return out


def emit_ui_controls() -> list:
    seq = [
        {"type": "ui_control", "action": "set_view", "view": "floating"},
        {"type": "ui_control", "action": "set_font", "font_size": 22},
        {"type": "ui_control", "action": "set_view", "view": "full"},
        {"type": "ui_control", "action": "set_font", "font_size": 16},
        {"type": "ui_control", "action": "set_view", "view": "both"},
        {"type": "ui_control", "action": "set_font", "font_size": 18},
    ]
    for ev in seq:
        emit(ev)
        time.sleep(0.15)
    return seq


def replay_two_synthetic_sources(samples_out: list) -> list:
    """Re-emit saved windows as two synthetic sources. No new ASR/MT. Not live dual-path."""
    wanted = {"zh_plain", "mix_type1_zh_embed_en"}
    out = []
    seq = 0
    for s in samples_out:
        if s.get("id") not in wanted:
            continue
        windows = (s.get("simulated_stream") or {}).get("windows") or []
        if not windows:
            continue
        for src, label in SOURCE_REPLAY.items():
            seq += 1
            eid = f"utt-8{seq:02d}-{s['id']}-{src}"
            recs = []
            for w in windows:
                ev = {
                    "type": "subtitle",
                    "event_id": eid,
                    "revision": w.get("revision"),
                    "state": w.get("state"),
                    "source": src,
                    "source_label": label,
                    "source_file": s.get("id"),
                    "kind": "synthetic_dual_replay",
                    "note": "synthetic replay of already-computed windows; not live dual capture; no new model call",
                    "asr_text": (w.get("asr") or {}).get("text") or "",
                    "asr_language_tag": (w.get("asr") or {}).get("language"),
                    "direction": w.get("direction"),
                    "mt_to": (w.get("direction") or {}).get("mt_to"),
                    "mt_text": (w.get("mt") or {}).get("text") or "",
                    "mt_ok": bool((w.get("mt") or {}).get("ok")),
                    "t_model_response_unix": time.time(),
                    "t_model_response_cst": now_cst(),
                    "t_asr_wall_s": 0,
                    "t_mt_wall_s": 0,
                    "low_level_checks": w.get("low_level_checks"),
                    "t_segment_end_content_s": w.get("t_segment_end_content_s"),
                }
                emit(ev)
                recs.append({"event_id": eid, "source": src, "source_label": label, "revision": w.get("revision"), "state": w.get("state")})
                time.sleep(0.05)
            out.append({"event_id": eid, "source": src, "source_label": label, "base_sample": s.get("id"), "n": len(recs), "live_dual_path": False})
    return out



def main() -> int:
    global LOG_FH, MT_PORT, EVENT_FH, EVENT_PATH, LIVE_FINALS_ONLY
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--job", required=True, help="JSON list of {id,wav} — must not include mt_to")
    ap.add_argument("--events-out", required=True)
    ap.add_argument("--results-out", required=True)
    ap.add_argument("--wait-for-client-sec", type=float, default=20.0)
    ap.add_argument("--live-only", action="store_true", help="Skip file_pipeline/file_stream and UI-control replay; live path only. Does not imply --live-finals-only")
    ap.add_argument("--live-finals-only", action="store_true", help="Run ASR/MT only on end-of-utterance finals, not 1s temporary windows")
    args = ap.parse_args()
    global EXP_ROOT
    exp = Path(args.root)
    EXP_ROOT = exp
    job = json.loads(Path(args.job).read_text(encoding="utf-8"))
    if any("mt_to" in (s or {}) for s in job):
        print("REFUSING: job contains mt_to; auto direction must not be preset", file=sys.stderr)
        return 2
    for d in ("logs", "output", "run", "end"):
        (exp / d).mkdir(parents=True, exist_ok=True)
    LIVE_FINALS_ONLY = bool(args.live_finals_only)
    LOG_FH = (exp / "logs" / "worker.log").open("w", encoding="utf-8")
    EVENT_PATH = Path(args.events_out)
    EVENT_FH = EVENT_PATH.open("w", encoding="utf-8")
    (exp / "run" / "worker.pid").write_text(str(os.getpid()) + "\n", encoding="utf-8")
    def _request_clean_stop(signum, frame):
        # Default SIGTERM skips finally and can orphan llama-server. Convert to SystemExit.
        log(f"signal {signum} received; clean stop so owned mt can be reaped")
        raise SystemExit(0)
    signal.signal(signal.SIGTERM, _request_clean_stop)
    signal.signal(signal.SIGINT, _request_clean_stop)
    log(f"start {SCRIPT_VERSION} pid={os.getpid()} HOME={os.environ.get('HOME')}")
    results = {
        "script_version": SCRIPT_VERSION,
        "started_at_cst": now_cst(),
        "pid": os.getpid(),
        "exp_root": str(exp),
        "env_cache": {
            "PYTHONDONTWRITEBYTECODE": os.environ.get("PYTHONDONTWRITEBYTECODE"),
            "HF_HUB_OFFLINE": os.environ.get("HF_HUB_OFFLINE"),
            "TRANSFORMERS_OFFLINE": os.environ.get("TRANSFORMERS_OFFLINE"),
            "HOME_unchanged_sample": os.environ.get("HOME"),
            "HF_HOME": os.environ.get("HF_HOME"),
        },
        "asr_call_policy": "auto_no_language_no_prompt",
        "direction_policy": "first_significant_script_run_then_tag + temporary sticky isolated by session|path|source|event_id; no preset mt_to",
        "samples": [],
        "ok": False,
    }
    evt_sock = None
    live_sock = None
    live_port = None
    stop_ev = threading.Event()
    accept_th = None
    evt_port = None
    try:
        evt_port = find_free_port(PREFERRED_EVT_PORT)
        evtf = exp / "run" / "event.port"
        evtf.write_text(str(evt_port) + "\n", encoding="utf-8")
        evt_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        evt_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        evt_sock.bind(("127.0.0.1", evt_port))
        evt_sock.listen(5)
        accept_th = threading.Thread(target=accept_loop, args=(evt_sock, stop_ev), daemon=True)
        accept_th.start()
        log(f"event socket 127.0.0.1:{evt_port}")
        results["event_port"] = evt_port

        live_port = find_free_port(PREFERRED_LIVE_PORT)
        live_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        live_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        live_sock.bind(("127.0.0.1", live_port))
        live_sock.listen(5)
        (exp / "run" / "live.port").write_text(str(live_port) + "\n", encoding="utf-8")
        threading.Thread(target=live_accept_loop, args=(live_sock, stop_ev), daemon=True).start()
        log(f"live pcm socket 127.0.0.1:{live_port}")
        results["live_port"] = live_port

        # Honour the session backend file before any local model start.
        maybe_refresh_backend_from_file()
        results["inference_backend_at_start"] = INFERENCE_BACKEND
        skip_local_models = (INFERENCE_BACKEND == "api")
        results["local_models_started"] = False
        if skip_local_models:
            MT_PORT = None
            log("skipping local ASR and llama-server; API backend is in use (models on disk are not started)")
            results["mt_server"] = {"ok": True, "skipped": "api_backend_no_local_models"}
            results["asr_load"] = {"ok": True, "skipped": "api_backend_no_local_models"}
        else:
            # v30 has no local option; do not start 5.5G models as a fallback.
            log("refusing to start local ASR/MT; v30 does not offer a local model path")
            results["mt_server"] = {"ok": False, "skipped": "local_option_removed"}
            results["asr_load"] = {"ok": False, "skipped": "local_option_removed"}
            raise SystemExit(8)

        ready = {"type": "ready", "event_port": evt_port, "pid": os.getpid(), "cst": now_cst(), "role": "bailian_api_worker"}
        emit(ready)
        (exp / "run" / "worker.ready").write_text(json.dumps(ready), encoding="utf-8")

        # wait briefly for UI client; proceed anyway so file regression is not blocked
        t_wait = time.time()
        while time.time() - t_wait < args.wait_for_client_sec:
            with CLIENTS_LOCK:
                n = len(CLIENTS)
            if n:
                log(f"client present after {time.time()-t_wait:.2f}s")
                break
            time.sleep(0.1)
        else:
            with CLIENTS_LOCK:
                n = len(CLIENTS)
            log(f"wait-for-client timeout; clients={n}; continuing")
        results["clients_at_start"] = n
        # Re-emit ready so a late App event client still sees it.
        emit({"type": "ready", "event_port": evt_port, "pid": os.getpid(), "cst": now_cst(), "repeat": True, "role": "bailian_api_worker"})
        results["live_only"] = bool(args.live_only)
        results["live_finals_only"] = bool(LIVE_FINALS_ONLY)

        # Live PCM consumer first: App injects through production readout/send.
        live_timeout = 300.0
        log(f"waiting for live pcm session (idle orphan timeout {live_timeout}s, not a meeting cap) live_only={args.live_only} finals_only={LIVE_FINALS_ONLY}")
        results["live_path"] = process_live_session(timeout_s=live_timeout)
        results["live_path_note"] = "live subtitles from Aliyun Bailian ASR+MT when API is configured; local 5.5G models are not started; auto-segment reasons recorded; not a protocol sink"

        if args.live_only:
            results["file_path_note"] = "skipped (--live-only); this is not a file-pipeline or mix-language rerun"
            results["samples"] = []
            results["ui_controls"] = []
        else:
            for i, sample in enumerate(job, 1):
                log(f"file pass {sample['id']}")
                rec = process_sample(sample, i)
                results["samples"].append(rec)
            results["file_path_note"] = "fpipeline-* / fstream-*; not used to prove the live consumption chain"
            results["ui_controls"] = emit_ui_controls()
        results["sticky_keys_present"] = sorted(STICKY.keys())
        emit({"type": "done", "cst": now_cst(),
              "n_file_samples": len(results["samples"]),
              "n_live_utterances": len((results.get("live_path") or {}).get("utterances") or [])})
        results["ok"] = True
        results["stats_final"] = {
            "python": proc_stats(os.getpid()),
            "llama_server": proc_stats(MT_PROC.pid if MT_PROC else None),
        }
    except SystemExit as e:
        results["ok"] = False
        results["stopped_exit"] = int(e.code) if isinstance(e.code, int) else 1
        log(f"stopped exit={results['stopped_exit']}")
    except Exception:
        results["ok"] = False
        results["fatal"] = traceback.format_exc()
        log("FATAL")
        (exp / "output" / "worker_fatal.txt").write_text(results["fatal"], encoding="utf-8")
    finally:
        stop_ev.set()
        try:
            if evt_sock:
                evt_sock.close()
            if live_sock:
                live_sock.close()
        except Exception:
            pass
        with CLIENTS_LOCK:
            for c in list(CLIENTS):
                try:
                    c.close()
                except Exception:
                    pass
            CLIENTS.clear()
        log("stopping own mt process")
        extra = [p for p in (evt_port, live_port, results.get('live_port')) if p]
        try:
            results["own_process_end"] = stop_own_processes(exp / "end", extra_ports=extra)
        except Exception:
            results["own_process_end_error"] = traceback.format_exc()
        results["ended_at_cst"] = now_cst()
        results["self_pid_at_write"] = os.getpid()
        Path(args.results_out).write_text(json.dumps(results, ensure_ascii=False, indent=2), encoding="utf-8")
        log(f"wrote {args.results_out}")
        if EVENT_FH:
            EVENT_FH.close()
        if LOG_FH:
            LOG_FH.close()
    return 0 if results.get("ok") else int(results.get("stopped_exit") or 1)


if __name__ == "__main__":
    sys.exit(main())
