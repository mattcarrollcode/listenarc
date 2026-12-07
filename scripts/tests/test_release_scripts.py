from __future__ import annotations

import os
import shutil
import stat
import subprocess
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[2]


def executable(path: Path, contents: str) -> None:
    path.write_text(contents, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


@pytest.fixture()
def release_repo(tmp_path: Path) -> tuple[Path, dict[str, str]]:
    repo = tmp_path / "repo"
    (repo / "scripts").mkdir(parents=True)
    (repo / "app/ListenArc/Sources").mkdir(parents=True)
    shutil.copy(ROOT / "scripts/release.sh", repo / "scripts/release.sh")
    shutil.copy(ROOT / "scripts/build-number.sh", repo / "scripts/build-number.sh")
    shutil.copy(ROOT / "scripts/app-identity.sh", repo / "scripts/app-identity.sh")
    (repo / "app/Config").mkdir(parents=True)
    shutil.copy(ROOT / "app/Config/ListenArc.xcconfig", repo / "app/Config/ListenArc.xcconfig")
    executable(repo / "scripts/release.sh", (repo / "scripts/release.sh").read_text())
    executable(repo / "scripts/build-number.sh", (repo / "scripts/build-number.sh").read_text())
    (repo / "app/project.yml").write_text("name: ListenArc\n", encoding="utf-8")
    (repo / "app/ListenArc/Sources/App.swift").write_text("// app\n", encoding="utf-8")

    subprocess.run(["git", "init", "-b", "main"], cwd=repo, check=True, capture_output=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, check=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=repo, check=True)
    subprocess.run(["git", "add", "."], cwd=repo, check=True)
    subprocess.run(["git", "commit", "-m", "fixture"], cwd=repo, check=True, capture_output=True)

    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    executable(bin_dir / "xcodegen", "#!/bin/sh\nexit 0\n")
    executable(
        bin_dir / "plistbuddy",
        "#!/usr/bin/env python3\nimport plistlib, sys\n"
        "print(plistlib.loads(open(sys.argv[3], 'rb').read())[sys.argv[2].split()[1]])\n",
    )
    executable(
        bin_dir / "xcodebuild",
        "#!/bin/bash\nset -eu\n"
        'if [[ -n "${STUB_ARGUMENT_LOG:-}" ]]; then printf "%s\\n" "$@" >> "$STUB_ARGUMENT_LOG"; fi\n'
        "if [[ \" $* \" == *\" archive \"* ]]; then\n"
        "  [[ ${STUB_ARCHIVE_FAIL:-0} != 1 ]] || exit 42\n"
        "  original=(\"$@\")\n"
        "  while [[ $# -gt 0 ]]; do [[ $1 == -archivePath ]] && { shift; archive=$1; }; shift; done\n"
        "  mkdir -p \"$archive/Products/Applications/ListenArc.app\"\n"
        "  python3 - \"$archive/Products/Applications/ListenArc.app/Info.plist\" \"${original[@]}\" <<'PY'\n"
        "import os, pathlib, plistlib, sys\n"
        "values = dict(arg.split('=', 1) for arg in sys.argv[2:] if '=' in arg)\n"
        "fields = {'CFBundleShortVersionString': 'MARKETING_VERSION', 'CFBundleVersion': 'CURRENT_PROJECT_VERSION',\n"
        "          'ListenArcGitCommit': 'LISTENARC_GIT_COMMIT', 'ListenArcSourceHash': 'LISTENARC_SOURCE_HASH'}\n"
        "info = {key: values[value] for key, value in fields.items()}\n"
        "if os.environ.get('STUB_WRONG_BUILD'): info['CFBundleVersion'] = '0.0'\n"
        "pathlib.Path(sys.argv[1]).write_bytes(plistlib.dumps(info))\n"
        "PY\n"
        "  if [[ ${STUB_EDIT_SOURCE:-0} == 1 ]]; then printf '// changed\\n' >> app/ListenArc/Sources/App.swift; fi\n"
        "  exit 0\n"
        "fi\n"
        "[[ ${STUB_EXPORT_FAIL:-0} != 1 ]] || exit 43\n"
        "while [[ $# -gt 0 ]]; do [[ $1 == -exportPath ]] && { shift; export_path=$1; }; shift; done\n"
        "mkdir -p \"$export_path\"\n: > \"$export_path/ListenArc.ipa\"\n",
    )
    env = os.environ.copy()
    for name in ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_KEY_PATH", "ASC_AUTH_MODE", "ASC_BETA_GROUP_ID", "ASC_BETA_GROUP_NAME", "ASC_PROCESSING_TIMEOUT"):
        env.pop(name, None)
    env.update(
        PATH=f"{bin_dir}:{env['PATH']}",
        LISTENARC_PLIST_BUDDY=str(bin_dir / "plistbuddy"),
        LISTENARC_RELEASE_BUILD_ROOT=str(tmp_path / "releases"),
        LISTENARC_RELEASE_RUN_ID="test-run",
    )
    return repo, env


def run_release(repo: Path, env: dict[str, str], *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", "scripts/release.sh", *args], cwd=repo, env=env,
        text=True, capture_output=True,
    )


def test_archive_failure_is_not_masked(release_repo: tuple[Path, dict[str, str]]) -> None:
    repo, env = release_repo
    env["STUB_ARCHIVE_FAIL"] = "1"
    result = run_release(repo, env, "--no-upload")
    assert result.returncode != 0
    assert "archive failed" in result.stderr
    assert "Exported" not in result.stdout


def test_export_failure_is_not_masked(release_repo: tuple[Path, dict[str, str]]) -> None:
    repo, env = release_repo
    env["STUB_EXPORT_FAIL"] = "1"
    result = run_release(repo, env, "--no-upload")
    assert result.returncode != 0
    assert "export failed" in result.stderr
    assert "Exported" not in result.stdout


def test_success_needs_no_filtered_console_lines(release_repo: tuple[Path, dict[str, str]]) -> None:
    repo, env = release_repo
    result = run_release(repo, env, "--no-upload")
    assert result.returncode == 0, result.stderr
    assert "Exported" in result.stdout
    assert "ListenArc.ipa" not in result.stderr


def test_archive_identity_mismatch_refuses_export(release_repo):
    repo, env = release_repo
    env["STUB_WRONG_BUILD"] = "1"
    result = run_release(repo, env, "--no-upload")
    assert result.returncode != 0
    assert "archived build identity differs" in result.stderr
    assert "Exporting" not in result.stdout


def test_source_changed_during_archive_refuses_export(release_repo):
    repo, env = release_repo
    env["STUB_EDIT_SOURCE"] = "1"
    result = run_release(repo, env, "--no-upload")
    assert result.returncode != 0
    assert "source changed while archiving" in result.stderr
    assert "Exporting" not in result.stdout


def test_configured_api_key_signs_archive_and_offline_export(release_repo):
    repo, env = release_repo
    key = repo / "key.p8"
    key.write_text("test-only placeholder\n")
    args = repo.parent / "xcode-arguments.txt"
    env.update(ASC_KEY_ID="TEST_KEY", ASC_ISSUER_ID="TEST_ISSUER", ASC_KEY_PATH=str(key),
               STUB_ARGUMENT_LOG=str(args))
    result = run_release(repo, env, "--no-upload")
    assert result.returncode == 0, result.stderr
    assert args.read_text().count("-authenticationKeyPath\n") == 2
    assert "Uploaded" not in result.stdout


@pytest.mark.parametrize("change", ["new", "modified", "deleted", "package", "transfer", "transfer_manifest", "Shared", "Widgets", "Watch"])
def test_upload_rejects_every_dirty_app_input(
    release_repo: tuple[Path, dict[str, str]], change: str
) -> None:
    repo, env = release_repo
    source = repo / "app/ListenArc/Sources/App.swift"
    if change == "new":
        (source.parent / "New.swift").write_text("// new\n", encoding="utf-8")
    elif change == "modified":
        source.write_text("// modified\n", encoding="utf-8")
    elif change == "deleted":
        source.unlink()
    elif change in {"Shared", "Widgets", "Watch"}:
        package = repo / "app" / change
        package.mkdir(parents=True)
        (package / "New.swift").write_text("// new\n", encoding="utf-8")
    elif change.startswith("transfer"):
        package = repo / "app/Packages/LibraryTransferCore"
        package.mkdir(parents=True)
        if change == "transfer_manifest":
            (package / "Package.swift").write_text("// manifest\n", encoding="utf-8")
        else:
            (package / "Sources/LibraryTransferCore").mkdir(parents=True)
            (package / "Sources/LibraryTransferCore/Archive.swift").write_text("// archive\n", encoding="utf-8")
    else:
        package = repo / "app/Packages/AdDetectionCore/Sources/AdDetectionCore"
        package.mkdir(parents=True)
        (package / "Engine.swift").write_text("// package\n", encoding="utf-8")
    result = run_release(repo, env)
    assert result.returncode != 0
    assert "uncommitted app inputs" in result.stderr


def test_upload_allows_unrelated_plan_edit(
    release_repo: tuple[Path, dict[str, str]]
) -> None:
    repo, env = release_repo
    (repo / "docs/plans").mkdir(parents=True)
    (repo / "docs/plans/notes.md").write_text("draft\n", encoding="utf-8")
    # It gets past cleanliness and reaches credential validation.
    result = run_release(repo, env)
    assert "uncommitted app inputs" not in result.stderr
    assert "ASC_KEY_ID" in result.stderr


def test_upload_loads_repo_env_from_another_directory(release_repo) -> None:
    repo, env = release_repo
    key = repo / "keys with spaces/AuthKey_TEST.p8"
    key.parent.mkdir()
    key.write_text("test-only placeholder\n", encoding="utf-8")
    (repo / ".env").write_text(
        '# Local release credentials\n'
        'ASC_KEY_ID="TEST_KEY"\n'
        'export ASC_ISSUER_ID="TEST_ISSUER"\n'
        'ASC_KEY_PATH="keys with spaces/AuthKey_TEST.p8"\n',
        encoding="utf-8",
    )
    # The local file takes precedence over an inherited value.
    env["ASC_KEY_PATH"] = "/nonexistent/inherited-key.p8"
    result = subprocess.run(
        ["bash", str(repo / "scripts/release.sh")], cwd=repo.parent,
        env=env, text=True, capture_output=True,
    )
    assert result.returncode == 0, result.stderr
    assert "Uploaded" in result.stdout
    assert "TEST_KEY" not in result.stdout + result.stderr
    assert "TEST_ISSUER" not in result.stdout + result.stderr


def test_upload_still_accepts_exported_credentials_without_env_file(release_repo) -> None:
    repo, env = release_repo
    key = repo / "AuthKey_TEST.p8"
    key.write_text("test-only placeholder\n", encoding="utf-8")
    env.update(ASC_KEY_ID="TEST_KEY", ASC_ISSUER_ID="TEST_ISSUER", ASC_KEY_PATH=str(key))
    result = run_release(repo, env)
    assert result.returncode == 0, result.stderr
    assert "Uploaded" in result.stdout


def test_mismatched_downloaded_key_is_rejected_before_archiving(release_repo) -> None:
    repo, env = release_repo
    key = repo / "AuthKey_ABCDEFGHIJ.p8"
    key.write_text("test-only placeholder\n", encoding="utf-8")
    env.update(ASC_KEY_ID="0123456789", ASC_ISSUER_ID="TEST_ISSUER", ASC_KEY_PATH=str(key))
    result = run_release(repo, env)
    assert result.returncode != 0
    assert "ASC_KEY_ID does not match" in result.stderr
    assert "Archiving" not in result.stdout


@pytest.mark.parametrize("target", ["Shared", "Widgets", "Watch", "Packages/LibraryTransferCore/Sources/LibraryTransferCore"])
def test_companion_and_shared_sources_change_build_identity(release_repo, target):
    repo, env = release_repo
    def identity():
        return subprocess.check_output(["bash", "scripts/build-number.sh"], cwd=repo, env=env)
    before = identity()
    folder = repo / "app" / target
    folder.mkdir(parents=True)
    source = folder / "New.swift"
    source.write_text("// first\n")
    added = identity()
    assert added != before
    source.write_text("// edited\n")
    assert identity() != added
    source.unlink()
    assert identity() == before


def test_xcode_account_mode_does_not_pass_api_credentials(release_repo) -> None:
    repo, env = release_repo
    (repo / ".env").write_text("ASC_AUTH_MODE=xcode-account\n", encoding="utf-8")
    args = repo.parent / "xcode-arguments.txt"
    env["STUB_ARGUMENT_LOG"] = str(args)
    result = run_release(repo, env)
    assert result.returncode == 0, result.stderr
    assert "Uploaded" in result.stdout
    assert "xcode-account" in result.stdout
    assert "-allowProvisioningUpdates" in args.read_text()
    assert "-authenticationKey" not in args.read_text()


def test_invalid_auth_mode_is_rejected_before_archiving(release_repo) -> None:
    repo, env = release_repo
    env["ASC_AUTH_MODE"] = "typo"
    result = run_release(repo, env)
    assert result.returncode != 0
    assert "ASC_AUTH_MODE must be" in result.stderr
    assert "Archiving" not in result.stdout


def test_distribution_requires_api_credentials_even_with_xcode_account(release_repo):
    repo, env = release_repo
    env.update(ASC_AUTH_MODE="xcode-account", ASC_BETA_GROUP_NAME="Family")
    result = run_release(repo, env)
    assert result.returncode != 0
    assert "ASC_KEY_ID" in result.stderr
    assert "Archiving" not in result.stdout


def test_distribute_only_skips_archive_and_uses_requested_build(release_repo):
    repo, env = release_repo
    key = repo / "key.p8"
    key.write_text("fixture")
    env.update(ASC_AUTH_MODE="xcode-account", ASC_BETA_GROUP_NAME="Family",
               ASC_KEY_ID="key", ASC_ISSUER_ID="issuer", ASC_KEY_PATH=str(key))
    (repo / "scripts/testflight.py").write_text("import sys; print('helper:', ' '.join(sys.argv[1:]))")
    result = run_release(repo, env, "--distribute-only", "86.41184980", "--version", "1.0")
    assert result.returncode == 0, result.stderr
    assert "helper: preflight" in result.stdout
    assert "distribute --version 1.0 --build 86.41184980" in result.stdout
    assert "Archiving" not in result.stdout
