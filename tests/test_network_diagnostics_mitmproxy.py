"""Run with a Python environment containing mitmproxy: python3 -m unittest discover -s tests -p test_network_diagnostics_mitmproxy.py"""

import base64
import importlib.util
import gzip
import io
from pathlib import Path
from types import SimpleNamespace
import unittest
from mitmproxy import io as mitmio


spec = importlib.util.spec_from_file_location(
    "shadow_mitmproxy", Path(__file__).resolve().parents[1] / "scripts/mitmproxy-network-diagnostics.py",
)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


def record(stage, *, pid=123, body=None, status=None, task_id="task-1", request_id=None):
    details = {"taskID": task_id}
    if request_id is not None:
        details["requestID"] = request_id
    if status:
        details["httpStatus"] = status
    return {
        "stage": stage, "pid": pid, "epoch": 1234, "method": "POST",
        "url": "https://example.invalid/arbitrary-page?test=1",
        "requestHeaders": {"Content-Length": "4"},
        "requestBody": body or {"availability": "stream-not-read"}, "details": details,
    }


def body_chunk(data, offset=0, sequence=1, *, direction="response", request_id="exchange-1", task_id="task-1", truncated=False, observed=None):
    result = record("task.body", task_id=task_id, request_id=request_id)
    result["details"]["bodyChunk"] = {
        "direction": direction, "offset": offset, "sequence": sequence,
        "encoding": "base64", "base64": base64.b64encode(data).decode(),
        "observedByteLength": observed if observed is not None else offset + len(data),
        "truncated": truncated, "limit": 1024 * 1024,
        "representation": "session-delivered" if direction == "response" else "stream-read",
    }
    return result


def complete(*, request_id="exchange-1", count=0, sequence=0, observed=None, direction="response", truncated=False):
    result = record("task.complete", request_id=request_id, status=200)
    result["details"][direction + "BodyCapture"] = {
        "observed": True, "observedByteLength": count if observed is None else observed,
        "capturedByteLength": count, "sequence": sequence, "truncated": truncated,
        "representation": "session-delivered" if direction == "response" else "stream-read",
    }
    return result


class View:
    def __init__(self):
        self.flows = {}

    def get_by_id(self, identifier):
        return self.flows.get(identifier)

    def add(self, flows):
        self.flows.update({f.id: f for f in flows})

    def update(self, flows):
        self.add(flows)

    def remove(self, flows):
        for flow in flows:
            self.flows.pop(flow.id, None)


class DiagnosticsTests(unittest.TestCase):
    def setUp(self):
        self.view = View()
        module.ctx = SimpleNamespace(master=SimpleNamespace(addons=SimpleNamespace(get=lambda _: self.view)))
        self.addon = module.ShadowDiagnostics()

    def test_transaction_headers_survive_later_partial_events(self):
        metric = record("task.transaction", request_id="exchange-1", status=200)
        metric["details"]["headerSource"] = "transaction-metrics"
        metric["requestHeaders"].update({"User-Agent": "fixture-agent", "Host": "example.invalid"})
        for event in (metric, complete(), body_chunk(b"data"), complete()):
            self.addon.consume(event)
        self.assertEqual(self.only_flow().request.headers["User-Agent"], "fixture-agent")
        self.assertEqual(self.only_flow().metadata["shadow_diagnostics"]["requestHeaderSource"], "transaction-metrics")

    def test_late_transaction_headers_replace_early_snapshot(self):
        self.addon.consume(complete())
        metric = record("task.transaction", request_id="exchange-1", status=200)
        metric["details"]["headerSource"] = "transaction-metrics"
        metric["requestHeaders"]["User-Agent"] = "fixture-agent"
        self.addon.consume(metric)
        self.assertEqual(self.only_flow().request.headers["User-Agent"], "fixture-agent")

    def test_transaction_headers_do_not_cross_exchange_ids(self):
        metric = record("task.transaction", request_id="first", status=200)
        metric["details"]["headerSource"] = "transaction-metrics"
        metric["requestHeaders"]["User-Agent"] = "first-agent"
        self.addon.consume(metric)
        self.addon.consume(record("task.complete", request_id="second", status=200))
        second = next(f for f in self.view.flows.values() if f.metadata["shadow_diagnostics"]["requestID"] == "second")
        self.assertNotIn("User-Agent", second.request.headers)

    def test_request_visible_before_completion(self):
        self.addon.consume(record("task.resume"))
        self.assertEqual(len(self.view.flows), 1)
        self.assertIsNone(next(iter(self.view.flows.values())).response)

    def test_transaction_visible_without_completion(self):
        self.addon.consume(record("task.transaction", status=201))
        self.assertEqual(len(self.view.flows), 1)
        self.assertEqual(next(iter(self.view.flows.values())).response.status_code, 201)

    def test_body_survives_repeated_completion(self):
        self.addon.consume(record("task.resume", body={
            "availability": "available", "base64": base64.b64encode(b"test").decode(),
        }))
        self.addon.consume(record("task.complete", status=200))
        self.addon.consume(record("task.complete", status=200))
        self.assertEqual(len(self.view.flows), 1)
        self.assertEqual(next(iter(self.view.flows.values())).request.raw_content, b"test")

    def test_network_process_pids_are_not_filtered(self):
        self.addon.consume(record("task.complete", pid=901, status=200))
        self.addon.consume(record("task.complete", pid=902, status=200))
        self.assertEqual(len(self.view.flows), 2)

    def test_missing_response_body_is_not_fabricated(self):
        result = module.diagnostic_flow(record("task.complete", status=200))
        self.assertIsNone(result.response.raw_content)
        self.assertEqual(result.request.query["test"], "1")

    def test_cache_lookup_metrics_do_not_create_bodyless_duplicate(self):
        cached = record("task.transaction", request_id="metrics-task-1-0", status=200)
        cached["details"].update(fetchType=3, transactionIndex=0)
        self.addon.consume(cached)
        self.assertEqual(len(self.view.flows), 0)
        self.addon.consume(body_chunk(b"payload"))
        done = complete(count=7, sequence=1)
        done["details"]["transactions"] = [{"fetchType": 3}, {"fetchType": 1}]
        self.addon.consume(done)
        result = self.only_flow()
        self.assertEqual(result.response.raw_content, b"payload")
        self.assertEqual(result.metadata["shadow_diagnostics"]["cachedTransactionCount"], 1)
        late = record("task.transaction", request_id="exchange-1", status=200)
        late["details"]["fetchType"] = 1
        self.addon.consume(late)
        self.assertEqual(len(result.metadata["shadow_diagnostics"]["transactions"]), 2)

    def test_existing_cache_metric_ghost_is_removed_on_reimport(self):
        cached = record("task.transaction", request_id="metrics-task-1-0", status=200)
        cached["details"]["fetchType"] = 3
        self.view.add([module.diagnostic_flow(cached)])
        self.addon.consume(cached)
        self.assertEqual(len(self.view.flows), 0)

    def test_network_metrics_and_resolved_cache_exchange_remain_visible(self):
        network = record("task.transaction", request_id="metrics-task-1-0", status=200)
        network["details"]["fetchType"] = 1
        self.addon.consume(network)
        actual_cache = record("task.transaction", request_id="real-cache-exchange", status=200)
        actual_cache["details"]["fetchType"] = 3
        self.addon.consume(actual_cache)
        self.assertEqual(len(self.view.flows), 2)

    def test_explicit_zero_length_completed_response_is_empty(self):
        done = record("task.complete", request_id="zero", status=200)
        done["details"].update(bytesReceived=0, responseHeaders={"Content-Length": "0"})
        self.addon.consume(done)
        result = self.only_flow()
        self.assertEqual(result.response.raw_content, b"")
        self.assertEqual(result.metadata["shadow_diagnostics"]["responseBodyCapture"]["status"], "empty")

    def test_zero_length_header_does_not_conceal_missing_body(self):
        for length, received, transfer in [("12", 0, None), ("0", 7, None), ("0", 0, "chunked")]:
            done = record("task.complete", request_id=f"case-{length}-{received}-{transfer}", status=200)
            done["details"].update(bytesReceived=received, responseHeaders={"Content-Length": length})
            if transfer:
                done["details"]["responseHeaders"]["Transfer-Encoding"] = transfer
            self.addon.consume(done)
        self.assertTrue(all(f.response.raw_content is None for f in self.view.flows.values()))

    def test_early_state_snapshot_survives_stream_conversion_without_resume(self):
        payload = b"x" * 60
        early = record("task.state", request_id="exchange-1", body={
            "availability": "available", "encoding": "base64", "byteLength": 60,
            "capturedByteLength": 60, "base64": base64.b64encode(payload).decode(),
        })
        early["details"]["state"] = 1
        early["requestHeaders"]["Content-Length"] = "60"
        self.addon.consume(early)
        self.assertEqual(len(self.view.flows), 0)
        response = record("task.response", request_id="exchange-1", status=200)
        response["requestHeaders"]["Content-Length"] = "60"
        self.addon.consume(response)
        metadata = record("task.transaction", request_id="exchange-1", status=200,
                          body={"availability": "not-present"})
        metadata["requestHeaders"]["Content-Length"] = "60"
        self.addon.consume(metadata)
        self.addon.consume(complete(count=0))
        self.assertEqual(self.only_flow().request.raw_content, payload)

    def test_late_early_snapshot_repairs_existing_empty_flow(self):
        self.addon.consume(record("task.complete", request_id="exchange-1", status=200,
                                  body={"availability": "not-present"}))
        early = record("task.state", request_id="exchange-1", body={
            "availability": "available", "base64": base64.b64encode(b"body").decode(),
        })
        early["epoch"] = 1233
        early["details"]["state"] = 0
        self.addon.consume(early)
        self.assertEqual(self.only_flow().request.raw_content, b"body")

    def test_newest_available_snapshot_wins_over_reordered_early_state(self):
        for timestamp, payload in [(1234, b"new!"), (1233, b"old!")]:
            event = record("task.state", request_id="exchange-1", body={
                "availability": "available", "base64": base64.b64encode(payload).decode(),
            })
            event["epoch"] = timestamp
            event["details"]["state"] = 0
            self.addon.consume(event)
        self.assertEqual(self.only_flow().request.raw_content, b"new!")

    def test_nonzero_request_length_without_snapshot_is_unknown_not_empty(self):
        self.addon.consume(record("task.response", request_id="exchange-1", status=200,
                                  body={"availability": "not-present"}))
        self.assertIsNone(self.only_flow().request.raw_content)

    def test_late_sent_bytes_do_not_preserve_a_false_empty_request(self):
        initial = record("task.response", request_id="exchange-1", status=200,
                         body={"availability": "not-present"})
        initial["requestHeaders"] = {}
        self.addon.consume(initial)
        self.assertEqual(self.only_flow().request.raw_content, b"")
        done = record("task.complete", request_id="exchange-1", status=200,
                      body={"availability": "not-present"})
        done["details"]["bytesSent"] = 4
        self.addon.consume(done)
        self.assertIsNone(self.only_flow().request.raw_content)

    def test_available_empty_snapshot_with_expected_body_is_unknown(self):
        event = record("task.response", request_id="exchange-1", status=200,
                       body={"availability": "available", "base64": ""})
        event["requestHeaders"]["Content-Length"] = "60"
        self.addon.consume(event)
        self.assertIsNone(self.only_flow().request.raw_content)

    def test_empty_snapshot_cannot_replace_cached_nonempty_snapshot(self):
        for epoch, payload in [(1233, b"body"), (1234, b"")]:
            event = record("task.state", request_id="exchange-1", body={
                "availability": "available", "base64": base64.b64encode(payload).decode(),
            })
            event["epoch"] = epoch
            event["details"]["state"] = 0
            self.addon.consume(event)
        self.assertEqual(self.only_flow().request.raw_content, b"body")

    def test_unstarted_snapshot_cache_is_bounded(self):
        previous = module.MAX_EXCHANGES
        module.MAX_EXCHANGES = 2
        try:
            for index in range(3):
                event = record("task.state", request_id=str(index), body={
                    "availability": "available", "base64": base64.b64encode(b"body").decode(),
                })
                event["details"]["state"] = 1
                self.addon.consume(event)
            self.assertEqual(len(self.view.flows), 0)
            self.assertLessEqual(len(self.addon.states), 2)
        finally:
            module.MAX_EXCHANGES = previous

    def only_flow(self):
        self.assertEqual(len(self.view.flows), 1)
        return next(iter(self.view.flows.values()))

    def test_binary_request_and_response_chunks_join_one_flow(self):
        request_body = b"\x00\xffrequest\x00"
        response_body = b"\xff\x00response\x00"
        self.addon.consume(record("task.resume", request_id="exchange-1"))
        self.addon.consume(body_chunk(request_body[:3], direction="request"))
        self.addon.consume(body_chunk(request_body[3:], 3, 2, direction="request"))
        self.addon.consume(record("task.response", request_id="exchange-1", status=201))
        self.addon.consume(body_chunk(response_body[:4]))
        self.addon.consume(body_chunk(response_body[4:], 4, 2))
        self.addon.consume(complete(count=len(response_body), sequence=2))
        self.addon.consume(complete(count=len(request_body), sequence=2, direction="request"))
        result = self.only_flow()
        self.assertEqual(result.request.raw_content, request_body)
        self.assertEqual(result.response.raw_content, response_body)
        metadata = result.metadata["shadow_diagnostics"]
        self.assertTrue(metadata["requestBodyCapture"]["complete"])
        self.assertTrue(metadata["responseBodyCapture"]["complete"])
        self.assertTrue(metadata["responseBodyCaptured"])

    def test_body_before_headers_and_repeated_completion_survives(self):
        self.addon.consume(body_chunk(b"before headers"))
        self.assertIsNone(self.only_flow().response)
        self.addon.consume(complete(count=14, sequence=1))
        self.addon.consume(complete(count=14, sequence=1))
        self.assertEqual(self.only_flow().response.raw_content, b"before headers")

    def test_same_url_concurrent_tasks_and_retry_ids_are_isolated(self):
        for task_id, request_id, data in (("task-a", "attempt-1", b"first"), ("task-a", "attempt-2", b"retry"), ("task-b", "attempt-1", b"parallel")):
            self.addon.consume(body_chunk(data, direction="request", request_id=request_id, task_id=task_id))
            self.addon.consume(record("task.complete", task_id=task_id, request_id=request_id, status=200))
        self.assertEqual(len(self.view.flows), 3)
        self.assertEqual({f.request.raw_content for f in self.view.flows.values()}, {b"first", b"retry", b"parallel"})

    def test_reordered_and_duplicate_chunks_are_exact(self):
        second = body_chunk(b"def", 3, 2)
        self.addon.consume(second)
        self.addon.consume(second)
        self.addon.consume(body_chunk(b"abc"))
        self.addon.consume(complete(count=6, sequence=2))
        result = self.only_flow()
        self.assertEqual(result.response.raw_content, b"abcdef")
        self.assertTrue(result.metadata["shadow_diagnostics"]["responseBodyCapture"]["complete"])

    def test_missing_chunk_never_invents_zero_filled_bytes(self):
        self.addon.consume(body_chunk(b"def", 3, 2))
        self.addon.consume(complete(count=6, sequence=2))
        result = self.only_flow()
        self.assertIsNone(result.response.raw_content)
        self.assertTrue(result.metadata["shadow_diagnostics"]["responseBodyCapture"]["gap"])
        self.assertIn("missing/conflicting", result.comment)

    def test_conflicting_duplicate_does_not_replace_original(self):
        self.addon.consume(body_chunk(b"abc"))
        self.addon.consume(body_chunk(b"xyz"))
        self.addon.consume(complete(count=3, sequence=1))
        result = self.only_flow()
        self.assertEqual(result.response.raw_content, b"abc")
        self.assertTrue(result.metadata["shadow_diagnostics"]["responseBodyCapture"]["invalid"])

    def test_truncation_preserves_exact_prefix_and_marks_incomplete(self):
        self.addon.consume(body_chunk(b"abc"))
        self.addon.consume(body_chunk(b"def", 3, 2, truncated=True, observed=8))
        self.addon.consume(complete(count=6, sequence=2, observed=8, truncated=True))
        result = self.only_flow()
        self.assertEqual(result.response.raw_content, b"abcdef")
        info = result.metadata["shadow_diagnostics"]["responseBodyCapture"]
        self.assertTrue(info["truncated"])
        self.assertFalse(info["complete"])

    def test_empty_captured_body_differs_from_unavailable_body(self):
        self.addon.consume(complete(count=0))
        result = self.only_flow()
        self.assertEqual(result.response.raw_content, b"")
        self.assertTrue(result.metadata["shadow_diagnostics"]["responseBodyCapture"]["complete"])

    def test_protocol_no_body_status_is_distinct_from_missed_content(self):
        self.addon.consume(record("task.complete", request_id="empty", status=204))
        empty = self.only_flow()
        self.assertEqual(empty.response.raw_content, b"")
        self.assertEqual(empty.metadata["shadow_diagnostics"]["responseBodyCapture"]["status"], "not-applicable")
        self.addon.consume(record("task.complete", request_id="missed", status=200))
        missed = next(f for f in self.view.flows.values() if f.metadata["shadow_diagnostics"]["requestID"] == "missed")
        self.assertIsNone(missed.response.raw_content)

    def test_delivered_response_does_not_decompress_twice(self):
        response = record("task.response", request_id="exchange-1", status=200)
        response["details"]["responseHeaders"] = {"Content-Encoding": "gzip", "Content-Length": "99", "X-Original": "yes"}
        self.addon.consume(response)
        self.addon.consume(body_chunk(b"decoded response"))
        self.addon.consume(complete(count=16, sequence=1))
        result = self.only_flow()
        self.assertEqual(result.response.content, b"decoded response")
        self.assertNotIn("content-encoding", result.response.headers)
        self.assertIn(("Content-Encoding", "gzip"), result.metadata["shadow_diagnostics"]["originalResponseHeaders"])

    def test_streamed_request_keeps_encoded_binary_representation(self):
        payload = gzip.compress(b"request representation")
        request = record("task.resume", request_id="exchange-1")
        request["requestHeaders"]["Content-Encoding"] = "gzip"
        self.addon.consume(request)
        self.addon.consume(body_chunk(payload, direction="request"))
        result = self.only_flow()
        self.assertEqual(result.request.raw_content, payload)
        self.assertEqual(result.request.headers["content-encoding"], "gzip")

    def test_exchange_end_does_not_create_an_extra_flow_or_response(self):
        self.addon.consume(record("task.resume", request_id="exchange-1"))
        self.addon.consume(body_chunk(b"upload", direction="request"))
        end = record("task.exchange.end", request_id="exchange-1")
        end["details"]["captureClosed"] = True
        self.addon.consume(end)
        self.assertEqual(self.only_flow().request.raw_content, b"upload")
        self.assertIsNone(self.only_flow().response)

    def test_unknown_or_malformed_body_direction_is_rejected(self):
        malformed = body_chunk(b"data")
        malformed["details"]["bodyChunk"]["direction"] = "other"
        with self.assertRaises(ValueError):
            self.addon.consume(malformed)

    def test_upload_snapshot_from_prior_attempt_is_not_attached(self):
        current = record("task.resume", request_id="retry-2")
        current["details"]["uploadBody"] = {
            "availability": "available", "requestID": "attempt-1",
            "base64": base64.b64encode(b"previous upload").decode(),
        }
        self.addon.consume(current)
        self.assertIsNone(self.only_flow().request.raw_content)

    def test_partial_and_truncated_snapshot_statuses_are_explicit(self):
        current = record("task.resume", body={
            "availability": "available", "base64": base64.b64encode(b"prefix").decode(),
            "truncated": True, "byteLength": 99,
        })
        self.addon.consume(current)
        self.assertIn("snapshot truncated", self.only_flow().comment)
        self.assertEqual(self.only_flow().metadata["shadow_diagnostics"]["requestBodyCapture"]["status"], "truncated-snapshot")
        self.addon.consume(body_chunk(b"part", request_id="partial"))
        partial = next(f for f in self.view.flows.values() if f.metadata["shadow_diagnostics"]["requestID"] == "partial")
        self.assertIn("body buffered", partial.comment)
        self.assertEqual(partial.metadata["shadow_diagnostics"]["responseBodyCapture"]["status"], "capturing")

    def test_late_response_headers_preserve_body_and_final_original_encoding(self):
        self.addon.consume(record("task.response", request_id="exchange-1", status=200))
        self.addon.consume(body_chunk(b"plain payload"))
        final = complete(count=13, sequence=1)
        final["details"]["responseHeaders"] = {"Content-Encoding": "gzip", "X-Late": "present"}
        self.addon.consume(final)
        result = self.only_flow()
        self.assertEqual(result.response.content, b"plain payload")
        self.assertEqual(result.response.headers["X-Late"], "present")
        self.assertIn(("Content-Encoding", "gzip"), result.metadata["shadow_diagnostics"]["originalResponseHeaders"])
        self.assertTrue(result.metadata["shadow_diagnostics"]["responseBodyCapture"]["complete"])

    def test_streamed_bytes_take_priority_over_conflicting_snapshot(self):
        initial = record("task.resume", request_id="exchange-1", body={
            "availability": "available", "base64": base64.b64encode(b"different snapshot").decode(),
        })
        self.addon.consume(initial)
        self.addon.consume(body_chunk(b"wire", direction="request"))
        self.assertEqual(self.only_flow().request.raw_content, b"wire")

    def test_native_flow_export_roundtrip_preserves_bytes_and_capture_metadata(self):
        response = record("task.response", request_id="exchange-1", status=200)
        response["details"]["responseHeaders"] = {"Content-Encoding": "gzip"}
        self.addon.consume(response)
        self.addon.consume(body_chunk(b"\x00\xffbinary"))
        self.addon.consume(complete(count=8, sequence=1))
        stream = io.BytesIO()
        mitmio.FlowWriter(stream).add(self.only_flow())
        stream.seek(0)
        restored = list(mitmio.FlowReader(stream).stream())[0]
        self.assertEqual(restored.response.raw_content, b"\x00\xffbinary")
        self.assertTrue(restored.metadata["shadow_diagnostics"]["responseBodyCapture"]["complete"])

    def test_assembly_caches_are_bounded_without_deleting_view_flows(self):
        previous = module.MAX_EXCHANGES, module.MAX_BUFFERED_BYTES
        module.MAX_EXCHANGES, module.MAX_BUFFERED_BYTES = 2, 6
        try:
            for i in range(3):
                self.addon.consume(body_chunk(b"four", direction="request", request_id=str(i)))
            self.assertEqual(len(self.view.flows), 3)
            self.assertLessEqual(len(self.addon.states), 2)
            self.assertLessEqual(sum(s.memory_bytes for s in self.addon.states.values()), 6)
            self.assertTrue(all(f.request.raw_content == b"four" for f in self.view.flows.values()))
        finally:
            module.MAX_EXCHANGES, module.MAX_BUFFERED_BYTES = previous


if __name__ == "__main__":
    unittest.main()
