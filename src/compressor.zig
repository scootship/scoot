//! Lightweight context compaction (`extractive` and `drop`).
//!
//! Keeps leading system messages, the first user goal, and the most recent
//! complete message suffix (never splitting an assistant tool_calls message
//! from its following tool results!).
const std = @import("std");
const llm = @import("llm.zig");
const session = @import("session.zig");

pub const Options = struct {
    keep_recent: usize,
    target_budget_bytes: ?usize = null,
    io: ?std.Io = null,
};

pub const Compressor = union(enum) {
    drop: void,
    extractive: void,

    pub fn compact(self: Compressor, gpa: std.mem.Allocator, sess: *session.Session, opts: Options) !bool {
        return switch (self) {
            .drop => compactSpan(gpa, sess, opts.keep_recent, false),
            .extractive => compactSpan(gpa, sess, opts.keep_recent, true),
        };
    }
};

pub const default: Compressor = .{ .extractive = {} };

pub fn fromString(s: []const u8) Compressor {
    if (std.mem.eql(u8, s, "drop")) return .{ .drop = {} };
    return .{ .extractive = {} };
}

fn compactSpan(gpa: std.mem.Allocator, sess: *session.Session, keep_recent: usize, extractive: bool) !bool {
    const msgs = sess.messages.items;
    const n = msgs.len;
    // Keep all leading system messages + first user message.
    var prefix: usize = 0;
    while (prefix < n and msgs[prefix].role == .system) : (prefix += 1) {}
    if (prefix < n and msgs[prefix].role == .user) prefix += 1;

    if (n <= prefix + keep_recent) return false;
    var drop_end = n - keep_recent;
    // Never leave an orphan `.tool` message at the start of the kept suffix.
    while (drop_end < n and msgs[drop_end].role == .tool) : (drop_end += 1) {}
    if (drop_end <= prefix) return false;

    const elided_count = drop_end - prefix;
    var elided_bytes: usize = 0;
    for (msgs[prefix..drop_end]) |m| elided_bytes += m.content.len;

    const marker = if (extractive)
        try buildExtractiveMarker(gpa, msgs[prefix..drop_end], elided_count, elided_bytes)
    else
        try std.fmt.allocPrint(
            gpa,
            "[Context compacted: {d} earlier messages ({d} bytes) omitted. Use recall if you need exact earlier output.]",
            .{ elided_count, elided_bytes },
        );

    var owned = false;
    errdefer if (!owned) gpa.free(marker);
    try sess.adoptActiveOnly(gpa, marker);
    owned = true;

    var rebuilt: std.ArrayList(llm.Message) = .empty;
    errdefer rebuilt.deinit(gpa);
    for (msgs[0..prefix]) |m| try rebuilt.append(gpa, m);
    try rebuilt.append(gpa, .{ .role = .user, .content = marker });
    for (msgs[drop_end..]) |m| try rebuilt.append(gpa, m);

    sess.messages.deinit(gpa);
    sess.messages = rebuilt;
    return true;
}

fn buildExtractiveMarker(
    gpa: std.mem.Allocator,
    dropped: []const llm.Message,
    elided_count: usize,
    elided_bytes: usize,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [256]u8 = undefined;
    const header = std.fmt.bufPrint(
        &buf,
        "[Context compacted: {d} earlier messages ({d} bytes) summarized below; use recall for verbatim details]\n",
        .{ elided_count, elided_bytes },
    ) catch "[Context compacted]\n";
    try out.appendSlice(gpa, header);

    var lines_added: usize = 0;
    for (dropped) |m| {
        if (lines_added >= 20 or out.items.len >= 3500) break;
        if (m.role == .assistant and m.tool_calls.len > 0) {
            for (m.tool_calls) |tc| {
                if (lines_added >= 20) break;
                const snippet_len = @min(tc.arguments.len, 120);
                const line = std.fmt.bufPrint(&buf, "- called {s}({s})\n", .{ tc.name, tc.arguments[0..snippet_len] }) catch continue;
                try out.appendSlice(gpa, line);
                lines_added += 1;
            }
        } else if (m.role == .user or m.role == .assistant) {
            const trimmed = std.mem.trim(u8, m.content, " \t\r\n");
            if (trimmed.len == 0) continue;
            const sn = @min(trimmed.len, 140);
            const line = std.fmt.bufPrint(&buf, "- {s}: {s}\n", .{ @tagName(m.role), trimmed[0..sn] }) catch continue;
            try out.appendSlice(gpa, line);
            lines_added += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

test "extractive compaction never leaves orphan tool message at suffix start" {
    const gpa = std.testing.allocator;
    var s = session.Session.init("c1");
    defer s.deinit(gpa);

    try s.append(gpa, .system, "sys");
    try s.append(gpa, .user, "goal");
    try s.appendAssistantToolCalls(gpa, "", &.{.{ .id = "c1", .name = "bash", .arguments = "{\"command\":\"ls\"}" }});
    try s.appendToolResult(gpa, "c1", "a.txt");
    try s.append(gpa, .assistant, "done 1");
    try s.append(gpa, .user, "next");
    try s.append(gpa, .assistant, "done 2");

    const ok = try (Compressor{ .extractive = {} }).compact(gpa, &s, .{ .keep_recent = 2 });
    try std.testing.expect(ok);
    // Marker followed by kept messages; no orphan .tool right after marker.
    try std.testing.expect(s.items()[3].role != .tool);
}
