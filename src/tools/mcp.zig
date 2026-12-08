//! Persistent MCP (Model Context Protocol) client with live tool discovery.
//!
//! Improvements over legacy one-shot calls:
//!   - Persistent `McpManager` connects once per session/run: stdio child
//!     processes stay alive across tool calls, and Streamable HTTP reuses
//!     `Mcp-Session-Id`.
//!   - `tools/list` results are parsed and cached (`name`, `description`,
//!     `inputSchema`) so the agent exposes real MCP tools natively to the LLM.
//!   - `allowed_tools` is optional: omitting it allows all tools advertised by
//!     that configured server; setting it filters to the listed names.
//!   - Stdio child environments inherit the parent environment and overlay
//!     server-specific `env` overrides so `PATH`/`HOME` work naturally.
const std = @import("std");
const proc = @import("proc.zig");
const jsonio = @import("../jsonio.zig");
const llm = @import("../llm.zig");
const obs = @import("../obs.zig");
const vault_mod = @import("../vault.zig");

pub const protocol_version = "2025-06-18";
pub const default_timeout_ms: u64 = 30_000;
const max_response_bytes: usize = 2 * 1024 * 1024;
const max_tool_output_tokens: usize = 4000;

pub const TransportKind = enum {
    stdio,
    http,
    sse,

    pub fn fromString(s: []const u8) ?TransportKind {
        if (std.mem.eql(u8, s, "stdio")) return .stdio;
        if (std.mem.eql(u8, s, "http") or std.mem.eql(u8, s, "streamable_http")) return .http;
        if (std.mem.eql(u8, s, "sse")) return .sse;
        return null;
    }
};

pub const EnvVar = struct {
    name: []const u8,
    value: []const u8 = "",
    value_vault: ?[]const u8 = null,
};

pub const Header = struct {
    name: []const u8,
    value: ?[]const u8 = null,
    value_env: ?[]const u8 = null,
    value_vault: ?[]const u8 = null,
    prefix: []const u8 = "",
};

pub const Server = struct {
    name: []const u8 = "",
    transport: []const u8 = "stdio",
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const EnvVar = &.{},
    /// Empty means allow all tools advertised by this configured server.
    allowed_tools: []const []const u8 = &.{},
    url: ?[]const u8 = null,
    headers: []const Header = &.{},
};

pub const Options = struct {
    timeout_ms: u64 = default_timeout_ms,
    ca_file: ?[]const u8 = null,
    env: ?*const std.process.Environ.Map = null,
    vault: ?*const vault_mod.Vault = null,
};

pub const DiscoveredTool = struct {
    server_index: usize,
    server_name: []const u8,
    tool_name: []const u8,
    /// Exposed LLM function name: `mcp__<server>__<tool>`.
    qualified_name: []const u8,
    description: []const u8,
    /// Raw valid JSON schema object string.
    input_schema_json: []const u8,
};

pub const ServerStatus = struct {
    name: []const u8,
    transport: []const u8,
    connected: bool,
    tool_count: usize,
    err_msg: ?[]const u8 = null,
};

pub fn findServer(servers: []const Server, name: []const u8) ?Server {
    for (servers) |s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

/// When `allowed_tools` is empty, all tools from that configured server are allowed.
pub fn toolAllowed(server: Server, tool: []const u8) bool {
    if (server.allowed_tools.len == 0) return true;
    for (server.allowed_tools) |allowed| {
        if (std.mem.eql(u8, allowed, tool)) return true;
    }
    return false;
}

const StdioConn = struct {
    child: std.process.Child,
    read_buf: [16 * 1024]u8 = undefined,
    reader: std.Io.File.Reader = undefined,
    initialized_reader: bool = false,

    fn ensureReader(self: *StdioConn, io: std.Io) *std.Io.Reader {
        if (!self.initialized_reader) {
            self.reader = .init(self.child.stdout.?, io, &self.read_buf);
            self.initialized_reader = true;
        }
        return &self.reader.interface;
    }

    fn close(self: *StdioConn, io: std.Io) void {
        if (self.child.stdin) |f| {
            f.close(io);
            self.child.stdin = null;
        }
        self.child.kill(io);
    }
};

const ServerConn = struct {
    server: Server,
    kind: TransportKind,
    next_id: u64 = 1,
    connected: bool = false,
    err_msg: ?[]const u8 = null,
    tool_count: usize = 0,
    stdio: ?*StdioConn = null,
    http_session_id: ?[]const u8 = null,
};

/// Long-lived MCP manager holding persistent connections and discovered tools
/// for all configured servers.
pub const Manager = struct {
    gpa: std.mem.Allocator,
    arena_state: std.heap.ArenaAllocator,
    io: std.Io,
    opts: Options,
    conns: std.ArrayList(ServerConn) = .empty,
    tools: std.ArrayList(DiscoveredTool) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, opts: Options) Manager {
        return .{
            .gpa = gpa,
            .arena_state = std.heap.ArenaAllocator.init(gpa),
            .io = io,
            .opts = opts,
        };
    }

    pub fn deinit(self: *Manager) void {
        for (self.conns.items) |*c| {
            if (c.stdio) |st| {
                st.close(self.io);
                self.gpa.destroy(st);
                c.stdio = null;
            }
        }
        self.conns.deinit(self.gpa);
        self.tools.deinit(self.gpa);
        self.arena_state.deinit();
    }

    /// Connects to all configured servers, runs `initialize` + `tools/list`,
    /// and caches discovered tools. Individual server failures are recorded on
    /// that server rather than aborting startup.
    pub fn connectAll(self: *Manager, servers: []const Server) !void {
        const store = self.arena_state.allocator();
        for (servers) |srv| {
            const kind = TransportKind.fromString(srv.transport) orelse {
                try self.conns.append(self.gpa, .{
                    .server = srv,
                    .kind = .stdio,
                    .connected = false,
                    .err_msg = "unsupported transport (expected stdio, http, or sse)",
                });
                continue;
            };
            const idx = self.conns.items.len;
            try self.conns.append(self.gpa, .{
                .server = srv,
                .kind = kind,
            });
            self.connectOne(store, idx) catch |err| {
                self.conns.items[idx].connected = false;
                self.conns.items[idx].err_msg = @errorName(err);
                if (self.conns.items[idx].stdio) |st| {
                    st.close(self.io);
                    self.gpa.destroy(st);
                    self.conns.items[idx].stdio = null;
                }
            };
        }
    }

    /// Appends native `llm.ToolDef` entries for all discovered MCP tools.
    pub fn appendToolDefs(self: *const Manager, arena: std.mem.Allocator, out: *std.ArrayList(llm.ToolDef)) !void {
        for (self.tools.items) |t| {
            const desc = if (t.description.len > 0)
                try std.fmt.allocPrint(arena, "[MCP:{s}] {s}", .{ t.server_name, t.description })
            else
                try std.fmt.allocPrint(arena, "[MCP:{s}] Call tool {s}", .{ t.server_name, t.tool_name });
            try out.append(arena, .{
                .name = t.qualified_name,
                .description = desc,
                .parameters_json = t.input_schema_json,
            });
        }
    }

    pub fn findToolByQualifiedName(self: *const Manager, qualified: []const u8) ?DiscoveredTool {
        for (self.tools.items) |t| {
            if (std.mem.eql(u8, t.qualified_name, qualified)) return t;
        }
        return null;
    }

    pub fn statuses(self: *const Manager, arena: std.mem.Allocator) ![]ServerStatus {
        var list: std.ArrayList(ServerStatus) = .empty;
        for (self.conns.items) |c| {
            try list.append(arena, .{
                .name = c.server.name,
                .transport = c.server.transport,
                .connected = c.connected,
                .tool_count = c.tool_count,
                .err_msg = c.err_msg,
            });
        }
        return list.items;
    }

    pub fn connectedCount(self: *const Manager) usize {
        var n: usize = 0;
        for (self.conns.items) |c| if (c.connected) {
            n += 1;
        };
        return n;
    }

    /// Calls a discovered MCP tool by its qualified name (`mcp__<server>__<tool>`).
    pub fn callQualified(
        self: *Manager,
        arena: std.mem.Allocator,
        qualified_name: []const u8,
        raw_args_json: []const u8,
    ) ![]const u8 {
        const dt = self.findToolByQualifiedName(qualified_name) orelse return error.McpToolNotFound;
        const conn = &self.conns.items[dt.server_index];
        if (!conn.connected) return error.McpNotConnected;

        const args_val: ?std.json.Value = blk: {
            const trimmed = std.mem.trim(u8, raw_args_json, " \t\r\n");
            if (trimmed.len == 0) break :blk null;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch
                return error.MalformedArgs;
            if (parsed != .object) return error.McpArgsMustBeObject;
            break :blk parsed;
        };

        const req_id = conn.next_id;
        conn.next_id += 1;
        const payload = try toolsCallRequest(arena, req_id, dt.tool_name, args_val);
        const resp_body = try self.exchange(arena, conn, req_id, payload);
        return formatCallResponse(arena, dt.server_name, dt.tool_name, resp_body);
    }

    fn connectOne(self: *Manager, store: std.mem.Allocator, idx: usize) !void {
        const conn = &self.conns.items[idx];
        var scratch_state = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        if (conn.kind == .stdio) {
            const st = try self.gpa.create(StdioConn);
            errdefer self.gpa.destroy(st);
            st.* = try spawnStdio(scratch, self.io, conn.server, self.opts);
            conn.stdio = st;
        }

        // 1. initialize
        const init_id = conn.next_id;
        conn.next_id += 1;
        const init_req = try initializeRequest(scratch, init_id);
        const init_resp = try self.exchange(scratch, conn, init_id, init_req);
        _ = try extractResultValue(scratch, init_resp, init_id);

        // 2. notifications/initialized
        const notif = try initializedNotification(scratch);
        try self.notify(scratch, conn, notif);

        // 3. tools/list
        const list_id = conn.next_id;
        conn.next_id += 1;
        const list_req = try toolsListRequest(scratch, list_id);
        const list_resp = try self.exchange(scratch, conn, list_id, list_req);
        const list_result = try extractResultValue(scratch, list_resp, list_id);

        var count: usize = 0;
        if (list_result == .object) {
            if (list_result.object.get("tools")) |tv| {
                if (tv == .array) {
                    for (tv.array.items) |item| {
                        if (item != .object) continue;
                        const name_val = item.object.get("name") orelse continue;
                        if (name_val != .string or name_val.string.len == 0) continue;
                        if (!toolAllowed(conn.server, name_val.string)) continue;

                        const desc = if (item.object.get("description")) |dv|
                            (if (dv == .string) dv.string else "")
                        else
                            "";
                        const schema_json = try serializeSchema(store, item.object.get("inputSchema"));
                        const qname = try buildQualifiedName(store, conn.server.name, name_val.string);
                        try self.tools.append(self.gpa, .{
                            .server_index = idx,
                            .server_name = try store.dupe(u8, conn.server.name),
                            .tool_name = try store.dupe(u8, name_val.string),
                            .qualified_name = qname,
                            .description = try store.dupe(u8, desc),
                            .input_schema_json = schema_json,
                        });
                        count += 1;
                    }
                }
            }
        }
        conn.tool_count = count;
        conn.connected = true;
    }

    fn notify(self: *Manager, arena: std.mem.Allocator, conn: *ServerConn, payload: []const u8) !void {
        const timeout_ms = proc.effectiveTimeoutMs(self.opts.timeout_ms, default_timeout_ms);
        switch (conn.kind) {
            .stdio => {
                const st = conn.stdio orelse return error.McpNotConnected;
                const line = try std.fmt.allocPrint(arena, "{s}\n", .{payload});
                try proc.writeStreamingAllWithTimeout(self.io, st.child.stdin.?, line, timeout_ms);
            },
            .http => {
                const url = conn.server.url orelse return error.McpMissingUrl;
                const ex = try postJson(arena, self.io, conn.server, url, payload, conn.http_session_id, self.opts);
                if (ex.session_id) |sid| {
                    conn.http_session_id = try self.arena_state.allocator().dupe(u8, sid);
                }
                if (!statusOkOrAccepted(ex.status)) return error.McpHttpStatus;
            },
            .sse => {},
        }
    }

    fn exchange(self: *Manager, arena: std.mem.Allocator, conn: *ServerConn, req_id: u64, payload: []const u8) ![]const u8 {
        const timeout_ms = proc.effectiveTimeoutMs(self.opts.timeout_ms, default_timeout_ms);
        switch (conn.kind) {
            .stdio => {
                const st = conn.stdio orelse return error.McpNotConnected;
                const line = try std.fmt.allocPrint(arena, "{s}\n", .{payload});
                try proc.writeStreamingAllWithTimeout(self.io, st.child.stdin.?, line, timeout_ms);
                const reader = st.ensureReader(self.io);
                return try readJsonRpcResponseWithTimeout(arena, self.io, reader, req_id, timeout_ms);
            },
            .http => {
                const url = conn.server.url orelse return error.McpMissingUrl;
                const ex = try postJson(arena, self.io, conn.server, url, payload, conn.http_session_id, self.opts);
                if (ex.session_id) |sid| {
                    conn.http_session_id = try self.arena_state.allocator().dupe(u8, sid);
                }
                if (!statusOk(ex.status)) return error.McpHttpStatus;
                return extractJsonBody(arena, ex.body, req_id);
            },
            .sse => return error.UnsupportedMcpTransport,
        }
    }
};

fn spawnStdio(arena: std.mem.Allocator, io: std.Io, server: Server, opts: Options) !StdioConn {
    if (server.command.len == 0) return error.McpMissingCommand;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, server.command);
    for (server.args) |a| try argv.append(arena, a);

    var env_map: ?std.process.Environ.Map = null;
    defer if (env_map) |*m| m.deinit();
    if (server.env.len != 0) {
        env_map = std.process.Environ.Map.init(arena);
        if (opts.env) |parent| {
            var it = parent.iterator();
            while (it.next()) |e| try env_map.?.put(e.key_ptr.*, e.value_ptr.*);
        }
        for (server.env) |kv| {
            if (kv.name.len == 0) return error.McpInvalidEnv;
            const resolved = try resolveEnvValue(arena, kv, opts.vault);
            try env_map.?.put(kv.name, resolved);
        }
    }

    const child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = if (env_map) |*m| m else opts.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    return .{ .child = child };
}

const ReadRpcAttempt = union(enum) {
    ok: []const u8,
    err: anyerror,
};

fn readJsonRpcResponseWithTimeout(
    arena: std.mem.Allocator,
    io: std.Io,
    reader: *std.Io.Reader,
    expected_id: u64,
    timeout_ms: u64,
) ![]const u8 {
    const Outcome = union(enum) { done: ReadRpcAttempt, timed_out: void };
    var buf: [2]Outcome = undefined;
    var sel = std.Io.Select(Outcome).init(io, &buf);

    sel.concurrent(.done, readJsonRpcAttempt, .{ arena, reader, expected_id }) catch |err| return err;
    sel.concurrent(.timed_out, sleepDeadline, .{ io, timeout_ms }) catch |err| {
        sel.cancelDiscard();
        return err;
    };

    const winner = sel.await() catch {
        sel.cancelDiscard();
        return error.Canceled;
    };
    sel.cancelDiscard();
    return switch (winner) {
        .done => |r| switch (r) {
            .ok => |body| body,
            .err => |err| err,
        },
        .timed_out => error.Timeout,
    };
}

fn readJsonRpcAttempt(arena: std.mem.Allocator, reader: *std.Io.Reader, expected_id: u64) ReadRpcAttempt {
    return .{ .ok = readJsonRpcLine(arena, reader, expected_id) catch |err| return .{ .err = err } };
}

fn readJsonRpcLine(arena: std.mem.Allocator, reader: *std.Io.Reader, expected_id: u64) ![]const u8 {
    var line_buf: std.ArrayList(u8) = .empty;
    var skipped: usize = 0;
    while (skipped < 256) : (skipped += 1) {
        line_buf.clearRetainingCapacity();
        const raw = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.StreamTooLong => blk: {
                while (true) {
                    const chunk = reader.take(reader.bufferedLen()) catch "";
                    if (chunk.len > 0) {
                        if (line_buf.items.len + chunk.len > max_response_bytes) return error.McpOutputTooLarge;
                        try line_buf.appendSlice(arena, chunk);
                    }
                    if (reader.takeDelimiterInclusive('\n')) |tail| {
                        try line_buf.appendSlice(arena, tail);
                        break;
                    } else |e2| switch (e2) {
                        error.StreamTooLong => continue,
                        error.EndOfStream => break,
                        else => return e2,
                    }
                }
                break :blk line_buf.items;
            },
            error.EndOfStream => return error.McpProtocolError,
            else => return err,
        };
        const line = std.mem.trim(u8, raw, " \t\r\n");
        if (line.len == 0 or line[0] != '{') continue;
        if (jsonRpcIdMatches(arena, line, expected_id)) {
            return try arena.dupe(u8, line);
        }
    }
    return error.McpProtocolError;
}

fn jsonRpcIdMatches(arena: std.mem.Allocator, line: []const u8, expected_id: u64) bool {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch return false;
    if (v != .object) return false;
    const idv = v.object.get("id") orelse return false;
    return switch (idv) {
        .integer => |n| n >= 0 and @as(u64, @intCast(n)) == expected_id,
        else => false,
    };
}

fn extractJsonBody(arena: std.mem.Allocator, body: []const u8, expected_id: u64) ![]const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') return trimmed;
    // Streamable HTTP may wrap JSON-RPC responses in SSE `data: {...}` frames.
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r\n");
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const data = std.mem.trim(u8, line["data:".len..], " \t");
        if (data.len > 0 and data[0] == '{' and jsonRpcIdMatches(arena, data, expected_id)) {
            return data;
        }
    }
    return trimmed;
}

fn extractResultValue(arena: std.mem.Allocator, body: []const u8, expected_id: u64) !std.json.Value {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return error.McpProtocolError;
    if (v != .object) return error.McpProtocolError;
    if (v.object.get("id")) |idv| {
        switch (idv) {
            .integer => |n| if (n < 0 or @as(u64, @intCast(n)) != expected_id) return error.McpProtocolError,
            else => return error.McpProtocolError,
        }
    }
    if (v.object.get("error") != null) return error.McpProtocolError;
    return v.object.get("result") orelse error.McpProtocolError;
}

fn formatCallResponse(arena: std.mem.Allocator, server_name: []const u8, tool_name: []const u8, body: []const u8) ![]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return error.McpProtocolError;
    if (v != .object) return error.McpProtocolError;
    if (v.object.get("error")) |ev| {
        const msg = if (ev == .object)
            (if (ev.object.get("message")) |mv| (if (mv == .string) mv.string else "unknown MCP error") else "unknown MCP error")
        else
            "unknown MCP error";
        return std.fmt.allocPrint(arena, "[MCP {s}.{s} error] {s}", .{ server_name, tool_name, msg });
    }
    const result = v.object.get("result") orelse return error.McpProtocolError;
    if (result != .object) {
        return std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(result, .{})});
    }
    const is_err = if (result.object.get("isError")) |ie| (ie == .bool and ie.bool) else false;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (is_err) try w.print("[MCP {s}.{s} error]\n", .{ server_name, tool_name });

    var wrote_text = false;
    if (result.object.get("content")) |cv| {
        if (cv == .array) {
            for (cv.array.items) |item| {
                if (item != .object) continue;
                if (item.object.get("text")) |tv| {
                    if (tv == .string) {
                        if (wrote_text) try w.writeByte('\n');
                        try w.writeAll(tv.string);
                        wrote_text = true;
                    }
                }
            }
        }
    }
    if (!wrote_text) {
        if (result.object.get("structuredContent")) |sc| {
            try w.print("{f}", .{std.json.fmt(sc, .{})});
        } else {
            try w.print("{f}", .{std.json.fmt(result, .{})});
        }
    }
    return obs.truncateTokens(arena, out.written(), max_tool_output_tokens);
}

fn serializeSchema(arena: std.mem.Allocator, maybe_schema: ?std.json.Value) ![]const u8 {
    const schema = maybe_schema orelse return arena.dupe(u8, "{\"type\":\"object\",\"properties\":{}}");
    if (schema != .object) return arena.dupe(u8, "{\"type\":\"object\",\"properties\":{}}");
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.print("{f}", .{std.json.fmt(schema, .{})});
    return aw.written();
}

pub fn buildQualifiedName(arena: std.mem.Allocator, server_name: []const u8, tool_name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "mcp__");
    try appendSanitized(&out, arena, server_name);
    try out.appendSlice(arena, "__");
    try appendSanitized(&out, arena, tool_name);
    return out.items;
}

fn appendSanitized(out: *std.ArrayList(u8), arena: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
        try out.append(arena, if (ok) c else '_');
    }
}

fn initializeRequest(arena: std.mem.Allocator, id: u64) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"initialize\",\"params\":{{\"protocolVersion\":", .{id});
    try jsonio.writeString(w, protocol_version);
    try w.writeAll(",\"capabilities\":{},\"clientInfo\":{\"name\":\"scoot\",\"version\":\"0.10.0\"}}}");
    return aw.written();
}

fn initializedNotification(arena: std.mem.Allocator) ![]const u8 {
    return arena.dupe(u8, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\",\"params\":{}}");
}

fn toolsListRequest(arena: std.mem.Allocator, id: u64) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\",\"params\":{{}}}}", .{id});
}

fn toolsCallRequest(arena: std.mem.Allocator, id: u64, tool: []const u8, args: ?std.json.Value) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":", .{id});
    try jsonio.writeString(w, tool);
    try w.writeAll(",\"arguments\":");
    if (args) |v| {
        try w.print("{f}", .{std.json.fmt(v, .{})});
    } else {
        try w.writeAll("{}");
    }
    try w.writeAll("}}");
    return aw.written();
}

const HttpExchange = struct {
    status: u16,
    body: []const u8,
    session_id: ?[]const u8 = null,
};

fn postJson(
    arena: std.mem.Allocator,
    io: std.Io,
    server: Server,
    url: []const u8,
    payload: []const u8,
    session_id: ?[]const u8,
    opts: Options,
) !HttpExchange {
    const timeout_ms = proc.effectiveTimeoutMs(opts.timeout_ms, default_timeout_ms);
    const Outcome = union(enum) { done: PostAttempt, timed_out: void };
    var buf: [2]Outcome = undefined;
    var sel = std.Io.Select(Outcome).init(io, &buf);
    sel.concurrent(.done, doPostAttempt, .{ arena, io, server, url, payload, session_id, opts }) catch |err| return err;
    sel.concurrent(.timed_out, sleepDeadline, .{ io, timeout_ms }) catch |err| {
        sel.cancelDiscard();
        return err;
    };
    const winner = sel.await() catch {
        sel.cancelDiscard();
        return error.Canceled;
    };
    sel.cancelDiscard();
    return switch (winner) {
        .done => |r| switch (r) {
            .ok => |ex| ex,
            .err => |err| err,
        },
        .timed_out => error.Timeout,
    };
}

const PostAttempt = union(enum) { ok: HttpExchange, err: anyerror };

fn doPostAttempt(
    arena: std.mem.Allocator,
    io: std.Io,
    server: Server,
    url: []const u8,
    payload: []const u8,
    session_id: ?[]const u8,
    opts: Options,
) PostAttempt {
    return .{ .ok = doPostJson(arena, io, server, url, payload, session_id, opts) catch |err| return .{ .err = err } };
}

fn doPostJson(
    arena: std.mem.Allocator,
    io: std.Io,
    server: Server,
    url: []const u8,
    payload: []const u8,
    session_id: ?[]const u8,
    opts: Options,
) !HttpExchange {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    if (opts.ca_file) |ca_path| {
        const now = std.Io.Clock.real.now(io);
        client.ca_bundle.addCertsFromFilePathAbsolute(arena, io, now, ca_path) catch
            return error.CertificateBundleLoadFailure;
        client.now = now;
    }

    const uri = try std.Uri.parse(url);
    var headers_list: std.ArrayList(std.http.Header) = .empty;
    try headers_list.append(arena, .{ .name = "Accept", .value = "application/json, text/event-stream" });
    if (session_id) |sid| {
        try headers_list.append(arena, .{ .name = "Mcp-Session-Id", .value = sid });
    }
    for (server.headers) |h| {
        const val = try resolveHeaderValue(arena, h, opts.env, opts.vault);
        try headers_list.append(arena, .{ .name = h.name, .value = val });
    }

    var req = try client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .omit,
        },
        .extra_headers = headers_list.items,
    });
    defer req.deinit();

    const body_mut = try arena.dupe(u8, payload);
    try req.sendBodyComplete(body_mut);
    var redirect_buf: [4096]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    const status = @backingInt(response.head.status);

    var resp_sid: ?[]const u8 = null;
    var it = response.head.iterateHeaders();
    while (it.next()) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "mcp-session-id")) {
            resp_sid = try arena.dupe(u8, hdr.value);
            break;
        }
    }

    var transfer_buf: [8192]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    const body = try reader.allocRemaining(arena, .limited(max_response_bytes));
    return .{ .status = status, .body = body, .session_id = resp_sid };
}

fn resolveEnvValue(arena: std.mem.Allocator, kv: EnvVar, maybe_vault: ?*const vault_mod.Vault) ![]const u8 {
    if (kv.value_vault) |vname| {
        const v = maybe_vault orelse return error.SecretNotFound;
        const secret_val = v.get(vname) orelse return error.SecretNotFound;
        return arena.dupe(u8, secret_val);
    }
    if (vault_mod.parseRef(kv.value)) |vname| {
        const v = maybe_vault orelse return error.SecretNotFound;
        const secret_val = v.get(vname) orelse return error.SecretNotFound;
        return arena.dupe(u8, secret_val);
    }
    if (maybe_vault) |v| {
        return v.interpolate(arena, kv.value);
    }
    return kv.value;
}

fn resolveHeaderValue(
    arena: std.mem.Allocator,
    h: Header,
    env: ?*const std.process.Environ.Map,
    maybe_vault: ?*const vault_mod.Vault,
) ![]const u8 {
    if (h.value_vault) |vname| {
        const v = maybe_vault orelse return error.SecretNotFound;
        const secret_val = v.get(vname) orelse return error.SecretNotFound;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ h.prefix, secret_val });
    }
    if (h.value) |raw| {
        if (vault_mod.parseRef(raw)) |vname| {
            const v = maybe_vault orelse return error.SecretNotFound;
            const secret_val = v.get(vname) orelse return error.SecretNotFound;
            return std.fmt.allocPrint(arena, "{s}{s}", .{ h.prefix, secret_val });
        }
        const interp = if (maybe_vault) |v| try v.interpolate(arena, raw) else raw;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ h.prefix, interp });
    }
    if (h.value_env) |env_name| {
        const m = env orelse return error.McpMissingHeaderEnv;
        const v = m.get(env_name) orelse return error.McpMissingHeaderEnv;
        if (v.len == 0) return error.McpMissingHeaderEnv;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ h.prefix, v });
    }
    return error.McpInvalidHeader;
}

fn statusOk(status: u16) bool {
    return status >= 200 and status < 300;
}

fn statusOkOrAccepted(status: u16) bool {
    return statusOk(status) or status == 202 or status == 204;
}

fn sleepDeadline(io: std.Io, timeout_ms: u64) void {
    const d: std.Io.Clock.Duration = .{
        .raw = std.Io.Duration.fromMilliseconds(@intCast(timeout_ms)),
        .clock = .awake,
    };
    d.sleep(io) catch {};
}

test "mcp: Manager connects to persistent stdio server, discovers tools, and reuses process across calls" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // A tiny inline POSIX sh fake MCP stdio server that counts calls in one process.
    const script =
        \\n=0
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{}}}\n'
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo","description":"Echo text","inputSchema":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}}]}}\n'
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      n=$((n+1))
        \\      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"call#%s"}]}}\n' "$id" "$n"
        \\      ;;
        \\  esac
        \\done
    ;

    const servers = [_]Server{.{
        .name = "demo",
        .transport = "stdio",
        .command = "/bin/sh",
        .args = &.{ "-c", script },
    }};

    var mgr = Manager.init(gpa, io, .{ .timeout_ms = 5_000 });
    defer mgr.deinit();
    try mgr.connectAll(&servers);

    try std.testing.expectEqual(@as(usize, 1), mgr.connectedCount());
    try std.testing.expectEqual(@as(usize, 1), mgr.tools.items.len);
    try std.testing.expectEqualStrings("mcp__demo__echo", mgr.tools.items[0].qualified_name);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Two calls against the SAME persistent stdio process -> call#1 then call#2!
    const r1 = try mgr.callQualified(arena, "mcp__demo__echo", "{\"text\":\"hi\"}");
    try std.testing.expectEqualStrings("call#1", r1);
    const r2 = try mgr.callQualified(arena, "mcp__demo__echo", "{\"text\":\"again\"}");
    try std.testing.expectEqualStrings("call#2", r2);
}

test "toolAllowed allows all when allowed_tools is empty and filters when set" {
    const open = Server{ .name = "a" };
    try std.testing.expect(toolAllowed(open, "anything"));
    const restricted = Server{ .name = "b", .allowed_tools = &.{"read_only"} };
    try std.testing.expect(toolAllowed(restricted, "read_only"));
    try std.testing.expect(!toolAllowed(restricted, "delete_all"));
}
