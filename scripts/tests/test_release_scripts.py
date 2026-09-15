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
        "#!/bin/sh\ncase \"$2\" in\n"
        "*CFBundleShortVersionString*) echo 1.0;;\n"
        "*CFBundleVersion*) echo 1.1;;\n"
        "*ListenArcGitCommit*) echo abc123;;\n"
        "*) echo deadbeef;;\nesac\n",
    )
    executable(
        bin_dir / "xcodebuild",
        "#!/bin/bash\nset -eu\n"
        "if [[ \" $* \" == *\" archive \"* ]]; then\n"
        "  [[ ${STUB_ARCHIVE_FAIL:-0} != 1 ]] || exit 42\n"
        "  while [[ $# -gt 0 ]]; do [[ $1 == -archivePath ]] && { shift; archive=$1; }; shift; done\n"
        "  mkdir -p \"$archive/Products/Applications/ListenArc.app\"\n"
        "  : > \"$archive/Products/Applications/ListenArc.app/Info.plist\"\n"
        "  exit 0\n"
        "fi\n"
        "[[ ${STUB_EXPORT_FAIL:-0} != 1 ]] || exit 43\n"
        "while [[ $# -gt 0 ]]; do [[ $1 == -exportPath ]] && { shift; export_path=$1; }; shift; done\n"
        "mkdir -p \"$export_path\"\n: > \"$export_path/ListenArc.ipa\"\n",
    )
    env = os.environ.copy()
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


@pytest.mark.parametrize("change", ["new", "modified", "deleted", "package", "Shared", "Widgets", "Watch"])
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
    (repo / "plans").mkdir()
    (repo / "plans/notes.md").write_text("draft\n", encoding="utf-8")
    # It gets past cleanliness and reaches credential validation.
    result = run_release(repo, env)
    assert "uncommitted app inputs" not in result.stderr
    assert "ASC_KEY_ID" in result.stderr


@pytest.mark.parametrize("target", ["Shared", "Widgets", "Watch"])
def test_companion_and_shared_sources_change_build_identity(release_repo, target):
    repo, env = release_repo
    def identity():
        return subprocess.check_output(["bash", "scripts/build-number.sh"], cwd=repo, env=env)
    before = identity()
    folder = repo / "app" / target
    folder.mkdir()
    source = folder / "New.swift"
    source.write_text("// first\n")
    added = identity()
    assert added != before
    source.write_text("// edited\n")
    assert identity() != added
    source.unlink()
    assert identity() == before
