//! Runtime configuration loaded from `<SCOOT_HOME>/config.toml` (preferred) or
//! `config.json`, falling back to practical defaults. Unknown legacy keys are
//! safely ignored so old config files continue to load cleanly.
const std = @import("std");
const Environ = std.process.Environ;
const paths = @import("paths.zig");
const secret = @import("secret.zig");
const vault_mod = @import("vault.zig");
const schedule = @import("schedule.zig");
const tomlmod = @import("toml.zig");
const mcp_tool = @import("tools/mcp.zig");
const compressor = @import("compressor.zig");
const audit_mod = @import("audit.zig");

pub const default_context_budget_bytes: usize = 200_000;

pub const Backend = struct {
    base_url: []const u8 = "http://127.0.0.1:8900/v1",
    model: []const u8 = "Qwen4-35B-A3B-4bit",
    timeout_ms: u64 = 180_000,
    /// Optional Vault secret name (e.g. `api_key_vault = "openai"`).
    api_key_vault: ?[]const u8 = null,
    /// Optional reference shorthand (`api_key = "vault:openai"`). Plaintext values are ignored.
    api_key: ?[]const u8 = null,
    api_key_env: []const u8 = "OPENAI_API_KEY",
    api_key_file: ?[]const u8 = null,
    api_key_cmd: ?[]const u8 = null,
    ca_file: ?[]const u8 = null,
    extra_body: ?std.json.Value = null,
};

pub const Agent = struct {
    max_turns: u32 = 32,
    compactor: []const u8 = "extractive",
    context_budget_bytes: usize = default_context_budget_bytes,
};

pub const Tools = struct {
    timeout_ms: u64 = 30_000,
    policy: []const u8 = "confirm",
    confine_writes: bool = false,
    block_internal_http: bool = false,
};

pub const Skills = struct {
    enabled: bool = true,
    include_project_skills: bool = true,
    include_agents_skills: bool = true,
    extra_paths: []const []const u8 = &.{},
};

pub const McpServer = mcp_tool.Server;

pub const Mcp = struct {
    servers: []const McpServer = &.{},
};

pub const Audit = struct {
    level: []const u8 = "info",
    to_file: bool = true,
    max_retained_generations: u32 = audit_mod.default_max_retained_generations,
};

pub const ScheduleJob = struct {
    id: []const u8 = "",
    goal: []const u8 = "",
    every_sec: ?u64 = null,
    at_unix: ?i64 = null,
    cron: ?[]const u8 = null,
    mode: []const u8 = "readonly",
};

pub const Schedule = struct {
    enabled: bool = false,
    poll_ms: u64 = 1000,
    jobs: []const ScheduleJob = &.{},
};

pub const LoadReport = struct {
    toml_diag: ?tomlmod.Diagnostic = null,
};

const FileConfig = struct {
    backend: Backend = .{},
    agent: Agent = .{},
    tools: Tools = .{},
    skills: Skills = .{},
    mcp: Mcp = .{},
    audit: Audit = .{},
    schedule: Schedule = .{},
};

pub const Config = struct {
    dirs: paths.Paths,
    active_config_file: []const u8 = "",
    backend: Backend = .{},
    agent: Agent = .{},
    tools: Tools = .{},
    skills: Skills = .{},
    mcp: Mcp = .{},
    audit: Audit = .{},
    schedule: Schedule = .{},

    pub fn load(arena: std.mem.Allocator, io: std.Io, env: *const Environ.Map) !Config {
        const dirs = try paths.Paths.resolve(arena, env);
        return loadFromDirs(arena, io, dirs, null);
    }

    pub fn loadFromDirs(
        arena: std.mem.Allocator,
        io: std.Io,
        dirs: paths.Paths,
        report: ?*LoadReport,
    ) !Config {
        const cwd = std.Io.Dir.cwd();
        if (cwd.readFileAlloc(io, dirs.config_toml_file, arena, .limited(256 * 1024))) |raw| {
            return parseTomlConfig(arena, dirs, raw, report);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        const raw_json = cwd.readFileAlloc(io, dirs.config_file, arena, .limited(256 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return defaultWithActivePath(dirs, dirs.config_toml_file),
            else => return err,
        };
        return parseJsonConfig(arena, dirs, raw_json);
    }

    pub fn parseJsonConfig(arena: std.mem.Allocator, dirs: paths.Paths, raw: []const u8) !Config {
        const fc = std.json.parseFromSliceLeaky(FileConfig, arena, raw, .{
            .ignore_unknown_fields = true,
        }) catch return error.InvalidConfig;
        return fromFileConfig(dirs, dirs.config_file, fc);
    }

    pub fn parseTomlConfig(
        arena: std.mem.Allocator,
        dirs: paths.Paths,
        raw: []const u8,
        report: ?*LoadReport,
    ) !Config {
        var diag: tomlmod.Diagnostic = .{ .line = 0, .col = 0, .byte = 0 };
        const value = tomlmod.parseDiag(arena, raw, &diag) catch {
            if (report) |r| r.toml_diag = diag;
            return error.InvalidConfig;
        };
        const fc = std.json.parseFromValueLeaky(FileConfig, arena, value, .{
            .ignore_unknown_fields = true,
        }) catch return error.InvalidConfig;
        return fromFileConfig(dirs, dirs.config_toml_file, fc);
    }

    fn defaultWithActivePath(dirs: paths.Paths, active: []const u8) Config {
        return .{
            .dirs = dirs,
            .active_config_file = active,
        };
    }

    fn fromFileConfig(dirs: paths.Paths, active: []const u8, fc: FileConfig) Config {
        return .{
            .dirs = dirs,
            .active_config_file = active,
            .backend = fc.backend,
            .agent = fc.agent,
            .tools = fc.tools,
            .skills = fc.skills,
            .mcp = fc.mcp,
            .audit = fc.audit,
            .schedule = fc.schedule,
        };
    }

    pub fn applyEnvOverrides(self: *Config, arena: std.mem.Allocator, env: *const Environ.Map) !void {
        if (env.get("SCOOT_BASE_URL")) |v| if (v.len > 0) {
            self.backend.base_url = try arena.dupe(u8, v);
        };
        if (env.get("SCOOT_MODEL")) |v| if (v.len > 0) {
            self.backend.model = try arena.dupe(u8, v);
        };
        if (env.get("SCOOT_API_KEY_ENV")) |v| if (v.len > 0) {
            self.backend.api_key_env = try arena.dupe(u8, v);
        };
        if (env.get("SCOOT_POLICY")) |v| if (v.len > 0) {
            self.tools.policy = try arena.dupe(u8, v);
        };
        if (env.get("SCOOT_MAX_TURNS")) |v| {
            if (std.fmt.parseInt(u32, v, 10)) |n| self.agent.max_turns = n else |_| {}
        }
        if (env.get("SCOOT_TIMEOUT_MS")) |v| {
            if (std.fmt.parseInt(u64, v, 10)) |n| self.backend.timeout_ms = n else |_| {}
        }
    }

    pub fn loadVault(
        self: Config,
        arena: std.mem.Allocator,
        io: std.Io,
        env: *const Environ.Map,
    ) !vault_mod.Vault {
        return vault_mod.Vault.load(
            arena,
            io,
            self.dirs.vault_file,
            self.dirs.vault_key_file,
            vault_mod.passphraseFromEnv(env),
        );
    }

    pub fn backendVaultKeyName(self: Config) ?[]const u8 {
        if (self.backend.api_key_vault) |n| if (n.len > 0) return n;
        if (self.backend.api_key) |raw| {
            if (vault_mod.parseRef(raw)) |n| return n;
        }
        return null;
    }

    pub fn resolveToken(
        self: Config,
        arena: std.mem.Allocator,
        io: std.Io,
        env: *const Environ.Map,
    ) !secret.Secret {
        const v = self.loadVault(arena, io, env) catch null;
        return self.resolveTokenWithVault(arena, io, env, if (v) |*vp| vp else null);
    }

    pub fn resolveTokenWithVault(
        self: Config,
        arena: std.mem.Allocator,
        io: std.Io,
        env: *const Environ.Map,
        maybe_vault: ?*const vault_mod.Vault,
    ) !secret.Secret {
        if (self.backendVaultKeyName()) |vname| {
            const v = maybe_vault orelse return error.SecretNotFound;
            const val = v.get(vname) orelse return error.SecretNotFound;
            return .{ .value = try arena.dupe(u8, val), .source = .inline_value };
        }
        var sources: [3]secret.Source = undefined;
        var n: usize = 0;
        if (self.backend.api_key_env.len > 0) {
            sources[n] = .{ .env = self.backend.api_key_env };
            n += 1;
        }
        sources[n] = .{ .file = self.backend.api_key_file orelse self.dirs.token_file };
        n += 1;
        if (self.backend.api_key_cmd) |cmd| {
            if (cmd.len > 0) {
                sources[n] = .{ .command = cmd };
                n += 1;
            }
        }
        return secret.resolve(arena, io, env, sources[0..n]);
    }

    pub fn secretEnvNames(self: Config, arena: std.mem.Allocator) ![]const []const u8 {
        if (self.backend.api_key_env.len == 0) return &.{};
        const out = try arena.alloc([]const u8, 1);
        out[0] = self.backend.api_key_env;
        return out;
    }

    pub fn secretPaths(self: Config, arena: std.mem.Allocator) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        if (self.dirs.token_file.len > 0) try list.append(arena, self.dirs.token_file);
        if (self.dirs.vault_file.len > 0) try list.append(arena, self.dirs.vault_file);
        if (self.dirs.vault_key_file.len > 0) try list.append(arena, self.dirs.vault_key_file);
        if (self.backend.api_key_file) |f| if (f.len > 0) try list.append(arena, f);
        return list.items;
    }

    pub fn redactSecretValues(
        self: Config,
        arena: std.mem.Allocator,
        resolved_api_key: []const u8,
        maybe_vault: ?*const vault_mod.Vault,
    ) ![]const []const u8 {
        _ = self;
        var list: std.ArrayList([]const u8) = .empty;
        if (resolved_api_key.len > 0) try list.append(arena, resolved_api_key);
        if (maybe_vault) |v| {
            for (v.entries.items) |e| {
                if (e.value.len > 0) try list.append(arena, e.value);
            }
        }
        return list.items;
    }

    pub fn skillPaths(self: Config, arena: std.mem.Allocator) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        if (self.skills.include_project_skills) {
            try list.append(arena, ".agents/skills");
        }
        if (self.skills.include_agents_skills) {
            if (self.dirs.agents_skills_dir) |d| try list.append(arena, d);
        }
        try list.append(arena, self.dirs.skills_dir);
        for (self.skills.extra_paths) |p| {
            if (p.len > 0) try list.append(arena, p);
        }
        return list.items;
    }

    pub fn resolveCompressor(self: Config) compressor.Compressor {
        return compressor.fromString(self.agent.compactor);
    }
};

test "config: loads TOML with MCP servers and ignores legacy keys" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dirs = try paths.Paths.fromHome(arena, "/tmp/scoot_cfg_test");
    const raw =
        \\[backend]
        \\base_url = "http://127.0.0.1:8900/v1"
        \\model = "Qwen4-35B-A3B-4bit"
        \\store = false
        \\
        \\[tools]
        \\policy = "yolo"
        \\
        \\[[mcp.servers]]
        \\name = "fs"
        \\transport = "stdio"
        \\command = "npx"
        \\args = ["-y", "demo-mcp"]
        \\
        \\[edge]
        \\max_job_policy = "readonly"
    ;
    const cfg = try Config.parseTomlConfig(arena, dirs, raw, null);
    try std.testing.expectEqualStrings("http://127.0.0.1:8900/v1", cfg.backend.base_url);
    try std.testing.expectEqualStrings("Qwen4-35B-A3B-4bit", cfg.backend.model);
    try std.testing.expectEqualStrings("yolo", cfg.tools.policy);
    try std.testing.expectEqual(@as(usize, 1), cfg.mcp.servers.len);
    try std.testing.expectEqualStrings("fs", cfg.mcp.servers[0].name);
    try std.testing.expect(cfg.skills.include_project_skills);
    try std.testing.expect(cfg.skills.include_agents_skills);
}
