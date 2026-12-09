//! Scoot CLI entrypoint: TUI, one-shot/piped Unix CLI, MCP inspection,
//! sessions/resume, skills, schedule/daemon, and stdio serve.
const std = @import("std");
const Io = std.Io;
const scoot = @import("scoot");

var daemon_stop_requested = std.atomic.Value(bool).init(false);

const usage =
    \\Scoot - fast, static local AI agent CLI & TUI
    \\
    \\Usage:
    \\  scoot [options] [prompt...]        run one-shot (or launch TUI if no prompt)
    \\  cat file | scoot [prompt...]       pipe stdin as context into a one-shot run
    \\  scoot [options] <command>
    \\
    \\Commands:
    \\  tui                     launch interactive full-screen TUI (default in TTY)
    \\  repl                    launch plain line-mode REPL
    \\  mcp                     connect to configured MCP servers and list discovered tools
    \\  models                  list configured [[models]] profiles and active model
    \\  vault [list|set|get|rm] manage encrypted local secrets (reference as vault:<name>)
    \\  skills                  list discovered local skills
    \\  sessions [list]         list saved sessions
    \\  session show <id>       print one session transcript as JSONL
    \\  audit show <id>         print audit events for one session as JSONL
    \\  config                  print resolved config
    \\  doctor                  check config, paths, token source, and skills
    \\  setup                   interactively create ~/.scoot/config.toml
    \\  schedule [list|run]     list or run scheduled jobs
    \\  daemon [run|status|stop] foreground scheduler daemon
    \\  serve                   stdio NDJSON app-server protocol
    \\
    \\Options:
    \\  -e, --eval <prompt>     explicit one-shot prompt
    \\  -c, --continue          resume the most recent session
    \\  --resume <id>           resume a specific session id
    \\  -y, --yolo              auto-approve all tool calls (unrestricted mode)
    \\  --readonly              read-only mode (no shell, writes, or network)
    \\  --policy <mode>         confirm | guarded | readonly | yolo | unrestricted
    \\  -m, --model <name>      select configured model profile (name/#) or override model ID
    \\  --base-url <url>        override backend base URL
    \\  --context-window <int>  set model context window size in tokens (e.g. 65536)
    \\  --max-output-tokens <n> set max output tokens per reply (alias: --max-tokens)
    \\  --temperature <float>   override sampling temperature
    \\  --top-p <float>         override nucleus sampling top_p
    \\  --max-tokens <int>      override max_tokens
    \\  --reasoning-effort <v>  set reasoning_effort (low | medium | high | none)
    \\  --no-thinking           disable model thinking (chat_template_kwargs.enable_thinking=false)
    \\  --scoot-home <dir>      override runtime directory (default ~/.scoot)
    \\  --trace                 print reasoning, tool trace, and token usage to stderr
    \\  --usage                 print token usage summary to stderr after one-shot runs
    \\  --no-stream             disable SSE streaming
    \\  --ticks <N>             schedule/daemon exit after N ticks
    \\  -h, --help              show this help
    \\  -v, --version           show version
    \\
;

const VaultAction = union(enum) {
    list,
    set: struct { name: []const u8, value: ?[]const u8 = null },
    get: []const u8,
    rm: []const u8,
};

const Command = union(enum) {
    auto,
    tui,
    repl,
    mcp,
    models,
    vault: VaultAction,
    skills,
    sessions_list,
    session_show: []const u8,
    audit_show: []const u8,
    config,
    doctor,
    setup,
    schedule: []const u8,
    daemon: []const u8,
    serve,
};

const CliOpts = struct {
    cmd: Command = .auto,
    prompt: ?[]const u8 = null,
    continue_last: bool = false,
    resume_id: ?[]const u8 = null,
    policy_override: ?[]const u8 = null,
    model_override: ?[]const u8 = null,
    base_url_override: ?[]const u8 = null,
    context_window_override: ?u32 = null,
    temperature_override: ?f64 = null,
    top_p_override: ?f64 = null,
    max_tokens_override: ?u32 = null,
    reasoning_effort_override: ?[]const u8 = null,
    no_thinking: bool = false,
    scoot_home: ?[]const u8 = null,
    trace: bool = false,
    show_usage: bool = false,
    stream: bool = true,
    daemon_json: bool = false,
    ticks: usize = 0,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    var stderr_buf: [8192]u8 = undefined;
    var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
    const err_out = &stderr_writer.interface;
    defer err_out.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);
    const opts = parseArgs(arena, out, args) catch |err| switch (err) {
        error.ExitZero => return,
        error.ExitUsage => die(out, 2),
        else => return err,
    };

    const dirs = if (opts.scoot_home) |home|
        try scoot.paths.Paths.fromHome(arena, home)
    else
        scoot.paths.Paths.resolve(arena, env) catch |err| switch (err) {
            error.NoHomeDir => {
                try err_out.writeAll("error: cannot determine home directory (set HOME or SCOOT_HOME)\n");
                die(err_out, 1);
            },
            else => return err,
        };

    if (opts.cmd == .setup) {
        try runSetup(out, arena, io, dirs.home);
        return;
    }

    var load_report: scoot.config.LoadReport = .{};
    var cfg = scoot.config.Config.loadFromDirs(arena, io, dirs, &load_report) catch |err| switch (err) {
        error.InvalidConfig => {
            if (load_report.toml_diag) |d| {
                try err_out.print("error: invalid TOML in {s}:{d}:{d}\n", .{ dirs.config_toml_file, d.line, d.col });
            } else {
                try err_out.print("error: invalid config file ({s})\n", .{dirs.config_toml_file});
            }
            die(err_out, 1);
        },
        else => return err,
    };
    try cfg.applyEnvOverrides(arena, env);
    if (opts.model_override) |m| _ = cfg.applyModelChoice(m);
    if (opts.base_url_override) |u| cfg.backend.base_url = u;
    if (opts.context_window_override) |cw| {
        cfg.backend.context_window = cw;
        cfg.backend.context_length = null;
    }
    if (opts.temperature_override) |t| cfg.backend.temperature = t;
    if (opts.top_p_override) |tp| cfg.backend.top_p = tp;
    if (opts.max_tokens_override) |mt| {
        cfg.backend.max_output_tokens = mt;
        cfg.backend.max_tokens = null;
    }
    if (opts.reasoning_effort_override) |re| cfg.backend.reasoning_effort = re;
    if (opts.no_thinking) cfg.backend.enable_thinking = false;
    if (opts.policy_override) |p| cfg.tools.policy = p;

    try cfg.dirs.ensure(io);

    switch (opts.cmd) {
        .config => {
            try out.print("home:     {s}\n", .{cfg.dirs.home});
            try out.print("config:   {s}\n", .{cfg.active_config_file});
            try out.print("base_url: {s}\n", .{cfg.backend.base_url});
            if (cfg.active_model_profile) |ap| {
                try out.print("model:    {s} (profile: {s})\n", .{ cfg.backend.model, ap });
            } else {
                try out.print("model:    {s}\n", .{cfg.backend.model});
            }
            try out.print("models:   {d} profile(s)\n", .{cfg.models.len});
            const mp = cfg.backend.modelParams();
            if (mp.hasAny()) {
                try out.writeAll("params:   ");
                try mp.writeSummary(out);
                try out.writeByte('\n');
            }
            try out.print("policy:   {s}\n", .{cfg.tools.policy});
            try out.print("mcp:      {d} server(s)\n", .{cfg.mcp.servers.len});
            return;
        },
        .models => {
            try printModels(out, cfg);
            return;
        },
        .doctor => {
            try runDoctor(out, arena, io, env, cfg);
            return;
        },
        .skills => {
            try printSkills(out, arena, io, cfg);
            return;
        },
        .mcp => {
            try runMcpInspect(out, gpa, arena, io, env, cfg);
            return;
        },
        .vault => |vact| {
            try runVaultCmd(out, err_out, arena, io, env, cfg, vact);
            return;
        },
        .sessions_list => {
            const list = try scoot.session.list(arena, io, cfg.dirs.sessions_dir);
            try out.print("Sessions ({d}):\n", .{list.len});
            for (list) |s| {
                try out.print("  {s}  msgs={d}  {s}\n", .{ s.id, s.message_count, s.first_user_summary });
            }
            return;
        },
        .session_show => |id| {
            const loaded = scoot.session.loadById(arena, io, cfg.dirs.sessions_dir, id) catch |err| {
                try err_out.print("error: cannot load session '{s}': {s}\n", .{ id, @errorName(err) });
                die(err_out, 1);
            };
            try scoot.session.writeMessagesJsonl(out, loaded.messages);
            return;
        },
        .audit_show => |id| {
            const events = try scoot.audit.querySession(arena, io, cfg.dirs.logs_dir, id);
            for (events) |ev| try scoot.audit.writeEventJsonl(out, ev);
            return;
        },
        .schedule => |action| {
            try runScheduleCmd(out, gpa, arena, io, env, cfg, action, opts.ticks);
            return;
        },
        .daemon => |action| {
            try runDaemonCmd(out, gpa, arena, io, env, cfg, action, opts.ticks, opts.daemon_json);
            return;
        },
        .serve => {
            try runServe(out, err_out, gpa, io, env, cfg, opts.scoot_home);
            return;
        },
        .tui => {
            try runInteractiveTui(gpa, arena, io, env, &cfg, opts);
            return;
        },
        .repl => {
            try runLineRepl(out, err_out, gpa, arena, io, env, &cfg, opts);
            return;
        },
        .auto => {},
        .setup => unreachable,
    }

    // Auto mode: detect piped stdin and/or positional prompt.
    const stdin_is_tty = Io.File.stdin().isTty(io) catch true;
    const stdout_is_tty = Io.File.stdout().isTty(io) catch true;

    var piped_stdin: ?[]const u8 = null;
    if (!stdin_is_tty) {
        const raw_in = readAllStdin(arena, io) catch "";
        const trimmed = std.mem.trim(u8, raw_in, " \t\r\n");
        if (trimmed.len > 0) piped_stdin = trimmed;
    }

    if (opts.prompt != null or piped_stdin != null) {
        const goal = try combinePromptAndStdin(arena, opts.prompt, piped_stdin);
        try runOneShot(out, err_out, gpa, arena, io, env, cfg, opts, goal, stdout_is_tty);
        return;
    }

    if (stdin_is_tty and stdout_is_tty) {
        try runInteractiveTui(gpa, arena, io, env, &cfg, opts);
    } else {
        try runLineRepl(out, err_out, gpa, arena, io, env, &cfg, opts);
    }
}

fn parseArgs(arena: std.mem.Allocator, out: *Io.Writer, args: []const []const u8) !CliOpts {
    var opts: CliOpts = .{};
    var positional: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(arg, "-h") or eql(arg, "--help")) {
            try out.writeAll(usage);
            return error.ExitZero;
        } else if (eql(arg, "-v") or eql(arg, "--version")) {
            try out.print("scoot {s}\n", .{scoot.version});
            return error.ExitZero;
        } else if (eql(arg, "-e") or eql(arg, "--eval")) {
            i += 1;
            if (i >= args.len) {
                try out.writeAll("error: -e/--eval requires a prompt\n");
                return error.ExitUsage;
            }
            opts.prompt = args[i];
        } else if (eql(arg, "-c") or eql(arg, "--continue")) {
            opts.continue_last = true;
        } else if (eql(arg, "--resume")) {
            i += 1;
            if (i >= args.len) {
                try out.writeAll("error: --resume requires a session id\n");
                return error.ExitUsage;
            }
            opts.resume_id = args[i];
        } else if (eql(arg, "-y") or eql(arg, "--yolo")) {
            opts.policy_override = "unrestricted";
        } else if (eql(arg, "--readonly")) {
            opts.policy_override = "readonly";
        } else if (eql(arg, "--policy")) {
            i += 1;
            if (i >= args.len) return error.ExitUsage;
            opts.policy_override = args[i];
        } else if (eql(arg, "-m") or eql(arg, "--model")) {
            i += 1;
            if (i >= args.len) return error.ExitUsage;
            opts.model_override = args[i];
        } else if (eql(arg, "--base-url")) {
            i += 1;
            if (i >= args.len) return error.ExitUsage;
            opts.base_url_override = args[i];
        } else if (eql(arg, "--context-window") or eql(arg, "--context-length")) {
            i += 1;
            if (i >= args.len) return error.ExitUsage;
            opts.context_window_override = std.fmt.parseInt(u32, args[i], 10) catch return error.ExitUsage;
        } else if (eql(arg, "--max-output-tokens") or eql(arg, "--max-tokens")) {
            i += 1;
            if (i >= args.len) return error.ExitUsage;
            opts.max_tokens_override = std.fmt.parseInt(u32, args[i], 10) catch return error.ExitUsage;
        } else if (eql(arg, "--temperature")) {
            i += 1;
            if (i >= args.len) return error.ExitUsage;
            opts.temperature_override = std.fmt.parseFloat(f64, args[i]) catch return error.ExitUsage;
        } else if (eql(arg, "--top-p")) {
            i += 1;
            if (i >= args.len) return error.ExitUsage;
            opts.top_p_override = std.fmt.parseFloat(f64, args[i]) catch return error.ExitUsage;
        } else if (eql(arg, "--reasoning-effort")) {
            i += 1;
            if (i >= args.len) return error.ExitUsage;
            opts.reasoning_effort_override = args[i];
        } else if (eql(arg, "--no-thinking")) {
            opts.no_thinking = true;
        } else if (eql(arg, "--scoot-home")) {
            i += 1;
            if (i >= args.len) return error.ExitUsage;
            opts.scoot_home = args[i];
        } else if (eql(arg, "--trace")) {
            opts.trace = true;
        } else if (eql(arg, "--usage")) {
            opts.show_usage = true;
        } else if (eql(arg, "--no-stream")) {
            opts.stream = false;
        } else if (eql(arg, "--json")) {
            opts.daemon_json = true;
        } else if (eql(arg, "--ticks")) {
            i += 1;
            if (i >= args.len) return error.ExitUsage;
            opts.ticks = std.fmt.parseInt(usize, args[i], 10) catch return error.ExitUsage;
        } else if (positional.items.len == 0 and opts.cmd == .auto and opts.prompt == null) {
            if (eql(arg, "tui")) {
                opts.cmd = .tui;
            } else if (eql(arg, "repl")) {
                opts.cmd = .repl;
            } else if (eql(arg, "mcp")) {
                opts.cmd = .mcp;
            } else if (eql(arg, "models")) {
                opts.cmd = .models;
            } else if (eql(arg, "vault")) {
                if (i + 1 >= args.len or std.mem.startsWith(u8, args[i + 1], "-")) {
                    opts.cmd = .{ .vault = .list };
                } else {
                    i += 1;
                    const sub = args[i];
                    if (eql(sub, "list") or eql(sub, "ls")) {
                        opts.cmd = .{ .vault = .list };
                    } else if (eql(sub, "set") or eql(sub, "add")) {
                        if (i + 1 >= args.len) {
                            try out.writeAll("error: usage: scoot vault set <name> [value]\n");
                            return error.ExitUsage;
                        }
                        i += 1;
                        const name = args[i];
                        var val: ?[]const u8 = null;
                        if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                            i += 1;
                            val = args[i];
                        }
                        opts.cmd = .{ .vault = .{ .set = .{ .name = name, .value = val } } };
                    } else if (eql(sub, "get")) {
                        if (i + 1 >= args.len) {
                            try out.writeAll("error: usage: scoot vault get <name>\n");
                            return error.ExitUsage;
                        }
                        i += 1;
                        opts.cmd = .{ .vault = .{ .get = args[i] } };
                    } else if (eql(sub, "rm") or eql(sub, "delete")) {
                        if (i + 1 >= args.len) {
                            try out.writeAll("error: usage: scoot vault rm <name>\n");
                            return error.ExitUsage;
                        }
                        i += 1;
                        opts.cmd = .{ .vault = .{ .rm = args[i] } };
                    } else {
                        try out.print("error: unknown vault subcommand '{s}' (list | set | get | rm)\n", .{sub});
                        return error.ExitUsage;
                    }
                }
            } else if (eql(arg, "skills")) {
                opts.cmd = .skills;
            } else if (eql(arg, "config")) {
                opts.cmd = .config;
            } else if (eql(arg, "doctor")) {
                opts.cmd = .doctor;
            } else if (eql(arg, "setup")) {
                opts.cmd = .setup;
            } else if (eql(arg, "serve")) {
                opts.cmd = .serve;
            } else if (eql(arg, "sessions")) {
                if (i + 1 < args.len and eql(args[i + 1], "list")) i += 1;
                opts.cmd = .sessions_list;
            } else if (eql(arg, "session")) {
                if (i + 2 >= args.len or !eql(args[i + 1], "show")) {
                    try out.writeAll("error: usage: scoot session show <id>\n");
                    return error.ExitUsage;
                }
                i += 2;
                opts.cmd = .{ .session_show = args[i] };
            } else if (eql(arg, "audit")) {
                if (i + 2 >= args.len or !eql(args[i + 1], "show")) {
                    try out.writeAll("error: usage: scoot audit show <id>\n");
                    return error.ExitUsage;
                }
                i += 2;
                opts.cmd = .{ .audit_show = args[i] };
            } else if (eql(arg, "schedule")) {
                const sub = if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) blk: {
                    i += 1;
                    break :blk args[i];
                } else "list";
                opts.cmd = .{ .schedule = sub };
            } else if (eql(arg, "daemon")) {
                const sub = if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) blk: {
                    i += 1;
                    break :blk args[i];
                } else "status";
                opts.cmd = .{ .daemon = sub };
            } else if (std.mem.startsWith(u8, arg, "-")) {
                try out.print("error: unknown option '{s}'\n", .{arg});
                return error.ExitUsage;
            } else {
                try positional.append(arena, arg);
            }
        } else {
            try positional.append(arena, arg);
        }
    }
    if (opts.prompt == null and positional.items.len > 0) {
        opts.prompt = try std.mem.join(arena, " ", positional.items);
    }
    return opts;
}

const PreparedRun = struct {
    client: scoot.llm.Client,
    vault: *scoot.vault.Vault,
    mcp_mgr: scoot.tools.mcp.Manager,
    sess: scoot.session.Session,
    skills: []const scoot.agent.SkillRef,
    audit_sink: AuditSink = .{},
};

fn prepareSession(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: scoot.config.Config,
    opts: CliOpts,
    prefix: []const u8,
) !PreparedRun {
    const v_ptr = try arena.create(scoot.vault.Vault);
    v_ptr.* = cfg.loadVault(arena, io, env) catch .{};

    const token = if (cfg.resolveTokenWithVault(arena, io, env, v_ptr)) |s|
        s.value
    else |err| switch (err) {
        error.NoApiKey => "",
        else => return err,
    };

    var client = scoot.llm.Client.init(io, cfg.backend.base_url, cfg.backend.model, token);
    client.ca_file = cfg.backend.ca_file;
    client.timeout_ms = cfg.backend.timeout_ms;
    client.params = cfg.backend.modelParams();
    client.extra_body = cfg.backend.extra_body;

    var mcp_mgr = scoot.tools.mcp.Manager.init(gpa, io, .{
        .timeout_ms = cfg.tools.timeout_ms,
        .ca_file = cfg.backend.ca_file,
        .env = env,
        .vault = v_ptr,
    });
    try mcp_mgr.connectAll(cfg.mcp.servers);

    var sess_id: []const u8 = undefined;
    var loaded_msgs: ?[]scoot.llm.Message = null;
    if (opts.resume_id) |rid| {
        const loaded = try scoot.session.loadById(arena, io, cfg.dirs.sessions_dir, rid);
        sess_id = try gpa.dupe(u8, loaded.id);
        loaded_msgs = loaded.messages;
    } else if (opts.continue_last) {
        if (try scoot.session.latestSessionId(arena, io, cfg.dirs.sessions_dir)) |latest| {
            const loaded = try scoot.session.loadById(arena, io, cfg.dirs.sessions_dir, latest);
            sess_id = try gpa.dupe(u8, loaded.id);
            loaded_msgs = loaded.messages;
        } else {
            sess_id = try newSessionId(gpa, io, prefix);
        }
    } else {
        sess_id = try newSessionId(gpa, io, prefix);
    }

    var sess = scoot.session.Session.init(sess_id);
    var skill_refs: []const scoot.agent.SkillRef = &.{};
    if (loaded_msgs) |msgs| {
        for (msgs) |m| try sess.appendMessage(gpa, m);
        skill_refs = discoverSkillsOnly(arena, io, cfg);
    } else {
        try sess.append(gpa, .system, scoot.agent.system_prompt);
        skill_refs = injectSkills(gpa, arena, io, cfg, &sess);
        if (v_ptr.count() > 0) {
            if (v_ptr.formatContextManifest(arena)) |vm| {
                if (vm.len > 0) try sess.append(gpa, .system, vm);
            } else |_| {}
        }
    }

    return .{
        .client = client,
        .vault = v_ptr,
        .mcp_mgr = mcp_mgr,
        .sess = sess,
        .skills = skill_refs,
    };
}

fn buildAgent(
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: scoot.config.Config,
    prep: *PreparedRun,
    policy_mode: scoot.policy.Mode,
    stream: bool,
) !scoot.agent.Agent {
    var ag = scoot.agent.Agent.initClient(&prep.client);
    ag.max_turns = cfg.agent.max_turns;
    ag.tool_timeout_ms = cfg.tools.timeout_ms;
    ag.policy_mode = policy_mode;
    ag.ca_file = cfg.backend.ca_file;
    ag.env = env;
    ag.secret_env_names = try cfg.secretEnvNames(arena);
    ag.secret_paths = try cfg.secretPaths(arena);
    ag.redact_secret_values = try cfg.redactSecretValues(arena, prep.client.api_key, prep.vault);
    ag.context_budget_bytes = cfg.agent.context_budget_bytes;
    ag.syncModelParams(prep.client.params);
    ag.compactor = cfg.resolveCompressor();
    ag.confine_writes = cfg.tools.confine_writes;
    ag.block_internal_http = cfg.tools.block_internal_http;
    ag.skills = prep.skills;
    ag.mcp = &prep.mcp_mgr;
    ag.vault = prep.vault;
    ag.stream = stream;
    if (cfg.audit.to_file) {
        prep.audit_sink.open(arena, io, cfg.dirs.logs_dir, cfg.audit.max_retained_generations);
        prep.audit_sink.setContext(prep.sess.id);
        ag.audit = prep.audit_sink.loggerPtr();
    }
    return ag;
}

const OneShotPrinter = struct {
    out: *Io.Writer,
    err_out: *Io.Writer,
    trace: bool,
    stream_to_stdout: bool,
    printed_content: bool = false,

    fn emit(raw: *anyopaque, ev: scoot.agent.Event) void {
        const self: *OneShotPrinter = @ptrCast(@alignCast(raw));
        switch (ev) {
            .thinking => |t| {
                if (self.trace) {
                    self.err_out.print("\x1b[90m[turn {d}] thinking...\x1b[0m\n", .{t.turn}) catch {};
                    self.err_out.flush() catch {};
                }
            },
            .reasoning_delta => |d| {
                if (self.trace) {
                    self.err_out.writeAll(d.chunk) catch {};
                    self.err_out.flush() catch {};
                }
            },
            .content_delta => |d| {
                if (self.stream_to_stdout) {
                    self.out.writeAll(d.chunk) catch {};
                    self.out.flush() catch {};
                    self.printed_content = true;
                }
            },
            .tool_start => |t| {
                if (self.printed_content) {
                    self.out.writeByte('\n') catch {};
                    self.out.flush() catch {};
                    self.printed_content = false;
                }
                self.err_out.print("\x1b[33m⚙ {s}\x1b[0m \x1b[90m{s}\x1b[0m\n", .{ t.name, clipPreview(t.arguments, 120) }) catch {};
                self.err_out.flush() catch {};
            },
            .tool_result => |r| {
                if (self.trace or r.denied) {
                    const color = if (r.denied) "\x1b[31m" else "\x1b[90m";
                    self.err_out.print("{s}  ↳ {s}\x1b[0m\n", .{ color, clipPreview(r.output, 160) }) catch {};
                    self.err_out.flush() catch {};
                }
            },
            .final => {},
            .usage => {},
            .compacted => |c| {
                if (self.trace) {
                    self.err_out.print("\x1b[90m[compacted to {d} bytes]\x1b[0m\n", .{c.used_bytes}) catch {};
                    self.err_out.flush() catch {};
                }
            },
        }
    }
};

fn runOneShot(
    out: *Io.Writer,
    err_out: *Io.Writer,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: scoot.config.Config,
    opts: CliOpts,
    goal: []const u8,
    stdout_is_tty: bool,
) !void {
    var prep = try prepareSession(gpa, arena, io, env, cfg, opts, "cli");
    defer {
        prep.audit_sink.close(io);
        prep.mcp_mgr.deinit();
        prep.sess.deinit(gpa);
        gpa.free(prep.sess.id);
    }

    // In one-shot non-TTY / scripted runs, default `confirm` downgrades to `guarded`
    // unless user passed --readonly or --yolo.
    var mode = scoot.policy.Mode.fromString(cfg.tools.policy);
    if (mode == .confirm and !stdout_is_tty) mode = .guarded;

    var ag = try buildAgent(arena, io, env, cfg, &prep, mode, opts.stream);
    var printer = OneShotPrinter{
        .out = out,
        .err_out = err_out,
        .trace = opts.trace,
        .stream_to_stdout = opts.stream,
    };
    const sink = scoot.agent.EventSink{ .ctx = &printer, .emitFn = OneShotPrinter.emit };
    ag.events = &sink;

    try prep.sess.append(gpa, .user, goal);
    if (ag.audit) |lg| lg.log(.run, goal) catch {};

    const reply = ag.run(gpa, &prep.sess) catch |err| {
        try err_out.print("error: {s}", .{@errorName(err)});
        if (prep.client.last_error_status != 0) {
            try err_out.print(" (HTTP {d})", .{prep.client.last_error_status});
        }
        const detail = prep.client.lastErrorBody();
        if (detail.len > 0) try err_out.print(": {s}", .{clipPreview(detail, 300)});
        try err_out.writeByte('\n');
        die(err_out, 1);
    };
    defer gpa.free(reply);

    prep.sess.persist(io, cfg.dirs.sessions_dir) catch {};
    if (printer.printed_content) {
        if (reply.len == 0 or reply[reply.len - 1] != '\n') try out.writeByte('\n');
    } else {
        try out.print("{s}\n", .{reply});
    }
    try out.flush();
    if ((opts.show_usage or opts.trace) and ag.usage.has_usage) {
        const u = ag.usage;
        try err_out.print(
            "\x1b[90m[usage] requests={d} prompt={d} (cached={d}) completion={d} (reasoning={d}) total={d} speed={d:.1}tok/s\x1b[0m\n",
            .{ u.requests, u.prompt_tokens, u.cached_tokens, u.completion_tokens, u.reasoning_tokens, u.total_tokens, u.tokens_per_sec },
        );
        try err_out.flush();
    }
}

fn runInteractiveTui(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: *scoot.config.Config,
    opts: CliOpts,
) !void {
    var prep = try prepareSession(gpa, arena, io, env, cfg.*, opts, "tui");
    defer {
        prep.audit_sink.close(io);
        prep.mcp_mgr.deinit();
        prep.sess.deinit(gpa);
        gpa.free(prep.sess.id);
    }

    const mode = scoot.policy.Mode.fromString(cfg.tools.policy);
    var ag = try buildAgent(arena, io, env, cfg.*, &prep, mode, opts.stream);

    var tui_ctx = scoot.tui.Context{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .env = env,
        .cfg = cfg,
        .client = &prep.client,
        .ag = &ag,
        .sess = &prep.sess,
        .vault = prep.vault,
        .sessions_dir = cfg.dirs.sessions_dir,
    };
    try scoot.tui.run(&tui_ctx);
}

fn runLineRepl(
    out: *Io.Writer,
    err_out: *Io.Writer,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: *scoot.config.Config,
    opts: CliOpts,
) !void {
    var prep = try prepareSession(gpa, arena, io, env, cfg.*, opts, "repl");
    defer {
        prep.audit_sink.close(io);
        prep.mcp_mgr.deinit();
        prep.sess.deinit(gpa);
        gpa.free(prep.sess.id);
    }

    const mode = scoot.policy.Mode.fromString(cfg.tools.policy);
    var ag = try buildAgent(arena, io, env, cfg.*, &prep, mode, opts.stream);

    try out.print("Scoot {s} (model={s}, policy={s}, mcp_tools={d})\nType /exit to quit.\n", .{
        scoot.version,
        prep.client.model,
        @tagName(ag.policy_mode),
        prep.mcp_mgr.tools.items.len,
    });
    try out.flush();

    var in_buf: [16 * 1024]u8 = undefined;
    var ir: Io.File.Reader = .init(.stdin(), io, &in_buf);
    while (true) {
        try out.writeAll("\n>>> ");
        try out.flush();
        const raw = (readLine(&ir.interface) catch break) orelse break;
        const line = std.mem.trim(u8, raw, " \t\r\n");
        if (line.len == 0) continue;
        if (eql(line, "/exit") or eql(line, "/quit")) break;
        if (eql(line, "/model") or std.mem.startsWith(u8, line, "/model ")) {
            const arg = if (line.len > "/model".len) std.mem.trim(u8, line["/model".len..], " \t") else "";
            if (arg.len == 0) {
                try printModels(out, cfg.*);
            } else if (cfg.findModelProfile(arg)) |prof| {
                const prev_backend = cfg.backend;
                const prev_active = cfg.active_model_profile;
                cfg.selectModelProfile(prof);
                const tok = cfg.resolveTokenWithVault(arena, io, env, prep.vault) catch |err| switch (err) {
                    error.NoApiKey => scoot.secret.Secret{ .value = "", .source = .inline_value },
                    else => {
                        cfg.backend = prev_backend;
                        cfg.active_model_profile = prev_active;
                        try err_out.print("error: cannot switch to '{s}': {s}\n", .{ prof.effectiveName(), @errorName(err) });
                        try err_out.flush();
                        continue;
                    },
                };
                prep.client.base_url = cfg.backend.base_url;
                prep.client.model = cfg.backend.model;
                prep.client.api_key = tok.value;
                prep.client.timeout_ms = cfg.backend.timeout_ms;
                prep.client.ca_file = cfg.backend.ca_file;
                prep.client.params = cfg.backend.modelParams();
                prep.client.extra_body = cfg.backend.extra_body;
                ag.syncModelParams(prep.client.params);
                ag.redact_secret_values = cfg.redactSecretValues(arena, prep.client.api_key, prep.vault) catch ag.redact_secret_values;
                try out.print("Switched to [{s}] {s} ({s})\n", .{ prof.effectiveName(), prep.client.model, prep.client.base_url });
            } else {
                const owned = try arena.dupe(u8, arg);
                cfg.backend.model = owned;
                cfg.active_model_profile = null;
                prep.client.model = owned;
                try out.print("Switched model to: {s} ({s})\n", .{ owned, prep.client.base_url });
            }
            try out.flush();
            continue;
        }

        try prep.sess.append(gpa, .user, line);
        var printer = OneShotPrinter{
            .out = out,
            .err_out = err_out,
            .trace = opts.trace,
            .stream_to_stdout = opts.stream,
        };
        const sink = scoot.agent.EventSink{ .ctx = &printer, .emitFn = OneShotPrinter.emit };
        ag.events = &sink;

        const reply = ag.run(gpa, &prep.sess) catch |err| {
            try err_out.print("error: {s}\n", .{@errorName(err)});
            try err_out.flush();
            continue;
        };
        defer gpa.free(reply);
        if (printer.printed_content) {
            try out.writeByte('\n');
        } else {
            try out.print("{s}\n", .{reply});
        }
        try out.flush();
        prep.sess.persist(io, cfg.dirs.sessions_dir) catch {};
    }
}

fn runMcpInspect(
    out: *Io.Writer,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: scoot.config.Config,
) !void {
    if (cfg.mcp.servers.len == 0) {
        try out.writeAll("No MCP servers configured. Add [[mcp.servers]] to config.toml.\n");
        return;
    }
    const v_ptr = try arena.create(scoot.vault.Vault);
    v_ptr.* = cfg.loadVault(arena, io, env) catch .{};
    var mgr = scoot.tools.mcp.Manager.init(gpa, io, .{
        .timeout_ms = cfg.tools.timeout_ms,
        .ca_file = cfg.backend.ca_file,
        .env = env,
        .vault = v_ptr,
    });
    defer mgr.deinit();
    try mgr.connectAll(cfg.mcp.servers);

    const stats = try mgr.statuses(arena);
    for (stats) |st| {
        if (st.connected) {
            try out.print("OK   {s} ({s}): {d} tool(s)\n", .{ st.name, st.transport, st.tool_count });
        } else {
            try out.print("FAIL {s} ({s}): {s}\n", .{ st.name, st.transport, st.err_msg orelse "connection failed" });
        }
    }
    for (mgr.tools.items) |t| {
        try out.print("  - {s}: {s}\n", .{ t.qualified_name, clipPreview(t.description, 90) });
    }
}

fn runVaultCmd(
    out: *Io.Writer,
    err_out: *Io.Writer,
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: scoot.config.Config,
    action: VaultAction,
) !void {
    const pass = scoot.vault.passphraseFromEnv(env);
    var v = scoot.vault.Vault.load(arena, io, cfg.dirs.vault_file, cfg.dirs.vault_key_file, pass) catch |err| {
        try err_out.print("error: failed to open vault: {s}\n", .{@errorName(err)});
        die(err_out, 1);
    };

    switch (action) {
        .list => {
            const names = try v.listNames(arena);
            if (names.len == 0) {
                try out.writeAll("Vault is empty. Add one with: scoot vault set <name>\n");
                return;
            }
            for (names) |n| try out.print("{s}\n", .{n});
        },
        .set => |s| {
            if (!scoot.vault.isValidName(s.name)) {
                try err_out.writeAll("error: secret name must be 1-64 chars of [A-Za-z0-9._-]\n");
                die(err_out, 2);
            }
            const value = if (s.value) |literal|
                literal
            else
                readSecretFromStdin(arena, io, err_out, s.name) catch |err| {
                    try err_out.print("error: failed reading secret input: {s}\n", .{@errorName(err)});
                    die(err_out, 1);
                };
            const trimmed = std.mem.trim(u8, value, "\r\n");
            if (trimmed.len == 0) {
                try err_out.writeAll("error: secret value cannot be empty\n");
                die(err_out, 2);
            }
            try v.set(arena, s.name, trimmed);
            try v.save(arena, io, cfg.dirs.vault_file, cfg.dirs.vault_key_file, pass);
            try out.print("Saved secret '{s}' to vault (reference as vault:{s}).\n", .{ s.name, s.name });
        },
        .get => |name| {
            const val = v.get(name) orelse {
                try err_out.print("error: secret '{s}' not found in vault\n", .{name});
                die(err_out, 1);
            };
            try out.print("{s}\n", .{val});
        },
        .rm => |name| {
            if (!v.remove(name)) {
                try err_out.print("error: secret '{s}' not found in vault\n", .{name});
                die(err_out, 1);
            }
            try v.save(arena, io, cfg.dirs.vault_file, cfg.dirs.vault_key_file, pass);
            try out.print("Removed secret '{s}' from vault.\n", .{name});
        },
    }
}

fn readSecretFromStdin(arena: std.mem.Allocator, io: Io, prompt_out: *Io.Writer, name: []const u8) ![]u8 {
    const stdin_file = Io.File.stdin();
    const is_tty = stdin_file.isTty(io) catch false;
    if (is_tty) {
        try prompt_out.print("Enter secret for '{s}': ", .{name});
        try prompt_out.flush();
        const fd = stdin_file.handle;
        const orig = try std.posix.tcgetattr(fd);
        var noecho = orig;
        noecho.lflag.ECHO = false;
        try std.posix.tcsetattr(fd, .NOW, noecho);
        defer {
            std.posix.tcsetattr(fd, .NOW, orig) catch {};
            prompt_out.writeByte('\n') catch {};
            prompt_out.flush() catch {};
        }
        var buf: [4096]u8 = undefined;
        var r: Io.File.Reader = .init(stdin_file, io, &buf);
        const line = (try readLine(&r.interface)) orelse return error.EndOfStream;
        return arena.dupe(u8, line);
    }
    var buf: [4096]u8 = undefined;
    var r: Io.File.Reader = .init(stdin_file, io, &buf);
    return r.interface.allocRemaining(arena, .limited(64 * 1024));
}

fn runDoctor(out: *Io.Writer, arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, cfg: scoot.config.Config) !void {
    try out.print("scoot doctor ({s})\n", .{scoot.version});
    try out.print("  home:     {s}\n", .{cfg.dirs.home});
    try out.print("  config:   {s}\n", .{cfg.active_config_file});
    try out.print("  base_url: {s}\n", .{cfg.backend.base_url});
    try out.print("  model:    {s}\n", .{cfg.backend.model});
    try out.print("  policy:   {s}\n", .{cfg.tools.policy});
    if (cfg.resolveToken(arena, io, env)) |s| {
        try out.print("  token:    found ({s})\n", .{@tagName(s.source)});
    } else |err| {
        try out.print("  token:    none ({s}; fine for local unauthenticated backends)\n", .{@errorName(err)});
    }
    const paths = try cfg.skillPaths(arena);
    var reg: scoot.skill.Registry = .{};
    reg.discoverAll(arena, io, paths) catch {};
    try out.print("  skills:   {d} discovered\n", .{reg.count()});
    try out.print("  mcp:      {d} server(s) configured\n", .{cfg.mcp.servers.len});
    if (cfg.loadVault(arena, io, env)) |v| {
        try out.print("  vault:    {d} secret(s) stored\n", .{v.count()});
    } else |err| {
        try out.print("  vault:    locked/error ({s})\n", .{@errorName(err)});
    }
}

fn printModels(out: *Io.Writer, cfg: scoot.config.Config) !void {
    if (cfg.active_model_profile) |ap| {
        try out.print("Active: [{s}] {s} ({s})\n", .{ ap, cfg.backend.model, cfg.backend.base_url });
    } else {
        try out.print("Active: {s} ({s})\n", .{ cfg.backend.model, cfg.backend.base_url });
    }
    if (cfg.models.len == 0) {
        try out.writeAll("No [[models]] profiles configured in config.toml.\n");
        return;
    }
    for (cfg.models, 0..) |p, idx| {
        const pname = p.effectiveName();
        const pmodel = p.effectiveModel();
        const purl = p.base_url orelse cfg.base_backend.base_url;
        const active = if (cfg.active_model_profile) |ap| std.mem.eql(u8, ap, pname) else false;
        const marker = if (active) "*" else " ";
        if (p.vaultKeyName()) |vn| {
            try out.print("{s} {d}. {s} -> {s} ({s}, vault:{s})", .{ marker, idx + 1, pname, pmodel, purl, vn });
        } else {
            try out.print("{s} {d}. {s} -> {s} ({s})", .{ marker, idx + 1, pname, pmodel, purl });
        }
        const mp = p.modelParams();
        if (mp.hasAny()) {
            try out.writeAll(" [");
            try mp.writeSummary(out);
            try out.writeByte(']');
        }
        try out.writeByte('\n');
    }
}

fn printSkills(out: *Io.Writer, arena: std.mem.Allocator, io: Io, cfg: scoot.config.Config) !void {
    const paths = try cfg.skillPaths(arena);
    var reg: scoot.skill.Registry = .{};
    try reg.discoverAll(arena, io, paths);
    try out.print("Discovered {d} skills:\n", .{reg.count()});
    for (reg.skills.items) |s| {
        try out.print("  - {s}: {s}\n    {s}\n", .{ s.name, s.description, s.dir });
    }
}

fn runSetup(out: *Io.Writer, arena: std.mem.Allocator, io: Io, home: []const u8) !void {
    const dirs = try scoot.paths.Paths.fromHome(arena, home);
    try dirs.ensure(io);
    const sample =
        \\[backend]
        \\base_url = "http://127.0.0.1:8900/v1"
        \\model = "Qwen4-35B-A3B-4bit"
        \\timeout_ms = 180000
        \\api_key_env = "OPENAI_API_KEY"
        \\
        \\[agent]
        \\max_turns = 32
        \\context_budget_bytes = 200000
        \\
        \\[tools]
        \\policy = "confirm"
        \\timeout_ms = 30000
        \\
        \\[skills]
        \\enabled = true
        \\include_project_skills = true
        \\include_agents_skills = true
        \\
    ;
    try scoot.tools.file.write(io, dirs.config_toml_file, sample);
    try out.print("Wrote default config to {s}\n", .{dirs.config_toml_file});
}

fn runScheduleCmd(
    out: *Io.Writer,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: scoot.config.Config,
    action: []const u8,
    max_ticks: usize,
) !void {
    if (eql(action, "list")) {
        try out.print("Scheduled jobs ({d}), enabled={any}:\n", .{ cfg.schedule.jobs.len, cfg.schedule.enabled });
        for (cfg.schedule.jobs) |j| {
            try out.print("  - {s}: mode={s} goal={s}\n", .{ j.id, j.mode, j.goal });
        }
        return;
    }
    if (!eql(action, "run")) {
        try out.print("error: unknown schedule subcommand '{s}'\n", .{action});
        die(out, 2);
    }
    try runSchedulerLoop(out, gpa, arena, io, env, cfg, max_ticks, false);
}

fn runDaemonCmd(
    out: *Io.Writer,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: scoot.config.Config,
    action: []const u8,
    max_ticks: usize,
    json_mode: bool,
) !void {
    if (eql(action, "status")) {
        const snap = try scoot.daemon.statusSnapshot(arena, io, cfg.dirs.state_dir);
        if (json_mode) {
            try std.json.Stringify.value(snap, .{}, out);
            try out.writeByte('\n');
        } else if (snap.state) |s| {
            try out.print("daemon status={s} pid={d} liveness={s}\n", .{ s.status, s.pid, @tagName(snap.liveness) });
        } else {
            try out.writeAll("daemon status=stopped\n");
        }
        return;
    }
    if (eql(action, "stop")) {
        const maybe_pid = scoot.daemon.readPid(arena, io, cfg.dirs.state_dir) catch null;
        if (maybe_pid) |pid| {
            if (pid > 0) {
                std.posix.kill(@intCast(pid), std.posix.SIG.TERM) catch {};
                try out.print("sent SIGTERM to daemon pid {d}\n", .{pid});
                return;
            }
        }
        try out.writeAll("daemon is not running\n");
        return;
    }
    if (eql(action, "run")) {
        try runSchedulerLoop(out, gpa, arena, io, env, cfg, max_ticks, true);
        return;
    }
    try out.print("error: unknown daemon subcommand '{s}'\n", .{action});
    die(out, 2);
}

fn runSchedulerLoop(
    out: *Io.Writer,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: scoot.config.Config,
    max_ticks: usize,
    record_daemon: bool,
) !void {
    const pid: i64 = if (@import("builtin").os.tag == .linux) std.os.linux.getpid() else std.c.getpid();
    const start_unix = std.Io.Timestamp.now(io, .real).toSeconds();
    if (record_daemon) {
        scoot.daemon.writePid(arena, io, cfg.dirs.state_dir, pid) catch {};
        scoot.daemon.writeState(arena, io, cfg.dirs.state_dir, .{
            .status = "running",
            .pid = pid,
            .started_at_unix = start_unix,
            .updated_at_unix = start_unix,
            .schedule_enabled = cfg.schedule.enabled,
            .jobs = cfg.schedule.jobs.len,
            .poll_ms = cfg.schedule.poll_ms,
        }) catch {};
    }
    defer if (record_daemon) {
        const now_u = std.Io.Timestamp.now(io, .real).toSeconds();
        scoot.daemon.writeState(arena, io, cfg.dirs.state_dir, .{
            .status = "stopped",
            .pid = pid,
            .started_at_unix = start_unix,
            .updated_at_unix = now_u,
            .stopped_at_unix = now_u,
            .stop_reason = "completed",
            .schedule_enabled = cfg.schedule.enabled,
            .jobs = cfg.schedule.jobs.len,
            .poll_ms = cfg.schedule.poll_ms,
        }) catch {};
        scoot.daemon.clearPid(arena, io, cfg.dirs.state_dir);
    };

    var sched: scoot.schedule.Scheduler = .{};
    defer sched.deinit(gpa);
    for (cfg.schedule.jobs) |j| {
        const trig: scoot.schedule.Trigger = if (j.every_sec) |s|
            .{ .every_sec = s }
        else if (j.at_unix) |t|
            .{ .at_unix = t }
        else if (j.cron) |c|
            .{ .cron = c }
        else
            continue;
        try sched.add(gpa, .{
            .id = j.id,
            .trigger = trig,
            .goal = j.goal,
            .mode = scoot.policy.Mode.fromString(j.mode),
        });
    }

    var ticks: usize = 0;
    while (!daemon_stop_requested.load(.monotonic)) {
        const now = std.Io.Timestamp.now(io, .real).toSeconds();
        const RunCtx = struct {
            gpa: std.mem.Allocator,
            arena: std.mem.Allocator,
            io: Io,
            env: *const std.process.Environ.Map,
            cfg: scoot.config.Config,
            out: *Io.Writer,
        };
        var run_ctx = RunCtx{ .gpa = gpa, .arena = arena, .io = io, .env = env, .cfg = cfg, .out = out };

        _ = sched.tick(now, &run_ctx, struct {
            fn fire(raw: *anyopaque, job: *scoot.schedule.Job) void {
                const c: *RunCtx = @ptrCast(@alignCast(raw));
                var prep = prepareSession(c.gpa, c.arena, c.io, c.env, c.cfg, .{}, "job") catch return;
                defer {
                    prep.audit_sink.close(c.io);
                    prep.mcp_mgr.deinit();
                    prep.sess.deinit(c.gpa);
                    c.gpa.free(prep.sess.id);
                }
                const eff = job.effectiveMode();
                var ag = buildAgent(c.arena, c.io, c.env, c.cfg, &prep, eff, false) catch return;
                prep.sess.append(c.gpa, .user, job.goal) catch return;
                const reply = ag.run(c.gpa, &prep.sess) catch return;
                defer c.gpa.free(reply);
                prep.sess.persist(c.io, c.cfg.dirs.sessions_dir) catch {};
                c.out.print("[job {s}] {s}\n", .{ job.id, clipPreview(reply, 200) }) catch {};
                c.out.flush() catch {};
            }
        }.fire);

        ticks += 1;
        if (max_ticks != 0 and ticks >= max_ticks) break;
        const d: Io.Clock.Duration = .{
            .raw = Io.Duration.fromMilliseconds(@intCast(@max(cfg.schedule.poll_ms, 100))),
            .clock = .awake,
        };
        d.sleep(io) catch {};
    }
}

fn runServe(
    out: *Io.Writer,
    err_out: *Io.Writer,
    gpa: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cfg: scoot.config.Config,
    scoot_home: ?[]const u8,
) !void {
    const rt = scoot.api.start(gpa, io, .{ .env = env, .scoot_home = scoot_home }) catch |err| {
        try err_out.print("error: serve start failed: {s}\n", .{@errorName(err)});
        die(err_out, 1);
    };
    defer scoot.api.stop(rt);

    var in_buf: [64 * 1024]u8 = undefined;
    var ir: Io.File.Reader = .init(.stdin(), io, &in_buf);
    while (true) {
        const raw = (readLine(&ir.interface) catch break) orelse break;
        const line = std.mem.trim(u8, raw, " \t\r\n");
        if (line.len == 0) continue;

        var req_arena_state = std.heap.ArenaAllocator.init(gpa);
        defer req_arena_state.deinit();
        const ra = req_arena_state.allocator();

        const Req = struct { id: ?std.json.Value = null, method: []const u8 = "", params: ?std.json.Value = null };
        const req = std.json.parseFromSliceLeaky(Req, ra, line, .{ .ignore_unknown_fields = true }) catch {
            try out.writeAll("{\"ok\":false,\"error\":\"bad_json\"}\n");
            try out.flush();
            continue;
        };
        if (eql(req.method, "run")) {
            const goal = if (req.params) |p|
                (if (p == .object) (if (p.object.get("goal")) |g| (if (g == .string) g.string else null) else null) else null)
            else
                null;
            if (goal == null) {
                try out.writeAll("{\"ok\":false,\"error\":\"missing_goal\"}\n");
            } else if (scoot.api.runDetailedWithOptions(rt, goal.?, .{ .result_allocator = ra })) |res| {
                try out.writeAll("{\"ok\":true,\"session_id\":");
                try scoot.jsonio.writeString(out, res.session_id);
                try out.writeAll(",\"reply\":");
                try scoot.jsonio.writeString(out, res.reply);
                try out.writeAll("}\n");
            } else |err| {
                try out.print("{{\"ok\":false,\"error\":\"{s}\"}}\n", .{@errorName(err)});
            }
        } else if (eql(req.method, "session.list")) {
            const list = scoot.session.list(ra, io, cfg.dirs.sessions_dir) catch &.{};
            try out.print("{{\"ok\":true,\"count\":{d}}}\n", .{list.len});
        } else {
            try out.writeAll("{\"ok\":false,\"error\":\"method_not_found\"}\n");
        }
        try out.flush();
    }
}

fn readAllStdin(arena: std.mem.Allocator, io: Io) ![]u8 {
    var buf: [8192]u8 = undefined;
    var r: Io.File.Reader = .init(.stdin(), io, &buf);
    return r.interface.allocRemaining(arena, .limited(512 * 1024));
}

fn combinePromptAndStdin(arena: std.mem.Allocator, prompt: ?[]const u8, stdin_data: ?[]const u8) ![]const u8 {
    if (prompt != null and stdin_data != null) {
        return std.fmt.allocPrint(arena, "{s}\n\n<stdin>\n{s}\n</stdin>", .{ prompt.?, stdin_data.? });
    }
    return prompt orelse stdin_data.?;
}

fn discoverSkillsOnly(arena: std.mem.Allocator, io: Io, cfg: scoot.config.Config) []const scoot.agent.SkillRef {
    if (!cfg.skills.enabled) return &.{};
    const paths = cfg.skillPaths(arena) catch return &.{};
    var reg: scoot.skill.Registry = .{};
    reg.discoverAll(arena, io, paths) catch return &.{};
    var refs: std.ArrayList(scoot.agent.SkillRef) = .empty;
    for (reg.skills.items) |s| refs.append(arena, .{ .name = s.name, .dir = s.dir }) catch return &.{};
    return refs.items;
}

fn injectSkills(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: Io, cfg: scoot.config.Config, sess: *scoot.session.Session) []const scoot.agent.SkillRef {
    if (!cfg.skills.enabled) return &.{};
    const paths = cfg.skillPaths(arena) catch return &.{};
    var reg: scoot.skill.Registry = .{};
    reg.discoverAll(arena, io, paths) catch return &.{};
    if (reg.count() == 0) return &.{};
    if (reg.manifest(arena)) |manifest| {
        sess.append(gpa, .system, manifest) catch {};
    } else |_| {}
    var refs: std.ArrayList(scoot.agent.SkillRef) = .empty;
    for (reg.skills.items) |s| refs.append(arena, .{ .name = s.name, .dir = s.dir }) catch return &.{};
    return refs.items;
}

fn newSessionId(gpa: std.mem.Allocator, io: Io, prefix: []const u8) ![]u8 {
    const ts_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    return std.fmt.allocPrint(gpa, "{s}-{d}", .{ prefix, ts_ms });
}

fn readLine(in: *Io.Reader) !?[]const u8 {
    const line = in.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => {
            const rest = in.take(in.bufferedLen()) catch return null;
            if (rest.len == 0) return null;
            return rest;
        },
        else => return err,
    };
    return std.mem.trimEnd(u8, line, "\r\n");
}

fn clipPreview(s: []const u8, max_bytes: usize) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len <= max_bytes) return t;
    var cut = max_bytes;
    while (cut > 0 and (t[cut] & 0xC0) == 0x80) : (cut -= 1) {}
    return t[0..cut];
}

const AuditSink = struct {
    file: ?Io.File = null,
    fw: Io.File.Writer = undefined,
    logger: scoot.audit.Logger = undefined,
    buf: [4096]u8 = undefined,

    fn open(self: *AuditSink, arena: std.mem.Allocator, io: Io, logs_dir: []const u8, max_gen: u32) void {
        const path = std.fmt.allocPrint(arena, "{s}/audit.jsonl", .{logs_dir}) catch return;
        _ = scoot.audit.rotateGenerational(io, arena, path, scoot.audit.default_max_jsonl_bytes, max_gen) catch .{};
        const f = Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch return;
        self.file = f;
        f.setPermissions(io, Io.File.Permissions.fromMode(0o600)) catch {};
        self.fw = f.writer(io, &self.buf);
        if (f.stat(io)) |st| self.fw.seekTo(st.size) catch {} else |_| {}
        self.logger = scoot.audit.Logger.init(&self.fw.interface, io);
    }

    fn loggerPtr(self: *AuditSink) ?*scoot.audit.Logger {
        return if (self.file != null) &self.logger else null;
    }

    fn setContext(self: *AuditSink, sid: []const u8) void {
        if (self.loggerPtr()) |lg| lg.setContext(sid, null);
    }

    fn close(self: *AuditSink, io: Io) void {
        if (self.file) |f| {
            self.fw.interface.flush() catch {};
            f.close(io);
            self.file = null;
        }
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn die(out: *Io.Writer, code: u8) noreturn {
    out.flush() catch {};
    std.process.exit(code);
}

test "parseArgs supports direct positional prompt, -y, -c, and subcommands" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);

    const o1 = try parseArgs(a, &w, &.{ "scoot", "-y", "-c", "summarize", "repo" });
    try std.testing.expectEqualStrings("unrestricted", o1.policy_override.?);
    try std.testing.expect(o1.continue_last);
    try std.testing.expectEqualStrings("summarize repo", o1.prompt.?);

    const o2 = try parseArgs(a, &w, &.{ "scoot", "mcp" });
    try std.testing.expect(o2.cmd == .mcp);
}
