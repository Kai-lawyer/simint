#!/usr/bin/env python3
"""Aliyun Bailian (DashScope) client for SimIntMin v31.

v31 adds optional env overrides for the local API endpoint (for a user-supplied
proxy / compatible host). The key still comes only from the process environment.

Reads DASHSCOPE_API_KEY only from the process environment. Never logs, prints,
writes, or returns the key value. Compatible host: dashscope.aliyuncs.com.
Optional workspace id may live in a local config file; it is never
required and must not be invented.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import socket
import ssl
import struct
import threading
import time
import traceback
import urllib.error
import urllib.request
import uuid
from pathlib import Path

ASR_MODEL_DEFAULT = "qwen-audio-3.1-asr-flash-streaming"
MT_MODEL_DEFAULT = "qwen-mt-flash"
COMPAT_HOST = "dashscope.aliyuncs.com"
ASR_WS_PATH_DEFAULT = "/api-ws/v1/inference"
MT_HTTP_PATH_DEFAULT = "/api/v1/services/aigc/text-generation/generation"
REGION_DEFAULT = "cn-beijing"

# Fields that must never be copied out of a local config file.
_FORBIDDEN_CONFIG_KEYS = {
    "api_key", "apikey", "api-key", "dashscope_api_key", "authorization",
    "secret", "token", "password", "key",
}


def key_status(env=None) -> dict:
    env = os.environ if env is None else env
    raw = env.get("DASHSCOPE_API_KEY")
    if raw is None:
        return {"present": False, "configured": False, "len": 0, "starts_sk": False}
    starts = raw.startswith("sk-")
    n = len(raw)
    return {
        "present": True,
        "configured": bool(starts and n >= 20),
        "len": n,
        "starts_sk": starts,
    }


def _get_key() -> str | None:
    st = key_status()
    if not st["configured"]:
        return None
    return os.environ.get("DASHSCOPE_API_KEY")


def load_local_config(config_path: Path | None = None) -> dict:
    """Load non-secret local config. Ignores any key-like fields without logging them."""
    if config_path is None:
        config_path = Path(__file__).resolve().parent.parent / "config" / "bailian-local.json"
    out = {
        "domain_type": "dashscope_compatible",
        "region": REGION_DEFAULT,
        "asr_model": ASR_MODEL_DEFAULT,
        "mt_model": MT_MODEL_DEFAULT,
        "compatible_host": COMPAT_HOST,
        "asr_ws_path": ASR_WS_PATH_DEFAULT,
        "mt_http_path": MT_HTTP_PATH_DEFAULT,
        "workspace_id_configured": False,
        "config_path_exists": bool(config_path and config_path.is_file()),
        "config_path_name": str(config_path.name) if config_path else "",
    }
    def _apply_env_overrides() -> None:
        # v31: in-app API settings (host / model names) are passed as env vars.
        # The key itself is still injected by the app into DASHSCOPE_API_KEY only.
        host = (os.environ.get("SIMINT_BAILIAN_HOST") or "").strip()
        if host:
            host = host.replace("https://", "").replace("http://", "").strip("/")
            host = host.split("/")[0].strip()
            if host:
                out["compatible_host"] = host
                out["domain_type"] = "dashscope_compatible"
        asr = (os.environ.get("SIMINT_BAILIAN_ASR_MODEL") or "").strip()
        if asr:
            out["asr_model"] = asr
        mt = (os.environ.get("SIMINT_BAILIAN_MT_MODEL") or "").strip()
        if mt:
            out["mt_model"] = mt

    if not config_path or not config_path.is_file():
        _apply_env_overrides()
        return out
    try:
        data = json.loads(config_path.read_text(encoding="utf-8"))
    except Exception:
        out["config_read_error"] = "unreadable_or_invalid_json"
        _apply_env_overrides()
        return out
    if not isinstance(data, dict):
        return out
    for k in list(data.keys()):
        if str(k).strip().lower() in _FORBIDDEN_CONFIG_KEYS:
            # Drop secretly stored keys; do not log the value or the raw key name content.
            data.pop(k, None)
            out["ignored_secret_like_field"] = True
    if data.get("domain_type") in ("dashscope_compatible", "workspace_dedicated"):
        out["domain_type"] = data["domain_type"]
    if data.get("region"):
        out["region"] = str(data["region"])
    if data.get("asr_model"):
        out["asr_model"] = str(data["asr_model"])
    if data.get("mt_model"):
        out["mt_model"] = str(data["mt_model"])
    if data.get("compatible_host") == COMPAT_HOST:
        out["compatible_host"] = COMPAT_HOST
    if data.get("asr_ws_path"):
        out["asr_ws_path"] = str(data["asr_ws_path"])
    if data.get("mt_http_path"):
        out["mt_http_path"] = str(data["mt_http_path"])
    ws = data.get("workspace_id") or data.get("WorkspaceId")
    if isinstance(ws, str) and ws.startswith("llm-") and len(ws) >= 8:
        out["workspace_id"] = ws  # kept in memory / local config only; callers must not emit full host
        out["workspace_id_configured"] = True
        out["workspace_id_prefix"] = "llm-…"
        if data.get("domain_type") != "dashscope_compatible":
            out["domain_type"] = "workspace_dedicated"
    _apply_env_overrides()
    return out


def endpoint_hosts(cfg: dict) -> dict:
    """Public description of endpoints. Never includes a full workspace host."""
    domain_type = cfg.get("domain_type") or "dashscope_compatible"
    if domain_type == "workspace_dedicated" and cfg.get("workspace_id_configured"):
        asr_host_kind = "workspace_dedicated_cn_beijing"
        mt_host_kind = "workspace_dedicated_cn_beijing"
    else:
        asr_host_kind = "dashscope_compatible"
        mt_host_kind = "dashscope_compatible"
    return {
        "domain_type": "workspace_dedicated" if asr_host_kind.startswith("workspace") else "dashscope_compatible",
        "asr_host_kind": asr_host_kind,
        "mt_host_kind": mt_host_kind,
        "region": cfg.get("region") or REGION_DEFAULT,
        "asr_model": cfg.get("asr_model") or ASR_MODEL_DEFAULT,
        "mt_model": cfg.get("mt_model") or MT_MODEL_DEFAULT,
    }


def _ws_url_parts(cfg: dict) -> tuple[str, int, str]:
    path = cfg.get("asr_ws_path") or ASR_WS_PATH_DEFAULT
    if cfg.get("domain_type") == "workspace_dedicated" and cfg.get("workspace_id"):
        host = f"{cfg['workspace_id']}.cn-beijing.maas.aliyuncs.com"
        return host, 443, path
    return cfg.get("compatible_host") or COMPAT_HOST, 443, path


def _mt_url(cfg: dict) -> str:
    path = cfg.get("mt_http_path") or MT_HTTP_PATH_DEFAULT
    if cfg.get("domain_type") == "workspace_dedicated" and cfg.get("workspace_id"):
        host = f"{cfg['workspace_id']}.cn-beijing.maas.aliyuncs.com"
        return f"https://{host}{path}"
    host = cfg.get("compatible_host") or COMPAT_HOST
    return f"https://{host}{path}"


class WSError(Exception):
    def __init__(self, cls: str, detail: str = ""):
        super().__init__(cls)
        self.cls = cls
        self.detail = detail  # must never contain a key


class WebSocketClient:
    def __init__(self, host: str, port: int, path: str, extra_headers: list[tuple[str, str]], timeout: float = 15.0):
        self.host = host
        self.port = port
        self.path = path if path.startswith("/") else "/" + path
        self.extra_headers = extra_headers
        self.timeout = timeout
        self.sock = None
        self._lock = threading.Lock()
        self.handshake_status = None
        self._pending = b""

    def connect(self) -> None:
        ctx = ssl.create_default_context()
        raw = socket.create_connection((self.host, self.port), timeout=self.timeout)
        sock = ctx.wrap_socket(raw, server_hostname=self.host)
        sock.settimeout(self.timeout)
        ws_key = base64.b64encode(os.urandom(16)).decode("ascii")
        lines = [
            f"GET {self.path} HTTP/1.1",
            f"Host: {self.host}",
            "Upgrade: websocket",
            "Connection: Upgrade",
            f"Sec-WebSocket-Key: {ws_key}",
            "Sec-WebSocket-Version: 13",
        ]
        for k, v in self.extra_headers:
            # Header names only may be listed by callers in logs; values may be secrets.
            lines.append(f"{k}: {v}")
        req = ("\r\n".join(lines) + "\r\n\r\n").encode("utf-8")
        sock.sendall(req)
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = sock.recv(4096)
            if not chunk:
                sock.close()
                raise WSError("handshake_closed", "no_http_response")
            buf += chunk
            if len(buf) > 65536:
                sock.close()
                raise WSError("handshake_overflow")
        header, rest = buf.split(b"\r\n\r\n", 1)
        first = header.split(b"\r\n", 1)[0].decode("iso-8859-1", "replace")
        parts = first.split(" ", 2)
        status = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 0
        self.handshake_status = status
        if status != 101:
            sock.close()
            cls = "auth_failed" if status in (401, 403) else "handshake_rejected"
            raise WSError(cls, f"http_{status}")
        self.sock = sock
        self._pending = rest

    def _send_frame(self, opcode: int, payload: bytes) -> None:
        if self.sock is None:
            raise WSError("not_connected")
        mask = os.urandom(4)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        n = len(payload)
        if n < 126:
            header = struct.pack("!BB", 0x80 | opcode, 0x80 | n)
        elif n < 65536:
            header = struct.pack("!BBH", 0x80 | opcode, 0x80 | 126, n)
        else:
            header = struct.pack("!BBQ", 0x80 | opcode, 0x80 | 127, n)
        with self._lock:
            self.sock.sendall(header + mask + masked)

    def send_text(self, text: str) -> None:
        self._send_frame(0x1, text.encode("utf-8"))

    def send_binary(self, data: bytes) -> None:
        self._send_frame(0x2, data)

    def send_close(self) -> None:
        try:
            self._send_frame(0x8, b"")
        except Exception:
            pass

    def _recv_exact(self, n: int) -> bytes:
        out = b""
        if self._pending:
            take = self._pending[:n]
            self._pending = self._pending[n:]
            out += take
            n -= len(take)
        while n > 0:
            chunk = self.sock.recv(n)
            if not chunk:
                raise WSError("connection_closed")
            out += chunk
            n -= len(chunk)
        return out

    def recv_message(self, timeout=None):
        if self.sock is None:
            raise WSError("not_connected")
        old = self.sock.gettimeout()
        if timeout is not None:
            self.sock.settimeout(timeout)
        try:
            while True:
                hdr = self._recv_exact(2)
                b1, b2 = hdr[0], hdr[1]
                fin = b1 & 0x80
                opcode = b1 & 0x0F
                masked = b2 & 0x80
                ln = b2 & 0x7F
                if ln == 126:
                    ln = struct.unpack("!H", self._recv_exact(2))[0]
                elif ln == 127:
                    ln = struct.unpack("!Q", self._recv_exact(8))[0]
                mask = self._recv_exact(4) if masked else b""
                payload = self._recv_exact(ln) if ln else b""
                if masked:
                    payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
                if opcode == 0x9:
                    self._send_frame(0xA, payload)
                    continue
                if opcode == 0xA:
                    continue
                if opcode == 0x8:
                    return ("close", payload)
                if opcode == 0x1:
                    return ("text", payload.decode("utf-8", "replace"))
                if opcode == 0x2:
                    return ("binary", payload)
                return ("other", payload)
        except socket.timeout as e:
            raise WSError("timeout") from e
        finally:
            try:
                self.sock.settimeout(old)
            except Exception:
                pass

    def close(self) -> None:
        try:
            self.send_close()
        except Exception:
            pass
        try:
            if self.sock:
                self.sock.close()
        except Exception:
            pass
        self.sock = None


def _sentence_from_event(msg: dict) -> dict:
    payload = msg.get("payload") or {}
    output = payload.get("output") or {}
    sentence = output.get("sentence") if isinstance(output, dict) else None
    if not isinstance(sentence, dict):
        # some payloads put fields at output level
        if isinstance(output, dict) and ("text" in output or "heartbeat" in output):
            sentence = output
        else:
            sentence = {}
    return sentence


class BailianASRStream:
    """One duplex streaming ASR task (one production-segmenter utterance, one source)."""

    def __init__(self, cfg: dict, source: str = "", sample_rate: int = 16000, log=None):
        self.cfg = cfg
        self.source = source
        self.sample_rate = int(sample_rate or 16000)
        self.log = log or (lambda m: None)
        self.task_id = str(uuid.uuid4())
        self.ws = None
        self.thread = None
        self.lock = threading.Lock()
        self.cv = threading.Condition(self.lock)
        self.started = False
        self.finished = False
        self.failed = False
        self.error_class = ""
        self.error_detail = ""
        self.latest_text = ""
        self.committed = []
        self.generation = 0
        self.emitted_generation = 0
        self.sentence_end = False
        self.n_result_events = 0
        self.n_bytes_sent = 0
        self.stop = False
        self.t_start = None
        self.t_first_text = None
        self.t_task_started = None
        self._pending_pcm = []

    def start(self) -> None:
        """Non-blocking start. PCM is queued until task-started, then flushed."""
        key = _get_key()
        if not key:
            self.failed = True
            self.error_class = "key_unconfigured"
            raise WSError("key_unconfigured")
        self.t_start = time.time()
        self.thread = threading.Thread(target=self._run, name=f"bailian-asr-{self.source}", daemon=True)
        self.thread.start()

    def _run(self) -> None:
        key = _get_key()
        if not key:
            with self.cv:
                self.failed = True
                self.error_class = "key_unconfigured"
                self.cv.notify_all()
            return
        host, port, path = _ws_url_parts(self.cfg)
        headers = [("Authorization", "Bearer " + key)]
        if self.cfg.get("workspace_id_configured") and self.cfg.get("workspace_id"):
            headers.append(("X-DashScope-WorkSpace", self.cfg["workspace_id"]))
        self.ws = WebSocketClient(host, port, path, headers, timeout=15.0)
        try:
            self.ws.connect()
        except WSError as e:
            with self.cv:
                self.failed = True
                self.error_class = e.cls
                self.error_detail = e.detail
                self.cv.notify_all()
            self.log(f"bailian asr handshake failed class={e.cls} detail={e.detail}")
            return
        except Exception as e:
            with self.cv:
                self.failed = True
                self.error_class = "connect_failed"
                self.error_detail = type(e).__name__
                self.cv.notify_all()
            self.log(f"bailian asr connect failed class=connect_failed typ={type(e).__name__}")
            return
        params = {
            "format": "pcm",
            "sample_rate": self.sample_rate,
        }
        src_l = (self.source or "").lower()
        if "near" in src_l or "mic" in src_l:
            params["vad_model"] = "near_meeting_16k"
        else:
            params["vad_model"] = "far_field_meeting_16k"
        run_task = {
            "header": {"action": "run-task", "task_id": self.task_id, "streaming": "duplex"},
            "payload": {
                "task_group": "audio",
                "task": "asr",
                "function": "recognition",
                "model": self.cfg.get("asr_model") or ASR_MODEL_DEFAULT,
                "parameters": params,
                "input": {},
            },
        }
        try:
            self.ws.send_text(json.dumps(run_task, ensure_ascii=False))
        except Exception as e:
            with self.cv:
                self.failed = True
                self.error_class = "run_task_send_failed"
                self.error_detail = type(e).__name__
                self.cv.notify_all()
            self.log(f"bailian asr run-task send failed typ={type(e).__name__}")
            return
        self._recv_loop()

    def _recv_loop(self) -> None:
        try:
            while not self.stop and self.ws and self.ws.sock:
                typ, payload = self.ws.recv_message(timeout=30)
                if typ == "close":
                    break
                if typ != "text":
                    continue
                try:
                    msg = json.loads(payload)
                except Exception:
                    continue
                header = msg.get("header") or {}
                event = header.get("event") or header.get("action") or ""
                if event == "task-started":
                    with self.cv:
                        self.started = True
                        self.t_task_started = time.time()
                        pending = list(self._pending_pcm)
                        self._pending_pcm = []
                        self.cv.notify_all()
                    for chunk in pending:
                        try:
                            self.ws.send_binary(chunk)
                            self.n_bytes_sent += len(chunk)
                        except Exception as e:
                            self.log(f"bailian asr flush pending failed typ={type(e).__name__}")
                            break
                    continue
                if event == "result-generated":
                    sentence = _sentence_from_event(msg)
                    if sentence.get("heartbeat") is True:
                        continue
                    text = (sentence.get("text") or "").strip()
                    with self.cv:
                        self.n_result_events += 1
                        if text:
                            if not self.t_first_text:
                                self.t_first_text = time.time()
                            if sentence.get("sentence_end"):
                                if not self.committed or self.committed[-1] != text:
                                    self.committed.append(text)
                                self.latest_text = " ".join(self.committed)
                                self.sentence_end = True
                            else:
                                # current partial + already committed previous sentences
                                prev = " ".join(self.committed)
                                self.latest_text = (prev + " " + text).strip() if prev else text
                            self.generation += 1
                            self.cv.notify_all()
                    continue
                if event == "task-finished":
                    with self.cv:
                        self.finished = True
                        self.cv.notify_all()
                    break
                if event in ("task-failed", "error"):
                    err_code = header.get("error_code") or ""
                    # error_message might theoretically leak; keep only a class, not body.
                    with self.cv:
                        self.failed = True
                        self.error_class = "task_failed"
                        self.error_detail = str(err_code or event)
                        self.cv.notify_all()
                    self.log(f"bailian asr task failed class=task_failed code={err_code or event}")
                    break
        except WSError as e:
            with self.cv:
                if not self.finished:
                    self.failed = True
                    self.error_class = e.cls
                    self.error_detail = e.detail
                    self.cv.notify_all()
            if e.cls != "timeout" or not self.finished:
                self.log(f"bailian asr recv class={e.cls} detail={e.detail}")
        except Exception as e:
            with self.cv:
                self.failed = True
                self.error_class = "recv_failed"
                self.error_detail = type(e).__name__
                self.cv.notify_all()
            self.log(f"bailian asr recv class=recv_failed typ={type(e).__name__}")

    def send_pcm(self, pcm: bytes) -> None:
        if not pcm or self.failed or self.finished or self.stop:
            return
        with self.lock:
            if not self.started or self.ws is None or self.ws.sock is None:
                self._pending_pcm.append(pcm)
                return
        try:
            self.ws.send_binary(pcm)
            self.n_bytes_sent += len(pcm)
        except Exception as e:
            self.log(f"bailian asr send failed typ={type(e).__name__}")

    def send_int16(self, samples) -> None:
        if samples is None:
            return
        try:
            n = len(samples)
        except TypeError:
            return
        if n == 0:
            return
        import numpy as np
        pcm = np.asarray(samples, dtype="<i2").tobytes()
        self.send_pcm(pcm)

    def latest_if_new(self) -> tuple[str, int]:
        with self.lock:
            if self.generation > self.emitted_generation and self.latest_text:
                return self.latest_text, self.generation
            return self.latest_text, 0

    def mark_emitted(self, generation: int) -> None:
        with self.lock:
            if generation > self.emitted_generation:
                self.emitted_generation = generation

    def current_text(self) -> str:
        with self.lock:
            return self.latest_text

    def finish(self, timeout: float = 15.0) -> dict:
        deadline = time.time() + timeout
        with self.cv:
            while not self.started and not self.failed and time.time() < deadline:
                self.cv.wait(0.1)
        if self.ws and self.started and not self.finished and not self.failed:
            finish_task = {
                "header": {"action": "finish-task", "task_id": self.task_id, "streaming": "duplex"},
                "payload": {"input": {}},
            }
            try:
                self.ws.send_text(json.dumps(finish_task, ensure_ascii=False))
            except Exception as e:
                self.log(f"bailian asr finish send failed typ={type(e).__name__}")
        with self.cv:
            while not self.finished and not self.failed and time.time() < deadline:
                self.cv.wait(0.1)
        self.stop = True
        try:
            if self.ws:
                self.ws.close()
        except Exception:
            pass
        with self.lock:
            return {
                "ok": bool(self.latest_text) and not (self.failed and not self.latest_text),
                "text": self.latest_text,
                "error_class": self.error_class if self.failed and not self.latest_text else "",
                "error_detail": self.error_detail if self.failed and not self.latest_text else "",
                "n_result_events": self.n_result_events,
                "n_bytes_sent": self.n_bytes_sent,
                "t_first_text": self.t_first_text,
                "finished": self.finished,
                "failed": self.failed,
            }

    def abort(self) -> None:
        self.stop = True
        try:
            if self.ws:
                self.ws.close()
        except Exception:
            pass


def _extract_mt_text(obj) -> str:
    if not isinstance(obj, dict):
        return ""
    output = obj.get("output") or {}
    if isinstance(output, dict):
        choices = output.get("choices")
        if isinstance(choices, list) and choices:
            ch0 = choices[0] or {}
            msg = ch0.get("message") or ch0.get("delta") or {}
            if isinstance(msg, dict) and msg.get("content"):
                return str(msg.get("content") or "")
            if ch0.get("text"):
                return str(ch0.get("text") or "")
        if output.get("text"):
            return str(output.get("text") or "")
    choices = obj.get("choices")
    if isinstance(choices, list) and choices:
        ch0 = choices[0] or {}
        delta = ch0.get("delta") or {}
        if isinstance(delta, dict) and delta.get("content"):
            return str(delta.get("content") or "")
        msg = ch0.get("message") or {}
        if isinstance(msg, dict) and msg.get("content"):
            return str(msg.get("content") or "")
    return ""


def translate_text(text: str, to_lang: str, cfg: dict, log=None, timeout: float = 30.0) -> dict:
    log = log or (lambda m: None)
    t0 = time.time()
    rec = {
        "ok": False,
        "to": to_lang,
        "text": "",
        "wall_s": 0,
        "backend": "api",
        "vendor": "bailian",
        "model": cfg.get("mt_model") or MT_MODEL_DEFAULT,
        "stream": True,
        "incremental_output": True,
    }
    key = _get_key()
    if not key:
        rec["error"] = "key_unconfigured"
        rec["error_class"] = "key_unconfigured"
        rec["wall_s"] = round(time.time() - t0, 3)
        return rec
    if not (text or "").strip():
        rec["error"] = "empty_source"
        rec["error_class"] = "empty_source"
        rec["wall_s"] = round(time.time() - t0, 3)
        return rec
    target = "Chinese" if str(to_lang).lower() in ("zh", "chinese", "cjk") else "English"
    source = "auto"
    url = _mt_url(cfg)
    body = {
        "model": cfg.get("mt_model") or MT_MODEL_DEFAULT,
        "input": {"messages": [{"role": "user", "content": text}]},
        "parameters": {
            "result_format": "message",
            "incremental_output": True,
            "translation_options": {"source_lang": source, "target_lang": target},
        },
    }
    data = json.dumps(body, ensure_ascii=False).encode("utf-8")

    def _request(stream: bool) -> tuple[int, object]:
        req = urllib.request.Request(url, data=data, method="POST")
        req.add_header("Authorization", "Bearer " + key)
        req.add_header("Content-Type", "application/json")
        if stream:
            req.add_header("X-DashScope-SSE", "enable")
        # Do not enable data inspection.
        try:
            resp = urllib.request.urlopen(req, timeout=timeout)
            status = getattr(resp, "status", 200) or 200
            return status, resp
        except urllib.error.HTTPError as e:
            # Do not include response body (might echo input only, but be safe).
            return int(e.code or 0), e

    status, resp = _request(True)
    if status in (401, 403):
        rec["error"] = "auth_failed"
        rec["error_class"] = "auth_failed"
        rec["http_status"] = status
        rec["wall_s"] = round(time.time() - t0, 3)
        log(f"bailian mt auth_failed http={status}")
        return rec
    chunks = []
    if status and 200 <= int(status) < 300:
        try:
            raw = resp.read() if hasattr(resp, "read") else b""
        except Exception as e:
            rec["error"] = "read_failed"
            rec["error_class"] = "read_failed"
            rec["error_typ"] = type(e).__name__
            rec["wall_s"] = round(time.time() - t0, 3)
            return rec
        text_body = raw.decode("utf-8", "replace")
        # SSE or JSON
        if text_body.lstrip().startswith("data:") or "\ndata:" in text_body:
            for line in text_body.splitlines():
                line = line.strip()
                if not line.startswith("data:"):
                    continue
                payload = line[5:].strip()
                if payload == "[DONE]":
                    continue
                try:
                    obj = json.loads(payload)
                except Exception:
                    continue
                piece = _extract_mt_text(obj)
                if piece:
                    chunks.append(piece)
        else:
            try:
                obj = json.loads(text_body)
            except Exception:
                obj = None
            piece = _extract_mt_text(obj) if obj else ""
            if piece:
                chunks.append(piece)
        rec["text"] = "".join(chunks).strip()
        rec["ok"] = bool(rec["text"])
        if not rec["ok"]:
            rec["error"] = "empty_translation"
            rec["error_class"] = "empty_translation"
    else:
        # Non-stream fallback on the same official endpoint (still Bailian, not local).
        rec["stream"] = False
        rec["incremental_output"] = False
        body["parameters"]["incremental_output"] = False
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        status2, resp2 = _request(False)
        rec["http_status"] = status2 or status
        if status2 and 200 <= int(status2) < 300:
            try:
                raw = resp2.read() if hasattr(resp2, "read") else b""
                obj = json.loads(raw.decode("utf-8", "replace"))
                rec["text"] = _extract_mt_text(obj).strip()
                rec["ok"] = bool(rec["text"])
                if not rec["ok"]:
                    rec["error"] = "empty_translation"
                    rec["error_class"] = "empty_translation"
            except Exception as e:
                rec["error"] = "parse_failed"
                rec["error_class"] = "parse_failed"
                rec["error_typ"] = type(e).__name__
        else:
            rec["error"] = "http_error"
            rec["error_class"] = "http_error"
            rec["http_status"] = status2 or status
            log(f"bailian mt http_error http={status2 or status}")
    rec["wall_s"] = round(time.time() - t0, 3)
    return rec
