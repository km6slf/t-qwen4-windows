"""
End-to-end test of context-relay.py with the real model: feed source files one per turn until the
conversation passes the handoff and compaction thresholds, then ask about the first file.

  python relay-longchat-test.py --url http://127.0.0.1:8070 file1 file2 ...
"""
import argparse
import json
import pathlib
import time
import urllib.request


def chat(url, messages, max_tokens):
    body = json.dumps({"messages": messages, "max_tokens": max_tokens, "temperature": 0.6,
                       "chat_template_kwargs": {"enable_thinking": False}}).encode()
    req = urllib.request.Request(url + "/v1/chat/completions", data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=1800) as r:
        return json.loads(r.read())


def status(url):
    with urllib.request.urlopen(url + "/relay/status", timeout=10) as r:
        return json.loads(r.read())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8070")
    ap.add_argument("--max-tokens", type=int, default=250)
    ap.add_argument("files", nargs="+")
    a = ap.parse_args()

    messages = [{"role": "system", "content": "You are reviewing a C++ codebase file by file. Be concise."}]
    first = pathlib.Path(a.files[0]).name
    for i, f in enumerate(a.files, 1):
        p = pathlib.Path(f)
        code = p.read_text(encoding="utf-8", errors="replace")
        messages.append({"role": "user", "content": f"File {i}: `{p.name}`\n\n```cpp\n{code}\n```\n\n"
                                                    f"In 3 bullets: what does this file do?"})
        t0 = time.time()
        d = chat(a.url, messages, a.max_tokens)
        reply = d["choices"][0]["message"].get("content") or ""
        t = d.get("timings", {})
        st = next(iter(status(a.url).values()), {})
        print(f"turn {i:2d} {p.name:32s} server ctx={t.get('cache_n',0)+t.get('prompt_n',0)+t.get('predicted_n',0):6d} "
              f"decode={t.get('predicted_per_second',0):5.1f} tok/s  {time.time()-t0:5.1f}s  "
              f"relay: used={st.get('used')} handoff={'yes' if st.get('handoff') else 'no'} "
              f"compacting={st.get('compacting')}", flush=True)
        messages.append({"role": "assistant", "content": reply})
        if st.get("compacting") and i >= 3 and st.get("used", 0) < 60000:
            break
        time.sleep(1)

    # wait for any pending handoff, then ask about the first file (now only in the handoff)
    for _ in range(120):
        if not any(s.get("pending") for s in status(a.url).values()):
            break
        time.sleep(2)
    messages.append({"role": "user", "content": f"Going back to the very first file, `{first}`: what was it for, "
                                                f"and which files have we reviewed so far? Answer briefly."})
    d = chat(a.url, messages, 400)
    print("\n=== question about the first file ===")
    print(d["choices"][0]["message"].get("content"))
    print("\n=== relay status ===")
    print(json.dumps(status(a.url), indent=2))


if __name__ == "__main__":
    main()
