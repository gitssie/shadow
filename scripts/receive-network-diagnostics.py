#!/usr/bin/env python3
"""Receive Shadow diagnostic JSONL on loopback and save private logs per PID."""

import argparse
import json
import os
from pathlib import Path
import socketserver
import threading


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=17866)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True, mode=0o700)
    output = args.output.resolve()
    lock = threading.Lock()

    class Handler(socketserver.StreamRequestHandler):
        def handle(self):
            self.connection.settimeout(3)
            try:
                line = self.rfile.readline(256 * 1024 + 1)
                if not line.endswith(b"\n") or len(line) >= 256 * 1024:
                    return
                record = json.loads(line)
                if not isinstance(record, dict):
                    return
                pid = record.get("pid")
                if type(pid) is not int or pid <= 0:
                    return
                path = output / f"shadow-network-{pid}.jsonl"
                with lock:
                    descriptor = os.open(
                        path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW,
                        0o600,
                    )
                    with os.fdopen(descriptor, "ab") as stream:
                        stream.write(line)
                print(f"pid={pid} stage={record.get('stage', '')}", flush=True)
            except (OSError, ValueError):
                return

    class Server(socketserver.ThreadingTCPServer):
        allow_reuse_address = True
        daemon_threads = True

    with Server(("127.0.0.1", args.port), Handler) as server:
        print(f"Listening on 127.0.0.1:{server.server_address[1]} -> {output}", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
