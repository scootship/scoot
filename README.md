# Scoot

[English](README.md) | [中文](docs/README.zh.md)

**A fast, <1 MB pure-static local AI agent CLI & TUI written in Zig.**

No Node, no Python, no runtime dependencies — copy a single static binary to your laptop, VPS, NAS, or container and work directly with any OpenAI-compatible backend (omlx, Ollama, vLLM, OpenAI, DeepSeek, OpenRouter).

## Highlights

- **<1 MB Pure-Static Binary**: stripped `ReleaseSmall` compiles to ~880 KB on macOS arm64, ~925 KB pure-static on Linux `x86_64-linux-musl`, and ~833 KB pure-static on Linux `aarch64-linux-musl`.
- **Built-in Raw-Mode TUI** (`scoot` / `scoot tui`): zero-dependency POSIX `termios` full-screen interface with live SSE streaming (including `reasoning_content`), live header token/speed counters, scrollable CJK-aware viewport, inline `[y]/[a]/[n]` tool confirmation, and `/help`, `/clear`, `/model`, `/mode`, `/mcp`, `/vault`, `/usage`, `/skills`, `/sessions`, `/resume`, `/exit`.
- **Ergonomic Unix CLI**:
  - Direct prompt: `scoot "summarize this repo"`
  - Pipe stdin: `git diff | scoot "write a commit message"`
  - Session resume: `scoot -c "continue from there"` or `scoot --resume <id>`
  - Auto-approve mode: `scoot -y "run zig build test and fix failures"`
- **Native OpenAI Chat Completions + Tool Calling + SSE Streaming** (`/v1/chat/completions`), supporting multi-tool turns and reasoning models.
- **Persistent MCP Client**: connects once per session (reuses stdio processes and Streamable HTTP `Mcp-Session-Id`), discovers tools via `tools/list`, and exposes them natively as `mcp__<server>__<tool>` with full JSON schemas. Inspect live servers with `scoot mcp`.
- **Encrypted Secret Vault**: stores API keys and tokens in `~/.scoot/vault.enc` (`XChaCha20-Poly1305` AEAD; machine-local `0600` keyfile by default, or PBKDF2-HMAC-SHA256 when `SCOOT_VAULT_PASSPHRASE` is set). Create secrets via hidden TTY input (`scoot vault set <name>`), stdin pipe, or TUI masked editor (`/vault set <name>`), and reference them by name (`vault:<name>` / `value_vault`) in `config.toml`, MCP servers, and `http_request` headers/URLs/body.
- **Pragmatic Built-in Tools**: `bash`, `file_read` (1-based line numbers), `file_write` (auto `mkdir -p`), `file_edit`, `grep` (recursive directory & file search), `glob`, `outline`, `http_request`, `skill` (`~/.agents/skills` & `.agents/skills` enabled by default), and `recall`.

## Quick Start

```sh
# Build (Zig 0.17+)
zig build -Doptimize=ReleaseSmall

# Pure-static Linux x86_64 binary (<1 MB)
zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl

# Generate default ~/.scoot/config.toml
./zig-out/bin/scoot setup

# Launch full-screen TUI
./zig-out/bin/scoot

# One-shot, pipe, and resume
./zig-out/bin/scoot "find all TODOs in src/"
git diff | ./zig-out/bin/scoot "review these changes"
./zig-out/bin/scoot -c "turn that into a commit message"
```

## Vault Usage

```sh
# Create secrets (hidden TTY input or pipe)
scoot vault set openai_key
printf '%s' "$GITHUB_TOKEN" | scoot vault set github_token

# Manage secrets
scoot vault list
scoot vault get openai_key
scoot vault rm github_token
```

Reference secrets by name in `~/.scoot/config.toml` (see [config.example.toml](config.example.toml)):

```toml
[backend]
api_key = "vault:openai_key"       # or api_key_vault = "openai_key"

[[mcp.servers]]
name = "github"
transport = "stdio"
command = "npx"
args = ["-y", "@modelcontextprotocol/server-github"]
env = [{ name = "GITHUB_PERSONAL_ACCESS_TOKEN", value_vault = "github_token" }]
```

## Testing & Automated Evaluation

```sh
# Zig unit tests
zig build test

# Full hermetic E2E evaluation (size gate + live LLM + MCP + Vault + PTY TUI)
make eval
```

See [eval/README.md](eval/README.md) for eval options and [AGENT.md](AGENT.md) for codebase architecture.

## License

MIT. See [LICENSE](LICENSE).
