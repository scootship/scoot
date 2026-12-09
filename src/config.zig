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
const llm = @import("llm.zig");

pub const default_context_budget_bytes: usize = 200_000;

pub const Backend = struct {
    /// Optional default profile name from `[[models]]`.
    default: ?[]const u8 = null,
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
    /// Model context window in tokens (e.g. 65536, 131072). `context_length` is accepted as an alias.
    context_window: ?u32 = null,
    context_length: ?u32 = null,
    /// Max output tokens per reply (emitted as `max_tokens` unless `max_completion_tokens` is set).
    max_output_tokens: ?u32 = null,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    top_k: ?u32 = null,
    min_p: ?f64 = null,
    max_tokens: ?u32 = null,
    max_completion_tokens: ?u32 = null,
    presence_penalty: ?f64 = null,
    frequency_penalty: ?f64 = null,
    repetition_penalty: ?f64 = null,
    seed: ?i64 = null,
    reasoning_effort: ?[]const u8 = null,
    enable_thinking: ?bool = null,
    stop: []const []const u8 = &.{},
    extra_body: ?std.json.Value = null,

    pub fn modelParams(self: Backend) llm.ModelParams {
        return .{
            .context_window = self.context_window orelse self.context_length,
            .max_output_tokens = self.max_output_tokens,
            .temperature = self.temperature,
            .top_p = self.top_p,
            .top_k = self.top_k,
            .min_p = self.min_p,
            .max_tokens = self.max_tokens,
            .max_completion_tokens = self.max_completion_tokens,
            .presence_penalty = self.presence_penalty,
            .frequency_penalty = self.frequency_penalty,
            .repetition_penalty = self.repetition_penalty,
            .seed = self.seed,
            .reasoning_effort = self.reasoning_effort,
            .enable_thinking = self.enable_thinking,
            .stop = self.stop,
        };
    }

    pub fn setModelParams(self: *Backend, p: llm.ModelParams) void {
        self.context_window = p.context_window;
        self.context_length = null;
        self.max_output_tokens = p.max_output_tokens;
        self.temperature = p.temperature;
        self.top_p = p.top_p;
        self.top_k = p.top_k;
        self.min_p = p.min_p;
        self.max_tokens = p.max_tokens;
        self.max_completion_tokens = p.max_completion_tokens;
        self.presence_penalty = p.presence_penalty;
        self.frequency_penalty = p.frequency_penalty;
        self.repetition_penalty = p.repetition_penalty;
        self.seed = p.seed;
        self.reasoning_effort = p.reasoning_effort;
        self.enable_thinking = p.enable_thinking;
        self.stop = p.stop;
    }
};

pub const ModelProfile = struct {
    /// Short alias used in `/model <name>` and `scoot -m <name>` (e.g. "local", "deepseek", "gpt").
    name: []const u8 = "",
    /// Model ID sent to the API (defaults to `name` if omitted).
    model: []const u8 = "",
    /// Optional endpoint override (inherits `[backend].base_url` when omitted).
    base_url: ?[]const u8 = null,
    timeout_ms: ?u64 = null,
    api_key_vault: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    api_key_file: ?[]const u8 = null,
    api_key_cmd: ?[]const u8 = null,
    ca_file: ?[]const u8 = null,
    context_window: ?u32 = null,
    context_length: ?u32 = null,
    max_output_tokens: ?u32 = null,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    top_k: ?u32 = null,
    min_p: ?f64 = null,
    max_tokens: ?u32 = null,
    max_completion_tokens: ?u32 = null,
    presence_penalty: ?f64 = null,
    frequency_penalty: ?f64 = null,
    repetition_penalty: ?f64 = null,
    seed: ?i64 = null,
    reasoning_effort: ?[]const u8 = null,
    enable_thinking: ?bool = null,
    stop: ?[]const []const u8 = null,
    extra_body: ?std.json.Value = null,

    pub fn effectiveModel(self: ModelProfile) []const u8 {
        return if (self.model.len > 0) self.model else self.name;
    }

    pub fn effectiveName(self: ModelProfile) []const u8 {
        return if (self.name.len > 0) self.name else self.model;
    }

    pub fn vaultKeyName(self: ModelProfile) ?[]const u8 {
        if (self.api_key_vault) |n| if (n.len > 0) return n;
        if (self.api_key) |raw| {
            if (vault_mod.parseRef(raw)) |n| return n;
        }
        return null;
    }

    pub fn modelParams(self: ModelProfile) llm.ModelParams {
        return .{
            .context_window = self.context_window orelse self.context_length,
            .max_output_tokens = self.max_output_tokens,
            .temperature = self.temperature,
            .top_p = self.top_p,
            .top_k = self.top_k,
            .min_p = self.min_p,
            .max_tokens = self.max_tokens,
            .max_completion_tokens = self.max_completion_tokens,
            .presence_penalty = self.presence_penalty,
            .frequency_penalty = self.frequency_penalty,
            .repetition_penalty = self.repetition_penalty,
            .seed = self.seed,
            .reasoning_effort = self.reasoning_effort,
            .enable_thinking = self.enable_thinking,
            .stop = self.stop orelse &.{},
        };
    }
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
    models: []const ModelProfile = &.{},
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
    /// Original `[backend]` block used as inheritance base when switching `[[models]]` profiles.
    base_backend: Backend = .{},
    models: []const ModelProfile = &.{},
    active_model_profile: ?[]const u8 = null,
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
        var cfg = Config{
            .dirs = dirs,
            .active_config_file = active,
            .backend = fc.backend,
            .base_backend = fc.backend,
            .models = fc.models,
            .agent = fc.agent,
            .tools = fc.tools,
            .skills = fc.skills,
            .mcp = fc.mcp,
            .audit = fc.audit,
            .schedule = fc.schedule,
        };
        if (fc.backend.default) |def_name| {
            if (def_name.len > 0) {
                if (cfg.findModelProfile(def_name)) |p| {
                    cfg.selectModelProfile(p);
                    return cfg;
                }
            }
        }
        // If current [backend] already matches a configured profile, mark it active.
        for (cfg.models) |*p| {
            const p_url = p.base_url orelse cfg.base_backend.base_url;
            if (std.mem.eql(u8, p.effectiveModel(), cfg.backend.model) and
                std.mem.eql(u8, p_url, cfg.backend.base_url))
            {
                cfg.active_model_profile = p.effectiveName();
                break;
            }
        }
        return cfg;
    }

    /// Finds a configured `[[models]]` profile by:
    ///   1. exact `name` (case-sensitive, then ASCII case-insensitive),
    ///   2. 1-based numeric index (`"1"`, `"2"`, ...),
    ///   3. exact `model` ID.
    pub fn findModelProfile(self: Config, query: []const u8) ?*const ModelProfile {
        const q = std.mem.trim(u8, query, " \t");
        if (q.len == 0 or self.models.len == 0) return null;
        for (self.models) |*p| {
            if (p.name.len > 0 and std.mem.eql(u8, p.name, q)) return p;
        }
        for (self.models) |*p| {
            if (p.name.len > 0 and std.ascii.eqlIgnoreCase(p.name, q)) return p;
        }
        if (std.fmt.parseInt(usize, q, 10)) |idx| {
            if (idx >= 1 and idx <= self.models.len) return &self.models[idx - 1];
        } else |_| {}
        for (self.models) |*p| {
            if (p.model.len > 0 and std.mem.eql(u8, p.model, q)) return p;
        }
        return null;
    }

    /// Applies `profile` on top of `base_backend` so switching profiles never
    /// leaks endpoint or auth settings from a previously active profile.
    pub fn selectModelProfile(self: *Config, profile: *const ModelProfile) void {
        var next = self.base_backend;
        next.model = profile.effectiveModel();
        if (profile.base_url) |u| if (u.len > 0) {
            next.base_url = u;
        };
        if (profile.timeout_ms) |t| next.timeout_ms = t;
        // If this profile declares its own auth source (or switches base_url without inheriting auth),
        // avoid accidentally leaking the base backend's vault key to a different provider.
        const has_own_auth = (profile.api_key_vault != null) or
            (profile.api_key != null) or
            (profile.api_key_env != null) or
            (profile.api_key_file != null) or
            (profile.api_key_cmd != null);
        const switched_endpoint = profile.base_url != null and
            !std.mem.eql(u8, profile.base_url.?, self.base_backend.base_url);
        if (has_own_auth or switched_endpoint) {
            next.api_key_vault = profile.api_key_vault;
            next.api_key = profile.api_key;
            next.api_key_env = profile.api_key_env orelse "";
            next.api_key_file = profile.api_key_file;
            next.api_key_cmd = profile.api_key_cmd;
        }
        if (profile.ca_file) |ca| next.ca_file = ca;
        // Cross-endpoint switch starts with clean generation params so provider-specific
        // knobs (e.g. local top_k/min_p/enable_thinking) don't leak to OpenAI/DeepSeek.
        if (switched_endpoint) {
            next.setModelParams(.{});
            next.extra_body = null;
        }
        if (profile.context_window orelse profile.context_length) |v| {
            next.context_window = v;
            next.context_length = null;
        }
        if (profile.max_output_tokens) |v| next.max_output_tokens = v;
        if (profile.temperature) |v| next.temperature = v;
        if (profile.top_p) |v| next.top_p = v;
        if (profile.top_k) |v| next.top_k = v;
        if (profile.min_p) |v| next.min_p = v;
        if (profile.max_tokens) |v| next.max_tokens = v;
        if (profile.max_completion_tokens) |v| next.max_completion_tokens = v;
        if (profile.presence_penalty) |v| next.presence_penalty = v;
        if (profile.frequency_penalty) |v| next.frequency_penalty = v;
        if (profile.repetition_penalty) |v| next.repetition_penalty = v;
        if (profile.seed) |v| next.seed = v;
        if (profile.reasoning_effort) |v| next.reasoning_effort = v;
        if (profile.enable_thinking) |v| next.enable_thinking = v;
        if (profile.stop) |v| next.stop = v;
        if (profile.extra_body) |eb| next.extra_body = eb;

        self.backend = next;
        self.active_model_profile = profile.effectiveName();
    }

    /// Selects a configured profile matching `query`, or falls back to setting
    /// `backend.model = query` directly on the current endpoint. Returns the
    /// matched profile if one was found.
    pub fn applyModelChoice(self: *Config, query: []const u8) ?*const ModelProfile {
        if (self.findModelProfile(query)) |p| {
            self.selectModelProfile(p);
            return p;
        }
        self.backend.model = query;
        self.active_model_profile = null;
        return null;
    }

    pub fn applyEnvOverrides(self: *Config, arena: std.mem.Allocator, env: *const Environ.Map) !void {
        if (env.get("SCOOT_MODEL")) |v| if (v.len > 0) {
            const dup = try arena.dupe(u8, v);
            _ = self.applyModelChoice(dup);
        };
        if (env.get("SCOOT_BASE_URL")) |v| if (v.len > 0) {
            self.backend.base_url = try arena.dupe(u8, v);
            self.base_backend.base_url = self.backend.base_url;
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
        var list: std.ArrayList([]const u8) = .empty;
        if (self.backend.api_key_env.len > 0) try list.append(arena, self.backend.api_key_env);
        if (self.base_backend.api_key_env.len > 0 and !std.mem.eql(u8, self.base_backend.api_key_env, self.backend.api_key_env)) {
            try list.append(arena, self.base_backend.api_key_env);
        }
        for (self.models) |m| {
            if (m.api_key_env) |e| {
                if (e.len == 0) continue;
                var dup = false;
                for (list.items) |existing| {
                    if (std.mem.eql(u8, existing, e)) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) try list.append(arena, e);
            }
        }
        return list.items;
    }

    pub fn secretPaths(self: Config, arena: std.mem.Allocator) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        if (self.dirs.token_file.len > 0) try list.append(arena, self.dirs.token_file);
        if (self.dirs.vault_file.len > 0) try list.append(arena, self.dirs.vault_file);
        if (self.dirs.vault_key_file.len > 0) try list.append(arena, self.dirs.vault_key_file);
        if (self.backend.api_key_file) |f| if (f.len > 0) try list.append(arena, f);
        for (self.models) |m| {
            if (m.api_key_file) |f| if (f.len > 0) try list.append(arena, f);
        }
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

test "config: multi-model [[models]] profiles, default selection, and clean switching" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dirs = try paths.Paths.fromHome(arena, "/tmp/scoot_multi_model_test");
    const raw =
        \\[backend]
        \\default = "deepseek"
        \\base_url = "http://127.0.0.1:8900/v1"
        \\model = "Qwen4-35B-A3B-4bit"
        \\timeout_ms = 120000
        \\temperature = 0.6
        \\top_k = 20
        \\
        \\[[models]]
        \\name = "local"
        \\model = "Qwen4-35B-A3B-4bit"
        \\enable_thinking = false
        \\
        \\[[models]]
        \\name = "deepseek"
        \\base_url = "https://api.deepseek.com/v1"
        \\model = "deepseek-chat"
        \\api_key = "vault:deepseek"
        \\api_key_env = "DEEPSEEK_API_KEY"
        \\context_window = 131072
        \\max_output_tokens = 8192
        \\temperature = 1.0
        \\
        \\[[models]]
        \\name = "gpt"
        \\base_url = "https://api.openai.com/v1"
        \\model = "gpt-4.1"
        \\api_key_vault = "openai"
        \\context_length = 128000
        \\reasoning_effort = "medium"
    ;
    var cfg = try Config.parseTomlConfig(arena, dirs, raw, null);
    // Startup selected `default = "deepseek"`: switched endpoint -> top_k=20 from local [backend] is NOT leaked!
    try std.testing.expectEqual(@as(usize, 3), cfg.models.len);
    try std.testing.expectEqualStrings("deepseek", cfg.active_model_profile.?);
    try std.testing.expectEqualStrings("https://api.deepseek.com/v1", cfg.backend.base_url);
    try std.testing.expectEqualStrings("deepseek-chat", cfg.backend.model);
    try std.testing.expectEqualStrings("deepseek", cfg.backendVaultKeyName().?);
    try std.testing.expectEqual(@as(f64, 1.0), cfg.backend.temperature.?);
    try std.testing.expectEqual(@as(u32, 131072), cfg.backend.modelParams().context_window.?);
    try std.testing.expectEqual(@as(u32, 8192), cfg.backend.modelParams().effectiveMaxOutputTokens().?);
    try std.testing.expect(cfg.backend.top_k == null);

    // Switch by 1-based index ("1" -> local) inherits base temperature=0.6 & top_k=20 + applies enable_thinking=false
    const p1 = cfg.applyModelChoice("1");
    try std.testing.expect(p1 != null);
    try std.testing.expectEqualStrings("local", cfg.active_model_profile.?);
    try std.testing.expectEqualStrings("http://127.0.0.1:8900/v1", cfg.backend.base_url);
    try std.testing.expectEqualStrings("Qwen4-35B-A3B-4bit", cfg.backend.model);
    try std.testing.expect(cfg.backendVaultKeyName() == null);
    try std.testing.expectEqual(@as(f64, 0.6), cfg.backend.temperature.?);
    try std.testing.expectEqual(@as(u32, 20), cfg.backend.top_k.?);
    try std.testing.expectEqual(false, cfg.backend.enable_thinking.?);
    try std.testing.expect(cfg.backend.max_tokens == null);

    // Switch by model ID ("gpt-4.1" -> gpt profile)
    const p3 = cfg.applyModelChoice("gpt-4.1");
    try std.testing.expect(p3 != null);
    try std.testing.expectEqualStrings("gpt", cfg.active_model_profile.?);
    try std.testing.expectEqualStrings("https://api.openai.com/v1", cfg.backend.base_url);
    try std.testing.expectEqualStrings("openai", cfg.backendVaultKeyName().?);
    try std.testing.expectEqualStrings("medium", cfg.backend.reasoning_effort.?);
    try std.testing.expect(cfg.backend.top_k == null);
    try std.testing.expect(cfg.backend.enable_thinking == null);

    // Ad-hoc raw model ID stays on current endpoint
    const adhoc = cfg.applyModelChoice("gpt-4.1-mini");
    try std.testing.expect(adhoc == null);
    try std.testing.expect(cfg.active_model_profile == null);
    try std.testing.expectEqualStrings("gpt-4.1-mini", cfg.backend.model);
    try std.testing.expectEqualStrings("https://api.openai.com/v1", cfg.backend.base_url);

    // Secret env names include all configured profiles' env vars
    const envs = try cfg.secretEnvNames(arena);
    var has_ds_env = false;
    for (envs) |e| {
        if (std.mem.eql(u8, e, "DEEPSEEK_API_KEY")) has_ds_env = true;
    }
    try std.testing.expect(has_ds_env);
}
