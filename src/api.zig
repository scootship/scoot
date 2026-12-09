//! Stable embedding API for the `scoot` package (`Runtime`, `Options`, `start`, `run`, `stop`, `version`).
const std = @import("std");
const agent = @import("agent.zig");
const audit = @import("audit.zig");
const config = @import("config.zig");
const llm = @import("llm.zig");
const paths = @import("paths.zig");
const policy = @import("policy.zig");
const session = @import("session.zig");
const skill = @import("skill.zig");
const mcp = @import("tools/mcp.zig");
const vault_mod = @import("vault.zig");

pub const version = @import("build_options").version;
pub const Runtime = opaque {};

pub const Options = struct {
    env: *const std.process.Environ.Map,
    scoot_home: ?[]const u8 = null,
    config_file: ?[]const u8 = null,
};

pub const RunResult = struct {
    session_id: []const u8,
    reply: []const u8,
};

pub const RunOptions = struct {
    result_allocator: ?std.mem.Allocator = null,
    max_retries: u32 = 0,
    event_sink: ?*const agent.EventSink = null,
};

const RuntimeState = struct {
    gpa: std.mem.Allocator,
    arena_state: std.heap.ArenaAllocator,
    io: std.Io,
    client: llm.Client,
    vault: vault_mod.Vault = .{},
    mcp_manager: mcp.Manager,
    agent_template: agent.Agent,
    dirs: paths.Paths,
    skill_paths: []const []const u8,
    run_seq: usize = 0,
    audit_max_retained_generations: u32 = audit.default_max_retained_generations,
};

pub fn start(gpa: std.mem.Allocator, io: std.Io, options: Options) !*Runtime {
    const state = try gpa.create(RuntimeState);
    errdefer gpa.destroy(state);
    state.* = .{
        .gpa = gpa,
        .arena_state = std.heap.ArenaAllocator.init(gpa),
        .io = io,
        .client = undefined,
        .mcp_manager = mcp.Manager.init(gpa, io, .{ .env = options.env }),
        .agent_template = undefined,
        .dirs = undefined,
        .skill_paths = &.{},
    };
    errdefer {
        state.mcp_manager.deinit();
        state.arena_state.deinit();
    }
    const arena = state.arena_state.allocator();

    const dirs = if (options.scoot_home) |home|
        try paths.Paths.fromHome(arena, home)
    else
        try paths.Paths.resolve(arena, options.env);

    var report: config.LoadReport = .{};
    var cfg = if (options.config_file) |file| blk: {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(256 * 1024));
        break :blk if (std.mem.endsWith(u8, file, ".json"))
            try config.Config.parseJsonConfig(arena, dirs, raw)
        else
            try config.Config.parseTomlConfig(arena, dirs, raw, &report);
    } else try config.Config.loadFromDirs(arena, io, dirs, &report);
    try cfg.applyEnvOverrides(arena, options.env);
    try cfg.dirs.ensure(io);
    if (cfg.agent.max_turns == 0) return error.InvalidAgentConfig;

    state.vault = cfg.loadVault(arena, io, options.env) catch .{};

    const token_value = if (cfg.resolveTokenWithVault(arena, io, options.env, &state.vault)) |s|
        s.value
    else |err| switch (err) {
        error.NoApiKey => "",
        else => return err,
    };
    const token = try arena.dupe(u8, token_value);

    state.client = llm.Client.init(io, cfg.backend.base_url, cfg.backend.model, token);
    state.client.ca_file = cfg.backend.ca_file;
    state.client.timeout_ms = cfg.backend.timeout_ms;
    state.client.params = cfg.backend.modelParams();
    state.client.extra_body = cfg.backend.extra_body;

    state.mcp_manager.opts.timeout_ms = cfg.tools.timeout_ms;
    state.mcp_manager.opts.ca_file = cfg.backend.ca_file;
    state.mcp_manager.opts.vault = &state.vault;
    try state.mcp_manager.connectAll(cfg.mcp.servers);

    state.agent_template = agent.Agent.initClient(&state.client);
    state.agent_template.max_turns = cfg.agent.max_turns;
    state.agent_template.tool_timeout_ms = cfg.tools.timeout_ms;
    state.agent_template.policy_mode = policy.Mode.fromString(cfg.tools.policy);
    state.agent_template.ca_file = cfg.backend.ca_file;
    state.agent_template.env = options.env;
    state.agent_template.secret_env_names = try cfg.secretEnvNames(arena);
    state.agent_template.secret_paths = try cfg.secretPaths(arena);
    state.agent_template.redact_secret_values = try cfg.redactSecretValues(arena, token, &state.vault);
    state.agent_template.context_budget_bytes = cfg.agent.context_budget_bytes;
    state.agent_template.syncModelParams(state.client.params);
    state.agent_template.compactor = cfg.resolveCompressor();
    state.agent_template.confine_writes = cfg.tools.confine_writes;
    state.agent_template.block_internal_http = cfg.tools.block_internal_http;
    state.agent_template.mcp = &state.mcp_manager;
    state.agent_template.vault = &state.vault;
    state.dirs = cfg.dirs;
    state.skill_paths = if (cfg.skills.enabled) try cfg.skillPaths(arena) else &.{};
    state.audit_max_retained_generations = cfg.audit.max_retained_generations;

    return @ptrCast(state);
}

pub fn run(rt: *Runtime, goal: []const u8) ![]const u8 {
    return (try runDetailed(rt, goal)).reply;
}

pub fn runDetailed(rt: *Runtime, goal: []const u8) !RunResult {
    return runDetailedWithOptions(rt, goal, .{});
}

pub fn runDetailedWithOptions(rt: *Runtime, goal: []const u8, options: RunOptions) !RunResult {
    const state: *RuntimeState = @ptrCast(@alignCast(rt));
    const runtime_arena = state.arena_state.allocator();
    const result_allocator = options.result_allocator orelse runtime_arena;
    var run_arena_state = std.heap.ArenaAllocator.init(state.gpa);
    defer run_arena_state.deinit();
    const arena = run_arena_state.allocator();

    const ts_ms = std.Io.Timestamp.now(state.io, .real).toMilliseconds();
    const sid = try std.fmt.allocPrint(arena, "api-{d}-{d}", .{ ts_ms, state.run_seq });
    state.run_seq += 1;

    var sess = session.Session.init(sid);
    defer sess.deinit(arena);
    try sess.append(arena, .system, agent.system_prompt);
    const refs = injectSkills(arena, state.io, state.skill_paths, &sess);
    if (state.vault.count() > 0) {
        if (state.vault.formatContextManifest(arena)) |vm| {
            if (vm.len > 0) try sess.append(arena, .system, vm);
        } else |_| {}
    }
    try sess.append(arena, .user, goal);

    var ag = state.agent_template;
    ag.skills = refs;
    ag.events = options.event_sink;
    ag.stream = options.event_sink != null;

    var attempt: u32 = 0;
    const reply = while (true) {
        if (ag.run(arena, &sess)) |r| break r else |err| {
            if (attempt < options.max_retries and err == error.BackendError) {
                attempt += 1;
                continue;
            }
            return err;
        }
    };
    sess.persist(state.io, state.dirs.sessions_dir) catch {};

    return .{
        .session_id = try result_allocator.dupe(u8, sid),
        .reply = try result_allocator.dupe(u8, reply),
    };
}

pub fn lastBackendErrorStatus(rt: *const Runtime) u16 {
    const state: *const RuntimeState = @ptrCast(@alignCast(rt));
    return state.client.last_error_status;
}

pub fn lastBackendErrorBody(rt: *const Runtime) []const u8 {
    const state: *const RuntimeState = @ptrCast(@alignCast(rt));
    return state.client.lastErrorBody();
}

pub fn stop(rt: *Runtime) void {
    const state: *RuntimeState = @ptrCast(@alignCast(rt));
    const gpa = state.gpa;
    state.mcp_manager.deinit();
    state.arena_state.deinit();
    gpa.destroy(state);
}

fn injectSkills(arena: std.mem.Allocator, io: std.Io, search_paths: []const []const u8, sess: *session.Session) []const agent.SkillRef {
    if (search_paths.len == 0) return &.{};
    var reg: skill.Registry = .{};
    reg.discoverAll(arena, io, search_paths) catch return &.{};
    if (reg.count() == 0) return &.{};
    const manifest = reg.manifest(arena) catch return &.{};
    sess.append(arena, .system, manifest) catch return &.{};
    var refs: std.ArrayList(agent.SkillRef) = .empty;
    for (reg.skills.items) |s| {
        refs.append(arena, .{ .name = s.name, .dir = s.dir }) catch return &.{};
    }
    return refs.items;
}

test "api: start and stop lifecycle with clean temp home" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/scoot_api_v1_test";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const rt = try start(gpa, io, .{ .env = &env, .scoot_home = dir });
    defer stop(rt);
    try std.testing.expect(version.len > 0);
}
