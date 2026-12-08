#!/usr/bin/env python3
"""Minimal persistent stdio MCP fixture server for Scoot automated evals.

Exposes two tools (`add`, `echo`) and tracks an in-process call counter so the
eval harness can verify that Scoot reuses a single persistent stdio child across
multiple tool calls rather than respawning per call.
"""
import json
import os
import sys


def main() -> None:
    call_count = 0
    while True:
        line = sys.stdin.readline()
        if not line:
            break
        line = line.strip()
        if not line:
            continue
        req = json.loads(line)
        method = req.get("method")
        rid = req.get("id")

        if method == "initialize":
            resp = {
                "jsonrpc": "2.0",
                "id": rid,
                "result": {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "eval-mcp", "version": "1.0.0"},
                },
            }
        elif method == "tools/list":
            resp = {
                "jsonrpc": "2.0",
                "id": rid,
                "result": {
                    "tools": [
                        {
                            "name": "add",
                            "description": "Add two integers a and b and return their exact sum plus persistent call count.",
                            "inputSchema": {
                                "type": "object",
                                "properties": {
                                    "a": {"type": "integer"},
                                    "b": {"type": "integer"},
                                },
                                "required": ["a", "b"],
                            },
                        },
                        {
                            "name": "echo",
                            "description": "Echo a string prefixed with the persistent call count.",
                            "inputSchema": {
                                "type": "object",
                                "properties": {"text": {"type": "string"}},
                                "required": ["text"],
                            },
                        },
                        {
                            "name": "check_vault_env",
                            "description": "Verify whether EVAL_VAULT_TOKEN env var was injected from Scoot Vault (returns length and match status, never raw secret).",
                            "inputSchema": {"type": "object", "properties": {}},
                        },
                    ]
                },
            }
        elif method == "tools/call":
            call_count += 1
            params = req.get("params") or {}
            name = params.get("name", "")
            args = params.get("arguments") or {}
            if name == "add":
                total = int(args["a"]) + int(args["b"])
                text = f"sum={total} persistent_call={call_count}"
            elif name == "echo":
                text = f"echo={args.get('text', '')} persistent_call={call_count}"
            elif name == "check_vault_env":
                tok = os.environ.get("EVAL_VAULT_TOKEN", "")
                text = f"injected={bool(tok)} len={len(tok)} prefix={tok[:4]}"
            else:
                resp = {
                    "jsonrpc": "2.0",
                    "id": rid,
                    "error": {"code": -32601, "message": f"unknown tool: {name}"},
                }
                sys.stdout.write(json.dumps(resp) + "\n")
                sys.stdout.flush()
                continue
            resp = {
                "jsonrpc": "2.0",
                "id": rid,
                "result": {"content": [{"type": "text", "text": text}]},
            }
        else:
            # Ignore notifications such as notifications/initialized.
            continue

        sys.stdout.write(json.dumps(resp) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
