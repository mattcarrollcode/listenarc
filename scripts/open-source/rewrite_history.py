#!/usr/bin/env python3
"""Rewrite ListenArc's history for the public repository.

    python3 scripts/open-source/rewrite_history.py --source . --out ../listenarc-public.git \
        --email 12345+user@users.noreply.github.com

Makes a fresh mirror clone of --source in --out and rewrites it there with
git filter-repo; --source is only read. See docs/plans/OPEN-SOURCE.md §1.4.

What it does, in the clone:

1. Keeps only `main` and the `archive/*` tags.
2. Removes, from every commit: transcripts of other people's podcasts
   (archives, data folders, and any blob holding transcript text, except
   the synthetic fixtures on main's tip), committed Xcode build products,
   every Git LFS pointer (the model comes from scripts/fetch-model.sh), and
   the old `.env` files and committed `__pycache__`.
3. Replaces, in every file and commit message: the maintainer's home path,
   device UDIDs, the TestFlight group ID (read from .env) and the authors'
   own email addresses (read from the log).
4. Rewrites every author and committer to --name/--email.
5. Checks the result and fails if anything above survives, or if main's
   tree differs from --source's main.

Values to remove are read at run time, so none is written here. Rerun from
scratch before every publish: main keeps moving.
"""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

LFS_POINTER = b"version https://git-lfs.github.com/spec/v1"
# Transcript-shaped text: word or segment strings in JSON or JSONL.
TEXT_FIELD = re.compile(rb'"(?:text|t|excerpt|snippet|context|quote|transcript)"\s*:\s*"((?:[^"\\]|\\.){1,2000})"')
TRANSCRIPT_WORDS = 200
# On main's tip, these hold transcript-shaped text that is synthetic
# (written for the repository), so they are kept.
SYNTHETIC = {
    "app/ListenArc/DebugResources/SampleTranscript.json",
    "app/ListenArc/DebugResources/SampleTranscriptLarge.json",
    "app/Packages/AdDetectionCore/Tests/AdDetectionCoreTests/Fixtures/structure-parity.json",
}
REMOVED_PATHS = [
    "regex:^app/\\.build[^/]*/",
    "app/build/",
    "regex:^app/Packages/[^/]+/build/",
    "benchmarks/data/",
    "data/",
    "ad-detection-model/data/",
    "glob:ad-detection-model/corpus-backups/text-corpus-v1.tar.gz.part-*",
    "ad-detection-model/corpus-backups/human32-text.tar.gz",
    ".env",
    ".env.example",
    # Compiled Python: binary, so --replace-text cannot clean the paths in it.
    "regex:(^|/)__pycache__/",
    "glob:*.pyc",
]
UDID = rb"\b0000[0-9A-F]{4}-[0-9A-F]{16}\b"
SECRETS = {
    "private key": rb"-----BEGIN [A-Z ]*PRIVATE KEY-----",
    "Hugging Face token": rb"\bhf_[A-Za-z0-9]{30,}",
    "RunPod key": rb"\brp[as]_[A-Za-z0-9]{20,}",
    "AWS key": rb"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b",
    "Google API key": rb"\bAIza[0-9A-Za-z_\-]{35}",
    "GitHub token": rb"\bgh[pousr]_[A-Za-z0-9]{30,}",
    "service account": rb'"type":\s*"service_account"',
}


def git(repo, *args, check=True, text=True):
    result = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=text)
    if check and result.returncode:
        sys.exit(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout


def blobs(repo):
    """Every blob reachable from any ref: (sha, size, path) for its first path."""
    listing = subprocess.run(
        f"git -C '{repo}' rev-list --objects --all | git -C '{repo}' cat-file "
        "--batch-check='%(objecttype) %(objectname) %(objectsize) %(rest)'",
        shell=True, capture_output=True, text=True, check=True).stdout
    for line in listing.splitlines():
        kind, sha, size, *rest = line.split(" ", 3)
        if kind == "blob":
            yield sha, int(size), rest[0] if rest else ""


def contents(repo, shas):
    reader = subprocess.Popen(["git", "-C", str(repo), "cat-file", "--batch"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    for sha in shas:
        reader.stdin.write(sha.encode() + b"\n")
        reader.stdin.flush()
        size = int(reader.stdout.readline().split()[2])
        data = reader.stdout.read(size)
        reader.stdout.read(1)
        yield sha, data
    reader.stdin.close()
    reader.wait()


def transcript_words(data):
    if b"\0" in data[:4000]:
        return 0
    return sum(len(v.split()) for v in TEXT_FIELD.findall(data) if v.count(b" ") >= 4)


def tip_blobs(repo):
    """main's tip: blob sha -> path."""
    out = git(repo, "ls-tree", "-r", "main")
    return {line.split()[2]: line.split("\t", 1)[1] for line in out.splitlines()}


def personal_values(source, keep_email):
    home = os.path.expanduser("~")
    emails = set(git(source, "log", "--all", "--format=%ae%n%ce").split())
    emails = {e for e in emails if e != keep_email and not e.endswith(("@anthropic.com", "@users.noreply.github.com"))}
    group = None
    env = Path(source, ".env")
    if env.exists():
        for line in env.read_text().splitlines():
            match = re.match(r"^\s*(?:export\s+)?ASC_BETA_GROUP_ID=(.+)$", line)
            if match:
                group = match.group(1).strip().strip("\"'")
    return home, emails, group


def replacement_rules(home, emails, group, email):
    rules = [
        f"{home}/dev/dop/==>",
        f"{home}/dev/dop==>.",
        f"{home}/==>~/",
        f"{home}==>~",
        f"regex:{UDID.decode()}==><device>",
    ]
    if group:
        rules.append(f"{group}==><beta-group>")
    rules += [f"{e}==>{email}" for e in sorted(emails)]
    return "\n".join(rules) + "\n"


def check(repo, source, home, emails, group):
    problems = []
    tip = tip_blobs(repo)
    for sha, data in contents(repo, [sha for sha, _, _ in blobs(repo)]):
        where = tip.get(sha, sha[:9])
        if data.startswith(LFS_POINTER):
            problems.append(f"LFS pointer {where}")
        if transcript_words(data) >= TRANSCRIPT_WORDS and tip.get(sha) not in SYNTHETIC:
            problems.append(f"transcript text {where}")
        if home.encode() in data:
            problems.append(f"home path {where}")
        if re.search(UDID, data):
            problems.append(f"device UDID {where}")
        if group and group.encode() in data:
            problems.append(f"TestFlight group {where}")
        for e in emails:
            if e.encode() in data:
                problems.append(f"personal email {where}")
        for name, pattern in SECRETS.items():
            if re.search(pattern, data):
                problems.append(f"{name} {where}")
        if len(data) > 50 * 1024 * 1024:
            problems.append(f"{len(data) >> 20} MB blob {where}")
    log = git(repo, "log", "--all", "--format=%an <%ae> %cn <%ce>%n%B")
    for e in emails:
        if e in log:
            problems.append("personal email in commit metadata or messages")
    if home in log:
        problems.append("home path in commit messages")
    refs = git(repo, "for-each-ref", "--format=%(refname)").split()
    extra = [r for r in refs if r != "refs/heads/main" and not r.startswith("refs/tags/archive/")]
    if extra:
        problems.append(f"unexpected refs {extra}")
    if git(repo, "rev-parse", "main^{tree}") != git(source, "rev-parse", "main^{tree}"):
        problems.append("main's tree differs from the source's main (clean main's tip first)")
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--source", type=Path, default=Path("."))
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--email", required=True, help="public author email, e.g. the GitHub noreply address")
    parser.add_argument("--name", help="public author name (default: the source's user.name)")
    args = parser.parse_args()
    source = args.source.resolve()
    out = args.out.resolve()
    if out.exists():
        sys.exit(f"{out} exists; the rewrite starts from a fresh clone")
    if shutil.which("git-filter-repo") is None:
        sys.exit("git filter-repo is not installed (pip install git-filter-repo)")
    name = args.name or git(source, "config", "user.name").strip()

    home, emails, group = personal_values(source, args.email)
    tip = tip_blobs(source)
    for sha, data in contents(source, list(tip)):
        if transcript_words(data) >= TRANSCRIPT_WORDS and tip[sha] not in SYNTHETIC:
            sys.exit(f"main's tip holds transcript text in {tip[sha]}; replace it before publishing")

    subprocess.run(["git", "clone", "--quiet", "--mirror", "--no-local", str(source), str(out)], check=True)
    for ref in git(out, "for-each-ref", "--format=%(refname)").split():
        if ref != "refs/heads/main" and not ref.startswith("refs/tags/archive/"):
            git(out, "update-ref", "-d", ref)

    strip = []
    for sha, data in contents(out, [sha for sha, size, _ in blobs(out) if size < 60 * 1024 * 1024]):
        if data.startswith(LFS_POINTER):
            strip.append(sha)
        elif transcript_words(data) >= TRANSCRIPT_WORDS and tip.get(sha) not in SYNTHETIC:
            strip.append(sha)

    with tempfile.TemporaryDirectory() as work:
        work = Path(work)
        (work / "paths").write_text("\n".join(REMOVED_PATHS) + "\n")
        (work / "blobs").write_text("\n".join(strip) + "\n")
        rules = replacement_rules(home, emails, group, args.email)
        (work / "rules").write_text(rules)
        (work / "mailmap").write_text("".join(f"{name} <{args.email}> <{e}>\n" for e in sorted(emails)))
        subprocess.run(["git", "-C", str(out), "filter-repo", "--force", "--quiet",
                        "--invert-paths", "--paths-from-file", str(work / "paths"),
                        "--strip-blobs-with-ids", str(work / "blobs"),
                        "--replace-text", str(work / "rules"),
                        "--replace-message", str(work / "rules"),
                        "--mailmap", str(work / "mailmap")], check=True)
    git(out, "gc", "--prune=now", "--aggressive", "--quiet")

    problems = check(out, source, home, emails, group)
    commits = git(out, "rev-list", "--count", "--all").strip()
    size = git(out, "count-objects", "-vH")
    print(f"rewrote {out}: {commits} commits, {len(strip)} blobs stripped")
    print(next(line for line in size.splitlines() if line.startswith("size-pack")))
    print(f"commit map: {out}/filter-repo/commit-map")
    if problems:
        print("\nNOT READY TO PUBLISH:", *sorted(set(problems)), sep="\n  ")
        sys.exit(1)
    print("checks passed: no transcripts, LFS pointers, home paths, UDIDs, group ID, personal emails or credentials")


if __name__ == "__main__":
    main()
