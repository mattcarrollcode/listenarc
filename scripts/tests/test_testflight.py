import importlib.util
from pathlib import Path

import pytest

spec = importlib.util.spec_from_file_location("testflight", Path(__file__).resolve().parents[1] / "testflight.py")
tf = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tf)


def test_collection_reads_every_page(monkeypatch):
    pages = {"apps/a/betaGroups": {"data": [{"id": "first"}], "links": {"next": tf.BASE + "next-page"}},
             "next-page": {"data": [{"id": "last"}]}}
    monkeypatch.setattr(tf, "request", lambda path: pages[path])
    assert tf.resource_data("apps/a/betaGroups") == [{"id": "first"}, {"id": "last"}]


def test_collection_rejects_a_different_pagination_origin(monkeypatch):
    monkeypatch.setattr(tf, "request", lambda path: {"data": [], "links": {"next": "https://example.com/next"}})
    with pytest.raises(RuntimeError, match="pagination URL"):
        tf.resource_data("apps")


def test_single_resource_remains_an_object(monkeypatch):
    monkeypatch.setattr(tf, "request", lambda path: {"data": {"id": "app"}})
    assert tf.resource_data("apps/app") == {"id": "app"}


def test_processing_compliance_and_assignment(monkeypatch):
    calls = []
    builds = iter([[], [{"id": "b", "attributes": {"processingState": "PROCESSING"}}],
                   [{"id": "b", "attributes": {"processingState": "VALID"}}]])
    def listing(path, **filters):
        if path == "builds":
            assert filters == {"app": "a", "version": "86.41184980", "preReleaseVersion.version": "1.0", "preReleaseVersion.platform": "IOS"}
            return next(builds)
        return []
    monkeypatch.setattr(tf, "listing", listing)
    monkeypatch.setattr(tf.time, "sleep", lambda _: None)
    monkeypatch.setattr(tf, "request", lambda *args, **kw: calls.append((args, kw)))
    tf.distribute("a", "g", "1.0", "86.41184980", 60)
    assert calls[0][1] == {"method": "PATCH"}
    assert calls[0][0][1]["data"]["attributes"] == {"usesNonExemptEncryption": False}
    assert calls[1][0] == ("betaGroups/g/relationships/builds", {"data": [{"type": "builds", "id": "b"}]})


@pytest.mark.parametrize("state", ["FAILED", "INVALID"])
def test_failed_processing_never_assigns(monkeypatch, state):
    monkeypatch.setattr(tf, "listing", lambda *a, **k: [{"id": "b", "attributes": {"processingState": state}}])
    with pytest.raises(RuntimeError, match=state):
        tf.distribute("a", "g", "1.0", "1", 60)


def test_timeout_has_exact_retry_command(monkeypatch):
    monkeypatch.setattr(tf, "listing", lambda *a, **k: [])
    with pytest.raises(RuntimeError, match="--distribute-only 86.1 --version 1.0"):
        tf.distribute("a", "g", "1.0", "86.1", 0)


def test_already_assigned_is_noop(monkeypatch):
    monkeypatch.setattr(tf, "listing", lambda *a, **k: [{"id": "b", "attributes": {"processingState": "VALID", "usesNonExemptEncryption": False}}])
    monkeypatch.setattr(tf, "request", lambda *a, **k: pytest.fail("unexpected mutation"))
    tf.distribute("a", "g", "1.0", "1", 60)


def test_nonexempt_declaration_is_not_overwritten(monkeypatch):
    monkeypatch.setattr(tf, "listing", lambda *a, **k: [{"id": "b", "attributes": {"processingState": "VALID", "usesNonExemptEncryption": True}}])
    with pytest.raises(RuntimeError, match="non-exempt"):
        tf.distribute("a", "g", "1.0", "1", 60)


@pytest.mark.parametrize("internal,matches", [(True, 1), (False, 0), (False, 2)])
def test_group_must_be_unique_and_external(monkeypatch, internal, matches):
    monkeypatch.delenv("ASC_BETA_GROUP_ID", raising=False)
    monkeypatch.setenv("ASC_BETA_GROUP_NAME", "Family")
    monkeypatch.setattr(tf, "listing", lambda *a: [{"id": "g", "attributes": {"name": "Family", "isInternalGroup": internal}}] * matches)
    with pytest.raises(RuntimeError, match="existing external"):
        tf.resolve_group("a")
