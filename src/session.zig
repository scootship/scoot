//! Session: bounded conversation history with native tool_calls/tool_call_id
//! support, JSONL persistence, and `--resume` reload.
const std = @import("std");
const llm = @import("llm.zig");
const jsonio = @import("jsonio.zig");

pub const max_session_jsonl_bytes: usize = 10 * 1024 * 1024;
const jsonl_line_buffer_bytes: usize = (1 << 20) + 4096;

pub const Summary = struct {
    id: []const u8,
    mtime_ms: i64,
    message_count: usize,
    first_user_summary: []const u8,
};

pub const Loaded = struct {
    id: []const u8,
    messages: []llm.Message,
};

pub const Session = struct {
    id: []const u8,
    messages: std.ArrayList(llm.Message) = .empty,
    archive: std.ArrayList(llm.Message) = .empty,
    active_only: std.ArrayList([]const u8) = .empty,

    pub fn init(id: []const u8) Session {
        return .{ .id = id };
    }

    pub fn append(self: *Session, gpa: std.mem.Allocator, role: llm.Role, content: []const u8) !void {
        return self.appendMessage(gpa, .{ .role = role, .content = content });
    }

    pub fn appendToolResult(self: *Session, gpa: std.mem.Allocator, tool_call_id: []const u8, content: []const u8) !void {
        return self.appendMessage(gpa, .{
            .role = .tool,
            .content = content,
            .tool_call_id = tool_call_id,
        });
    }

    pub fn appendAssistantToolCalls(
        self: *Session,
        gpa: std.mem.Allocator,
        content: []const u8,
        tool_calls: []const llm.ToolCall,
    ) !void {
        return self.appendMessage(gpa, .{
            .role = .assistant,
            .content = content,
            .tool_calls = tool_calls,
        });
    }

    pub fn appendMessage(self: *Session, gpa: std.mem.Allocator, src: llm.Message) !void {
        const owned_content = try gpa.dupe(u8, src.content);
        errdefer gpa.free(owned_content);

        const owned_call_id: ?[]const u8 = if (src.tool_call_id) |cid| try gpa.dupe(u8, cid) else null;
        errdefer if (owned_call_id) |cid| gpa.free(cid);

        var owned_calls: []llm.ToolCall = &.{};
        if (src.tool_calls.len > 0) {
            owned_calls = try gpa.alloc(llm.ToolCall, src.tool_calls.len);
            var initialized: usize = 0;
            errdefer {
                for (owned_calls[0..initialized]) |tc| {
                    gpa.free(tc.id);
                    gpa.free(tc.name);
                    gpa.free(tc.arguments);
                }
                gpa.free(owned_calls);
            }
            for (src.tool_calls, 0..) |tc, i| {
                owned_calls[i] = .{
                    .id = try gpa.dupe(u8, tc.id),
                    .name = try gpa.dupe(u8, tc.name),
                    .arguments = try gpa.dupe(u8, tc.arguments),
                };
                initialized += 1;
            }
        }

        const m: llm.Message = .{
            .role = src.role,
            .content = owned_content,
            .tool_call_id = owned_call_id,
            .tool_calls = owned_calls,
        };
        try self.messages.append(gpa, m);
        errdefer _ = self.messages.pop();
        try self.archive.append(gpa, m);
    }

    pub fn items(self: *const Session) []const llm.Message {
        return self.messages.items;
    }

    pub fn archiveItems(self: *const Session) []const llm.Message {
        return if (self.archive.items.len != 0) self.archive.items else self.messages.items;
    }

    pub fn count(self: *const Session) usize {
        return self.messages.items.len;
    }

    pub fn last(self: *const Session) ?llm.Message {
        const n = self.messages.items.len;
        return if (n == 0) null else self.messages.items[n - 1];
    }

    pub fn adoptActiveOnly(self: *Session, gpa: std.mem.Allocator, content: []const u8) !void {
        try self.active_only.append(gpa, content);
    }

    pub fn clear(self: *Session, gpa: std.mem.Allocator) void {
        freeArchivedMessages(gpa, self.archive.items);
        for (self.active_only.items) |content| gpa.free(content);
        self.messages.clearRetainingCapacity();
        self.archive.clearRetainingCapacity();
        self.active_only.clearRetainingCapacity();
    }

    pub fn deinit(self: *Session, gpa: std.mem.Allocator) void {
        freeArchivedMessages(gpa, self.archive.items);
        for (self.active_only.items) |content| gpa.free(content);
        self.messages.deinit(gpa);
        self.archive.deinit(gpa);
        self.active_only.deinit(gpa);
    }

    pub fn writeJsonl(self: *const Session, w: *std.Io.Writer) !void {
        try writeMessagesJsonl(w, self.archiveItems());
    }

    /// Writes the current complete transcript cleanly to `<sessions_dir>/<id>.jsonl`.
    pub fn persist(self: *const Session, io: std.Io, sessions_dir: []const u8) !void {
        var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&pathbuf, "{s}/{s}.jsonl", .{ sessions_dir, self.id });
        var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer file.close(io);
        file.setPermissions(io, std.Io.File.Permissions.fromMode(0o600)) catch {};

        var buf: [4096]u8 = undefined;
        var fw = file.writer(io, &buf);
        try self.writeJsonl(&fw.interface);
        try fw.interface.flush();
    }
};

fn freeArchivedMessages(gpa: std.mem.Allocator, items: []const llm.Message) void {
    for (items) |m| {
        gpa.free(m.content);
        if (m.tool_call_id) |cid| gpa.free(cid);
        if (m.tool_calls.len > 0) {
            for (m.tool_calls) |tc| {
                gpa.free(tc.id);
                gpa.free(tc.name);
                gpa.free(tc.arguments);
            }
            gpa.free(m.tool_calls);
        }
    }
}

pub fn list(arena: std.mem.Allocator, io: std.Io, sessions_dir: []const u8) ![]Summary {
    var summaries: std.ArrayList(Summary) = .empty;
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, sessions_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return summaries.items,
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const is_file = switch (entry.kind) {
            .file => true,
            .unknown => blk: {
                const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch break :blk false;
                break :blk st.kind == .file;
            },
            else => false,
        };
        if (!is_file) continue;

        const id_part = entry.name[0 .. entry.name.len - ".jsonl".len];
        if (!isSafeSessionId(id_part)) continue;
        const full = try std.fs.path.join(arena, &.{ sessions_dir, entry.name });
        const st = cwd.statFile(io, full, .{}) catch continue;
        const summary = summarizeFile(arena, io, full, id_part, st.mtime.toMilliseconds()) catch continue;
        try summaries.append(arena, summary);
    }

    std.mem.sort(Summary, summaries.items, {}, summaryRecentFirst);
    return summaries.items;
}

pub fn latestSessionId(arena: std.mem.Allocator, io: std.Io, sessions_dir: []const u8) !?[]const u8 {
    const all = try list(arena, io, sessions_dir);
    if (all.len == 0) return null;
    return all[0].id;
}

pub fn loadById(arena: std.mem.Allocator, io: std.Io, sessions_dir: []const u8, id: []const u8) !Loaded {
    if (!isSafeSessionId(id)) return error.InvalidSessionId;
    const path = try std.fmt.allocPrint(arena, "{s}/{s}.jsonl", .{ sessions_dir, id });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_session_jsonl_bytes)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.SessionNotFound,
        else => return err,
    };

    var messages: std.ArrayList(llm.Message) = .empty;
    var it = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;
        try messages.append(arena, try parseMessageLine(arena, line));
    }

    return .{
        .id = try arena.dupe(u8, id),
        .messages = messages.items,
    };
}

pub fn writeMessagesJsonl(w: *std.Io.Writer, messages: []const llm.Message) !void {
    for (messages) |m| {
        try writeMessageJson(w, m);
        try w.writeByte('\n');
    }
}

fn writeMessageJson(w: *std.Io.Writer, m: llm.Message) !void {
    try w.writeAll("{\"role\":\"");
    try w.writeAll(@tagName(m.role));
    try w.writeAll("\",\"content\":");
    try jsonio.writeString(w, m.content);
    if (m.tool_call_id) |cid| {
        try w.writeAll(",\"tool_call_id\":");
        try jsonio.writeString(w, cid);
    }
    if (m.tool_calls.len > 0) {
        try w.writeAll(",\"tool_calls\":[");
        for (m.tool_calls, 0..) |tc, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"id\":");
            try jsonio.writeString(w, tc.id);
            try w.writeAll(",\"name\":");
            try jsonio.writeString(w, tc.name);
            try w.writeAll(",\"arguments\":");
            try jsonio.writeString(w, tc.arguments);
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    try w.writeByte('}');
}

fn summarizeFile(arena: std.mem.Allocator, io: std.Io, path: []const u8, id: []const u8, mtime_ms: i64) !Summary {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const buf = try arena.alloc(u8, jsonl_line_buffer_bytes);
    var fr = file.reader(io, buf);

    var count: usize = 0;
    var first_user_summary: []const u8 = "";
    while (try readJsonLine(&fr.interface)) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) continue;
        const msg = try parseMessageLine(arena, line);
        count += 1;
        if (first_user_summary.len == 0 and msg.role == .user) {
            first_user_summary = try summarizeContent(arena, msg.content);
        }
    }
    return .{
        .id = try arena.dupe(u8, id),
        .mtime_ms = mtime_ms,
        .message_count = count,
        .first_user_summary = first_user_summary,
    };
}

fn parseMessageLine(arena: std.mem.Allocator, line: []const u8) !llm.Message {
    const RawCall = struct {
        id: []const u8,
        name: []const u8,
        arguments: []const u8 = "{}",
    };
    const Raw = struct {
        role: []const u8,
        content: []const u8 = "",
        tool_call_id: ?[]const u8 = null,
        tool_calls: []const RawCall = &.{},
    };
    const parsed = std.json.parseFromSliceLeaky(Raw, arena, line, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidSessionLog;
    const role = std.meta.stringToEnum(llm.Role, parsed.role) orelse return error.InvalidSessionLog;
    var calls: []llm.ToolCall = &.{};
    if (parsed.tool_calls.len > 0) {
        calls = try arena.alloc(llm.ToolCall, parsed.tool_calls.len);
        for (parsed.tool_calls, 0..) |rc, i| {
            calls[i] = .{
                .id = try arena.dupe(u8, rc.id),
                .name = try arena.dupe(u8, rc.name),
                .arguments = try arena.dupe(u8, rc.arguments),
            };
        }
    }
    return .{
        .role = role,
        .content = try arena.dupe(u8, parsed.content),
        .tool_call_id = if (parsed.tool_call_id) |cid| try arena.dupe(u8, cid) else null,
        .tool_calls = calls,
    };
}

fn summarizeContent(arena: std.mem.Allocator, content: []const u8) ![]const u8 {
    const max_bytes = 120;
    var out: std.ArrayList(u8) = .empty;
    var last_space = false;
    for (content) |c| {
        const is_space = c == ' ' or c == '\t' or c == '\r' or c == '\n';
        if (is_space) {
            if (out.items.len == 0 or last_space) continue;
            try out.append(arena, ' ');
            last_space = true;
        } else {
            try out.append(arena, c);
            last_space = false;
        }
        if (out.items.len >= max_bytes) {
            try out.appendSlice(arena, "...");
            break;
        }
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
    return out.items;
}

pub fn isSafeSessionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    return std.mem.indexOfAny(u8, id, "/\\") == null;
}

fn readJsonLine(in: *std.Io.Reader) !?[]const u8 {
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

fn summaryRecentFirst(_: void, a: Summary, b: Summary) bool {
    if (a.mtime_ms == b.mtime_ms) return std.mem.lessThan(u8, a.id, b.id);
    return a.mtime_ms > b.mtime_ms;
}

test "session: round-trips tool_calls and tool_call_id through JSONL" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/scoot_session_toolcalls_test";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);

    var s = Session.init("s1");
    defer s.deinit(gpa);
    try s.append(gpa, .user, "check pwd");
    try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "call_1", .name = "bash", .arguments = "{\"command\":\"pwd\"}" }});
    try s.appendToolResult(gpa, "call_1", "/tmp");
    try s.append(gpa, .assistant, "You are in /tmp.");
    try s.persist(io, dir);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const loaded = try loadById(arena_state.allocator(), io, dir, "s1");
    try std.testing.expectEqual(@as(usize, 4), loaded.messages.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.messages[1].tool_calls.len);
    try std.testing.expectEqualStrings("bash", loaded.messages[1].tool_calls[0].name);
    try std.testing.expectEqualStrings("call_1", loaded.messages[2].tool_call_id.?);
}
