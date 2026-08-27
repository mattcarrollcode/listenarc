from pathlib import Path

from admodel.sponsorblock_benchmark import sponsorblock_manifest


ROOT = Path(__file__).resolve().parents[1]


def test_sponsorblock_benchmark_is_held_out_and_has_no_manual_labels():
    manifest, provenance = sponsorblock_manifest(ROOT)
    assert len(manifest.rows("test")) == 41
    assert provenance["audioVerifiedRowsIncluded"] == 0
    assert provenance["lunaAnnotatedRowsIncluded"] == 0
    assert provenance["hours"] > 67.0
    assert all(not values for values in provenance["trainingOverlap"].values())
    assert all(row["labelOrigin"] == "sponsorblock" for row in manifest.rows("test"))
    assert all(row["corpusSource"] == "youtube" for row in manifest.rows("test"))

