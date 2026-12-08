# Scoot Engineering Guide

Concise map and guardrails for contributors and coding agents working on Scoot.

## Core Principles

1. **Pragmatic local-first UX**: Scoot must be immediately pleasant to run in any terminal, SSH box, NAS, or container. Do not add speculative security bureaucracy that blocks ordinary workflows.
2. **Hard binary budget**: Stripped `ReleaseSmall` pure-static Linux binaries (`x86_64-linux-musl` and `aarch64-linux-musl`) **must stay <= 1 MiB (1,048,576 bytes)** with zero external runtime dependencies.
3. **Zig 0.17+ stdlib only**: Prefer Zig standard library primitives (`std.http.Client`, `std.crypto`, `std.posix`, `std.Io`) over heavy external dependencies.
4. **Native OpenAI Chat Completions + Tool Calling**: Speak `/v1/chat/completions` with native `tools`/`tool_calls` and SSE streaming (`reasoning_content` + `content`).
5. **Secrets stay out of plaintext config and logs**: Store credentials in the encrypted Vault (`src/vault.zig`) and reference by name (`vault:<name>` / `value_vault`); redact resolved values before writing audit logs or tool observations.

## Code Map

- `build.zig` / `build.zig.zon` — Zig 0.17 build graph (`scoot` exe, `scoot` public lib, `test` step; auto-strip in `ReleaseSmall`, static linkage for `*-linux-musl`).
- `src/main.zig` — CLI arg parser, one-shot/piped execution, TUI/REPL launcher, `vault`, `mcp`, `skills`, `sessions`, `schedule`, `daemon`, `serve`.
- `src/tui.zig` — Pure-Zig raw-mode full-screen TUI (`termios` + ANSI, CJK wrapping, streaming viewport, inline `[y]/[a]/[n]` confirmation, masked `/vault set` editor).
- `src/agent.zig` — Native tool-calling agent loop, built-in + discovered MCP tool dispatch, confirmation hook, context compaction, and `vault:<name>` HTTP interpolation.
- `src/llm.zig` — OpenAI-compatible `/v1/chat/completions` client with SSE streaming (`delta.reasoning_content`, `delta.content`, chunked `delta.tool_calls`) and non-streaming fallback.
- `src/vault.zig` — Local `XChaCha20-Poly1305` AEAD encrypted secret vault (machine-local `0600` keyfile or PBKDF2-HMAC-SHA256 passphrase via `SCOOT_VAULT_PASSPHRASE`).
- `src/config.zig` / `src/toml.zig` / `src/paths.zig` / `src/secret.zig` — Config loading, env overrides, `~/.scoot` paths, and token resolution.
- `src/policy.zig` — Execution guardrails (`confirm`, `guarded`, `readonly`, `unrestricted`/`yolo`).
- `src/session.zig` / `src/compressor.zig` / `src/audit.zig` / `src/obs.zig` — JSONL session persistence/resume, tool-pair-safe compaction, audit logging, and token truncation.
- `src/skill.zig` — `SKILL.md` discovery and progressive loading (`~/.agents/skills`, `.agents/skills`, `~/.scoot/skills`).
- `src/tools/` — Built-in tools: `bash.zig`, `file.zig` (`read`, auto-`mkdir` `write`, `edit`), `search.zig` (recursive directory `grep` + `glob`), `http.zig`, `outline.zig`, `mcp.zig` (persistent stdio/HTTP `McpManager` with `tools/list` discovery), `proc.zig`.
- `src/schedule.zig` / `src/daemon.zig` — Periodic/cron scheduling and foreground daemon state.
- `src/root.zig` / `src/api.zig` — Narrow stable Zig embedding facade.
- `eval/run.py` / `eval/mcp_fixture.py` — Hermetic end-to-end automated evaluation harness.

## Common Commands

```sh
zig build test                                                # Unit tests
zig build -Doptimize=ReleaseSmall                             # Native stripped build (<1 MB)
zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl  # Pure-static Linux x86_64 (<1 MB)
make eval                                                     # Full 11-case E2E + size gate
python3 eval/run.py --skip-static                             # Fast live E2E loop
```
