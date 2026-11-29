"""Import Shadow JSONL into mitmweb's view without sending network requests.

Load with mitmweb -s scripts/mitmproxy-network-diagnostics.py and set
shadow_diagnostics_directory to the TCP receiver's output directory.
"""

import asyncio
import base64
from collections import OrderedDict
import hashlib
import json
import logging
import math
import uuid
from pathlib import Path

from mitmproxy import connection, ctx, flow, http


def diagnostic_flow(record, started=None, snapshot=None):
    if record.get("stage") not in TASK_STAGES:
        return None
    url = record.get("url", "")
    if not url.startswith(("http://", "https://")):
        return None
    details = record.get("details", {})
    task_id = details.get("taskID")
    if not task_id:
        return None
    identifier = f"shadow:{record['pid']}:{task_id}"
    if details.get("requestID"):
        identifier += ":" + str(details["requestID"])
    end = float(record["epoch"])
    begin = float((started or record)["epoch"])
    if not math.isfinite(begin) or not math.isfinite(end):
        return None
    begin = min(begin, end)
    client = connection.Client(peername=("127.0.0.1", 0), sockname=("127.0.0.1", 0))
    result = http.HTTPFlow(client, connection.Server(address=None))
    result.id = str(uuid.uuid5(uuid.NAMESPACE_URL, identifier))
    result.request = http.Request.make(record.get("method", "GET"), url)
    result.server_conn.address = (result.request.host, result.request.port)
    headers = record.get("requestHeaders", {})
    result.request.headers = diagnostic_headers(headers)
    candidates = [details.get("uploadBody", {}), record.get("requestBody", {}),
                  details.get("currentRequestBody", {})]
    if snapshot is not None:
        candidates.insert(0, snapshot)
    if started and started.get("url") == url and started.get("method") == record.get("method"):
        candidates.append(started.get("requestBody", {}))
    if any(not isinstance(b, dict) for b in candidates):
        raise ValueError("request body snapshot must be an object")
    candidates = [b for b in candidates if not b.get("requestID") or b["requestID"] == details.get("requestID")]
    fallback = record.get("requestBody", {})
    if fallback.get("requestID") and fallback["requestID"] != details.get("requestID"):
        fallback = {"availability": "unavailable"}
    body = next((b for b in candidates if b.get("availability") == "available"),
                fallback)
    availability = body.get("availability", "unavailable")
    declared_lengths = [part.strip() for value in result.request.headers.get_all("content-length")
                        for part in value.split(",")]
    expected_body = any(value.isdecimal() and int(value) > 0 for value in declared_lengths) or \
        bool(result.request.headers.get("transfer-encoding")) or \
        (type(details.get("bytesSent")) is int and details["bytesSent"] > 0)
    if availability == "available":
        decoded = base64.b64decode(body.get("base64", ""), validate=True)
        result.request.raw_content = None if expected_body and not decoded else decoded
    elif availability == "not-present":
        result.request.raw_content = None if expected_body else b""
    else:
        result.request.raw_content = None
    result.request.timestamp_start = begin
    result.request.timestamp_end = begin
    status = details.get("httpStatus")
    if isinstance(status, int) and 100 <= status <= 599:
        result.response = http.Response.make(status)
        result.response.headers = diagnostic_headers(details.get("responseHeaders", {}))
        result.response.raw_content = None
        result.response.timestamp_start = end
        result.response.timestamp_end = end
    elif details.get("errorDomain"):
        result.error = flow.Error(
            f"{details['errorDomain']} ({details.get('errorCode', '')})", timestamp=end,
        )
    result.metadata["shadow_diagnostics"] = {
        "pid": record["pid"], "taskID": task_id, "requestID": details.get("requestID"),
        "stage": record["stage"],
        "requestBodyAvailability": availability,
        "expectedRequestBody": expected_body,
        "requestHeaderSource": details.get("headerSource", "request-snapshot"),
        "requestBodyTruncated": bool(body.get("truncated")),
        "requestBodySnapshot": {key: value for key, value in body.items() if key != "base64"},
        "responseHeadersObserved": isinstance(details.get("responseHeaders"), dict),
        "responseBodyCaptured": False,
    }
    if "transactions" in details:
        result.metadata["shadow_diagnostics"]["transactions"] = details["transactions"]
    received = details.get("bytesReceived")
    if type(received) is int and received >= 0:
        result.metadata["shadow_diagnostics"]["responseBytesReceived"] = received
    result.comment = f"Shadow diagnostics | PID {record['pid']} | response body not captured"
    if body.get("truncated"):
        result.comment += " | request body truncated"
    elif availability not in ("available", "not-present"):
        result.comment += f" | request body: {availability}"
    return result


def diagnostic_headers(values):
    return http.Headers([
        (str(key).encode("utf-8"), str(value).encode("utf-8"))
        for key, values_for_key in values.items()
        for value in (values_for_key if isinstance(values_for_key, list) else [values_for_key])
    ])


TASK_STAGES = {"task.state", "task.resume", "task.response", "task.transaction", "task.complete", "task.body", "task.exchange.end"}
MAX_BODY_BYTES = 1024 * 1024
MAX_CHUNK_BYTES = 16 * 1024
MAX_BODY_CHUNKS = 4096
MAX_EXCHANGES = 256
MAX_BUFFERED_BYTES = 32 * 1024 * 1024


def nonnegative_integer(value, name):
    if type(value) is not int or value < 0:
        raise ValueError(f"invalid {name}")
    return value


class BodyAssembly:
    """Keep sparse captured bytes; never fill a missing range with fabricated data."""

    def __init__(self):
        self.chunks = {}
        self.sequences = {}
        self.summary = {}
        self.observed = False
        self.observed_bytes = 0
        self.truncated = False
        self.invalid = False
        self.host_limited = False
        self.representation = ""

    @property
    def memory_bytes(self):
        return sum(len(data) for data in self.chunks.values())

    def consume_chunk(self, chunk):
        self.observed = True
        if chunk.get("encoding") != "base64":
            self.invalid = True
            raise ValueError("unsupported body chunk encoding")
        offset = nonnegative_integer(chunk.get("offset"), "body offset")
        sequence = nonnegative_integer(chunk.get("sequence"), "body sequence")
        if sequence == 0:
            self.invalid = True
            raise ValueError("body sequence must start at one")
        data = base64.b64decode(chunk.get("base64", ""), validate=True)
        if len(data) > MAX_CHUNK_BYTES:
            self.invalid = True
            raise ValueError("body chunk exceeds limit")
        self.observed_bytes = max(self.observed_bytes, nonnegative_integer(chunk.get("observedByteLength", offset + len(data)), "observed body length"))
        self.truncated |= bool(chunk.get("truncated"))
        self.representation = chunk.get("representation", self.representation)
        signature = (offset, len(data), hashlib.sha256(data).digest())
        if sequence in self.sequences:
            if self.sequences[sequence] != signature:
                self.invalid = True
            return
        if len(self.sequences) >= MAX_BODY_CHUNKS or offset + len(data) > MAX_BODY_BYTES:
            self.host_limited = True
            self.truncated = True
            return
        for old_offset, old_data in self.chunks.items():
            left, right = max(offset, old_offset), min(offset + len(data), old_offset + len(old_data))
            if left < right and data[left - offset:right - offset] != old_data[left - old_offset:right - old_offset]:
                self.invalid = True
                return
        self.sequences[sequence] = signature
        if data:
            # Merge adjacent/overlapping ranges, retaining at most one copy of
            # each captured byte even when a sender repeats a segment.
            start, end = offset, offset + len(data)
            joined = []
            for old_offset, old_data in sorted(self.chunks.items()):
                if old_offset <= end and old_offset + len(old_data) >= start:
                    joined.append((old_offset, old_data))
                    start = min(start, old_offset)
                    end = max(end, old_offset + len(old_data))
            merged = bytearray(end - start)
            for old_offset, old_data in joined:
                merged[old_offset - start:old_offset - start + len(old_data)] = old_data
                del self.chunks[old_offset]
            merged[offset - start:offset - start + len(data)] = data
            self.chunks[start] = bytes(merged)

    def consume_summary(self, summary):
        if not isinstance(summary, dict):
            raise ValueError("body summary must be an object")
        for key, value in summary.items():
            if key in ("observedByteLength", "capturedByteLength", "sequence"):
                value = max(nonnegative_integer(value, key), self.summary.get(key, 0))
            self.summary[key] = value
        self.observed |= bool(summary.get("observed"))
        self.observed_bytes = max(self.observed_bytes, nonnegative_integer(summary.get("observedByteLength", 0), "observed body length"))
        self.truncated |= bool(summary.get("truncated"))
        self.representation = summary.get("representation", self.representation)

    def prefix(self):
        parts = []
        at = 0
        for offset, data in sorted(self.chunks.items()):
            if offset > at:
                break
            skip = max(0, at - offset)
            if skip < len(data):
                parts.append(data[skip:])
                at = offset + len(data)
        return b"".join(parts)

    def information(self, closed):
        prefix = self.prefix()
        furthest = max((offset + len(data) for offset, data in self.chunks.items()), default=0)
        expected = max(nonnegative_integer(self.summary.get("capturedByteLength", 0), "captured body length"), furthest)
        last_sequence = max(nonnegative_integer(self.summary.get("sequence", 0), "final body sequence"), max(self.sequences, default=0))
        sequence_gap = len(self.sequences) != last_sequence or (last_sequence and (min(self.sequences, default=0) != 1 or max(self.sequences, default=0) != last_sequence))
        gap = len(prefix) < max(expected, furthest) or bool(sequence_gap) or self.invalid or self.host_limited
        complete = bool(closed and self.observed and not gap and not self.truncated and len(prefix) == self.observed_bytes)
        status = ("unavailable" if not self.observed else "invalid" if self.invalid else
                  "truncated" if self.truncated else ("missing-chunks" if closed else "awaiting-chunks") if gap else
                  "complete" if complete else "incomplete" if closed else "capturing")
        return {
            "observed": self.observed,
            "observedByteLength": self.observed_bytes,
            "capturedByteLength": self.memory_bytes,
            "contiguousByteLength": len(prefix),
            "expectedCapturedByteLength": expected,
            "sequence": last_sequence,
            "representation": self.representation,
            "truncated": self.truncated,
            "gap": gap,
            "invalid": self.invalid,
            "hostLimited": self.host_limited,
            "closed": closed,
            "complete": complete,
            "status": status,
        }


class ExchangeState:
    def __init__(self, record):
        self.started = record
        self.request = BodyAssembly()
        self.response = BodyAssembly()
        self.closed = False
        self.flow_id = None
        self.snapshot = None
        self.snapshot_rank = (-1, float("-inf"))

    @property
    def memory_bytes(self):
        return self.request.memory_bytes + self.response.memory_bytes + len((self.snapshot or {}).get("base64", ""))

    def consume(self, record):
        details = record["details"]
        if record.get("stage") in ("task.resume", "task.state") and float(record["epoch"]) < float(self.started["epoch"]):
            self.started = record
        candidates = [details.get("uploadBody", {}), record.get("requestBody", {}), details.get("currentRequestBody", {})]
        for candidate in candidates:
            if not isinstance(candidate, dict):
                raise ValueError("request body snapshot must be an object")
            if candidate.get("availability") != "available" or not candidate.get("base64") or \
                    (candidate.get("requestID") and candidate["requestID"] != details.get("requestID")):
                continue
            timestamp = float(record["epoch"])
            if not math.isfinite(timestamp):
                raise ValueError("invalid snapshot timestamp")
            rank = (0 if record["stage"] == "task.transaction" else 1, timestamp)
            if rank > self.snapshot_rank:
                self.snapshot, self.snapshot_rank = candidate.copy(), rank
            break
        for name, body in (("request", self.request), ("response", self.response)):
            summary = details.get(name + "BodyCapture")
            if summary is not None:
                body.consume_summary(summary)
        chunk = details.get("bodyChunk")
        if chunk is not None:
            if not isinstance(chunk, dict):
                raise ValueError("body chunk must be an object")
            direction = chunk.get("direction")
            if direction not in ("request", "response"):
                raise ValueError("invalid body direction")
            getattr(self, direction).consume_chunk(chunk)
        self.closed |= record.get("stage") in ("task.complete", "task.exchange.end") or bool(details.get("captureClosed"))

    def render(self, result):
        self.flow_id = result.id
        metadata = result.metadata["shadow_diagnostics"]
        transactions = metadata.get("transactions", [])
        if isinstance(transactions, list):
            metadata["cachedTransactionCount"] = sum(
                isinstance(transaction, dict) and transaction.get("fetchType") == 3
                for transaction in transactions
            )
        metadata["responseBodyCaptured"] = result.response is not None and result.response.raw_content is not None
        notes = [f"Shadow diagnostics | PID {metadata['pid']}"]
        for direction, body in (("request", self.request), ("response", self.response)):
            info = body.information(self.closed)
            if direction == "request" and not body.observed and result.request.raw_content is not None:
                snapshot = metadata.get("requestBodySnapshot", {})
                info["status"] = ("not-present" if snapshot.get("availability") == "not-present" else
                                  "truncated-snapshot" if snapshot.get("truncated") else "snapshot")
                info["snapshot"] = snapshot
            metadata[direction + "BodyCapture"] = info
            message = result.request if direction == "request" else result.response
            if direction == "response" and message is not None and not body.observed and (
                    result.request.method == "HEAD" or message.status_code in (204, 205, 304) or 100 <= message.status_code < 200):
                # These response types have no representation body by protocol.
                # Distinguish that from a 200 response whose content was missed.
                message.raw_content = b""
                info["status"] = "not-applicable"
                info["bodyForbidden"] = True
            elif direction == "response" and message is not None and not body.observed and self.closed:
                lengths = message.headers.get_all("content-length")
                if lengths and all(length.strip() == "0" for length in lengths) and \
                        not message.headers.get("transfer-encoding") and metadata.get("responseBytesReceived") == 0:
                    message.raw_content = b""
                    info.update(status="empty", complete=True, emptyFromHeaders=True)
            prefix = body.prefix()
            if body.observed and message is not None:
                previous = message.raw_content
                if prefix or info["complete"]:
                    # Replaying old metadata or reloading an addon cannot erase an
                    # already assembled longer prefix for this same exchange.
                    if previous is None or len(prefix) >= len(previous) or not previous.startswith(prefix):
                        message.raw_content = prefix
                if direction == "response":
                    metadata["responseBodyCaptured"] = message.raw_content is not None
                if direction == "response" and body.representation == "session-delivered" and message.raw_content is not None:
                    # Session callbacks deliver representation data rather than raw
                    # transfer bytes. Keep captured headers in metadata and display
                    # the delivered body without asking mitmweb to decompress it twice.
                    metadata.setdefault("originalResponseHeaders", list(message.headers.items(multi=True)))
                    message.headers.pop("content-encoding", None)
                    message.headers.pop("transfer-encoding", None)
                    message.headers["content-length"] = str(len(message.raw_content))
            if info["gap"]:
                notes.append(f"{direction} body: " + ("missing/conflicting chunks" if self.closed or info["invalid"] else "awaiting chunks"))
            if info["truncated"]:
                notes.append(f"{direction} body truncated")
            elif direction == "request" and not body.observed and metadata.get("requestBodyTruncated"):
                notes.append("request body snapshot truncated")
            if body.observed and not info["closed"]:
                notes.append(f"{direction} body capturing")
            if direction == "response" and message is None and body.observed:
                notes.append("response headers pending; body buffered")
            elif direction == "response" and (message is None or message.raw_content is None):
                notes.append("response body not captured")
            elif direction == "request" and message.raw_content is None:
                notes.append("request body not captured")
        result.comment = " | ".join(notes)
        metadata["responseBodyCaptured"] = result.response is not None and result.response.raw_content is not None


def merge_flow(existing, result, stage):
    known_request_body = existing.request.raw_content
    request = result.request
    previous_source = existing.metadata.get("shadow_diagnostics", {}).get("requestHeaderSource")
    fresh_metadata = result.metadata["shadow_diagnostics"]
    if (stage in ("task.body", "task.exchange.end") or
            (previous_source == "transaction-metrics" and
             fresh_metadata.get("requestHeaderSource") != "transaction-metrics")) and existing.request.headers:
        request.headers = existing.request.headers.copy()
        fresh_metadata["requestHeaderSource"] = previous_source or "request-snapshot"
    known_body_usable = known_request_body is not None and (bool(known_request_body) or
        not result.metadata["shadow_diagnostics"].get("expectedRequestBody") or
        existing.metadata.get("shadow_diagnostics", {}).get("requestBodyAvailability") == "available")
    if known_body_usable and (request.raw_content is None or
            stage in ("task.body", "task.exchange.end") or
            result.metadata["shadow_diagnostics"]["requestBodyAvailability"] != "available"):
        request.raw_content = known_request_body
    request.timestamp_start = min(request.timestamp_start, existing.request.timestamp_start)
    existing.request = request
    if result.response:
        if existing.response is not None:
            result.response.raw_content = existing.response.raw_content
            result.response.timestamp_start = min(result.response.timestamp_start, existing.response.timestamp_start)
            if not result.metadata["shadow_diagnostics"]["responseHeadersObserved"]:
                result.response.headers = existing.response.headers.copy()
        existing.response = result.response
    if result.error:
        existing.error = result.error
    previous = existing.metadata.get("shadow_diagnostics", {})
    fresh = result.metadata["shadow_diagnostics"]
    if "responseBytesReceived" in fresh:
        fresh["responseBytesReceived"] = max(fresh["responseBytesReceived"], previous.get("responseBytesReceived", 0))
    if result.response is not None and fresh.get("responseHeadersObserved"):
        previous["originalResponseHeaders"] = list(result.response.headers.items(multi=True))
    for key in ("requestBodyAvailability", "requestBodyTruncated", "requestBodySnapshot", "transactions"):
        if stage in ("task.body", "task.exchange.end") or (key.startswith("requestBody") and
                previous.get("requestBodyAvailability") == "available" and fresh.get("requestBodyAvailability") != "available"):
            fresh.pop(key, None)
    previous.update(fresh)
    existing.metadata["shadow_diagnostics"] = previous


class ShadowDiagnostics:
    def __init__(self):
        self.task = None
        self.offsets = {}
        self.states = OrderedDict()

    def load(self, loader):
        loader.add_option("shadow_diagnostics_directory", str, "",
                          "Directory containing the Shadow TCP receiver's JSONL files.")

    def running(self):
        self.task = asyncio.create_task(self.watch())

    def done(self):
        if self.task:
            self.task.cancel()

    async def watch(self):
        while True:
            try:
                directory = ctx.options.shadow_diagnostics_directory
                if directory:
                    for path in sorted(Path(directory).glob("shadow-network-*.jsonl")):
                        self.read_file(path)
            except (OSError, ValueError, TypeError, KeyError) as error:
                logging.warning("Shadow diagnostics import: %s", error)
            await asyncio.sleep(0.5)

    def read_file(self, path):
        stat = path.stat()
        previous_inode, offset = self.offsets.get(path, (stat.st_ino, 0))
        if previous_inode != stat.st_ino or stat.st_size < offset:
            offset = 0
        with path.open("rb") as stream:
            stream.seek(offset)
            for _ in range(1000):
                line = stream.readline(256 * 1024 + 1)
                if not line or not line.endswith(b"\n"):
                    break
                offset = stream.tell()
                try:
                    self.consume(json.loads(line))
                except (ValueError, TypeError, KeyError) as error:
                    logging.warning("Skipping invalid Shadow diagnostic: %s", error)
        self.offsets[path] = (stat.st_ino, offset)

    def consume(self, record):
        if not isinstance(record, dict):
            raise ValueError("diagnostic record must be an object")
        details = record.get("details", {})
        if not isinstance(details, dict):
            raise ValueError("diagnostic details must be an object")
        key = (record.get("pid"), details.get("taskID"), details.get("requestID"))
        if not key[1]:
            return
        stage = record.get("stage")
        if stage not in TASK_STAGES:
            return
        if stage == "task.transaction" and details.get("fetchType") == 3 and \
                isinstance(details.get("requestID"), str) and details["requestID"].startswith("metrics-"):
            # An unmatched local-cache metric is not another network exchange.
            # The task's completion retains it in the transactions metadata.
            metric = diagnostic_flow(record)
            view = ctx.master.addons.get("view")
            existing = view.get_by_id(metric.id) if metric else None
            if existing:
                metadata = existing.metadata.get("shadow_diagnostics", {})
                if (metadata.get("pid"), metadata.get("taskID"), metadata.get("requestID")) == key and \
                        existing.request.raw_content in (None, b"") and \
                        (existing.response is None or existing.response.raw_content is None) and \
                        not any(metadata.get(direction + "BodyCapture", {}).get("observed") for direction in ("request", "response")):
                    view.remove([existing])
            return
        state = self.states.get(key)
        if state is None:
            state = ExchangeState(record)
            self.states[key] = state
        self.states.move_to_end(key)
        state.consume(record)
        view = ctx.master.addons.get("view")
        result = diagnostic_flow(record, state.started, state.snapshot)
        if result is None:
            self.trim_states(view)
            return
        existing = view.get_by_id(result.id)
        if stage == "task.state" and details.get("state") != 0 and existing is None:
            self.trim_states(view)
            return
        if existing:
            merge_flow(existing, result, stage)
            result = existing
        state.render(result)
        if existing:
            view.update([result])
        else:
            view.add([result])
        self.trim_states(view)

    def trim_states(self, view):
        while len(self.states) > MAX_EXCHANGES or sum(s.memory_bytes for s in self.states.values()) > MAX_BUFFERED_BYTES:
            _, evicted = self.states.popitem(last=False)
            evicted_result = view.get_by_id(evicted.flow_id) if evicted.flow_id else None
            if evicted_result:
                evicted_result.metadata["shadow_diagnostics"]["bodyAssemblyEvicted"] = True
                view.update([evicted_result])


addons = [ShadowDiagnostics()]
