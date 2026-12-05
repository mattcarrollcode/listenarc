"""Send a labeling queue to a vLLM server and write every answer.

Runs on the TPU VM next to the server, with the standard library only. Each
request gets one greedy answer (retried once with the rule breaks appended)
and ``samples`` sampled answers. Results are appended one line per request,
so a preempted session resumes where it stopped, and a rerun retries the
requests that failed (``collect`` keeps the last line per request).

Exit codes: 0 every request that fits has an answer, 3 some failed, 1 all
failed. The VM deletes itself only on 0.

    python3 -m structure_labels.serve_client queue.jsonl results.jsonl
    python3 -m structure_labels.serve_client queue.jsonl results.jsonl --fake   # no server
"""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import json
from pathlib import Path
import random
import sys
import threading
import time
import urllib.error
import urllib.request

from structure_labels.prompt import retry
from structure_labels.validate import SCHEMA, parse, repair

TEMPERATURE = 0.7
# A long episode's chapter list is under 1,000 tokens; a cap well above that
# still stops a runaway answer from holding a slot.
MAX_OUTPUT = 2048


class Server:
    def __init__(self, url: str, model: str, timeout: int, schema: bool):
        self.url, self.model, self.timeout = url.rstrip("/"), model, timeout
        # JSON-schema decoding produced garbage on vLLM TPU (xgrammar "Failed
        # to advance FSM", December 4, 2026), so it is opt-in; validation and
        # retries keep plain answers honest.
        self.schema_ok = schema
        self.n_ok = True

    def _post(self, body: dict) -> dict:
        request = urllib.request.Request(f"{self.url}/chat/completions", json.dumps(body).encode(),
                                         {"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=self.timeout) as response:
            return json.loads(response.read())

    def ask(self, prompt: str, *, n: int, temperature: float) -> list[str]:
        body = {"model": self.model, "messages": [{"role": "user", "content": prompt}],
                "temperature": temperature, "max_tokens": MAX_OUTPUT,
                # Labeling needs no visible reasoning; keep answers to JSON.
                "chat_template_kwargs": {"enable_thinking": False}}
        if self.schema_ok:
            body["response_format"] = {"type": "json_schema",
                                       "json_schema": {"name": "chapters", "schema": SCHEMA}}
        if self.n_ok or n == 1:
            reply = self._post({**body, "n": n})
            return [c["message"]["content"] or "" for c in reply["choices"]]
        # Without n > 1, the prefix cache still makes repeats cheap.
        return [self._post({**body, "n": 1})["choices"][0]["message"]["content"] or ""
                for _ in range(n)]

    def probe(self) -> dict:
        """Check the server's answers are sound before spending TPU time.

        A tiny prompt must come back as parseable JSON with the title changed;
        otherwise labeling stops at once (and the VM deletes itself).
        """
        prompt = ('Reply with JSON only, no other text: {"chapters": [{"start": 0, "type": '
                  '"intro", "title": "Welcome"}], "suspected_ads": []} but with the title '
                  'changed to "Hello there".')
        for flag in ("schema_ok", "n_ok"):
            if not getattr(self, flag):
                continue
            try:
                self.ask(prompt, n=2, temperature=TEMPERATURE)
            except urllib.error.HTTPError as error:
                print(f"server refused {flag}: {error.code} {error.read()[:300]!r}", flush=True)
                setattr(self, flag, False)
        # vLLM accepts n > 1 only when sampling, so the greedy check asks once.
        answers = self.ask(prompt, n=1, temperature=0.0)
        parsed = [parse(a) for a in answers]
        sound = all(p and p.get("chapters", [{}])[0].get("title") == "Hello there" for p in parsed)
        print(f"probe answers: {[a[:120] for a in answers]}", flush=True)
        if not sound:
            raise SystemExit("probe answers are not sound JSON; stopping before labeling")
        return {"json_schema": self.schema_ok, "n": self.n_ok}

    def wait(self, limit: int) -> None:
        deadline = time.time() + limit
        while time.time() < deadline:
            try:
                with urllib.request.urlopen(self.url.rsplit("/v1", 1)[0] + "/health", timeout=10):
                    return
            except Exception:
                time.sleep(15)
        raise TimeoutError("vLLM server did not become healthy")


class Fake:
    """Plausible answers without a server, for dry runs on the Mac."""

    def __init__(self, metas: dict):
        self.metas = metas

    def answer(self, meta: dict, rng: random.Random, broken: bool) -> str:
        open_ = [i for i, ad in enumerate(meta["ad"]) if not ad]
        if not open_:
            return json.dumps({"chapters": [{"start": 0, "type": "intro", "title": ""}],
                               "suspected_ads": []})
        if broken:
            return "Here are the chapters: none"
        starts, last = [open_[0]], meta["starts"][open_[0]]
        for i in open_[1:]:
            if meta["starts"][i] - last > rng.uniform(300, 700):
                starts.append(i)
                last = meta["starts"][i]
        chapters = [{"start": s, "type": "content", "title": f"Topic at s{s}"} for s in starts]
        chapters[0]["type"] = "intro"
        chapters[0]["title"] = ""
        return json.dumps({"chapters": chapters, "suspected_ads": []})

    def ask_fake(self, request_id: str, meta: dict, *, n: int, temperature: float) -> list[str]:
        rng = random.Random(f"{request_id}{temperature}{n}{time.time_ns() if temperature else 0}")
        return [self.answer(meta, rng, broken=temperature > 0 and rng.random() < 0.1) for _ in range(n)]


def label(row: dict, server, fake: Fake | None) -> dict:
    meta, prompt, n = row["meta"], row["prompt"], row["samples"]
    started = time.time()

    def ask(text, *, n, temperature):
        if fake:
            return fake.ask_fake(row["request_id"], meta, n=n, temperature=temperature)
        return server.ask(text, n=n, temperature=temperature)

    # ``repair`` only merges chapters that break a length rule; any other
    # break leaves the answer unusable.
    greedy_text = ask(prompt, n=1, temperature=0.0)[0]
    greedy, errors = repair(parse(greedy_text), meta)
    attempts = [{"text": greedy_text, "errors": errors}]
    if errors:
        greedy_text = ask(retry(prompt, greedy_text, errors), n=1, temperature=0.0)[0]
        greedy, errors = repair(parse(greedy_text), meta)
        attempts.append({"text": greedy_text, "errors": errors})
    samples = []
    for text in ask(prompt, n=n, temperature=TEMPERATURE):
        answer, sample_errors = repair(parse(text), meta)
        samples.append({"text": text, "errors": sample_errors,
                        "answer": answer if not sample_errors else None})
    return {"request_id": row["request_id"], "episode_id": row["episode_id"],
            "variant": row["variant"], "prompt_tokens": row["prompt_tokens"],
            "greedy": greedy if not errors else None, "greedy_attempts": attempts,
            "samples": samples, "seconds": round(time.time() - started, 1)}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("queue", type=Path)
    parser.add_argument("results", type=Path)
    parser.add_argument("--url", default="http://localhost:8000/v1")
    parser.add_argument("--model", default="google/gemma-4-31B-it")
    parser.add_argument("--concurrency", type=int, default=16)
    parser.add_argument("--timeout", type=int, default=3600, help="seconds per request")
    parser.add_argument("--wait", type=int, default=3600, help="seconds to wait for the server")
    parser.add_argument("--fake", action="store_true", help="dry run without a server")
    parser.add_argument("--schema", action="store_true", help="ask the server for JSON-schema decoding")
    parser.add_argument("--max-context", type=int, default=None,
                        help="the server's context; longer prompts are left for a larger TPU")
    args = parser.parse_args()

    rows = [json.loads(line) for line in args.queue.read_text().splitlines()]
    done = set()
    if args.results.exists():
        done = {r["request_id"] for r in map(json.loads, filter(None, args.results.read_text().splitlines()))
                if "error" not in r}
    todo = [r for r in rows if r["request_id"] not in done]
    if args.max_context:
        # Room for the chat template (under 1K tokens) and the answer.
        fits = [r for r in todo if r["prompt_tokens"] + MAX_OUTPUT + 1024 <= args.max_context]
        if len(fits) < len(todo):
            print(f"{len(todo) - len(fits)} prompts are too long for a {args.max_context}-token "
                  "context; they stay in the queue for a larger TPU", flush=True)
        todo = fits
    print(f"{len(todo)} of {len(rows)} requests to label", flush=True)

    server = fake = None
    if args.fake:
        fake = Fake({})
    else:
        server = Server(args.url, args.model, args.timeout, args.schema)
        server.wait(args.wait)
        print(f"server features: {server.probe()}", flush=True)

    lock = threading.Lock()
    started, finished, failures = time.time(), 0, 0
    with args.results.open("a") as out, ThreadPoolExecutor(args.concurrency) as pool:
        futures = {pool.submit(label, r, server, fake): r for r in todo}
        for future in as_completed(futures):
            row = futures[future]
            try:
                result = future.result()
            except Exception as error:  # record and move on; collect reports failures
                failures += 1
                result = {"request_id": row["request_id"], "episode_id": row["episode_id"],
                          "variant": row["variant"], "error": repr(error)[:500]}
            with lock:
                out.write(json.dumps(result) + "\n")
                out.flush()
                finished += 1
            if finished % 10 == 0 or finished == len(todo):
                rate = finished / max(1.0, time.time() - started) * 3600
                print(f"{finished}/{len(todo)} done, {failures} failed, {rate:.0f} requests/hour",
                      flush=True)
    sys.exit(0 if not failures else 1 if failures == len(todo) else 3)


if __name__ == "__main__":
    main()
