//! LLM backend adapter for OpenAI-compatible Chat Completions (`/v1/chat/completions`).
//!
//! Supports:
//!   - Native function calling (`tools` / `tool_calls`), including multiple tool calls per turn
//!   - Real-time SSE streaming (`stream: true`) with live `reasoning_content` and `content` callbacks
//!   - Automatic fallback parsing when a backend returns non-streaming JSON
//!   - Hard request deadlines via `std.Io.Select`
//!   - Works with OpenAI, omlx, Ollama, vLLM, DeepSeek, Qwen, OpenRouter, and compatible gateways
const std = @import("std");
const jsonio = @import("jsonio.zig");
const proc = @import("tools/proc.zig");

pub const Role = enum { system, user, assistant, tool };
pub const default_timeout_ms: u64 = 180_000;

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,
};

pub const ToolDef = struct {
    name: []const u8,
    description: []const u8,
    /// Raw JSON Schema object string for `function.parameters`.
    parameters_json: []const u8,
};

pub const Message = struct {
    role: Role,
    content: []const u8,
    /// Required when `role == .tool`.
    tool_call_id: ?[]const u8 = null,
    /// Present on `.assistant` messages that requested tool executions.
    tool_calls: []const ToolCall = &.{},
};

pub const StreamSink = struct {
    ctx: *anyopaque,
    on_reasoning: ?*const fn (*anyopaque, []const u8) void = null,
    on_content: ?*const fn (*anyopaque, []const u8) void = null,

    pub fn emitReasoning(self: StreamSink, chunk: []const u8) void {
        if (chunk.len == 0) return;
        if (self.on_reasoning) |f| f(self.ctx, chunk);
    }

    pub fn emitContent(self: StreamSink, chunk: []const u8) void {
        if (chunk.len == 0) return;
        if (self.on_content) |f| f(self.ctx, chunk);
    }
};

pub const ChatOptions = struct {
    tools: []const ToolDef = &.{},
    temperature: ?f64 = null,
    stream: bool = true,
    sink: ?StreamSink = null,
};

/// Per-model context window, output limit, and sampling parameters.
pub const ModelParams = struct {
    /// Model total context window in tokens (client-side compaction & UI display; not sent in JSON body).
    context_window: ?u32 = null,
    /// Max output tokens per completion (emitted as `max_tokens` unless `max_completion_tokens` is set).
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

    pub fn effectiveMaxOutputTokens(self: ModelParams) ?u32 {
        return self.max_completion_tokens orelse self.max_tokens orelse self.max_output_tokens;
    }

    pub fn hasAny(self: ModelParams) bool {
        return self.context_window != null or
            self.max_output_tokens != null or
            self.temperature != null or
            self.top_p != null or
            self.top_k != null or
            self.min_p != null or
            self.max_tokens != null or
            self.max_completion_tokens != null or
            self.presence_penalty != null or
            self.frequency_penalty != null or
            self.repetition_penalty != null or
            self.seed != null or
            (self.reasoning_effort != null and self.reasoning_effort.?.len > 0) or
            self.enable_thinking != null or
            self.stop.len > 0;
    }

    /// Writes a compact single-line summary like `ctx=65536 out=4096 temp=0.6 top_p=0.9 thinking=off`.
    pub fn writeSummary(self: ModelParams, w: *std.Io.Writer) !void {
        var first = true;
        if (self.context_window) |v| {
            try writeSep(w, &first);
            try w.print("ctx={d}", .{v});
        }
        if (self.max_completion_tokens) |v| {
            try writeSep(w, &first);
            try w.print("max_comp={d}", .{v});
        } else if (self.max_tokens orelse self.max_output_tokens) |v| {
            try writeSep(w, &first);
            try w.print("out={d}", .{v});
        }
        if (self.temperature) |v| {
            try writeSep(w, &first);
            try w.print("temp={d:.2}", .{v});
        }
        if (self.top_p) |v| {
            try writeSep(w, &first);
            try w.print("top_p={d:.2}", .{v});
        }
        if (self.top_k) |v| {
            try writeSep(w, &first);
            try w.print("top_k={d}", .{v});
        }
        if (self.min_p) |v| {
            try writeSep(w, &first);
            try w.print("min_p={d:.2}", .{v});
        }
        if (self.presence_penalty) |v| {
            try writeSep(w, &first);
            try w.print("pres={d:.2}", .{v});
        }
        if (self.frequency_penalty) |v| {
            try writeSep(w, &first);
            try w.print("freq={d:.2}", .{v});
        }
        if (self.repetition_penalty) |v| {
            try writeSep(w, &first);
            try w.print("rep={d:.2}", .{v});
        }
        if (self.seed) |v| {
            try writeSep(w, &first);
            try w.print("seed={d}", .{v});
        }
        if (self.reasoning_effort) |v| if (v.len > 0) {
            try writeSep(w, &first);
            try w.print("reasoning={s}", .{v});
        };
        if (self.enable_thinking) |v| {
            try writeSep(w, &first);
            try w.print("thinking={s}", .{if (v) "on" else "off"});
        }
        if (self.stop.len > 0) {
            try writeSep(w, &first);
            try w.print("stop={d}", .{self.stop.len});
        }
    }

    fn writeSep(w: *std.Io.Writer, first: *bool) !void {
        if (!first.*) try w.writeByte(' ');
        first.* = false;
    }

    /// Parses and applies one `<key> <value>` override (pass `"unset"` / `"null"` / `"none"` for numeric fields to clear).
    pub fn setKeyValue(self: *ModelParams, arena: std.mem.Allocator, key: []const u8, raw_val: []const u8) !void {
        const val = std.mem.trim(u8, raw_val, " \t");
        const is_clear = std.ascii.eqlIgnoreCase(val, "unset") or std.ascii.eqlIgnoreCase(val, "null") or std.mem.eql(u8, val, "-");

        if (std.mem.eql(u8, key, "context_window") or std.mem.eql(u8, key, "context_length") or std.mem.eql(u8, key, "ctx")) {
            self.context_window = if (is_clear) null else std.fmt.parseInt(u32, val, 10) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "max_output_tokens") or std.mem.eql(u8, key, "out")) {
            self.max_output_tokens = if (is_clear) null else std.fmt.parseInt(u32, val, 10) catch return error.InvalidParamValue;
            self.max_tokens = null;
            return;
        }
        if (std.mem.eql(u8, key, "temperature") or std.mem.eql(u8, key, "temp")) {
            self.temperature = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "top_p")) {
            self.top_p = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "top_k")) {
            self.top_k = if (is_clear) null else std.fmt.parseInt(u32, val, 10) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "min_p")) {
            self.min_p = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "max_tokens")) {
            self.max_tokens = if (is_clear) null else std.fmt.parseInt(u32, val, 10) catch return error.InvalidParamValue;
            self.max_output_tokens = null;
            return;
        }
        if (std.mem.eql(u8, key, "max_completion_tokens")) {
            self.max_completion_tokens = if (is_clear) null else std.fmt.parseInt(u32, val, 10) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "presence_penalty")) {
            self.presence_penalty = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "frequency_penalty")) {
            self.frequency_penalty = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "repetition_penalty")) {
            self.repetition_penalty = if (is_clear) null else std.fmt.parseFloat(f64, val) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "seed")) {
            self.seed = if (is_clear) null else std.fmt.parseInt(i64, val, 10) catch return error.InvalidParamValue;
            return;
        }
        if (std.mem.eql(u8, key, "reasoning_effort") or std.mem.eql(u8, key, "reasoning")) {
            self.reasoning_effort = if (is_clear) null else try arena.dupe(u8, val);
            return;
        }
        if (std.mem.eql(u8, key, "enable_thinking") or std.mem.eql(u8, key, "thinking")) {
            if (is_clear) {
                self.enable_thinking = null;
            } else if (std.ascii.eqlIgnoreCase(val, "true") or std.ascii.eqlIgnoreCase(val, "on") or std.mem.eql(u8, val, "1")) {
                self.enable_thinking = true;
            } else if (std.ascii.eqlIgnoreCase(val, "false") or std.ascii.eqlIgnoreCase(val, "off") or std.mem.eql(u8, val, "0")) {
                self.enable_thinking = false;
            } else {
                return error.InvalidParamValue;
            }
            return;
        }
        return error.UnknownParam;
    }

    fn isEmittedField(self: ModelParams, opts_temp: ?f64, key: []const u8) bool {
        if (std.mem.eql(u8, key, "temperature")) return (opts_temp orelse self.temperature) != null;
        if (std.mem.eql(u8, key, "top_p")) return self.top_p != null;
        if (std.mem.eql(u8, key, "top_k")) return self.top_k != null;
        if (std.mem.eql(u8, key, "min_p")) return self.min_p != null;
        if (std.mem.eql(u8, key, "max_tokens")) return self.max_completion_tokens == null and (self.max_tokens orelse self.max_output_tokens) != null;
        if (std.mem.eql(u8, key, "max_completion_tokens")) return self.max_completion_tokens != null;
        if (std.mem.eql(u8, key, "presence_penalty")) return self.presence_penalty != null;
        if (std.mem.eql(u8, key, "frequency_penalty")) return self.frequency_penalty != null;
        if (std.mem.eql(u8, key, "repetition_penalty")) return self.repetition_penalty != null;
        if (std.mem.eql(u8, key, "seed")) return self.seed != null;
        if (std.mem.eql(u8, key, "reasoning_effort")) return self.reasoning_effort != null and self.reasoning_effort.?.len > 0;
        if (std.mem.eql(u8, key, "stop")) return self.stop.len > 0;
        return false;
    }
};

pub const Usage = struct {
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    total_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    tokens_per_sec: f64 = 0,
    requests: u32 = 0,
    has_usage: bool = false,

    pub fn add(self: *Usage, other: Usage) void {
        if (!other.has_usage) return;
        self.prompt_tokens += other.prompt_tokens;
        self.completion_tokens += other.completion_tokens;
        self.total_tokens += other.total_tokens;
        self.cached_tokens += other.cached_tokens;
        self.reasoning_tokens += other.reasoning_tokens;
        if (other.tokens_per_sec > 0) self.tokens_per_sec = other.tokens_per_sec;
        self.requests += if (other.requests > 0) other.requests else 1;
        self.has_usage = true;
    }
};

pub const Completion = struct {
    content: []const u8 = "",
    reasoning: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    finish_reason: []const u8 = "",
    id: []const u8 = "",
    usage: Usage = .{},
};

pub const Client = struct {
    io: std.Io,
    base_url: []const u8,
    model: []const u8,
    api_key: []const u8 = "",
    timeout_ms: u64 = default_timeout_ms,
    ca_file: ?[]const u8 = null,
    params: ModelParams = .{},
    extra_body: ?std.json.Value = null,
    last_error_status: u16 = 0,
    last_error_body_buf: [2048]u8 = undefined,
    last_error_body_len: usize = 0,
    last_error_body_truncated: bool = false,

    pub fn init(io: std.Io, base_url: []const u8, model: []const u8, api_key: []const u8) Client {
        return .{ .io = io, .base_url = base_url, .model = model, .api_key = api_key };
    }

    pub fn lastErrorBody(self: *const Client) []const u8 {
        return self.last_error_body_buf[0..self.last_error_body_len];
    }

    /// Sends one Chat Completions request (streaming by default) and returns an
    /// arena-owned `Completion`.
    pub fn chat(
        self: *Client,
        arena: std.mem.Allocator,
        messages: []const Message,
        opts: ChatOptions,
    ) !Completion {
        self.clearLastError();
        const body = try buildRequestBody(arena, self.model, messages, opts, self.params, self.extra_body);
        const trimmed_base = std.mem.trimEnd(u8, self.base_url, "/");
        const url = try std.fmt.allocPrint(arena, "{s}/chat/completions", .{trimmed_base});

        var http_client: std.http.Client = .{ .allocator = arena, .io = self.io };
        defer http_client.deinit();

        if (self.ca_file) |path| {
            const ca_now = std.Io.Clock.real.now(self.io);
            http_client.ca_bundle.addCertsFromFilePathAbsolute(arena, self.io, ca_now, path) catch
                return error.CertificateBundleLoadFailure;
            http_client.now = ca_now;
        }

        const has_key = self.api_key.len > 0;
        const auth: []const u8 = if (has_key)
            try std.fmt.allocPrint(arena, "Bearer {s}", .{self.api_key})
        else
            "";

        const fetched = executeWithTimeout(
            arena,
            self.io,
            &http_client,
            url,
            body,
            has_key,
            auth,
            opts,
            self.timeout_ms,
        );

        if (fetched.timed_out) {
            self.rememberBackendResponse(0, "backend request exceeded hard timeout");
            return error.BackendError;
        }
        if (fetched.err) |e| {
            self.rememberBackendResponse(fetched.status, fetched.raw_error orelse e);
            return error.BackendError;
        }
        const code = fetched.status;
        if (code < 200 or code >= 300) {
            self.rememberBackendResponse(code, fetched.raw_error orelse "");
            if (code == 401 or code == 403) return error.Unauthorized;
            return error.BackendError;
        }
        return fetched.completion orelse {
            self.rememberBackendResponse(code, fetched.raw_error orelse "empty completion");
            return error.MalformedResponse;
        };
    }

    fn clearLastError(self: *Client) void {
        self.last_error_status = 0;
        self.last_error_body_len = 0;
        self.last_error_body_truncated = false;
    }

    fn rememberBackendResponse(self: *Client, status: u16, body: []const u8) void {
        self.last_error_status = status;
        const n = @min(body.len, self.last_error_body_buf.len);
        @memcpy(self.last_error_body_buf[0..n], body[0..n]);
        self.last_error_body_len = n;
        self.last_error_body_truncated = body.len > n;
    }
};

const FetchOutcome = struct {
    status: u16 = 0,
    completion: ?Completion = null,
    timed_out: bool = false,
    err: ?[]const u8 = null,
    raw_error: ?[]const u8 = null,
};

fn executeWithTimeout(
    arena: std.mem.Allocator,
    io: std.Io,
    http_client: *std.http.Client,
    url: []const u8,
    body: []u8,
    has_key: bool,
    auth: []const u8,
    opts: ChatOptions,
    timeout_ms: u64,
) FetchOutcome {
    const effective_timeout_ms = proc.effectiveTimeoutMs(timeout_ms, default_timeout_ms);
    const Outcome = union(enum) { done: FetchOutcome, timed_out: void };
    var buf: [2]Outcome = undefined;
    var sel = std.Io.Select(Outcome).init(io, &buf);

    sel.concurrent(.done, doChatRequest, .{ arena, http_client, url, body, has_key, auth, opts }) catch |err| {
        return .{ .err = @errorName(err) };
    };
    sel.concurrent(.timed_out, sleepDeadline, .{ io, effective_timeout_ms }) catch |err| {
        sel.cancelDiscard();
        return .{ .err = @errorName(err) };
    };

    const winner = sel.await() catch |err| {
        sel.cancelDiscard();
        return .{ .err = @errorName(err) };
    };
    sel.cancelDiscard();

    return switch (winner) {
        .done => |r| r,
        .timed_out => .{ .timed_out = true },
    };
}

fn doChatRequest(
    arena: std.mem.Allocator,
    http_client: *std.http.Client,
    url: []const u8,
    body: []u8,
    has_key: bool,
    auth: []const u8,
    opts: ChatOptions,
) FetchOutcome {
    const uri = std.Uri.parse(url) catch |e| return .{ .err = @errorName(e) };
    const extra_headers: []const std.http.Header = if (opts.stream)
        &.{.{ .name = "Accept", .value = "text/event-stream, application/json" }}
    else
        &.{.{ .name = "Accept", .value = "application/json" }};

    var req = http_client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .authorization = if (has_key) .{ .override = auth } else .default,
            .accept_encoding = .omit,
        },
        .extra_headers = extra_headers,
    }) catch |e| return .{ .err = @errorName(e) };
    defer req.deinit();

    req.sendBodyComplete(body) catch |e| return .{ .err = @errorName(e) };

    var redirect_buf: [4096]u8 = undefined;
    var response = req.receiveHead(&redirect_buf) catch |e| return .{ .err = @errorName(e) };

    const status = @backingInt(response.head.status);
    const is_sse = if (response.head.content_type) |ct|
        std.mem.indexOf(u8, ct, "text/event-stream") != null
    else
        false;

    var transfer_buf: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buf);

    if (status < 200 or status >= 300) {
        const err_body = reader.allocRemaining(arena, .limited(64 * 1024)) catch "";
        return .{ .status = status, .raw_error = err_body };
    }

    if (is_sse or opts.stream) {
        // Peek first non-whitespace byte if content-type wasn't explicitly SSE, so a
        // server ignoring stream:true and returning JSON still parses seamlessly.
        if (!is_sse) {
            const full = reader.allocRemaining(arena, .limited(8 * 1024 * 1024)) catch |e|
                return .{ .status = status, .err = @errorName(e) };
            const trimmed = std.mem.trimStart(u8, full, " \t\r\n");
            if (trimmed.len > 0 and trimmed[0] == '{') {
                const comp = parseNonStreaming(arena, trimmed) catch |e|
                    return .{ .status = status, .err = @errorName(e), .raw_error = full };
                if (opts.sink) |s| {
                    s.emitReasoning(comp.reasoning);
                    s.emitContent(comp.content);
                }
                return .{ .status = status, .completion = comp };
            }
            const comp = parseSsePayload(arena, full, opts.sink) catch |e|
                return .{ .status = status, .err = @errorName(e), .raw_error = full };
            return .{ .status = status, .completion = comp };
        }

        const comp = readSseStream(arena, reader, opts.sink) catch |e|
            return .{ .status = status, .err = @errorName(e) };
        return .{ .status = status, .completion = comp };
    }

    const resp_body = reader.allocRemaining(arena, .limited(8 * 1024 * 1024)) catch |e|
        return .{ .status = status, .err = @errorName(e) };
    const comp = parseNonStreaming(arena, resp_body) catch |e|
        return .{ .status = status, .err = @errorName(e), .raw_error = resp_body };
    if (opts.sink) |s| {
        s.emitReasoning(comp.reasoning);
        s.emitContent(comp.content);
    }
    return .{ .status = status, .completion = comp };
}

fn sleepDeadline(io: std.Io, timeout_ms: u64) void {
    const d: std.Io.Clock.Duration = .{
        .raw = std.Io.Duration.fromMilliseconds(@intCast(timeout_ms)),
        .clock = .awake,
    };
    d.sleep(io) catch {};
}

/// Builds a Chat Completions JSON request body.
pub fn buildRequestBody(
    arena: std.mem.Allocator,
    model: []const u8,
    messages: []const Message,
    opts: ChatOptions,
    params: ModelParams,
    extra_body: ?std.json.Value,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;

    try w.writeAll("{\"model\":");
    try jsonio.writeString(w, model);
    if (opts.stream) {
        try w.writeAll(",\"stream\":true,\"stream_options\":{\"include_usage\":true}");
    } else {
        try w.writeAll(",\"stream\":false");
    }
    if (opts.temperature orelse params.temperature) |t| try w.print(",\"temperature\":{d}", .{t});
    if (params.top_p) |v| try w.print(",\"top_p\":{d}", .{v});
    if (params.top_k) |v| try w.print(",\"top_k\":{d}", .{v});
    if (params.min_p) |v| try w.print(",\"min_p\":{d}", .{v});
    if (params.max_completion_tokens) |v| {
        try w.print(",\"max_completion_tokens\":{d}", .{v});
    } else if (params.max_tokens orelse params.max_output_tokens) |v| {
        try w.print(",\"max_tokens\":{d}", .{v});
    }
    if (params.presence_penalty) |v| try w.print(",\"presence_penalty\":{d}", .{v});
    if (params.frequency_penalty) |v| try w.print(",\"frequency_penalty\":{d}", .{v});
    if (params.repetition_penalty) |v| try w.print(",\"repetition_penalty\":{d}", .{v});
    if (params.seed) |v| try w.print(",\"seed\":{d}", .{v});
    if (params.reasoning_effort) |v| if (v.len > 0) {
        try w.writeAll(",\"reasoning_effort\":");
        try jsonio.writeString(w, v);
    };
    if (params.stop.len > 0) {
        try w.writeAll(",\"stop\":[");
        for (params.stop, 0..) |s, si| {
            if (si != 0) try w.writeByte(',');
            try jsonio.writeString(w, s);
        }
        try w.writeByte(']');
    }
    // Emit `chat_template_kwargs.enable_thinking` unless user already provided `chat_template_kwargs` in extra_body.
    const extra_has_ctk = if (extra_body) |eb| (eb == .object and eb.object.contains("chat_template_kwargs")) else false;
    if (params.enable_thinking) |et| {
        if (!extra_has_ctk) {
            try w.print(",\"chat_template_kwargs\":{{\"enable_thinking\":{s}}}", .{if (et) "true" else "false"});
        }
    }

    try w.writeAll(",\"messages\":[");
    for (messages, 0..) |m, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"role\":\"");
        try w.writeAll(@tagName(m.role));
        try w.writeAll("\",\"content\":");
        try jsonio.writeString(w, m.content);
        if (m.role == .tool) {
            if (m.tool_call_id) |cid| {
                try w.writeAll(",\"tool_call_id\":");
                try jsonio.writeString(w, cid);
            }
        }
        if (m.role == .assistant and m.tool_calls.len > 0) {
            try w.writeAll(",\"tool_calls\":[");
            for (m.tool_calls, 0..) |tc, j| {
                if (j != 0) try w.writeByte(',');
                try w.writeAll("{\"id\":");
                try jsonio.writeString(w, tc.id);
                try w.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
                try jsonio.writeString(w, tc.name);
                try w.writeAll(",\"arguments\":");
                try jsonio.writeString(w, tc.arguments);
                try w.writeAll("}}");
            }
            try w.writeByte(']');
        }
        try w.writeByte('}');
    }
    try w.writeByte(']');

    if (opts.tools.len > 0) {
        try w.writeAll(",\"tools\":[");
        for (opts.tools, 0..) |t, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
            try jsonio.writeString(w, t.name);
            try w.writeAll(",\"description\":");
            try jsonio.writeString(w, t.description);
            try w.writeAll(",\"parameters\":");
            try w.writeAll(t.parameters_json);
            try w.writeAll("}}");
        }
        try w.writeByte(']');
    }

    if (extra_body) |extra| try writeExtraBody(w, extra, params, opts.temperature);
    try w.writeByte('}');
    return aw.writer.buffered();
}

fn writeExtraBody(w: *std.Io.Writer, extra: std.json.Value, params: ModelParams, opts_temp: ?f64) !void {
    if (extra != .object) return;
    var it = extra.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (isReservedRequestField(key) or params.isEmittedField(opts_temp, key)) continue;
        try w.writeByte(',');
        try jsonio.writeString(w, key);
        try w.writeByte(':');
        try w.print("{f}", .{std.json.fmt(entry.value_ptr.*, .{})});
    }
}

fn isReservedRequestField(key: []const u8) bool {
    return std.mem.eql(u8, key, "model") or
        std.mem.eql(u8, key, "messages") or
        std.mem.eql(u8, key, "tools") or
        std.mem.eql(u8, key, "stream") or
        std.mem.eql(u8, key, "stream_options");
}

const PartialToolCall = struct {
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,
};

const SseAccumulator = struct {
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    tool_calls: std.ArrayList(PartialToolCall) = .empty,
    finish_reason: []const u8 = "",
    id: []const u8 = "",
    usage: Usage = .{},
    got_any_chunk: bool = false,

    fn feedLine(self: *SseAccumulator, arena: std.mem.Allocator, raw_line: []const u8, sink: ?StreamSink) !bool {
        const line = std.mem.trimEnd(u8, raw_line, "\r\n");
        if (line.len == 0 or line[0] == ':') return false;
        if (!std.mem.startsWith(u8, line, "data:")) return false;
        var payload = line["data:".len..];
        if (payload.len > 0 and payload[0] == ' ') payload = payload[1..];
        payload = std.mem.trim(u8, payload, " \t");
        if (payload.len == 0) return false;
        if (std.mem.eql(u8, payload, "[DONE]")) return true;

        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch return false;
        if (parsed != .object) return false;
        self.got_any_chunk = true;

        if (parsed.object.get("id")) |iv| {
            if (iv == .string and iv.string.len > 0) self.id = iv.string;
        }
        if (parsed.object.get("usage")) |uv| {
            const parsed_u = parseUsageValue(uv);
            if (parsed_u.has_usage) self.usage = parsed_u;
        }
        const choices_val = parsed.object.get("choices") orelse return false;
        if (choices_val != .array or choices_val.array.items.len == 0) return false;
        const choice = choices_val.array.items[0];
        if (choice != .object) return false;

        if (choice.object.get("finish_reason")) |fr| {
            if (fr == .string and fr.string.len > 0) self.finish_reason = fr.string;
        }
        const delta_val = choice.object.get("delta") orelse return false;
        if (delta_val != .object) return false;
        const delta = delta_val.object;

        if (delta.get("reasoning_content") orelse delta.get("reasoning")) |rv| {
            if (rv == .string and rv.string.len > 0) {
                try self.reasoning.appendSlice(arena, rv.string);
                if (sink) |s| s.emitReasoning(rv.string);
            }
        }
        if (delta.get("content")) |cv| {
            if (cv == .string and cv.string.len > 0) {
                try self.content.appendSlice(arena, cv.string);
                if (sink) |s| s.emitContent(cv.string);
            }
        }
        if (delta.get("tool_calls")) |tcs| {
            if (tcs == .array) {
                for (tcs.array.items) |item| {
                    try self.mergeToolCallDelta(arena, item);
                }
            }
        }
        return false;
    }

    fn mergeToolCallDelta(self: *SseAccumulator, arena: std.mem.Allocator, item: std.json.Value) !void {
        if (item != .object) return;
        const idx: usize = blk: {
            if (item.object.get("index")) |iv| {
                if (iv == .integer and iv.integer >= 0) break :blk @intCast(iv.integer);
            }
            break :blk if (self.tool_calls.items.len == 0) 0 else self.tool_calls.items.len - 1;
        };
        if (idx >= 64) return;
        while (self.tool_calls.items.len <= idx) {
            try self.tool_calls.append(arena, .{});
        }
        var tc = &self.tool_calls.items[idx];
        if (item.object.get("id")) |idv| {
            if (idv == .string and idv.string.len > 0 and tc.id.items.len == 0) {
                try tc.id.appendSlice(arena, idv.string);
            }
        }
        if (item.object.get("function")) |fv| {
            if (fv == .object) {
                if (fv.object.get("name")) |nv| {
                    if (nv == .string and nv.string.len > 0) {
                        try tc.name.appendSlice(arena, nv.string);
                    }
                }
                if (fv.object.get("arguments")) |av| {
                    if (av == .string and av.string.len > 0) {
                        try tc.arguments.appendSlice(arena, av.string);
                    }
                }
            }
        }
    }

    fn finish(self: *SseAccumulator, arena: std.mem.Allocator) !Completion {
        var calls: std.ArrayList(ToolCall) = .empty;
        for (self.tool_calls.items, 0..) |tc, idx| {
            if (tc.name.items.len == 0) continue;
            const call_id = if (tc.id.items.len > 0)
                tc.id.items
            else
                try std.fmt.allocPrint(arena, "call_{d}", .{idx});
            const args = if (tc.arguments.items.len > 0) tc.arguments.items else "{}";
            try calls.append(arena, .{
                .id = call_id,
                .name = tc.name.items,
                .arguments = args,
            });
        }
        return .{
            .content = self.content.items,
            .reasoning = self.reasoning.items,
            .tool_calls = calls.items,
            .finish_reason = self.finish_reason,
            .id = self.id,
            .usage = self.usage,
        };
    }
};

fn readSseStream(arena: std.mem.Allocator, reader: *std.Io.Reader, sink: ?StreamSink) !Completion {
    var acc: SseAccumulator = .{};
    var line_buf: std.ArrayList(u8) = .empty;
    while (true) {
        line_buf.clearRetainingCapacity();
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => {
                const rem = reader.take(reader.bufferedLen()) catch "";
                if (rem.len > 0) {
                    _ = try acc.feedLine(arena, rem, sink);
                }
                break;
            },
            error.StreamTooLong => {
                // Assemble very long SSE line chunk-by-chunk.
                while (true) {
                    const chunk = reader.take(reader.bufferedLen()) catch "";
                    if (chunk.len > 0) try line_buf.appendSlice(arena, chunk);
                    if (reader.takeDelimiterInclusive('\n')) |tail| {
                        try line_buf.appendSlice(arena, tail);
                        break;
                    } else |e2| switch (e2) {
                        error.StreamTooLong => continue,
                        error.EndOfStream => break,
                        else => return e2,
                    }
                }
                if (try acc.feedLine(arena, line_buf.items, sink)) break;
                continue;
            },
            else => return err,
        };
        if (try acc.feedLine(arena, line, sink)) break;
    }
    if (!acc.got_any_chunk) return error.MalformedResponse;
    return acc.finish(arena);
}

pub fn parseSsePayload(arena: std.mem.Allocator, payload: []const u8, sink: ?StreamSink) !Completion {
    var acc: SseAccumulator = .{};
    var it = std.mem.splitScalar(u8, payload, '\n');
    while (it.next()) |line| {
        if (try acc.feedLine(arena, line, sink)) break;
    }
    if (!acc.got_any_chunk) return error.MalformedResponse;
    return acc.finish(arena);
}

/// Parses a standard non-streaming Chat Completions response JSON.
pub fn parseNonStreaming(arena: std.mem.Allocator, body: []const u8) !Completion {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return error.MalformedResponse;
    if (parsed != .object) return error.MalformedResponse;

    const id = if (parsed.object.get("id")) |iv| (if (iv == .string) iv.string else "") else "";
    const choices_val = parsed.object.get("choices") orelse return error.MalformedResponse;
    if (choices_val != .array or choices_val.array.items.len == 0) return error.MalformedResponse;
    const choice = choices_val.array.items[0];
    if (choice != .object) return error.MalformedResponse;

    const finish_reason = if (choice.object.get("finish_reason")) |fr| (if (fr == .string) fr.string else "") else "";
    const msg_val = choice.object.get("message") orelse return error.MalformedResponse;
    if (msg_val != .object) return error.MalformedResponse;
    const msg = msg_val.object;

    const content = if (msg.get("content")) |cv| (if (cv == .string) cv.string else "") else "";
    const reasoning = if (msg.get("reasoning_content") orelse msg.get("reasoning")) |rv|
        (if (rv == .string) rv.string else "")
    else
        "";

    var calls: std.ArrayList(ToolCall) = .empty;
    if (msg.get("tool_calls")) |tcs| {
        if (tcs == .array) {
            for (tcs.array.items, 0..) |item, idx| {
                if (item != .object) continue;
                const fv = item.object.get("function") orelse continue;
                if (fv != .object) continue;
                const nv = fv.object.get("name") orelse continue;
                if (nv != .string or nv.string.len == 0) continue;
                const call_id = if (item.object.get("id")) |idv|
                    (if (idv == .string and idv.string.len > 0) idv.string else try std.fmt.allocPrint(arena, "call_{d}", .{idx}))
                else
                    try std.fmt.allocPrint(arena, "call_{d}", .{idx});
                const args = if (fv.object.get("arguments")) |av|
                    (if (av == .string) av.string else "{}")
                else
                    "{}";
                try calls.append(arena, .{
                    .id = call_id,
                    .name = nv.string,
                    .arguments = args,
                });
            }
        }
    }

    const usage = if (parsed.object.get("usage")) |uv| parseUsageValue(uv) else Usage{};
    return .{
        .content = content,
        .reasoning = reasoning,
        .tool_calls = calls.items,
        .finish_reason = finish_reason,
        .id = id,
        .usage = usage,
    };
}

fn jsonU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        .float => |f| if (f >= 0) @intFromFloat(f) else null,
        else => null,
    };
}

fn jsonF64(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

fn parseUsageValue(val: std.json.Value) Usage {
    if (val != .object) return .{};
    const obj = val.object;
    const pt = jsonU64(obj, "prompt_tokens") orelse jsonU64(obj, "input_tokens") orelse 0;
    const ct = jsonU64(obj, "completion_tokens") orelse jsonU64(obj, "output_tokens") orelse 0;
    const tt = jsonU64(obj, "total_tokens") orelse (pt + ct);
    if (pt == 0 and ct == 0 and tt == 0) return .{};

    var cached: u64 = 0;
    if (obj.get("prompt_tokens_details")) |pd| {
        if (pd == .object) cached = jsonU64(pd.object, "cached_tokens") orelse 0;
    }
    var reasoning: u64 = 0;
    if (obj.get("completion_tokens_details")) |cd| {
        if (cd == .object) reasoning = jsonU64(cd.object, "reasoning_tokens") orelse 0;
    }
    const tps = jsonF64(obj, "generation_tokens_per_second") orelse 0;

    return .{
        .prompt_tokens = pt,
        .completion_tokens = ct,
        .total_tokens = tt,
        .cached_tokens = cached,
        .reasoning_tokens = reasoning,
        .tokens_per_sec = tps,
        .requests = 1,
        .has_usage = true,
    };
}

test "buildRequestBody serializes messages, tool_calls, tool results, and tools" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tc = [_]ToolCall{.{ .id = "call_1", .name = "bash", .arguments = "{\"command\":\"ls\"}" }};
    const msgs = [_]Message{
        .{ .role = .system, .content = "sys" },
        .{ .role = .user, .content = "list files" },
        .{ .role = .assistant, .content = "", .tool_calls = &tc },
        .{ .role = .tool, .tool_call_id = "call_1", .content = "README.md" },
    };
    const tools = [_]ToolDef{
        .{
            .name = "bash",
            .description = "Run shell command",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"]}",
        },
    };

    const stops = [_][]const u8{"END"};
    const params = ModelParams{
        .context_window = 65536,
        .max_output_tokens = 2048,
        .temperature = 0.25,
        .top_p = 0.9,
        .top_k = 20,
        .min_p = 0.05,
        .repetition_penalty = 1.05,
        .seed = 42,
        .reasoning_effort = "low",
        .enable_thinking = false,
        .stop = &stops,
    };
    const body = try buildRequestBody(arena, "Qwen4-35B-A3B-4bit", &msgs, .{ .tools = &tools, .stream = true }, params, null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    try std.testing.expectEqualStrings("Qwen4-35B-A3B-4bit", parsed.object.get("model").?.string);
    try std.testing.expect(parsed.object.get("stream").?.bool);
    try std.testing.expect(parsed.object.get("context_window") == null); // client-side only
    try std.testing.expectEqual(@as(f64, 0.25), parsed.object.get("temperature").?.float);
    try std.testing.expectEqual(@as(f64, 0.9), parsed.object.get("top_p").?.float);
    try std.testing.expectEqual(@as(i64, 20), parsed.object.get("top_k").?.integer);
    try std.testing.expectEqual(@as(i64, 2048), parsed.object.get("max_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 42), parsed.object.get("seed").?.integer);
    try std.testing.expectEqualStrings("low", parsed.object.get("reasoning_effort").?.string);
    try std.testing.expect(!parsed.object.get("chat_template_kwargs").?.object.get("enable_thinking").?.bool);
    try std.testing.expectEqualStrings("END", parsed.object.get("stop").?.array.items[0].string);
    try std.testing.expectEqual(@as(usize, 4), parsed.object.get("messages").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), parsed.object.get("tools").?.array.items.len);
}

test "parseSsePayload accumulates reasoning, content, and chunked tool_calls" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sse =
        \\data: {"id":"c1","choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"think "}}]}
        \\
        \\data: {"id":"c1","choices":[{"index":0,"delta":{"reasoning_content":"more"}}]}
        \\
        \\data: {"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_9","type":"function","function":{"name":"file_read","arguments":"{\"path\":"}}]}}]}
        \\
        \\data: {"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"README.md\"}"}}]}}]}
        \\
        \\data: {"id":"c1","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}
        \\
        \\data: {"id":"c1","choices":[],"usage":{"prompt_tokens":120,"completion_tokens":45,"total_tokens":165,"prompt_tokens_details":{"cached_tokens":80},"completion_tokens_details":{"reasoning_tokens":20},"generation_tokens_per_second":92.5}}
        \\
        \\data: [DONE]
        \\
    ;
    const comp = try parseSsePayload(arena, sse, null);
    try std.testing.expectEqualStrings("c1", comp.id);
    try std.testing.expectEqualStrings("think more", comp.reasoning);
    try std.testing.expectEqualStrings("tool_calls", comp.finish_reason);
    try std.testing.expectEqual(@as(usize, 1), comp.tool_calls.len);
    try std.testing.expectEqualStrings("call_9", comp.tool_calls[0].id);
    try std.testing.expectEqualStrings("file_read", comp.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", comp.tool_calls[0].arguments);
    try std.testing.expect(comp.usage.has_usage);
    try std.testing.expectEqual(@as(u64, 120), comp.usage.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 45), comp.usage.completion_tokens);
    try std.testing.expectEqual(@as(u64, 165), comp.usage.total_tokens);
    try std.testing.expectEqual(@as(u64, 80), comp.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 20), comp.usage.reasoning_tokens);
}

test "parseNonStreaming extracts content and tool_calls" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body =
        \\{"id":"c2","choices":[{"finish_reason":"stop","message":{"role":"assistant","reasoning_content":"ok","content":"hello"}}]}
    ;
    const comp = try parseNonStreaming(arena, body);
    try std.testing.expectEqualStrings("hello", comp.content);
    try std.testing.expectEqualStrings("ok", comp.reasoning);
    try std.testing.expectEqual(@as(usize, 0), comp.tool_calls.len);
}
