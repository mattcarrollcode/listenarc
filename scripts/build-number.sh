#!/usr/bin/env bash
#
# Derive a build number from the source itself.
#
#   eval "$(scripts/build-number.sh)"
#   echo "$BUILD_NUMBER $SOURCE_HASH $COMMIT"
#
# Prints shell assignments for BUILD_NUMBER, SOURCE_HASH, and COMMIT.
#
# Why the build number has two fields
# -----------------------------------
# The two things wanted here are in tension. A build number should identify
# the source exactly — same source, same number; any change, a different one —
# and App Store Connect requires it to *increase* with every upload of a given
# marketing version. A content hash gives the first and cannot give the
# second: hashes have no order.
#
#   CFBundleVersion   1284.734920118
#                     ^^^^ ^^^^^^^^^
#                     |    9 digits of SHA-256 over everything that goes into
#                     |    the app. Changes if and only if the source changes.
#                     commits on HEAD — increases with every commit.
#
# Ordering therefore comes from history and identity from content. Two builds
# of the same commit with the same working tree produce the same number; any
# edit changes the second field; any commit increases the first.
#
# The one case this does not order is two *dirty* builds at the same commit,
# where the hash field can fall rather than rise. `release.sh` refuses to
# upload from a dirty tree, which removes it for the only path that cares.
#
# CFBundleVersion accepts at most three period-separated integers and 18
# characters, so the full hash cannot live there. It goes to Info.plist as
# ListenArcSourceHash and is shown in Settings next to the commit.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# Everything the built product is made of, and nothing else. Tests, the
# generated .xcodeproj, and the build directories are all excluded: a change
# to any of them produces a byte-identical app, and a build number that moved
# anyway would be lying about what changed.
#
# `--others --exclude-standard` includes files that are not committed yet,
# because an untracked new source file is very much part of the build.
source_paths() {
  git ls-files -z --cached --others --exclude-standard \
    -- app/ListenArc app/Shared app/Widgets app/Watch \
       app/Packages/AdDetectionCore/Package.swift \
       app/Packages/AdDetectionCore/Sources/AdDetectionCore \
       app/Packages/LibraryTransferCore/Package.swift \
       app/Packages/LibraryTransferCore/Sources \
       app/project.yml app/Config
}

# Hash content and path, never mtime — a fresh clone or a `touch` must not
# change the answer. `shasum` prints "<hash>  <path>", so a rename changes the
# digest even when every byte is the same. Sorted so the order is the
# repository's rather than the filesystem's.
source_hash() {
  source_paths | python3 -c '
import hashlib, os, sys
paths = sorted(set(sys.stdin.buffer.read().split(b"\0")) - {b""})
digest = hashlib.sha256()
for path in paths:
    if not os.path.exists(path):
        continue  # A tracked deletion is a change in the source, too.
    with open(path, "rb") as source:
        content = hashlib.file_digest(source, "sha256").hexdigest()
    digest.update(content.encode() + b"  " + path + b"\n")
print(digest.hexdigest())
'
}

HASH="$(source_hash)"
[[ -n "$HASH" ]] || { echo "error: could not hash the source tree" >&2; exit 1; }

# 32 bits of the digest folded into 9 digits: a value CFBundleVersion accepts
# (each field must be below 4294967295) with room for tens of thousands of
# builds before a collision is even worth thinking about.
HASH_FIELD=$(( 16#${HASH:0:8} % 1000000000 ))

# `git rev-list --count` is the number of commits reachable from HEAD, so it
# increases along a branch. Releasing from a branch with fewer commits than the
# last upload would go backwards; releases come from main, and release.sh
# prints the number so a wrong one is visible before the upload.
COMMIT_COUNT="$(git rev-list --count HEAD 2>/dev/null || echo 0)"
COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"

printf 'BUILD_NUMBER=%q\n' "$COMMIT_COUNT.$HASH_FIELD"
printf 'SOURCE_HASH=%q\n' "${HASH:0:12}"
printf 'COMMIT=%q\n' "$COMMIT"
