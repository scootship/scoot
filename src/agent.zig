//! Core agent execution loop using native LLM tool calling and streaming.
//!
//! Each turn sends the conversation plus built-in & discovered MCP tool schemas
//! to the LLM, streams reasoning/content deltas live to the attached EventSink,
//! guards/confirms any requested tool calls, executes them, and loops until the
//! model produces a final answer (or hits `max_turns`).
const std = @import("std");
const llm = @import("llm.zig");
const session = @import("session.zig");
const compressor = @import("compressor.zig");
const tools = @import("tools/tools.zig");
const audit = @import("audit.zig");
const policy = @import("policy.zig");
const pathsafe = @import("paths.zig");
const jsonio = @import("jsonio.zig");
const obs = @import("obs.zig");
const secret = @import("secret.zig");
const vault_mod = @import("vault.zig");

pub const default_context_budget_bytes: usize = 200_000;

pub const system_prompt =
    \\You are Scoot, a fast, pragmatic local AI assistant in the user's terminal.
    \\Use the provided tools to inspect files, search directories, edit code, run commands, or invoke connected MCP tools.
    \\
    \\Guidelines:
    \\- Prefer file_read, grep (supports directories and files), glob, file_edit, and file_write over shelling out for basic file tasks.
    \\- file_read displays 1-based line numbers; pass offset/limit for large files.
    \\- file_edit requires `old` to match exactly once; read the file first if unsure.
    \\- For bash, run non-interactive commands that exit cleanly.
    \\- When you have enough information, reply directly and concisely to the user.
;

pub const BuiltinTool = enum {
    bash,
    file_read,
    file_write,
    file_edit,
    grep,
    glob,
    outline,
    http_request,
    skill,
    recall,
};

pub const Event = union(enum) {
    thinking: struct { turn: u32 },
    reasoning_delta: struct { chunk: []const u8 },
    content_delta: struct { chunk: []const u8 },
    tool_start: struct { turn: u32, name: []const u8, arguments: []const u8 },
    tool_result: struct { turn: u32, name: []const u8, output: []const u8, denied: bool },
    final: struct { turn: u32, reply: []const u8 },
    usage: struct { turn: u32, turn_usage: llm.Usage, total_usage: llm.Usage },
    compacted: struct { turn: u32, used_bytes: usize },
};

pub const EventSink = struct {
    ctx: *anyopaque,
    emitFn: *const fn (*anyopaque, Event) void,

    pub fn emit(self: *const EventSink, ev: Event) void {
        self.emitFn(self.ctx, ev);
    }
};

pub const ConfirmDecision = enum {
    allow_once,
    allow_session,
    deny,
};

pub const ConfirmHook = struct {
    ctx: *anyopaque,
    askFn: *const fn (*anyopaque, tool_name: []const u8, arguments: []const u8) ConfirmDecision,

    pub fn ask(self: ConfirmHook, tool_name: []const u8, arguments: []const u8) ConfirmDecision {
        return self.askFn(self.ctx, tool_name, arguments);
    }
};

pub const CompleteFn = *const fn (
    ctx: *anyopaque,
    arena: std.mem.Allocator,
    messages: []const llm.Message,
    opts: llm.ChatOptions,
) anyerror!llm.Completion;

pub const SkillRef = struct { name: []const u8, dir: []const u8 };

const BashArgs = struct { command: []const u8 };
const FileReadArgs = struct { path: []const u8, offset: ?usize = null, limit: ?usize = null };
const FileWriteArgs = struct { path: []const u8, content: []const u8 };
const FileEditArgs = struct { path: []const u8, old: []const u8, new: []const u8 };
const GrepArgs = struct { pattern: []const u8, path: []const u8 = ".", context: ?usize = null };
const GlobArgs = struct { pattern: []const u8, root: []const u8 = "." };
const OutlineArgs = struct { path: []const u8 };
const HttpArgs = struct { method: []const u8 = "GET", url: []const u8, body: ?[]const u8 = null, headers: ?std.json.Value = null };
const SkillArgs = struct { name: []const u8, path: []const u8 = "SKILL.md" };
const RecallArgs = struct { query: ?[]const u8 = null, seq: ?usize = null, context: ?usize = null, limit: ?usize = null };

fn parseToolArgs(comptime T: type, arena: std.mem.Allocator, input: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, input, .{
        .ignore_unknown_fields = true,
    }) catch error.MalformedArgs;
}

const builtin_tool_defs = [_]llm.ToolDef{
    .{
        .name = "bash",
        .description = "Run a non-interactive POSIX shell command (/bin/sh -c) with a timeout.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\",\"description\":\"Shell command to execute\"}},\"required\":[\"command\"]}",
    },
    .{
        .name = "file_read",
        .description = "Read a file with 1-based line numbers. Use offset/limit for large files.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"offset\":{\"type\":\"integer\",\"description\":\"1-based start line\"},\"limit\":{\"type\":\"integer\",\"description\":\"Max lines to read\"}},\"required\":[\"path\"]}",
    },
    .{
        .name = "file_write",
        .description = "Write complete content to a file, creating parent directories if needed.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}",
    },
    .{
        .name = "file_edit",
        .description = "Replace one exact unique text span in a file.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"}},\"required\":[\"path\",\"old\",\"new\"]}",
    },
    .{
        .name = "grep",
        .description = "Search for a regex pattern in a file or recursively in a directory.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\",\"description\":\"File or directory path (default '.')\"},\"context\":{\"type\":\"integer\",\"description\":\"Context lines around matches (single file)\"}},\"required\":[\"pattern\"]}",
    },
    .{
        .name = "glob",
        .description = "Find file paths matching a glob pattern (*, **, ?).",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"root\":{\"type\":\"string\",\"description\":\"Start directory (default '.')\"}},\"required\":[\"pattern\"]}",
    },
    .{
        .name = "outline",
        .description = "Extract a structural outline (functions, types, headings) of a file.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
    },
    .{
        .name = "http_request",
        .description = "Make an HTTP/HTTPS request and return status and response body. Headers/url/body may reference vault secrets as `vault:<name>` or `${vault:<name>}`.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"url\":{\"type\":\"string\"},\"method\":{\"type\":\"string\",\"enum\":[\"GET\",\"POST\",\"PUT\",\"DELETE\",\"HEAD\",\"PATCH\"]},\"headers\":{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\"}},\"body\":{\"type\":\"string\"}},\"required\":[\"url\"]}",
    },
    .{
        .name = "recall",
        .description = "Recall earlier verbatim messages from the current session transcript.",
        .parameters_json = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"},\"seq\":{\"type\":\"integer\"},\"context\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}}}",
    },
};

const skill_tool_def = llm.ToolDef{
    .name = "skill",
    .description = "Read instructions or resource files from a loaded local skill.",
    .parameters_json = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"},\"path\":{\"type\":\"string\",\"description\":\"Relative file inside skill dir (default SKILL.md)\"}},\"required\":[\"name\"]}",
};

pub const Agent = struct {
    io: std.Io,
    complete_ctx: *anyopaque,
    complete_fn: CompleteFn,
    max_turns: u32 = 32,
    context_budget_bytes: usize = default_context_budget_bytes,
    /// Optional active model context window (tokens) for token-aware compaction.
    context_window: ?u32 = null,
    /// Optional active model max output tokens (reserved from context_window).
    max_output_tokens: ?u32 = null,
    compactor: compressor.Compressor = .{ .extractive = {} },
    tool_timeout_ms: u64 = 30_000,
    audit: ?*audit.Logger = null,
    policy_mode: policy.Mode = .confirm,
    confine_writes: bool = false,
    block_internal_http: bool = false,
    ca_file: ?[]const u8 = null,
    env: ?*const std.process.Environ.Map = null,
    secret_env_names: []const []const u8 = &.{},
    secret_paths: []const []const u8 = &.{},
    redact_secret_values: []const []const u8 = &.{},
    stream: bool = true,
    events: ?*const EventSink = null,
    confirm: ?ConfirmHook = null,
    session_auto_approve: bool = false,
    skills: []const SkillRef = &.{},
    mcp: ?*tools.mcp.Manager = null,
    vault: ?*const vault_mod.Vault = null,
    usage: llm.Usage = .{},
    last_turn_prompt_tokens: u64 = 0,

    pub fn initClient(client: *llm.Client) Agent {
        return .{ .io = client.io, .complete_ctx = client, .complete_fn = clientComplete };
    }

    pub fn initGuard(io: std.Io) Agent {
        return .{ .io = io, .complete_ctx = undefined, .complete_fn = guardOnlyComplete };
    }

    pub fn syncModelParams(self: *Agent, params: llm.ModelParams) void {
        self.context_window = params.context_window;
        self.max_output_tokens = params.effectiveMaxOutputTokens();
    }

    pub fn effectiveContextBudgetBytes(self: Agent) usize {
        if (self.context_window) |cw| {
            const reserve: u32 = @min(self.max_output_tokens orelse 4096, cw / 4);
            const avail: usize = if (cw > reserve) cw - reserve else cw / 2;
            const derived = avail * 3;
            if (self.context_budget_bytes != 0 and self.context_budget_bytes != default_context_budget_bytes) {
                return @min(self.context_budget_bytes, derived);
            }
            return derived;
        }
        return self.context_budget_bytes;
    }

    fn guardOnlyComplete(_: *anyopaque, _: std.mem.Allocator, _: []const llm.Message, _: llm.ChatOptions) anyerror!llm.Completion {
        return error.GuardOnlyAgent;
    }

    /// Runs the native tool-calling loop until the assistant produces a final
    /// response (with no tool calls) or `max_turns` is reached.
    pub fn run(self: *Agent, backing: std.mem.Allocator, sess: *session.Session) ![]const u8 {
        var turn: u32 = 0;
        while (turn < self.max_turns) : (turn += 1) {
            var arena_state = std.heap.ArenaAllocator.init(backing);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const effective_budget = self.effectiveContextBudgetBytes();
            const token_trigger: ?u64 = if (self.context_window) |cw| blk: {
                const reserve: u32 = @min(self.max_output_tokens orelse 4096, cw / 4);
                const avail: u64 = if (cw > reserve) cw - reserve else cw / 2;
                break :blk (avail * 85) / 100;
            } else null;
            if (effective_budget != 0) {
                var used = historyBytes(sess.items());
                const over_tokens = if (token_trigger) |tt| self.last_turn_prompt_tokens > tt else false;
                if (used > effective_budget or over_tokens) {
                    const target = if (over_tokens) @min(effective_budget, (used * 65) / 100) else effective_budget;
                    const compacted = self.compactor.compact(backing, sess, .{
                        .keep_recent = 10,
                        .target_budget_bytes = @max(target, 4096),
                        .io = self.io,
                    }) catch false;
                    if (compacted) {
                        used = historyBytes(sess.items());
                        self.last_turn_prompt_tokens = 0;
                        self.emitEvent(.{ .compacted = .{ .turn = turn + 1, .used_bytes = used } });
                    }
                    if (used > effective_budget) return error.ContextBudgetExceeded;
                }
            }

            const tool_defs = try self.collectToolDefs(arena);
            self.emitEvent(.{ .thinking = .{ .turn = turn + 1 } });

            var stream_bridge = StreamBridge{ .agent = self };
            const completion = try self.complete_fn(self.complete_ctx, arena, sess.items(), .{
                .tools = tool_defs,
                .stream = self.stream,
                .sink = if (self.events != null) .{
                    .ctx = &stream_bridge,
                    .on_reasoning = StreamBridge.onReasoning,
                    .on_content = StreamBridge.onContent,
                } else null,
            });

            if (completion.usage.has_usage) {
                self.usage.add(completion.usage);
                self.last_turn_prompt_tokens = completion.usage.prompt_tokens;
                self.emitEvent(.{ .usage = .{
                    .turn = turn + 1,
                    .turn_usage = completion.usage,
                    .total_usage = self.usage,
                } });
                if (self.audit) |lg| {
                    var ub: [160]u8 = undefined;
                    const umsg = std.fmt.bufPrint(
                        &ub,
                        "usage turn={d} prompt={d} completion={d} total={d} cached={d} reasoning={d}",
                        .{ turn + 1, completion.usage.prompt_tokens, completion.usage.completion_tokens, completion.usage.total_tokens, completion.usage.cached_tokens, completion.usage.reasoning_tokens },
                    ) catch "usage";
                    lg.log(.observation, umsg) catch {};
                }
            }

            if (completion.reasoning.len > 0) {
                if (self.audit) |lg| lg.log(.thought, self.redacted(arena, completion.reasoning)) catch {};
            }

            // No tool calls -> final answer!
            if (completion.tool_calls.len == 0) {
                try sess.append(backing, .assistant, completion.content);
                if (self.audit) |lg| lg.log(.final, self.redacted(arena, completion.content)) catch {};
                self.emitEvent(.{ .final = .{ .turn = turn + 1, .reply = completion.content } });
                return try backing.dupe(u8, completion.content);
            }

            // Record assistant message with its requested tool_calls.
            try sess.appendAssistantToolCalls(backing, completion.content, completion.tool_calls);

            // Execute each tool call and feed back matching role="tool" messages.
            for (completion.tool_calls) |tc| {
                if (self.audit) |lg| {
                    const line = std.fmt.allocPrint(arena, "{s} {s}", .{ tc.name, tc.arguments }) catch tc.name;
                    lg.log(.tool_call, self.redacted(arena, line)) catch {};
                }
                self.emitEvent(.{ .tool_start = .{
                    .turn = turn + 1,
                    .name = tc.name,
                    .arguments = tc.arguments,
                } });

                const decision = self.guardTool(arena, tc.name, tc.arguments);
                switch (decision) {
                    .deny => |reason| {
                        const msg = try std.fmt.allocPrint(arena, "[Denied] {s}", .{reason});
                        if (self.audit) |lg| lg.log(.policy_deny, self.redacted(arena, msg)) catch {};
                        self.emitEvent(.{ .tool_result = .{ .turn = turn + 1, .name = tc.name, .output = msg, .denied = true } });
                        try sess.appendToolResult(backing, tc.id, msg);
                        continue;
                    },
                    .allow => {},
                }

                // Interactive confirmation in `.confirm` mode for mutating/external actions.
                if (self.policy_mode == .confirm and !self.session_auto_approve and self.needsConfirmation(tc.name, tc.arguments)) {
                    if (self.confirm) |hook| {
                        switch (hook.ask(tc.name, tc.arguments)) {
                            .allow_once => {},
                            .allow_session => self.session_auto_approve = true,
                            .deny => {
                                const msg = "[Denied by user] The user declined this tool call. Ask or try a safer approach.";
                                if (self.audit) |lg| lg.log(.policy_deny, msg) catch {};
                                self.emitEvent(.{ .tool_result = .{ .turn = turn + 1, .name = tc.name, .output = msg, .denied = true } });
                                try sess.appendToolResult(backing, tc.id, msg);
                                continue;
                            },
                        }
                    }
                }

                const output = self.execTool(arena, sess, tc.name, tc.arguments) catch |err|
                    try toolErrorText(arena, err);
                if (self.audit) |lg| lg.log(.observation, self.redacted(arena, output)) catch {};
                self.emitEvent(.{ .tool_result = .{
                    .turn = turn + 1,
                    .name = tc.name,
                    .output = output,
                    .denied = false,
                } });
                try sess.appendToolResult(backing, tc.id, output);
            }
        }
        return error.MaxTurnsExceeded;
    }

    fn collectToolDefs(self: *const Agent, arena: std.mem.Allocator) ![]const llm.ToolDef {
        var list: std.ArrayList(llm.ToolDef) = .empty;
        for (builtin_tool_defs) |d| {
            // In readonly mode, hide write/shell tools so the model doesn't waste turns trying them.
            if (self.policy_mode == .readonly) {
                if (std.mem.eql(u8, d.name, "bash") or
                    std.mem.eql(u8, d.name, "file_write") or
                    std.mem.eql(u8, d.name, "file_edit") or
                    std.mem.eql(u8, d.name, "http_request")) continue;
            }
            try list.append(arena, d);
        }
        if (self.skills.len > 0) {
            try list.append(arena, skill_tool_def);
        }
        if (self.mcp) |mgr| {
            if (self.policy_mode != .readonly) {
                try mgr.appendToolDefs(arena, &list);
            }
        }
        return list.items;
    }

    fn needsConfirmation(self: *const Agent, name: []const u8, raw_args: []const u8) bool {
        _ = self;
        const bt = std.meta.stringToEnum(BuiltinTool, name) orelse {
            // MCP tools ask confirmation in confirm mode.
            return std.mem.startsWith(u8, name, "mcp__");
        };
        return switch (bt) {
            .file_read, .grep, .glob, .outline, .skill, .recall => false,
            .bash, .file_write, .file_edit => true,
            .http_request => std.mem.indexOf(u8, raw_args, "\"POST\"") != null or
                std.mem.indexOf(u8, raw_args, "\"PUT\"") != null or
                std.mem.indexOf(u8, raw_args, "\"DELETE\"") != null or
                std.mem.indexOf(u8, raw_args, "\"PATCH\"") != null,
        };
    }

    pub fn guardTool(self: *Agent, arena: std.mem.Allocator, name: []const u8, input: []const u8) policy.Decision {
        if (std.mem.startsWith(u8, name, "mcp__")) {
            switch (policy.evaluateTool(.net_write, self.policy_mode)) {
                .deny => |r| return .{ .deny = r },
                .allow => {},
            }
            const mgr = self.mcp orelse return .{ .deny = "no MCP manager connected" };
            if (mgr.findToolByQualifiedName(name) == null) return .{ .deny = "unknown MCP tool" };
            return .allow;
        }
        const bt = std.meta.stringToEnum(BuiltinTool, name) orelse return .{ .deny = "unknown tool" };
        return switch (bt) {
            .bash => blk: {
                const args = parseToolArgs(BashArgs, arena, input) catch break :blk .{ .deny = "invalid bash arguments" };
                break :blk policy.evaluate(arena, args.command, self.policy_mode);
            },
            .file_read, .grep, .glob, .outline => self.guardLocalRead(arena, bt, input),
            .file_write, .file_edit => self.guardWrite(arena, bt, input),
            .http_request => self.guardHttp(arena, input),
            .skill, .recall => .allow,
        };
    }

    fn guardLocalRead(self: *Agent, arena: std.mem.Allocator, bt: BuiltinTool, input: []const u8) policy.Decision {
        switch (policy.evaluateTool(.read, self.policy_mode)) {
            .deny => |r| return .{ .deny = r },
            .allow => {},
        }
        const path: []const u8 = switch (bt) {
            .file_read => (parseToolArgs(FileReadArgs, arena, input) catch return .{ .deny = "invalid file_read args" }).path,
            .grep => (parseToolArgs(GrepArgs, arena, input) catch return .{ .deny = "invalid grep args" }).path,
            .glob => (parseToolArgs(GlobArgs, arena, input) catch return .{ .deny = "invalid glob args" }).root,
            .outline => (parseToolArgs(OutlineArgs, arena, input) catch return .{ .deny = "invalid outline args" }).path,
            else => return .allow,
        };
        switch (policy.evaluateSecretPath(path, self.policy_mode, self.secret_paths)) {
            .deny => |r| return .{ .deny = r },
            .allow => {},
        }
        return policy.evaluateReadPath(path, self.policy_mode);
    }

    fn guardWrite(self: *Agent, arena: std.mem.Allocator, bt: BuiltinTool, input: []const u8) policy.Decision {
        switch (policy.evaluateTool(.write, self.policy_mode)) {
            .deny => |r| return .{ .deny = r },
            .allow => {},
        }
        if (!self.confine_writes) return .allow;
        const path: []const u8 = switch (bt) {
            .file_write => (parseToolArgs(FileWriteArgs, arena, input) catch return .{ .deny = "invalid file_write args" }).path,
            .file_edit => (parseToolArgs(FileEditArgs, arena, input) catch return .{ .deny = "invalid file_edit args" }).path,
            else => return .allow,
        };
        switch (policy.evaluateWritePath(path, self.policy_mode, self.confine_writes)) {
            .deny => |r| return .{ .deny = r },
            .allow => {},
        }
        if (self.policy_mode == .guarded and pathsafe.writeEscapesBase(self.io, arena, ".", path))
            return .{ .deny = "write confinement: symlink escapes project directory" };
        return .allow;
    }

    fn guardHttp(self: *Agent, arena: std.mem.Allocator, input: []const u8) policy.Decision {
        const args = parseToolArgs(HttpArgs, arena, input) catch return .{ .deny = "invalid http_request args" };
        const cap: policy.Capability = blk: {
            const m = tools.http.methodFromString(args.method) orelse break :blk .net_write;
            break :blk if (tools.http.isWrite(m)) .net_write else .net_read;
        };
        switch (policy.evaluateTool(cap, self.policy_mode)) {
            .deny => |r| return .{ .deny = r },
            .allow => {},
        }
        return policy.evaluateHttpUrl(args.url, self.policy_mode, self.block_internal_http);
    }

    fn execTool(self: *Agent, arena: std.mem.Allocator, sess: *const session.Session, name: []const u8, input: []const u8) ![]const u8 {
        if (std.mem.startsWith(u8, name, "mcp__")) {
            const mgr = self.mcp orelse return error.McpNotConnected;
            return try mgr.callQualified(arena, name, input);
        }
        const bt = std.meta.stringToEnum(BuiltinTool, name) orelse return error.UnknownAction;
        return switch (bt) {
            .bash => blk: {
                const args = try parseToolArgs(BashArgs, arena, input);
                const environ_map = try self.subprocessEnviron(arena);
                const res = try tools.bash.run(arena, self.io, args.command, .{
                    .timeout_ms = self.tool_timeout_ms,
                    .environ_map = environ_map,
                });
                break :blk try formatBashResult(arena, res);
            },
            .file_read => blk: {
                const args = try parseToolArgs(FileReadArgs, arena, input);
                break :blk try formatFileRead(arena, self.io, args);
            },
            .file_write => blk: {
                const args = try parseToolArgs(FileWriteArgs, arena, input);
                try tools.file.write(self.io, args.path, args.content);
                break :blk try std.fmt.allocPrint(arena, "Wrote {s} ({d} bytes).", .{ args.path, args.content.len });
            },
            .file_edit => blk: {
                const args = try parseToolArgs(FileEditArgs, arena, input);
                const out = try tools.file.edit(arena, self.io, args.path, args.old, args.new, tools.file.default_read_limit);
                break :blk try std.fmt.allocPrint(arena, "Edited {s}: replaced 1 occurrence ({d} bytes).", .{ args.path, out.len });
            },
            .grep => blk: {
                const args = try parseToolArgs(GrepArgs, arena, input);
                break :blk try formatGrep(arena, self.io, args);
            },
            .glob => blk: {
                const args = try parseToolArgs(GlobArgs, arena, input);
                const paths = try tools.search.glob(arena, self.io, args.pattern, args.root, tools.search.default_max_results);
                break :blk try formatGlob(arena, args.pattern, paths);
            },
            .outline => blk: {
                const args = try parseToolArgs(OutlineArgs, arena, input);
                break :blk try formatOutline(arena, self.io, args);
            },
            .http_request => blk: {
                const args = try parseToolArgs(HttpArgs, arena, input);
                const method = tools.http.methodFromString(args.method) orelse return error.UnknownMethod;
                const resolved_url = if (self.vault) |v| try v.interpolate(arena, args.url) else args.url;
                const resolved_body: ?[]const u8 = if (args.body) |b|
                    (if (self.vault) |v| try v.interpolate(arena, b) else b)
                else
                    null;
                var hdrs: std.ArrayList(std.http.Header) = .empty;
                if (args.headers) |hv| {
                    if (hv == .object) {
                        var it = hv.object.iterator();
                        while (it.next()) |e| {
                            if (e.value_ptr.* != .string) continue;
                            const val = if (self.vault) |v|
                                try v.interpolate(arena, e.value_ptr.string)
                            else
                                e.value_ptr.string;
                            try hdrs.append(arena, .{ .name = e.key_ptr.*, .value = val });
                        }
                    }
                }
                const resp = try tools.http.request(arena, self.io, method, resolved_url, resolved_body, .{
                    .timeout_ms = self.tool_timeout_ms,
                    .ca_file = self.ca_file,
                    .extra_headers = hdrs.items,
                });
                const formatted = try formatHttp(arena, args.url, resp);
                break :blk self.redacted(arena, formatted);
            },
            .skill => blk: {
                const args = try parseToolArgs(SkillArgs, arena, input);
                break :blk try self.readSkill(arena, args.name, args.path);
            },
            .recall => blk: {
                const args = try parseToolArgs(RecallArgs, arena, input);
                break :blk try formatRecall(arena, sess, args);
            },
        };
    }

    fn subprocessEnviron(self: *Agent, arena: std.mem.Allocator) !?*const std.process.Environ.Map {
        const source = self.env orelse return null;
        if (self.secret_env_names.len == 0) return source;
        const scrubbed = try arena.create(std.process.Environ.Map);
        scrubbed.* = try secret.scrubEnvForSubprocess(arena, source, self.secret_env_names);
        return scrubbed;
    }

    fn redacted(self: *const Agent, arena: std.mem.Allocator, text: []const u8) []const u8 {
        if (self.redact_secret_values.len == 0) return text;
        return secret.redactSecretsInText(arena, text, self.redact_secret_values) catch text;
    }

    fn readSkill(self: *Agent, arena: std.mem.Allocator, name: []const u8, rel: []const u8) ![]const u8 {
        const dir = for (self.skills) |s| {
            if (std.mem.eql(u8, s.name, name)) break s.dir;
        } else return try std.fmt.allocPrint(arena, "Skill '{s}' not found.", .{name});

        const sub = blk: {
            const t = std.mem.trim(u8, rel, " \t\r\n");
            break :blk if (t.len == 0) "SKILL.md" else t;
        };
        if (std.fs.path.isAbsolute(sub) or pathHasDotDot(sub))
            return arena.dupe(u8, "Skill path must be relative and stay inside the skill directory.");
        const full = try std.fs.path.join(arena, &.{ dir, sub });
        if (pathsafe.realPathEscapes(self.io, arena, dir, full))
            return arena.dupe(u8, "Skill path escapes skill directory.");
        const content = tools.file.read(arena, self.io, full, .limited(1 << 20)) catch |err|
            return std.fmt.allocPrint(arena, "Failed reading skill {s}/{s}: {s}", .{ name, sub, @errorName(err) });
        return obs.truncateTokens(arena, content, 8000);
    }

    inline fn emitEvent(self: *Agent, ev: Event) void {
        if (self.events) |s| s.emit(ev);
    }
};

const StreamBridge = struct {
    agent: *Agent,

    fn onReasoning(ctx: *anyopaque, chunk: []const u8) void {
        const self: *StreamBridge = @ptrCast(@alignCast(ctx));
        self.agent.emitEvent(.{ .reasoning_delta = .{ .chunk = chunk } });
    }

    fn onContent(ctx: *anyopaque, chunk: []const u8) void {
        const self: *StreamBridge = @ptrCast(@alignCast(ctx));
        self.agent.emitEvent(.{ .content_delta = .{ .chunk = chunk } });
    }
};

fn clientComplete(
    ctx: *anyopaque,
    arena: std.mem.Allocator,
    messages: []const llm.Message,
    opts: llm.ChatOptions,
) anyerror!llm.Completion {
    const client: *llm.Client = @ptrCast(@alignCast(ctx));
    return client.chat(arena, messages, opts);
}

fn formatFileRead(arena: std.mem.Allocator, io: std.Io, args: FileReadArgs) ![]const u8 {
    const off = args.offset orelse 1;
    const win = try tools.file.readLineRange(arena, io, args.path, tools.file.default_read_limit, off, args.limit);
    if (win.total_lines == 0) return std.fmt.allocPrint(arena, "{s}: empty file.", .{args.path});
    if (win.start_line == 0) return std.fmt.allocPrint(arena, "{s}: offset {d} exceeds {d} lines.", .{ args.path, off, win.total_lines });

    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{s} (lines {d}-{d} of {d}):\n", .{ args.path, win.start_line, win.end_line, win.total_lines });
    var ln = win.start_line;
    var it = std.mem.splitScalar(u8, win.text, '\n');
    while (it.next()) |line| : (ln += 1) {
        try w.print("{d}: {s}\n", .{ ln, line });
    }
    return obs.truncateTokens(arena, aw.written(), 3000);
}

fn formatGrep(arena: std.mem.Allocator, io: std.Io, args: GrepArgs) ![]const u8 {
    const target = if (args.path.len == 0) "." else args.path;
    const ctx = args.context orelse 0;
    const st = try std.Io.Dir.cwd().statFile(io, target, .{});

    if (st.kind != .directory and ctx > 0) {
        const blocks = try tools.search.grepFileContext(arena, io, args.pattern, target, tools.search.default_max_hits, ctx);
        if (blocks.len == 0) return std.fmt.allocPrint(arena, "No matches for /{s}/ in {s}.", .{ args.pattern, target });
        var aw: std.Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        for (blocks, 0..) |b, bi| {
            if (bi != 0) try w.writeAll("--\n");
            for (b.lines, b.hit_mask, 0..) |line, is_hit, k| {
                const sep: u8 = if (is_hit) ':' else '-';
                try w.print("{s}:{d}{c}{s}\n", .{ target, b.start_line + k, sep, line });
            }
        }
        return obs.truncateTokens(arena, aw.written(), 2500);
    }

    const hits = try tools.search.grepPath(arena, io, args.pattern, target, tools.search.default_max_hits);
    if (hits.len == 0) return std.fmt.allocPrint(arena, "No matches for /{s}/ in {s}.", .{ args.pattern, target });
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("Found {d} matches in {s}:\n", .{ hits.len, target });
    for (hits) |h| {
        try w.print("{s}:{d}:{s}\n", .{ h.path, h.line, h.text });
    }
    return obs.truncateTokens(arena, aw.written(), 2500);
}

fn formatGlob(arena: std.mem.Allocator, pattern: []const u8, paths: []const []const u8) ![]const u8 {
    if (paths.len == 0) return std.fmt.allocPrint(arena, "No files matched {s}.", .{pattern});
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("Matched {d} paths:\n", .{paths.len});
    for (paths) |p| try w.print("{s}\n", .{p});
    return obs.truncateTokens(arena, aw.written(), 2000);
}

fn formatOutline(arena: std.mem.Allocator, io: std.Io, args: OutlineArgs) ![]const u8 {
    const content = try tools.file.read(arena, io, args.path, tools.file.default_read_limit);
    const lang = tools.outline.detectLang(args.path);
    const res = try tools.outline.extract(arena, content, lang);
    if (res.entries.len == 0) return std.fmt.allocPrint(arena, "No outline items found in {s}.", .{args.path});
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    for (res.entries) |e| try w.print("{d}: {s}\n", .{ e.line, e.text });
    return obs.truncateTokens(arena, aw.written(), 2000);
}

fn formatHttp(arena: std.mem.Allocator, url: []const u8, resp: tools.http.Response) ![]const u8 {
    if (resp.timed_out) return std.fmt.allocPrint(arena, "HTTP {s} timed out.", .{url});
    if (resp.err) |e| return std.fmt.allocPrint(arena, "HTTP {s} failed: {s}", .{ url, e });
    const clipped = try obs.truncateTokens(arena, resp.body, 2500);
    return std.fmt.allocPrint(arena, "HTTP {d} ({d} bytes):\n{s}", .{ resp.status, resp.body.len, clipped });
}

fn formatBashResult(arena: std.mem.Allocator, r: tools.Result) ![]u8 {
    if (r.timed_out) return arena.dupe(u8, "Command timed out and was terminated.");
    const out = try obs.optimizeStream(arena, r.stdout, 1500);
    const err = try obs.optimizeStream(arena, r.stderr, 800);
    if (err.len == 0) {
        return std.fmt.allocPrint(arena, "exit_code={d}\n{s}", .{ r.exit_code, out });
    }
    return std.fmt.allocPrint(arena, "exit_code={d}\n--- stdout ---\n{s}\n--- stderr ---\n{s}", .{ r.exit_code, out, err });
}

fn formatRecall(arena: std.mem.Allocator, sess: *const session.Session, args: RecallArgs) ![]const u8 {
    const msgs = sess.archiveItems();
    if (msgs.len == 0) return arena.dupe(u8, "Session transcript is empty.");
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    const context = @min(args.context orelse 0, 3);
    if (args.seq) |seq| {
        if (seq == 0 or seq > msgs.len) return std.fmt.allocPrint(arena, "seq {d} out of range 1..{d}", .{ seq, msgs.len });
        const idx = seq - 1;
        const start = if (idx > context) idx - context else 0;
        const end = @min(msgs.len, idx + context + 1);
        for (start..end) |i| try w.print("[{d}] {s}: {s}\n", .{ i + 1, @tagName(msgs[i].role), msgs[i].content });
        return obs.truncateTokens(arena, aw.written(), 3000);
    }
    const q = std.mem.trim(u8, args.query orelse return arena.dupe(u8, "Provide query or seq."), " \t\r\n");
    if (q.len == 0) return arena.dupe(u8, "Query must not be empty.");
    const limit = @min(args.limit orelse 8, 20);
    var hits: usize = 0;
    for (msgs, 0..) |m, i| {
        if (hits >= limit) break;
        if (std.mem.indexOf(u8, m.content, q) != null) {
            hits += 1;
            try w.print("[{d}] {s}: {s}\n", .{ i + 1, @tagName(m.role), m.content });
        }
    }
    if (hits == 0) return std.fmt.allocPrint(arena, "No matches in transcript for '{s}'.", .{q});
    return obs.truncateTokens(arena, aw.written(), 3000);
}

fn toolErrorText(arena: std.mem.Allocator, err: anyerror) ![]u8 {
    const hint = switch (err) {
        error.MalformedArgs => "Invalid JSON arguments for tool.",
        error.FileNotFound => "File or directory not found.",
        error.PatternNotFound => "file_edit old text not found; inspect the file with file_read first.",
        error.AmbiguousMatch => "file_edit old text matched multiple places; provide more surrounding context.",
        error.EmptyPattern => "file_edit old text must not be empty.",
        error.InvalidPattern => "Invalid regex pattern.",
        error.AccessDenied => "Access denied.",
        error.IsDir => "Path is a directory, not a file.",
        error.McpToolNotFound => "MCP tool not found.",
        error.McpNotConnected => "MCP server is not connected.",
        error.SecretNotFound => "Referenced vault secret name does not exist in the vault.",
        else => @errorName(err),
    };
    return std.fmt.allocPrint(arena, "Error: {s}", .{hint});
}

fn historyBytes(messages: []const llm.Message) usize {
    var total: usize = 0;
    for (messages) |m| {
        total += m.content.len;
        for (m.tool_calls) |tc| total += tc.name.len + tc.arguments.len;
    }
    return total;
}

fn pathHasDotDot(p: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, p, "/\\");
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return true;
    return false;
}

test "agent: native tool call loop runs file_write, file_read, and returns final answer" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/scoot_agent_native_test";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const Brain = struct {
        step: usize = 0,
        fn complete(ctx: *anyopaque, arena: std.mem.Allocator, _: []const llm.Message, opts: llm.ChatOptions) anyerror!llm.Completion {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expect(opts.tools.len >= 5);
            self.step += 1;
            return switch (self.step) {
                1 => .{
                    .tool_calls = try arena.dupe(llm.ToolCall, &.{.{
                        .id = "c1",
                        .name = "file_write",
                        .arguments = "{\"path\":\"/tmp/scoot_agent_native_test/sub/hello.txt\",\"content\":\"line1\\nline2\"}",
                    }}),
                },
                2 => .{
                    .tool_calls = try arena.dupe(llm.ToolCall, &.{.{
                        .id = "c2",
                        .name = "file_read",
                        .arguments = "{\"path\":\"/tmp/scoot_agent_native_test/sub/hello.txt\"}",
                    }}),
                },
                else => .{ .content = "All done!" },
            };
        }
    };

    var brain = Brain{};
    var ag = Agent{
        .io = io,
        .complete_ctx = &brain,
        .complete_fn = Brain.complete,
        .policy_mode = .unrestricted,
    };
    var sess = session.Session.init("test");
    defer sess.deinit(gpa);
    try sess.append(gpa, .system, system_prompt);
    try sess.append(gpa, .user, "write and read hello.txt");

    const reply = try ag.run(gpa, &sess);
    defer gpa.free(reply);
    try std.testing.expectEqualStrings("All done!", reply);
    // Verify file_read observation contained 1-based line numbers.
    try std.testing.expect(std.mem.indexOf(u8, sess.items()[5].content, "1: line1") != null);
}

test "agent: confirm hook can deny a tool call gracefully" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const Brain = struct {
        step: usize = 0,
        fn complete(ctx: *anyopaque, arena: std.mem.Allocator, _: []const llm.Message, _: llm.ChatOptions) anyerror!llm.Completion {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.step += 1;
            return switch (self.step) {
                1 => .{
                    .tool_calls = try arena.dupe(llm.ToolCall, &.{.{
                        .id = "c1",
                        .name = "bash",
                        .arguments = "{\"command\":\"echo hi\"}",
                    }}),
                },
                else => .{ .content = "Understood, cancelled." },
            };
        }
    };
    const DenyHook = struct {
        fn ask(_: *anyopaque, _: []const u8, _: []const u8) ConfirmDecision {
            return .deny;
        }
    };

    var brain = Brain{};
    var dummy: u8 = 0;
    var ag = Agent{
        .io = io,
        .complete_ctx = &brain,
        .complete_fn = Brain.complete,
        .policy_mode = .confirm,
        .confirm = .{ .ctx = &dummy, .askFn = DenyHook.ask },
    };
    var sess = session.Session.init("confirm_test");
    defer sess.deinit(gpa);
    try sess.append(gpa, .user, "run echo");

    const reply = try ag.run(gpa, &sess);
    defer gpa.free(reply);
    try std.testing.expectEqualStrings("Understood, cancelled.", reply);
    try std.testing.expect(std.mem.indexOf(u8, sess.items()[2].content, "Denied by user") != null);
}
