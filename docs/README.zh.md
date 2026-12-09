# Scoot

[English](../README.md) | [中文](README.zh.md)

**用纯 Zig 编写的轻量级本地 AI Agent CLI & TUI——单文件纯静态、小于 1 MB、零外部运行时依赖。**

无需 Node、无需 Python，拷贝单个二进制文件到本机、VPS、NAS 或容器中即可直接对接任意 OpenAI 兼容后端（omlx、Ollama、vLLM、OpenAI、DeepSeek、OpenRouter）。

## 核心特性

- **<1 MB 纯静态单文件**：`ReleaseSmall` 编译产物 macOS arm64 约 879 KB，Linux `x86_64-linux-musl` 纯静态约 925 KB，Linux `aarch64-linux-musl` 纯静态约 833 KB。
- **内置纯 Zig 全屏 TUI**（`scoot` / `scoot tui`）：基于 POSIX `termios` 与 ANSI 转义零依赖实现，支持 SSE 实时流式输出（含 `reasoning_content` 思考流）、顶栏实时 token/吞吐速度显示、CJK 宽字符换行与滚动、内联单键工具确认（`[y]/[a]/[n]`）及 `/help`、`/clear`、`/model`、`/mode`、`/mcp`、`/vault`、`/usage`、`/skills`、`/sessions`、`/resume`、`/exit`。
- **顺手的 Unix CLI**：
  - 直接提问：`scoot "总结当前目录结构"`（免打 `-e`）
  - 管道输入：`git diff | scoot "写一条简洁的 commit message"`
  - 会话续聊：`scoot -c "改成英文"` 或 `scoot --resume <id>`
  - 自动放行：`scoot -y "运行 zig build test 并修复报错"`
- **现代化 LLM 接入**：原生 OpenAI Chat Completions（`/v1/chat/completions`）+ 原生 `tools` / `tool_calls` + SSE 流式传输，单轮支持多工具调用。
- **持久化 MCP 客户端**：每个会话连接一次（复用 stdio 子进程与 Streamable HTTP `Mcp-Session-Id`），自动执行 `tools/list` 发现工具并以 `mcp__<server>__<tool>` 原生暴露给模型；可用 `scoot mcp` 实时排查连接与工具列表。
- **本地加密保险库（Vault）**：使用 `XChaCha20-Poly1305` AEAD 加密存储机密于 `~/.scoot/vault.enc`（默认自动生成本机 `0600` 密钥文件，设置 `SCOOT_VAULT_PASSPHRASE` 时自动切换 PBKDF2-HMAC-SHA256 口令派生）。支持 CLI 隐藏回显输入（`scoot vault set <name>`）、管道写入以及 TUI 掩码输入（`/vault set <name>`），在 `config.toml`、MCP 环境变量/请求头及 `http_request` 工具中均可通过 `vault:<name>` 或 `value_vault` 按名引用，并自动脱敏审计日志。
- **实用内置工具集**：`bash`（保留业务 CLI 环境变量，仅剥离 Scoot 自身 `api_key_env`）、`file_read`（带 1-based 行号）、`file_write`（自动创建父目录）、`file_edit`、`grep`（支持目录递归与单文件）、`glob`、`outline`、`http_request`、`skill`（默认自动加载 `~/.agents/skills` 与 `.agents/skills`）、`recall`。

## 快速开始

```sh
# 编译（需要 Zig 0.17+）
zig build -Doptimize=ReleaseSmall

# 编译 Linux x86_64 纯静态单文件（<1 MB）
zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl

# 生成默认配置 ~/.scoot/config.toml
./zig-out/bin/scoot setup

# 启动全屏 TUI
./zig-out/bin/scoot

# 单次提问、管道输入与续聊
./zig-out/bin/scoot "查找 src/ 下的所有 TODO"
git diff | ./zig-out/bin/scoot "审查这些改动"
./zig-out/bin/scoot -c "总结成三条要点"
```

## 多模型配置与切换

在 `~/.scoot/config.toml` 中通过 `[[models]]` 配置多个模型/服务商，支持在 TUI/REPL 中用 `/model` 实时切换，或在 CLI 用 `-m <别名>` 指定：

```toml
[backend]
default = "local"
base_url = "http://127.0.0.1:8900/v1"
model = "Qwen4-35B-A3B-4bit"

[[models]]
name = "local"
base_url = "http://127.0.0.1:8900/v1"
model = "Qwen4-35B-A3B-4bit"
context_window = 65536
max_output_tokens = 8192
temperature = 0.6
top_p = 0.95
top_k = 20
min_p = 0.05

[[models]]
name = "deepseek"
base_url = "https://api.deepseek.com/v1"
model = "deepseek-chat"
api_key = "vault:deepseek"
context_window = 131072
max_output_tokens = 8192
temperature = 1.0
```

每个模型均支持独立配置参数：`context_window`（上下文窗口，单位 tokens，别名 `context_length`）、`max_output_tokens`（最大输出 tokens，别名 `max_tokens`）、`max_completion_tokens`、`temperature`、`top_p`、`top_k`、`min_p`、`presence_penalty`、`frequency_penalty`、`repetition_penalty`、`seed`、`reasoning_effort`、`enable_thinking`、`stop` 以及自定义 `extra_body`。配置 `context_window` 后，TUI 顶栏和 `/usage` 会实时显示 `ctx:XX%` 占用，并在逼近上限前按真实 token 数自动触发历史压缩。

```sh
scoot models                                       # 查看已配置模型与参数摘要
scoot -m deepseek --temperature 0.2 "分析这段代码" # 命令行选用配置并覆盖参数
scoot --context-window 65536 --max-output-tokens 2048 --no-thinking "一句话总结"
# TUI 内：/model [别名|序号] 切换模型，/param [键 值|reset] 实时调参（如 /param ctx 65536）
```

## 保险库（Vault）用法

```sh
# 创建机密（终端隐藏回显输入，或通过管道写入）
scoot vault set openai_key
printf '%s' "$GITHUB_TOKEN" | scoot vault set github_token

# 管理机密
scoot vault list          # 仅列名称
scoot vault get openai_key
scoot vault rm github_token
```

在 `~/.scoot/config.toml` 中按名称引用（完整示例见 [config.example.toml](../config.example.toml)）：

```toml
[backend]
api_key = "vault:openai_key"       # 或 api_key_vault = "openai_key"

[[mcp.servers]]
name = "github"
transport = "stdio"
command = "npx"
args = ["-y", "@modelcontextprotocol/server-github"]
env = [{ name = "GITHUB_PERSONAL_ACCESS_TOKEN", value_vault = "github_token" }]
```

在 TUI 内也可以直接执行 `/vault set <name>` 通过掩码输入框实时录入机密，并在 `http_request` 请求头/URL/Body 中以 `vault:<name>` 引用。

## 测试与自动评估

```sh
# 单元测试
zig build test

# 全量隔离端到端评估（含 <1 MB 纯静态体积门禁 + 实时 LLM + MCP + Vault + TUI）
make eval
```

评估套件说明见 [eval/README.md](../eval/README.md)，代码结构与开发约束见 [AGENT.md](../AGENT.md)。

## 许可证

MIT，见 [LICENSE](../LICENSE)。
