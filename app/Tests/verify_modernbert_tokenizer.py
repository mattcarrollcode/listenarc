"""Compare the shipping Swift tokenizer with the pinned HF tokenizer, no labels.

Run with the new training environment's pinned tokenizers dependency and pass
--tokenizer tokenizer.json and --swift-runner the compiled
ModernBERTParityHarness executable. This generic check contains no trained weights
or training examples; old model/parity receipts are retired.
"""
import argparse
import hashlib
import json
import random
import subprocess

from tokenizers import Tokenizer


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--tokenizer", required=True)
    parser.add_argument("--swift-runner", required=True)
    args = parser.parse_args()
    tokenizer = Tokenizer.from_file(args.tokenizer)
    cases = ["hello world", "  hi   there", "Cafe\u0301 💖 👩‍🔬", "a [MASK] b [CLS]",
             "A\u030a\u0323 z", "👍🏽", "", "I'd try Acme.com—use SAVE20!", "\t\n line\r\n",
             "한글 한", "|||EMAIL_ADDRESS||| wow", "𝕏\u00a0中文 عربي",
             " " * 50, "   [MASK] [SEP][unused82]", "I'm WE'RE they're don't."]
    randomizer = random.Random(12)
    for _ in range(300):
        cases.append("".join(randomizer.choice(["a", "e", "o", "A", "\u0300", "\u0301", "\u0308",
                    "\u0323", "\u030a", "\u0315", "\u0344", "\u212b", "\u0958", "\u093c", " "]) for _ in range(10)))
    result = subprocess.run([args.swift_runner, args.tokenizer], input=json.dumps(cases),
                            text=True, capture_output=True, check=True)
    actual = json.loads(result.stdout)
    assert len(actual) == len(cases)
    failures = []
    for text, got in zip(cases, actual):
        reference = tokenizer.encode(text)
        expected = [dict(id=token, start=offset[0], end=offset[1], special=bool(special))
                    for token, offset, special in zip(reference.ids, reference.offsets, reference.special_tokens_mask)]
        if got != expected:
            failures.append(dict(text=text, actual=got, expected=expected))
    with open(args.tokenizer, "rb") as source:
        digest = hashlib.sha256(source.read()).hexdigest()
    print(json.dumps(dict(schema="modernbert-tokenizer-parity-v1", tokenizer_sha256=digest,
                          cases=len(cases), passed=not failures, failures=failures[:5]), ensure_ascii=False))
    raise SystemExit(bool(failures))


if __name__ == "__main__":
    main()
