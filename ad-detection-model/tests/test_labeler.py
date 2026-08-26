from pathlib import Path
from types import SimpleNamespace
from types import SimpleNamespace

from admodel.labeler import (
    api_custom_id,
    calibration_metrics,
    chunk_transcript,
    create_batch,
    parse_response_payload,
    request_for_chunk,
    run_label_batch,
    TranscriptChunk,
    write_labels,
)
from admodel.schema import AdBlock, Transcript, TranscriptLine


def test_chunking_uses_overlap_and_global_line_indices():
    lines = tuple(TranscriptLine(i, i * 60, (i + 1) * 60, str(i)) for i in range(70))
    chunks = chunk_transcript(Transcript("slug", lines, 4200))
    assert len(chunks) == 3
    assert chunks[1].start_line < chunks[0].end_line
    assert chunks[0].custom_id == "slug#0"


def test_structured_response_parser_accepts_text_block():
    payload = parse_response_payload({"content": [{"type": "text", "text": '{"blocks": []}'}]})
    assert payload == {"blocks": []}


def test_calibration_uses_iou_half_matching():
    gold = {"e": type("Gold", (), {"blocks": (AdBlock(10, 20),)})()}
    metrics = calibration_metrics({"e": [AdBlock(11, 19)]}, gold)
    assert metrics["f1"] == 1.0
    assert metrics["boundaryP50Sec"] == 1


def test_batch_transport_ids_are_api_safe_and_round_trip_mapped():
    class Batches:
        def __init__(self):
            self.requests = None

        def create(self, *, requests):
            self.requests = requests
            return SimpleNamespace(id="batch-1")

    class Client:
        def __init__(self):
            self.messages = SimpleNamespace(batches=Batches())

    client = Client()
    batch, estimate = create_batch(
        [{"custom_id": "episode slug#0", "params": {"messages": [], "max_tokens": 1}}],
        client=client,
    )
    assert batch.id == "batch-1"
    sent_id = client.messages.batches.requests[0]["custom_id"]
    assert sent_id == api_custom_id("episode slug#0")
    assert "#" not in sent_id and " " not in sent_id
    assert estimate["customIdMap"][sent_id] == "episode slug#0"


def test_label_batch_maps_api_id_back_to_plan_id_and_keeps_empty_episodes():
    class Batches:
        def __init__(self):
            self.requests = []

        def create(self, *, requests):
            self.requests = list(requests)
            return SimpleNamespace(id="batch-2")

        def retrieve(self, _batch_id):
            return SimpleNamespace(processing_status="ended")

        def results(self, _batch_id):
            return [
                {
                    "custom_id": self.requests[0]["custom_id"],
                    "result": {
                        "type": "succeeded",
                        "message": {
                            "content": [{
                                "type": "text",
                                "text": '{"blocks":[{"startLine":0,"endLine":1,"category":"hostReadSponsor","advertisers":["Acme"],"confidence":0.9,"rationale":"break read"}]}',
                            }]
                        },
                    },
                }
            ]

    client = SimpleNamespace(messages=SimpleNamespace(batches=Batches()))
    lines = (TranscriptLine(0, 0, 5, "hello"), TranscriptLine(1, 5, 12, "Acme"))
    chunks = [TranscriptChunk("episode slug", 0, 0, 1, lines)]
    labels, spend = run_label_batch(
        chunks,
        template="<lines>",
        titles={"episode slug": "Title"},
        shows={"episode slug": "Show"},
        client=client,
    )
    assert list(labels) == ["episode slug"]
    assert labels["episode slug"][0].start_line == 0
    assert spend["batchId"] == "batch-2"
    assert client.messages.batches.requests[0]["custom_id"] == api_custom_id("episode slug#0")


def test_labels_writer_emits_required_empty_advertiser_and_confidence_fields(tmp_path):
    output = write_labels(
        tmp_path,
        {"episode": [AdBlock(0, 10, 0, 1, category="programmaticSpot", verified=False)]},
        prompt_sha="prompt-sha",
    )
    payload = __import__("json").loads(output.read_text())
    block = payload[0]["blocks"][0]
    assert block["advertisers"] == []
    assert block["confidence"] == 0.0
    assert block["verified"] is False
