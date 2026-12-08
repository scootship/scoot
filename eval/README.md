# Scoot Automated Eval

Hermetic end-to-end evaluation suite for Scoot. Every run creates isolated temporary sandboxes under `/tmp/scoot-eval-*` and cleans up after itself — it never touches `~/.scoot` or your working tree.

## Usage

```sh
# Full suite (including <=1 MB pure-static Linux x86_64/aarch64 checks)
make eval
# or
python3 eval/run.py

# Fast loop (skip cross-compiling Linux static binaries)
python3 eval/run.py --skip-static

# Run specific case(s)
python3 eval/run.py --case mcp_persistent --case tui_pty_smoke

# Override backend/model
SCOOT_BASE_URL=http://127.0.0.1:8900/v1 SCOOT_MODEL=Qwen4-35B-A3B-4bit python3 eval/run.py

# Machine-readable JSON output
python3 eval/run.py --json
```

## Cases

1. `build_and_size` — `ReleaseSmall` native + pure-static `x86_64-linux-musl` & `aarch64-linux-musl` all <= 1 MiB.
2. `backend_health` — `/v1/models` reachable and serves the configured model.
3. `unix_pipe` — stdin piping without `-e`.
4. `session_resume` — multi-turn recall via `-c`.
5. `file_write_edit_read` — auto `mkdir -p` write + exact `file_edit` verified on disk.
6. `recursive_grep_and_secret_read` — directory recursive `grep` + reading `src/auth/secret.zig` in `guarded` mode.
7. `bash_and_env_preservation` — preserves user CLI tokens (`MY_CLI_TOKEN`) while scrubbing `OPENAI_API_KEY`.
8. `readonly_policy` — `--readonly` blocks file writes.
9. `mcp_persistent` — `scoot mcp` live discovery + 2 LLM calls reusing 1 persistent stdio process (`eval/mcp_fixture.py`).
10. `vault_lifecycle_and_refs` — pipe & hidden-echo TTY secret creation, AEAD ciphertext verification, MCP `value_vault` env injection, `http_request` `vault:<name>` header resolution, and audit redaction.
11. `tui_pty_smoke` — real PTY launch, header (`MCP:3`), `/help`, live streaming answer, and clean `/exit`.

Reports are written to `eval/last-report.md` and `eval/last-report.json` (gitignored).
