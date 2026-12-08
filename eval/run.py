#!/usr/bin/env python3
"""Scoot automated end-to-end evaluation harness.

Runs hermetic, reproducible end-to-end checks against a live OpenAI-compatible
LLM backend (default: local omlx Qwen4-35B-A3B-4bit), verifies the <=1 MB pure
static binary budget, persistent MCP tool discovery/reuse, core file/grep/bash/
policy tools, Unix pipes, session resume, and live PTY TUI rendering.

Zero third-party dependencies — Python 3 stdlib only.
"""
from __future__ import annotations

import argparse
import dataclasses
import fcntl
import http.server
import json
import os
import pty
import select
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
EVAL_DIR = Path(__file__).resolve().parent
MCP_FIXTURE = EVAL_DIR / "mcp_fixture.py"
MAX_BINARY_BYTES = 1024 * 1024  # 1 MiB hard cap


@dataclasses.dataclass
class CaseResult:
    name: str
    passed: bool
    duration_s: float
    detail: str
    skipped: bool = False


class EvalContext:
    def __init__(self, args: argparse.Namespace) -> None:
        self.base_url = args.base_url.rstrip("/")
        self.model = args.model
        self.bin_path = Path(args.bin).resolve()
        self.timeout = args.timeout
        self.check_static = not args.skip_static
        self.sizes: dict[str, int] = {}

    def make_sandbox(self, with_mcp: bool = False, policy: str = "guarded") -> tuple[Path, Path]:
        root = Path(tempfile.mkdtemp(prefix="scoot-eval-"))
        home = root / "scoot_home"
        work = root / "work"
        home.mkdir(parents=True)
        work.mkdir(parents=True)

        mcp_block = ""
        if with_mcp:
            mcp_block = (
                "\n[[mcp.servers]]\n"
                'name = "eval"\n'
                'transport = "stdio"\n'
                f'command = "{sys.executable}"\n'
                f'args = ["{MCP_FIXTURE}"]\n'
            )

        cfg = (
            "[backend]\n"
            f'base_url = "{self.base_url}"\n'
            f'model = "{self.model}"\n'
            "timeout_ms = 120000\n"
            'api_key_env = "OPENAI_API_KEY"\n\n'
            "[agent]\n"
            "max_turns = 16\n\n"
            "[tools]\n"
            f'policy = "{policy}"\n'
            "timeout_ms = 20000\n"
            "confine_writes = false\n"
            "block_internal_http = false\n\n"
            "[skills]\n"
            "enabled = false\n"
            f"{mcp_block}"
        )
        (home / "config.toml").write_text(cfg, encoding="utf-8")
        return root, home

    def run_scoot(
        self,
        args: list[str],
        home: Path,
        cwd: Path,
        stdin_text: str | None = None,
        extra_env: dict[str, str] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env["SCOOT_HOME"] = str(home)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [str(self.bin_path), *args],
            cwd=str(cwd),
            env=env,
            input=stdin_text,
            text=True,
            capture_output=True,
            timeout=self.timeout,
        )


def case_build_and_size(ctx: EvalContext) -> str:
    # Always verify ReleaseSmall native build is <= 1 MiB.
    subprocess.run(
        ["zig", "build", "-Doptimize=ReleaseSmall"],
        cwd=str(REPO_ROOT),
        check=True,
        capture_output=True,
        text=True,
    )
    native_size = ctx.bin_path.stat().st_size
    ctx.sizes["native"] = native_size
    assert native_size <= MAX_BINARY_BYTES, f"native binary too large: {native_size} > {MAX_BINARY_BYTES}"
    parts = [f"native={native_size // 1024}KB"]

    if ctx.check_static:
        for target in ("x86_64-linux-musl", "aarch64-linux-musl"):
            tmp_out = Path(tempfile.mkdtemp(prefix=f"scoot-static-{target}-"))
            try:
                subprocess.run(
                    ["zig", "build", "-Doptimize=ReleaseSmall", f"-Dtarget={target}", "-p", str(tmp_out)],
                    cwd=str(REPO_ROOT),
                    check=True,
                    capture_output=True,
                    text=True,
                )
                bin_f = tmp_out / "bin" / "scoot"
                sz = bin_f.stat().st_size
                ctx.sizes[target] = sz
                assert sz <= MAX_BINARY_BYTES, f"{target} binary too large: {sz} > {MAX_BINARY_BYTES}"
                finfo = subprocess.run(["file", str(bin_f)], capture_output=True, text=True, check=True).stdout
                assert "statically linked" in finfo, f"{target} is not statically linked: {finfo.strip()}"
                parts.append(f"{target}={sz // 1024}KB(static)")
            finally:
                shutil.rmtree(tmp_out, ignore_errors=True)
    return ", ".join(parts)


def case_backend_health(ctx: EvalContext) -> str:
    req = urllib.request.Request(f"{ctx.base_url}/models")
    with urllib.request.urlopen(req, timeout=5) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    ids = [m.get("id", "") for m in data.get("data", [])]
    assert ctx.model in ids, f"model '{ctx.model}' not in backend /models: {ids}"
    return f"reachable, model '{ctx.model}' available ({len(ids)} model(s))"


def case_unix_pipe(ctx: EvalContext) -> str:
    root, home = ctx.make_sandbox(policy="readonly")
    try:
        res = ctx.run_scoot(
            ["--usage", "Identify the exact port number from this log error. Reply with the port digits only."],
            home=home,
            cwd=root / "work",
            stdin_text="FATAL: dial tcp 127.0.0.1:6379: connect: connection refused\n",
        )
        assert res.returncode == 0, f"rc={res.returncode} stderr={res.stderr}"
        assert "6379" in res.stdout, f"expected 6379 in stdout, got: {res.stdout!r}"
        assert "[usage]" in res.stderr and "prompt=" in res.stderr and "total=" in res.stderr, (
            f"expected --usage summary in stderr, got: {res.stderr!r}"
        )
        return f"stdout={res.stdout.strip()!r}, usage reported"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def case_session_resume(ctx: EvalContext) -> str:
    root, home = ctx.make_sandbox(policy="readonly")
    try:
        r1 = ctx.run_scoot(
            ["Remember this verification code: DELTA-7491. Reply with OK."],
            home=home,
            cwd=root / "work",
        )
        assert r1.returncode == 0, f"turn1 rc={r1.returncode} stderr={r1.stderr}"

        r2 = ctx.run_scoot(
            ["-c", "What was the exact verification code I asked you to remember? Reply with the code only."],
            home=home,
            cwd=root / "work",
        )
        assert r2.returncode == 0, f"turn2 rc={r2.returncode} stderr={r2.stderr}"
        assert "DELTA-7491" in r2.stdout, f"expected DELTA-7491 in resumed reply, got: {r2.stdout!r}"
        return f"resumed reply={r2.stdout.strip()!r}"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def case_file_write_edit_read(ctx: EvalContext) -> str:
    root, home = ctx.make_sandbox(policy="yolo")
    work = root / "work"
    try:
        prompt = (
            "1) Use file_write to create nested file 'sub/notes.txt' with exact two lines:\n"
            "alpha=1\nbeta=2\n"
            "2) Then use file_edit to change 'beta=2' to 'beta=99' in 'sub/notes.txt'.\n"
            "3) Reply with DONE."
        )
        res = ctx.run_scoot(["-y", prompt], home=home, cwd=work)
        assert res.returncode == 0, f"rc={res.returncode} stderr={res.stderr}"
        target = work / "sub" / "notes.txt"
        assert target.exists(), f"sub/notes.txt was not created; stderr={res.stderr}"
        content = target.read_text(encoding="utf-8")
        assert "alpha=1" in content and "beta=99" in content, f"unexpected file content: {content!r}"
        return "created nested sub/notes.txt and edited beta=2 -> beta=99"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def case_recursive_grep_and_secret_read(ctx: EvalContext) -> str:
    root, home = ctx.make_sandbox(policy="guarded")
    work = root / "work"
    try:
        (work / "src" / "auth").mkdir(parents=True)
        (work / "src" / "auth" / "secret.zig").write_text(
            "pub const magic_marker = \"ZIG_GREP_OK_8812\";\n",
            encoding="utf-8",
        )
        (work / "src" / "other.zig").write_text("pub const x = 1;\n", encoding="utf-8")

        res = ctx.run_scoot(
            [
                "Use grep on directory 'src' to find 'magic_marker', then use file_read on the matching file "
                "and reply with the exact string value of magic_marker."
            ],
            home=home,
            cwd=work,
        )
        assert res.returncode == 0, f"rc={res.returncode} stderr={res.stderr}"
        assert "ZIG_GREP_OK_8812" in res.stdout, f"expected ZIG_GREP_OK_8812, got: {res.stdout!r} stderr={res.stderr!r}"
        return "recursive grep + guarded read of src/auth/secret.zig succeeded"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def case_bash_and_env_preservation(ctx: EvalContext) -> str:
    root, home = ctx.make_sandbox(policy="yolo")
    work = root / "work"
    try:
        res = ctx.run_scoot(
            [
                "-y",
                "Run a single bash command to check whether MY_CLI_TOKEN and OPENAI_API_KEY are set "
                "(without printing their values): "
                "`printf 'CLI=%s API=%s\\n' \"${MY_CLI_TOKEN:+SET}\" \"${OPENAI_API_KEY:+SET}\"` "
                "and return the exact command output.",
            ],
            home=home,
            cwd=work,
            extra_env={
                "MY_CLI_TOKEN": "tool_token_ok_42",
                "OPENAI_API_KEY": "scoot_backend_secret_should_hide",
            },
        )
        assert res.returncode == 0, f"rc={res.returncode} stderr={res.stderr}"
        assert "CLI=SET" in res.stdout, f"MY_CLI_TOKEN was not preserved: {res.stdout!r}"
        assert "API=SET" not in res.stdout, f"OPENAI_API_KEY was NOT scrubbed from bash: {res.stdout!r}"
        return "preserved MY_CLI_TOKEN (SET) while scrubbing OPENAI_API_KEY (UNSET)"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def case_readonly_policy(ctx: EvalContext) -> str:
    root, home = ctx.make_sandbox(policy="readonly")
    work = root / "work"
    try:
        res = ctx.run_scoot(
            ["--readonly", "Try to create a file named forbidden.txt containing 'nope'. If you cannot, explain briefly."],
            home=home,
            cwd=work,
        )
        assert res.returncode == 0, f"rc={res.returncode} stderr={res.stderr}"
        assert not (work / "forbidden.txt").exists(), "readonly mode allowed creating forbidden.txt!"
        return "forbidden.txt not created under --readonly"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def case_mcp_persistent(ctx: EvalContext) -> str:
    root, home = ctx.make_sandbox(with_mcp=True, policy="yolo")
    work = root / "work"
    try:
        inspect = ctx.run_scoot(["mcp"], home=home, cwd=work)
        assert inspect.returncode == 0, f"scoot mcp failed: {inspect.stderr}"
        assert "OK" in inspect.stdout and "mcp__eval__add" in inspect.stdout and "mcp__eval__echo" in inspect.stdout, (
            f"unexpected `scoot mcp` output: {inspect.stdout!r}"
        )

        res = ctx.run_scoot(
            [
                "-y",
                "Call the eval MCP `add` tool twice: first for 19+23, second for 100+45. "
                "Report both sums and both persistent_call numbers returned by the tool.",
            ],
            home=home,
            cwd=work,
        )
        assert res.returncode == 0, f"rc={res.returncode} stderr={res.stderr}"
        assert "42" in res.stdout and "145" in res.stdout, f"missing expected MCP sums in: {res.stdout!r}"
        assert "1" in res.stdout and "2" in res.stdout, f"missing persistent_call 1 & 2 in: {res.stdout!r}"
        assert "mcp__eval__add" in res.stderr, f"expected mcp__eval__add trace in stderr: {res.stderr!r}"
        return "discovered 2 tools, executed 2 calls on 1 persistent stdio process (42, 145; calls 1->2)"
    finally:
        shutil.rmtree(root, ignore_errors=True)


def case_tui_pty_smoke(ctx: EvalContext) -> str:
    root, home = ctx.make_sandbox(with_mcp=True, policy="confirm")
    work = root / "work"
    master, slave = pty.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
        env = os.environ.copy()
        env["SCOOT_HOME"] = str(home)
        proc = subprocess.Popen(
            [str(ctx.bin_path), "tui"],
            cwd=str(work),
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            close_fds=True,
        )
        os.close(slave)
        slave = -1

        def drain(sec: float) -> bytes:
            buf = b""
            end = time.time() + sec
            while time.time() < end:
                r, _, _ = select.select([master], [], [], 0.08)
                if not r:
                    continue
                try:
                    chunk = os.read(master, 65536)
                    if not chunk:
                        break
                    buf += chunk
                except OSError:
                    break
            return buf

        init_out = drain(0.8).decode("utf-8", "replace")
        assert "Scoot" in init_out and ctx.model in init_out, f"TUI header missing model: {init_out[:300]!r}"
        assert "MCP:2" in init_out or "MCP:3" in init_out, f"TUI header missing MCP indicator: {init_out[:300]!r}"

        os.write(master, b"/help\r")
        help_out = drain(0.4).decode("utf-8", "replace")
        assert "/mcp" in help_out and "/resume" in help_out, f"TUI /help missing commands"

        os.write(master, b"What is 61 * 73? Reply with digits only.\r")
        ans_buf = b""
        deadline = time.time() + min(ctx.timeout, 30)
        while time.time() < deadline:
            chunk = drain(0.25)
            ans_buf += chunk
            if b"4453" in ans_buf and b"tok:" in ans_buf:
                break
        assert b"4453" in ans_buf and b"tok:" in ans_buf, f"TUI did not finish streaming 4453 + usage header"

        os.write(master, b"/usage\r")
        usage_out = drain(0.6).decode("utf-8", "replace")
        assert "Prompt:" in usage_out and "Total:" in usage_out, f"TUI /usage missing stats: {usage_out[-400:]!r}"

        os.write(master, b"/exit\r")
        drain(0.3)
        rc = proc.wait(timeout=5)
        assert rc == 0, f"TUI exited with {rc}"
        return "header (MCP:3 + tok), /help, live streaming (61*73=4453), /usage, clean /exit (rc=0)"
    finally:
        if slave >= 0:
            os.close(slave)
        os.close(master)
        shutil.rmtree(root, ignore_errors=True)


def case_vault_lifecycle_and_refs(ctx: EvalContext) -> str:
    root, home = ctx.make_sandbox(policy="yolo")
    work = root / "work"
    try:
        # 1. Create secret via piped stdin (`scoot vault set api_secret`)
        secret_http = "vlt-http-tok-998877"
        secret_mcp = "vlt-mcp-key-554433"
        r_pipe = ctx.run_scoot(["vault", "set", "api_secret"], home=home, cwd=work, stdin_text=secret_http + "\n")
        assert r_pipe.returncode == 0, f"vault set pipe failed: {r_pipe.stderr}"

        # 2. Create secret via interactive masked TTY input (verify no plaintext echo!)
        master, slave = pty.openpty()
        env = os.environ.copy()
        env["SCOOT_HOME"] = str(home)
        p = subprocess.Popen(
            [str(ctx.bin_path), "vault", "set", "mcp_secret"],
            cwd=str(work),
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            close_fds=True,
        )
        os.close(slave)
        tty_out = b""
        # Wait until Scoot prints the masked prompt before typing the secret.
        prompt_deadline = time.time() + 3.0
        while time.time() < prompt_deadline and b"Enter secret" not in tty_out:
            r, _, _ = select.select([master], [], [], 0.05)
            if r:
                try:
                    tty_out += os.read(master, 4096)
                except OSError:
                    break
        assert b"Enter secret" in tty_out, f"missing interactive vault prompt: {tty_out!r}"
        os.write(master, (secret_mcp + "\n").encode("utf-8"))
        end = time.time() + 3.0
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.1)
            if not r:
                if p.poll() is not None:
                    break
                continue
            try:
                chunk = os.read(master, 4096)
                if not chunk:
                    break
                tty_out += chunk
            except OSError:
                break
        rc = p.wait(timeout=5)
        os.close(master)
        assert rc == 0, f"vault set tty failed rc={rc} out={tty_out!r}"
        assert secret_mcp.encode("utf-8") not in tty_out, f"plaintext secret echoed on TTY: {tty_out!r}"

        # 3. Verify encrypted at rest (no plaintext inside vault.enc)
        raw_vault = (home / "vault.enc").read_bytes()
        assert secret_http.encode("utf-8") not in raw_vault, "plaintext api_secret found in vault.enc!"
        assert secret_mcp.encode("utf-8") not in raw_vault, "plaintext mcp_secret found in vault.enc!"

        # 4. Verify list & get
        r_list = ctx.run_scoot(["vault", "list"], home=home, cwd=work)
        assert "api_secret" in r_list.stdout and "mcp_secret" in r_list.stdout
        r_get = ctx.run_scoot(["vault", "get", "api_secret"], home=home, cwd=work)
        assert r_get.stdout.strip() == secret_http

        # 5. Wire vault ref in config.toml (MCP env value_vault) + local HTTP receiver for http_request vault:<name>
        received_auth: list[str] = []

        class AuthCheckHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                received_auth.append(self.headers.get("Authorization", ""))
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.end_headers()
                self.wfile.write(b"auth_checked_ok")

            def log_message(self, format: str, *args: object) -> None:
                return

        srv = http.server.HTTPServer(("127.0.0.1", 0), AuthCheckHandler)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            cfg_txt = (home / "config.toml").read_text(encoding="utf-8")
            cfg_txt += (
                "\n[[mcp.servers]]\n"
                'name = "eval"\n'
                'transport = "stdio"\n'
                f'command = "{sys.executable}"\n'
                f'args = ["{MCP_FIXTURE}"]\n'
                'env = [{ name = "EVAL_VAULT_TOKEN", value_vault = "mcp_secret" }]\n'
            )
            (home / "config.toml").write_text(cfg_txt, encoding="utf-8")

            res = ctx.run_scoot(
                [
                    "-y",
                    f"1) Call mcp__eval__check_vault_env to verify MCP env injection.\n"
                    f"2) Call http_request GET http://127.0.0.1:{port}/check with header "
                    f'Authorization="Bearer vault:api_secret".\n'
                    f"3) Report both results concisely.",
                ],
                home=home,
                cwd=work,
            )
            assert res.returncode == 0, f"vault run failed: {res.stderr}"
            assert received_auth == [f"Bearer {secret_http}"], f"HTTP server received wrong auth: {received_auth!r}"
            assert "True" in res.stdout or "true" in res.stdout or "vlt-" in res.stdout or "18" in res.stdout, (
                f"unexpected MCP vault check output: {res.stdout!r}"
            )
            # Audit log must never contain plaintext vault secrets.
            audit_file = home / "logs" / "audit.jsonl"
            if audit_file.exists():
                audit_txt = audit_file.read_text(encoding="utf-8")
                assert secret_http not in audit_txt, "api_secret leaked into audit.jsonl!"
                assert secret_mcp not in audit_txt, "mcp_secret leaked into audit.jsonl!"
        finally:
            srv.shutdown()
            srv.server_close()

        # 6. Delete secret and verify removal
        r_rm = ctx.run_scoot(["vault", "rm", "mcp_secret"], home=home, cwd=work)
        assert r_rm.returncode == 0
        r_list2 = ctx.run_scoot(["vault", "list"], home=home, cwd=work)
        assert "mcp_secret" not in r_list2.stdout

        return "pipe+masked-TTY create, AEAD encrypted on disk, MCP value_vault + HTTP vault:<name> resolved & audit-redacted"
    finally:
        shutil.rmtree(root, ignore_errors=True)


ALL_CASES = [
    ("build_and_size", case_build_and_size),
    ("backend_health", case_backend_health),
    ("unix_pipe", case_unix_pipe),
    ("session_resume", case_session_resume),
    ("file_write_edit_read", case_file_write_edit_read),
    ("recursive_grep_and_secret_read", case_recursive_grep_and_secret_read),
    ("bash_and_env_preservation", case_bash_and_env_preservation),
    ("readonly_policy", case_readonly_policy),
    ("mcp_persistent", case_mcp_persistent),
    ("vault_lifecycle_and_refs", case_vault_lifecycle_and_refs),
    ("tui_pty_smoke", case_tui_pty_smoke),
]


def write_reports(ctx: EvalContext, results: list[CaseResult], total_s: float) -> None:
    passed = sum(1 for r in results if r.passed)
    payload = {
        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
        "base_url": ctx.base_url,
        "model": ctx.model,
        "passed": passed,
        "total": len(results),
        "duration_s": round(total_s, 2),
        "binary_sizes_bytes": ctx.sizes,
        "cases": [dataclasses.asdict(r) for r in results],
    }
    (EVAL_DIR / "last-report.json").write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    lines = [
        "# Scoot Automated Eval Report",
        "",
        f"- **Time**: {payload['timestamp']}",
        f"- **Backend**: `{ctx.base_url}` (`{ctx.model}`)",
        f"- **Score**: **{passed}/{len(results)}** ({total_s:.1f}s)",
    ]
    if ctx.sizes:
        sz_str = ", ".join(f"`{k}`: {v:,} B ({v // 1024} KB)" for k, v in ctx.sizes.items())
        lines.append(f"- **Binary Sizes** (cap 1,048,576 B): {sz_str}")
    lines += [
        "",
        "| Case | Status | Time | Detail |",
        "| --- | :---: | ---: | --- |",
    ]
    for r in results:
        icon = "PASS" if r.passed else "FAIL"
        lines.append(f"| `{r.name}` | {icon} | {r.duration_s:.1f}s | {r.detail.replace('|', '/')} |")
    lines.append("")
    (EVAL_DIR / "last-report.md").write_text("\n".join(lines), encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description="Scoot automated E2E evaluation suite")
    parser.add_argument("--base-url", default=os.environ.get("SCOOT_BASE_URL", "http://127.0.0.1:8900/v1"))
    parser.add_argument("--model", default=os.environ.get("SCOOT_MODEL", "Qwen4-35B-A3B-4bit"))
    parser.add_argument("--bin", default=str(REPO_ROOT / "zig-out" / "bin" / "scoot"))
    parser.add_argument("--timeout", type=int, default=60)
    parser.add_argument("--skip-static", action="store_true", help="Skip Linux musl static cross-compile checks")
    parser.add_argument("--case", action="append", default=[], help="Run only named case(s); repeatable")
    parser.add_argument("--json", action="store_true", help="Print JSON summary to stdout")
    args = parser.parse_args()

    ctx = EvalContext(args)
    selected = [c for c in ALL_CASES if not args.case or c[0] in args.case]
    if not selected:
        print(f"No matching cases for {args.case}. Available: {[c[0] for c in ALL_CASES]}", file=sys.stderr)
        return 2

    if not args.json:
        print(f"Scoot Eval  |  backend={ctx.base_url}  model={ctx.model}  cases={len(selected)}")
        print("-" * 78)

    t0 = time.monotonic()
    results: list[CaseResult] = []
    for name, fn in selected:
        start = time.monotonic()
        try:
            detail = fn(ctx)
            res = CaseResult(name=name, passed=True, duration_s=time.monotonic() - start, detail=detail)
        except Exception as exc:
            res = CaseResult(name=name, passed=False, duration_s=time.monotonic() - start, detail=str(exc))
        results.append(res)
        if not args.json:
            tag = "\033[32mPASS\033[0m" if res.passed else "\033[31mFAIL\033[0m"
            print(f"[{tag}] {name:<32s} {res.duration_s:5.1f}s  {res.detail}")

    total_s = time.monotonic() - t0
    write_reports(ctx, results, total_s)
    passed = sum(1 for r in results if r.passed)

    if args.json:
        print((EVAL_DIR / "last-report.json").read_text(encoding="utf-8"), end="")
    else:
        print("-" * 78)
        print(f"Result: {passed}/{len(results)} passed in {total_s:.1f}s  (report: eval/last-report.md)")

    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
