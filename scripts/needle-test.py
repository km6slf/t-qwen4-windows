"""
Long-context recall test: hide N facts at spread-out depths in ~TARGET tokens of filler,
then ask for all of them. Talks to a running llama-server (OpenAI-compatible API).

  python needle-test.py --url http://127.0.0.1:8071 --tokens 100000 --label q8_0
"""
import argparse
import json
import random
import time
import urllib.request

WORDS = ("river mountain lantern harbor copper meadow signal orchard granite violet beacon canyon "
         "thunder willow compass harvest marble falcon prairie cobalt glacier ember quartz timber "
         "valley anchor summit breeze cedar delta forge island jasmine kettle ledger mosaic nectar "
         "opal pebble quiver ribbon saddle tundra umber vessel wagon yarrow zephyr").split()


def filler_sentence(rng):
    n = rng.randint(8, 16)
    return " ".join(rng.choice(WORDS) for _ in range(n)).capitalize() + "."


def post(url, payload, timeout=1800):
    req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://127.0.0.1:8071")
    ap.add_argument("--tokens", type=int, default=100000)
    ap.add_argument("--needles", type=int, default=6)
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--label", default="")
    a = ap.parse_args()
    rng = random.Random(a.seed)

    # calibrate tokens per sentence
    sample = " ".join(filler_sentence(random.Random(1)) for _ in range(200))
    ntok = len(post(a.url + "/tokenize", {"content": sample})["tokens"])
    per_sentence = ntok / 200
    n_sent = int(a.tokens / per_sentence)

    names = ["Aldren", "Brisa", "Corvel", "Dunmore", "Elspeth", "Fenwick", "Galen", "Hollis", "Isolde", "Jareth"]
    codes = [f"{rng.randint(1000, 9999)}-{rng.choice('KMRTVXZ')}{rng.randint(10, 99)}" for _ in range(a.needles)]
    all_sentences = [filler_sentence(rng) for _ in range(int(n_sent * 1.5))]
    question = ("The document above contains several 'Important record' lines giving vault codes for people. "
                "List every person and their exact vault code, one per line as 'Name: code'. Nothing else.")

    def build(n):
        needles = [(int((i + 0.5) / a.needles * n), names[i], codes[i]) for i in range(a.needles)]
        sentences = all_sentences[:n]
        for pos, name, code in sorted(needles, reverse=True):
            sentences.insert(pos, f"Important record: the vault code for {name} is {code}.")
        return needles, " ".join(sentences)

    # short samples undercount tokens: measure the real document and rescale twice
    for _ in range(2):
        needles, doc = build(n_sent)
        actual = len(post(a.url + "/tokenize", {"content": doc + "\n\n" + question})["tokens"])
        n_sent = int(n_sent * a.tokens / actual)
    needles, doc = build(n_sent)
    t0 = time.time()
    d = post(a.url + "/v1/chat/completions", {
        "messages": [{"role": "user", "content": doc + "\n\n" + question}],
        "max_tokens": 400, "temperature": 0,
        "chat_template_kwargs": {"enable_thinking": False},
    })
    dt = time.time() - t0
    answer = d["choices"][0]["message"].get("content") or ""
    t = d.get("timings", {})
    found = sum(1 for _, name, code in needles if code in answer and name in answer)
    print(json.dumps({
        "label": a.label, "context_tokens": t.get("prompt_n", 0) + t.get("cache_n", 0),
        "found": found, "of": len(needles),
        "prompt_tps": round(t.get("prompt_per_second", 0), 1), "seconds": round(dt, 1),
        "missed": [f"{n}:{c}" for _, n, c in needles if not (c in answer and n in answer)],
    }))


if __name__ == "__main__":
    main()
