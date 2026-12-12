"""
context-relay: an OpenAI-compatible relay in front of llama-server that handles long conversations.

  client  ->  relay (:8070)  ->  llama-server (:8071)

* Every request and response passes through unchanged (streaming included).
* After each chat completion it reads llama-server's `timings` (cached + new prompt tokens +
  generated tokens) to learn how full the context is.
* The first time a conversation reaches --handoff-at tokens (default 85000) it asks the model,
  in the background, to write a handoff document: handoffs/<time>-<conversation>.md
  (also copied to handoffs/LATEST.md).
* Optional (--compact-at N): once a conversation that already has a handoff passes N tokens,
  later requests are rewritten to: system prompt + handoff + the most recent turns, so the
  conversation keeps going instead of overflowing the context.

Standard library only. Python 3.9+.
"""
import argparse
import datetime
import hashlib
import http.client
import http.server
import json
import pathlib
import socketserver
import sys
import threading
import time
import urllib.parse

HANDOFF_PROMPT = """Stop the current task for a moment. The conversation is close to this model's context limit, \
so it will continue in a fresh session that sees only what you write now.

Write a handoff document in Markdown that lets a new session pick up exactly where this one is. Include:

1. **Goal**: what the user is trying to achieve overall.
2. **Current state**: what is done, what is in progress, and what is verified versus assumed.
3. **Key facts and decisions**: names, paths, versions, commands, settings, numbers, and the user's \
preferences or constraints. Quote exact values; do not paraphrase identifiers.
4. **Open problems**: errors still unresolved, with the exact message where known.
5. **Next steps**: a short ordered list of what to do next.
6. **Files and artifacts**: every file created or changed, with one line on each.

Be complete but compact: no pleasantries, no restating this request. Do not call any tools."""

CONTINUE_PREAMBLE = ("The earlier part of this conversation was summarised in the handoff document below "
                     "because it no longer fits in the context window. Treat it as accurate history.\n\n")

STATE_LOCK = threading.Lock()
STATE = {}  # conversation id -> {"used": int, "handoff": path or None, "pending": bool}
HANDOFF_WAIT_S = 300  # how long a request that needs compacting waits for a handoff still being drafted


def wait_for_handoff(st):
    """The handoff being drafted for this conversation, once written (None if drafting failed or took too long).
    Needed on small contexts: the next request can arrive, too big to send whole, before the draft is done."""
    end = time.monotonic() + HANDOFF_WAIT_S
    while time.monotonic() < end:
        with STATE_LOCK:
            if not st["pending"]:
                return st["handoff"]
        time.sleep(0.5)
    return None


def log(msg):
    print(f"[relay {datetime.datetime.now():%H:%M:%S}] {msg}", flush=True)


def conversation_id(messages):
    """Identify a conversation by its system prompt and first user message."""
    key = []
    for m in messages:
        if m.get("role") in ("system", "developer"):
            key.append(json.dumps(m.get("content"), sort_keys=True))
        elif m.get("role") == "user":
            key.append(json.dumps(m.get("content"), sort_keys=True))
            break
    return hashlib.sha256("\n".join(key).encode()).hexdigest()[:12]


def used_tokens(timings):
    if not timings:
        return None
    return int(timings.get("cache_n", 0)) + int(timings.get("prompt_n", 0)) + int(timings.get("predicted_n", 0))


def compact_messages(messages, handoff_text, keep_turns):
    """System prompt + handoff + the last `keep_turns` user turns (each with everything after it).

    Cuts only at user messages, so assistant tool calls are never separated from their tool results."""
    system = [m for m in messages if m.get("role") in ("system", "developer")]
    rest = [m for m in messages if m.get("role") not in ("system", "developer")]
    user_idx = [i for i, m in enumerate(rest) if m.get("role") == "user"]
    if len(user_idx) <= keep_turns:
        return None  # nothing to drop
    tail = rest[user_idx[-keep_turns]:]
    note = {"role": "user", "content": CONTINUE_PREAMBLE + handoff_text}
    ack = {"role": "assistant", "content": "Understood. I have the handoff and will continue from it."}
    return system + [note, ack] + tail


def describe_age(seconds):
    seconds = max(0, int(seconds))
    if seconds < 90:
        return f"{seconds} s"
    if seconds < 90 * 60:
        return f"{round(seconds / 60)} min"
    if seconds < 36 * 3600:
        return f"{seconds / 3600:.1f} h"
    return f"{seconds / 86400:.1f} days"


def compaction_note(handoff_path, cfg):
    """The note added to compacted replies: what the model now sees, and how old the handoff is."""
    p = pathlib.Path(handoff_path)
    try:
        mtime = p.stat().st_mtime
        age = describe_age(datetime.datetime.now().timestamp() - mtime)
        when = datetime.datetime.fromtimestamp(mtime).strftime("%H:%M")
        age_text = f"written {age} ago at {when}"
    except OSError:
        age_text = "age unknown"
    latest = p.parent / "LATEST.md"
    return (f"\n\n---\n*Context note: this conversation passed {cfg.compact_at:,} tokens, so the model now sees "
            f"only a handoff summary ({age_text}) plus the last "
            f"{'turn' if cfg.keep_turns == 1 else f'{cfg.keep_turns} turns'}; older details may be "
            f"missing. Consider starting a new session from `{latest}`.*")


def allowed_origin(origin):
    """CORS: browser extensions (e.g. nanobrowser's side panel) and pages on this machine only.
    Any other website gets no CORS headers, so it cannot use the local model from a visitor's browser."""
    if not origin:
        return None
    if origin.startswith(("chrome-extension://", "moz-extension://")):
        return origin
    host = urllib.parse.urlparse(origin).hostname
    return origin if host in ("127.0.0.1", "localhost", "::1") else None


class Relay(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    cfg = None

    def log_message(self, fmt, *args):  # quiet default access log
        pass

    def end_headers(self):
        origin = allowed_origin(self.headers.get("Origin"))
        if origin:
            http.server.BaseHTTPRequestHandler.send_header(self, "Access-Control-Allow-Origin", origin)
            http.server.BaseHTTPRequestHandler.send_header(self, "Vary", "Origin")
        super().end_headers()

    def send_header(self, keyword, value):
        if keyword.lower().startswith("access-control-"):
            return  # the relay decides CORS itself; drop llama-server's headers
        super().send_header(keyword, value)

    def do_OPTIONS(self):
        origin = allowed_origin(self.headers.get("Origin"))
        self.send_response(204 if origin else 403)
        if origin:
            http.server.BaseHTTPRequestHandler.send_header(self, "Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            http.server.BaseHTTPRequestHandler.send_header(
                self, "Access-Control-Allow-Headers",
                self.headers.get("Access-Control-Request-Headers") or "Content-Type, Authorization")
            http.server.BaseHTTPRequestHandler.send_header(self, "Access-Control-Max-Age", "600")
        self.send_header("Content-Length", "0")
        self.end_headers()

    # ---- plumbing -------------------------------------------------------------------------
    def _upstream(self):
        u = urllib.parse.urlparse(self.cfg.upstream)
        return http.client.HTTPConnection(u.hostname, u.port or 80, timeout=self.cfg.timeout)

    def _forward_headers(self):
        # Origin/Referer are dropped: the relay has already applied CORS, and llama-server only accepts same-origin
        skip = {"host", "content-length", "connection", "accept-encoding", "transfer-encoding", "origin", "referer"}
        return {k: v for k, v in self.headers.items() if k.lower() not in skip}

    def _proxy_simple(self, body=None):
        conn = self._upstream()
        conn.request(self.command, self.path, body=body, headers=self._forward_headers())
        resp = conn.getresponse()
        data = resp.read()
        self.send_response(resp.status)
        for k, v in resp.getheaders():
            if k.lower() not in ("transfer-encoding", "connection", "content-length"):
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        conn.close()

    def do_GET(self):
        if self.path == "/relay/status":
            with STATE_LOCK:
                data = json.dumps(STATE, indent=2).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        self._proxy_simple()

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length) if length else b""
        if not self.path.rstrip("/").endswith("/chat/completions"):
            return self._proxy_simple(raw)
        try:
            req = json.loads(raw)
        except ValueError:
            return self._proxy_simple(raw)
        self._chat(req)

    # ---- chat completions -----------------------------------------------------------------
    def _chat(self, req):
        messages = req.get("messages") or []
        cid = conversation_id(messages)
        cfg = self.cfg
        with STATE_LOCK:
            st = STATE.setdefault(cid, {"used": 0, "n_msgs": 0, "handoff": None, "pending": False,
                                        "compacting": False, "redraft_ok": False})
            # Estimate this request's size before sending: last measured size + the new messages
            # (about 3 characters per token), so one large message cannot overflow the context first.
            new_chars = len(json.dumps(messages[st["n_msgs"]:])) if st["n_msgs"] <= len(messages) else 0
            estimate = st["used"] + new_chars // 3
            st["n_msgs"] = len(messages)
            # Once a conversation is compacted it stays compacted: the client keeps sending the full history.
            if cfg.compact_at and st["handoff"] and (st["compacting"] or estimate >= cfg.compact_at):
                if not st["compacting"]:
                    log(f"{cid}: about {estimate} tokens >= {cfg.compact_at}; compacting from now on")
                st["compacting"] = True
            handoff = st["handoff"] if st["compacting"] else None
            wait = bool(cfg.compact_at and not handoff and st["pending"] and estimate >= cfg.compact_at)
        if wait:
            log(f"{cid}: about {estimate} tokens >= {cfg.compact_at}; waiting for the handoff being drafted")
            handoff = wait_for_handoff(st)
            if handoff:
                with STATE_LOCK:
                    st["compacting"] = True

        compacted = False
        if handoff:
            new = compact_messages(messages, pathlib.Path(handoff).read_text(encoding="utf-8"), cfg.keep_turns)
            if new is not None:
                log(f"{cid}: sending handoff + last {cfg.keep_turns} turns ({len(messages)} -> {len(new)} messages)")
                req = dict(req, messages=new)
                compacted = True

        headers = self._forward_headers()
        headers["Content-Type"] = "application/json"
        conn = self._upstream()
        conn.request("POST", self.path, body=json.dumps(req).encode(), headers=headers)
        resp = conn.getresponse()

        # Safety net: llama-server rejected the request as too long. Retry once, compacted, if a handoff exists.
        if resp.status == 400 and not compacted:
            err = resp.read()
            conn.close()
            with STATE_LOCK:
                handoff = st["handoff"] if cfg.compact_at else None
                pending = st["pending"]
            if cfg.compact_at and not handoff and pending and b"context" in err.lower():
                log(f"{cid}: request exceeded the context; waiting for the handoff being drafted")
                handoff = wait_for_handoff(st)
            new = (compact_messages(messages, pathlib.Path(handoff).read_text(encoding="utf-8"), cfg.keep_turns)
                   if handoff and b"context" in err.lower() else None)
            if new is None:
                self.send_response(400)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(err)))
                self.end_headers()
                self.wfile.write(err)
                return
            log(f"{cid}: request exceeded the context; retrying with handoff + last {cfg.keep_turns} turns")
            with STATE_LOCK:
                st["compacting"] = True
            req = dict(req, messages=new)
            compacted = True
            conn = self._upstream()
            conn.request("POST", self.path, body=json.dumps(req).encode(), headers=headers)
            resp = conn.getresponse()

        self.send_response(resp.status)
        for k, v in resp.getheaders():
            if k.lower() not in ("transfer-encoding", "connection", "content-length"):
                self.send_header(k, v)

        # A compacted reply that ends the turn gets a visible note (never added to tool-call replies).
        note = compaction_note(handoff, cfg) if (compacted and resp.status == 200) else None

        timings, reply = None, []
        if req.get("stream"):
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()

            def send(b):
                self.wfile.write(f"{len(b):X}\r\n".encode() + b + b"\r\n")
                self.wfile.flush()

            buf = b""
            while True:
                chunk = resp.read1(65536) if hasattr(resp, "read1") else resp.read(4096)
                if not chunk:
                    break
                buf += chunk
                # pass the stream through line by line so a note can be inserted before the final event
                while b"\n" in buf:
                    raw_line, buf = buf.split(b"\n", 1)
                    line = raw_line.strip()
                    ev = None
                    if line.startswith(b"data:") and line != b"data: [DONE]":
                        try:
                            ev = json.loads(line[5:])
                        except ValueError:
                            ev = None
                    if ev:
                        timings = ev.get("timings", timings)
                        choices = ev.get("choices") or []
                        for ch in choices:
                            piece = (ch.get("delta") or {}).get("content")
                            if piece:
                                reply.append(piece)
                        if note and any(ch.get("finish_reason") == "stop" for ch in choices):
                            extra = {k: ev[k] for k in ("id", "object", "created", "model") if k in ev}
                            extra["choices"] = [{"index": 0, "delta": {"content": note}, "finish_reason": None}]
                            send(b"data: " + json.dumps(extra).encode() + b"\n\n")
                            note = None
                    send(raw_line + b"\n")
            if buf:
                send(buf)
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        else:
            data = resp.read()
            try:
                d = json.loads(data)
                timings = d.get("timings")
                choice = (d.get("choices") or [{}])[0]
                msg = choice.get("message") or {}
                if note and choice.get("finish_reason") == "stop":
                    msg["content"] = (msg.get("content") or "") + note
                    data = json.dumps(d).encode()
                if msg.get("content"):
                    reply.append(msg["content"])
            except ValueError:
                pass
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        conn.close()

        used = used_tokens(timings)
        if used is None or resp.status != 200:
            return
        with STATE_LOCK:
            st["used"] = used
            if st["compacting"] and used < cfg.handoff_at:
                st["redraft_ok"] = True   # compaction brought it back under; redraft if it grows again
            start = (used >= cfg.handoff_at and not st["pending"]
                     and (not st["handoff"] or (st["compacting"] and st["redraft_ok"])))
            if start:
                st["pending"] = True
                st["redraft_ok"] = False
        if start:
            log(f"{cid}: {used} tokens >= {cfg.handoff_at}; drafting handoff in the background")
            history = req["messages"] + ([{"role": "assistant", "content": "".join(reply)}] if reply else [])
            threading.Thread(target=self._draft_handoff, args=(cid, req, history, used), daemon=True).start()

    def _draft_handoff(self, cid, req, history, used):
        # Keep tools and other request fields so the prompt prefix matches llama-server's cache.
        hreq = {k: v for k, v in req.items() if k not in ("stream", "stream_options", "max_tokens",
                                                          "max_completion_tokens", "n")}
        hreq["messages"] = history + [{"role": "user", "content": HANDOFF_PROMPT}]
        hreq["stream"] = False
        hreq["max_tokens"] = self.cfg.handoff_tokens
        if hreq.get("tools"):
            hreq["tool_choice"] = "none"
        try:
            conn = self._upstream()
            conn.request("POST", "/v1/chat/completions", body=json.dumps(hreq).encode(),
                         headers={"Content-Type": "application/json"})
            resp = conn.getresponse()
            d = json.loads(resp.read())
            conn.close()
            text = ((d.get("choices") or [{}])[0].get("message") or {}).get("content") or ""
            if resp.status != 200 or not text.strip():
                raise RuntimeError(f"status {resp.status}: {str(d)[:300]}")
        except Exception as e:  # noqa: BLE001 - report and allow a retry on the next request
            log(f"{cid}: handoff failed: {e}")
            with STATE_LOCK:
                STATE[cid]["pending"] = False
            return
        out = pathlib.Path(self.cfg.handoff_dir)
        out.mkdir(parents=True, exist_ok=True)
        stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        path = out / f"{stamp}-{cid}.md"
        header = (f"<!-- handoff: conversation {cid}, {used} tokens used, written {stamp} -->\n\n")
        path.write_text(header + text.strip() + "\n", encoding="utf-8")
        (out / "LATEST.md").write_text(header + text.strip() + "\n", encoding="utf-8")
        with STATE_LOCK:
            STATE[cid]["handoff"] = str(path)
            STATE[cid]["pending"] = False
        log(f"{cid}: handoff written to {path}")


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--listen", default="127.0.0.1:8070")
    ap.add_argument("--upstream", default="http://127.0.0.1:8071")
    ap.add_argument("--handoff-at", type=int, default=85000, help="tokens used that trigger a handoff draft")
    ap.add_argument("--handoff-tokens", type=int, default=4096, help="max tokens for the handoff document")
    ap.add_argument("--handoff-dir", default=str(pathlib.Path(__file__).resolve().parent.parent / "handoffs"))
    ap.add_argument("--compact-at", type=int, default=0,
                    help="if set, rewrite requests to handoff + recent turns past this many tokens (0 = off)")
    ap.add_argument("--keep-turns", type=int, default=4, help="user turns kept verbatim when compacting")
    ap.add_argument("--timeout", type=float, default=3600)
    cfg = ap.parse_args()
    Relay.cfg = cfg
    host, port = cfg.listen.rsplit(":", 1)
    srv = Server((host, int(port)), Relay)
    log(f"listening on http://{cfg.listen} -> {cfg.upstream}; handoff at {cfg.handoff_at} tokens"
        + (f", compact at {cfg.compact_at}" if cfg.compact_at else ", compaction off"))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    sys.exit(main())
