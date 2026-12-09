//! Pure-Zig full-screen raw-mode Terminal UI (TUI) for Scoot.
//!
//! Uses only POSIX termios + ANSI escape sequences (zero external dependencies)
//! so the final binary stays tiny and 100% static.
//!
//! Features:
//!   - Alternate screen buffer, resize detection (ioctl TIOCGWINSZ), clean restore
//!   - Live SSE streaming of reasoning (dim) and assistant responses
//!   - Compact tool-call cards and inline single-key confirmation ([y]/[a]/[n])
//!   - UTF-8 / CJK display-width-aware wrapping & viewport scrolling (PgUp/PgDn)
//!   - Line editor with cursor movement, Ctrl-A/E/U/W, history (Up/Down)
//!   - Slash commands: /help /clear /model /mode /mcp /skills /sessions /resume /exit
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("agent.zig");
const config = @import("config.zig");
const llm = @import("llm.zig");
const markdown = @import("markdown.zig");
const policy = @import("policy.zig");
const secret = @import("secret.zig");
const session = @import("session.zig");
const mcp = @import("tools/mcp.zig");
const vault_mod = @import("vault.zig");

pub const TermSize = struct {
    rows: u16 = 24,
    cols: u16 = 80,
};

const BlockKind = enum {
    user,
    reasoning,
    assistant,
    tool_call,
    tool_result,
    tool_denied,
    notice,
    err,
};

const Block = struct {
    kind: BlockKind,
    title: []const u8,
    body: std.ArrayList(u8) = .empty,
    started_ms: i64 = 0,
    finished_ms: i64 = 0,
};

const WrappedLine = struct {
    kind: BlockKind,
    is_header: bool,
    preformatted: bool = false,
    text: []const u8,
};

pub const Context = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cfg: *config.Config,
    client: *llm.Client,
    ag: *agent.Agent,
    sess: *session.Session,
    vault: *vault_mod.Vault,
    sessions_dir: []const u8,
};

const RawTerm = struct {
    fd: std.posix.fd_t,
    orig: std.posix.termios,
    active: bool = false,

    fn enter(fd: std.posix.fd_t) !RawTerm {
        const orig = try std.posix.tcgetattr(fd);
        var raw = orig;
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.iflag.BRKINT = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;
        try std.posix.tcsetattr(fd, .FLUSH, raw);
        return .{ .fd = fd, .orig = orig, .active = true };
    }

    fn leave(self: *RawTerm) void {
        if (!self.active) return;
        std.posix.tcsetattr(self.fd, .FLUSH, self.orig) catch {};
        self.active = false;
    }
};

pub fn queryTermSize(fd: std.posix.fd_t) TermSize {
    var ws: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    const req: u32 = comptime if (builtin.os.tag == .macos or builtin.os.tag == .freebsd or builtin.os.tag == .netbsd or builtin.os.tag == .openbsd)
        0x40087468
    else
        std.posix.T.IOCGWINSZ;
    const rc = std.posix.system.ioctl(fd, req, @intFromPtr(&ws));
    if (rc == 0 and ws.row >= 8 and ws.col >= 20) {
        return .{ .rows = ws.row, .cols = ws.col };
    }
    return .{};
}

/// Runs the interactive full-screen TUI loop until `/exit`, `Ctrl-C`, or EOF.
pub fn run(ctx: *Context) !void {
    const stdin_file = std.Io.File.stdin();
    const stdout_file = std.Io.File.stdout();
    const in_fd = stdin_file.handle;
    const out_fd = stdout_file.handle;

    var raw = try RawTerm.enter(in_fd);
    defer raw.leave();

    var out_buf: [64 * 1024]u8 = undefined;
    var out_writer = stdout_file.writer(ctx.io, &out_buf);
    const out = &out_writer.interface;

    // Enter alternate screen and enable SGR mouse wheel reporting; hide cursor during paint.
    try out.writeAll("\x1b[?1049h\x1b[?1000h\x1b[?1006h\x1b[2J\x1b[H");
    try out.flush();
    defer {
        out.writeAll("\x1b[0m\x1b[?25h\x1b[?1006l\x1b[?1000l\x1b[?1049l") catch {};
        out.flush() catch {};
    }

    var ui = UiState.init(ctx, in_fd, out_fd, out);
    defer ui.deinit();

    // Seed welcome notice or restored session messages.
    try ui.seedFromSession();

    // Wire EventSink and interactive ConfirmHook to this TUI.
    const sink = agent.EventSink{ .ctx = &ui, .emitFn = UiState.onAgentEvent };
    const confirm_hook = agent.ConfirmHook{ .ctx = &ui, .askFn = UiState.onConfirm };
    ctx.ag.events = &sink;
    ctx.ag.confirm = confirm_hook;
    ctx.ag.stream = true;
    defer {
        ctx.ag.events = null;
        ctx.ag.confirm = null;
    }

    try ui.render();

    while (!ui.should_quit) {
        const key = readKey(in_fd) catch break;
        try ui.handleKey(key);
        if (!ui.should_quit) try ui.render();
    }

    // Persist session on exit.
    ctx.sess.persist(ctx.io, ctx.sessions_dir) catch {};
}

const Key = union(enum) {
    utf8: struct { bytes: [4]u8, len: u8 },
    enter,
    newline,
    backspace,
    delete,
    left,
    right,
    up,
    down,
    home,
    end,
    page_up,
    page_down,
    scroll_up,
    scroll_down,
    ctrl_a,
    ctrl_c,
    ctrl_d,
    ctrl_e,
    ctrl_k,
    ctrl_l,
    ctrl_n,
    ctrl_p,
    ctrl_t,
    ctrl_u,
    ctrl_w,
    escape,
    none,
};

fn readByte(fd: std.posix.fd_t) !u8 {
    var b: [1]u8 = undefined;
    while (true) {
        const rc = std.posix.system.read(fd, &b, 1);
        if (rc == 1) return b[0];
        if (rc == 0) return error.EndOfStream;
        const e = std.posix.errno(rc);
        if (e == .INTR) continue;
        return error.ReadError;
    }
}

fn readByteTimeout(fd: std.posix.fd_t, timeout_ms: i32) ?u8 {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    while (true) {
        const ready = std.posix.poll(&fds, timeout_ms) catch return null;
        if (ready == 0) return null;
        if ((fds[0].revents & std.posix.POLL.IN) == 0) return null;
        return readByte(fd) catch null;
    }
}

fn readKey(fd: std.posix.fd_t) !Key {
    const b = try readByte(fd);
    return switch (b) {
        '\r' => .enter,
        '\n' => .newline,
        127, 8 => .backspace,
        1 => .ctrl_a,
        3 => .ctrl_c,
        4 => .ctrl_d,
        5 => .ctrl_e,
        11 => .ctrl_k,
        12 => .ctrl_l,
        14 => .ctrl_n,
        16 => .ctrl_p,
        20 => .ctrl_t,
        21 => .ctrl_u,
        23 => .ctrl_w,
        0x1b => parseEscape(fd),
        else => blk: {
            if (b < 0x20) break :blk .none;
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch break :blk .none;
            var buf = [4]u8{ b, 0, 0, 0 };
            var i: usize = 1;
            while (i < seq_len) : (i += 1) {
                buf[i] = readByte(fd) catch break :blk .none;
            }
            break :blk .{ .utf8 = .{ .bytes = buf, .len = @intCast(seq_len) } };
        },
    };
}

fn parseEscape(fd: std.posix.fd_t) Key {
    // Use a short poll timeout so a bare Esc press returns `.escape` immediately
    // without blocking, while multi-byte escape sequences are consumed in full.
    const b1 = readByteTimeout(fd, 25) orelse return .escape;
    if (b1 == '\r' or b1 == '\n') return .newline; // Alt+Enter -> newline
    if (b1 == 0x1b) {
        // Double-ESC (e.g. macOS Option+Up/Down sends `\x1b\x1bOA` / `\x1b\x1bOB`).
        const inner = parseEscape(fd);
        return switch (inner) {
            .up, .scroll_up => .scroll_up,
            .down, .scroll_down => .scroll_down,
            .page_up => .page_up,
            .page_down => .page_down,
            else => .none,
        };
    }
    if (b1 == 'O') {
        const b2 = readByteTimeout(fd, 25) orelse return .none;
        return decodeSs3(b2);
    }
    if (b1 == '[') {
        var csi: [64]u8 = undefined;
        var n: usize = 0;
        while (n < csi.len) {
            const ch = readByteTimeout(fd, 25) orelse break;
            csi[n] = ch;
            n += 1;
            // X10 mouse sequence (`\x1b[M` + 3 raw bytes)
            if (n == 1 and ch == 'M') {
                var mb: [3]u8 = undefined;
                var mi: usize = 0;
                while (mi < 3) : (mi += 1) {
                    mb[mi] = readByteTimeout(fd, 25) orelse return .none;
                }
                const btn = mb[0];
                if (btn == 96) return .scroll_up; // 32 + 64
                if (btn == 97) return .scroll_down; // 32 + 65
                return .none;
            }
            // Final byte of any CSI sequence is in 0x40..0x7E
            if (ch >= 0x40 and ch <= 0x7E) break;
        }
        return decodeCsi(csi[0..n]);
    }
    // Alt+<char> or unrecognized 2-byte escape: consume cleanly so nothing leaks.
    return .none;
}

fn decodeSs3(b: u8) Key {
    return switch (b) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        else => .none,
    };
}

fn decodeCsi(seq: []const u8) Key {
    if (seq.len == 0) return .none;
    const final = seq[seq.len - 1];
    // SGR mouse event: `<btn;col;rowM` or `<btn;col;rowm`
    if (seq[0] == '<') {
        if (final != 'M') return .none; // ignore releases
        const semi = std.mem.indexOfScalar(u8, seq[1..], ';') orelse return .none;
        const btn = std.fmt.parseInt(u32, seq[1 .. 1 + semi], 10) catch return .none;
        if (btn == 64 or (btn & 67) == 64) return .scroll_up;
        if (btn == 65 or (btn & 67) == 65) return .scroll_down;
        return .none;
    }
    if (seq.len == 1) {
        return switch (final) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            else => .none,
        };
    }
    if (final == '~') {
        const body = seq[0 .. seq.len - 1];
        const first_part = if (std.mem.indexOfScalar(u8, body, ';')) |s| body[0..s] else body;
        const code = std.fmt.parseInt(u32, first_part, 10) catch return .none;
        return switch (code) {
            1, 7 => .home,
            3 => .delete,
            4, 8 => .end,
            5 => .page_up,
            6 => .page_down,
            else => .none, // includes bracketed paste 200~/201~
        };
    }
    // Modified navigation keys like `1;2A` (Shift+Up), `1;5A` (Ctrl+Up), `1;3B` (Alt+Down)
    return switch (final) {
        'A' => .scroll_up,
        'B' => .scroll_down,
        'H' => .home,
        'F' => .end,
        else => .none,
    };
}

const UiState = struct {
    ctx: *Context,
    in_fd: std.posix.fd_t,
    out_fd: std.posix.fd_t,
    out: *std.Io.Writer,
    blocks: std.ArrayList(Block) = .empty,
    input: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    history: std.ArrayList([]u8) = .empty,
    history_idx: ?usize = null,
    scroll_offset: usize = 0, // lines scrolled UP from bottom; 0 = follow bottom
    status: []const u8 = "Ready  ·  Enter send  ·  PgUp/PgDn scroll  ·  Ctrl-T think  ·  /help commands",
    confirm_prompt: ?[]const u8 = null,
    busy: bool = false,
    should_quit: bool = false,
    show_thinking: bool = false,
    mouse_enabled: bool = true,
    active_reasoning_idx: ?usize = null,
    active_assistant_idx: ?usize = null,
    last_render_ms: i64 = 0,
    pending_vault_name: ?[]u8 = null,
    secret_buf: std.ArrayList(u8) = .empty,

    fn init(ctx: *Context, in_fd: std.posix.fd_t, out_fd: std.posix.fd_t, out: *std.Io.Writer) UiState {
        return .{
            .ctx = ctx,
            .in_fd = in_fd,
            .out_fd = out_fd,
            .out = out,
        };
    }

    fn deinit(self: *UiState) void {
        const gpa = self.ctx.gpa;
        for (self.blocks.items) |*b| {
            gpa.free(b.title);
            b.body.deinit(gpa);
        }
        self.blocks.deinit(gpa);
        self.input.deinit(gpa);
        for (self.history.items) |h| gpa.free(h);
        self.history.deinit(gpa);
        if (self.pending_vault_name) |n| gpa.free(n);
        if (self.secret_buf.items.len > 0) std.crypto.secureZero(u8, self.secret_buf.items);
        self.secret_buf.deinit(gpa);
    }

    fn seedFromSession(self: *UiState) !void {
        var restored: usize = 0;
        for (self.ctx.sess.items()) |m| {
            switch (m.role) {
                .system => {},
                .user => {
                    try self.addBlock(.user, "You", m.content);
                    restored += 1;
                },
                .assistant => {
                    if (m.content.len > 0) try self.addBlock(.assistant, "Scoot", m.content);
                    for (m.tool_calls) |tc| {
                        try self.addBlock(.tool_call, tc.name, tc.arguments);
                    }
                    restored += 1;
                },
                .tool => {
                    try self.addBlock(.tool_result, "tool", previewText(m.content, 240));
                },
            }
        }
        if (restored == 0) {
            const mcp_tools = if (self.ctx.ag.mcp) |m| m.tools.items.len else 0;
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(
                &buf,
                "Connected to {s} ({s}). Skills: {d}, MCP tools: {d}. Type a message or /help.",
                .{ self.ctx.client.base_url, self.ctx.client.model, self.ctx.ag.skills.len, mcp_tools },
            ) catch "Scoot ready. Type a message or /help.";
            try self.addBlock(.notice, "Welcome", msg);
        } else {
            var buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Resumed session {s} ({d} messages).", .{ self.ctx.sess.id, restored }) catch "Session resumed.";
            try self.addBlock(.notice, "Session", msg);
        }
    }

    fn addBlock(self: *UiState, kind: BlockKind, title: []const u8, body: []const u8) !void {
        const gpa = self.ctx.gpa;
        var b = Block{
            .kind = kind,
            .title = try gpa.dupe(u8, title),
        };
        errdefer {
            gpa.free(b.title);
            b.body.deinit(gpa);
        }
        try b.body.appendSlice(gpa, body);
        try self.blocks.append(gpa, b);
    }

    fn clearBlocks(self: *UiState) void {
        const gpa = self.ctx.gpa;
        for (self.blocks.items) |*b| {
            gpa.free(b.title);
            b.body.deinit(gpa);
        }
        self.blocks.clearRetainingCapacity();
        self.scroll_offset = 0;
    }

    fn handleKey(self: *UiState, key: Key) !void {
        const gpa = self.ctx.gpa;
        if (self.pending_vault_name != null) {
            try self.handleSecretInputKey(key);
            return;
        }
        switch (key) {
            .ctrl_c => {
                if (self.input.items.len > 0) {
                    self.input.clearRetainingCapacity();
                    self.cursor = 0;
                    self.status = "Input cleared. Press Ctrl-C again or /exit to quit.";
                } else {
                    self.should_quit = true;
                }
            },
            .ctrl_d => {
                if (self.input.items.len == 0) self.should_quit = true;
            },
            .ctrl_l => {
                try self.out.writeAll("\x1b[2J");
            },
            .ctrl_t => {
                self.show_thinking = !self.show_thinking;
                self.status = if (self.show_thinking)
                    "Thinking trace expanded (Ctrl-T or /think to collapse)"
                else
                    "Thinking trace collapsed (Ctrl-T or /think to expand)";
            },
            .scroll_up => {
                self.scroll_offset += 3;
            },
            .scroll_down => {
                self.scroll_offset = if (self.scroll_offset > 3) self.scroll_offset - 3 else 0;
            },
            .page_up => {
                self.scroll_offset += 10;
            },
            .page_down => {
                self.scroll_offset = if (self.scroll_offset > 10) self.scroll_offset - 10 else 0;
            },
            .escape => {
                if (self.scroll_offset > 0) self.scroll_offset = 0;
            },
            .left => {
                self.cursor = prevUtf8Pos(self.input.items, self.cursor);
            },
            .right => {
                self.cursor = nextUtf8Pos(self.input.items, self.cursor);
            },
            .home, .ctrl_a => self.cursor = 0,
            .end, .ctrl_e => self.cursor = self.input.items.len,
            .ctrl_u => {
                self.input.clearRetainingCapacity();
                self.cursor = 0;
            },
            .ctrl_k => {
                self.input.shrinkRetainingCapacity(self.cursor);
            },
            .ctrl_w => {
                if (self.cursor > 0) {
                    var pos = self.cursor;
                    while (pos > 0 and self.input.items[pos - 1] == ' ') pos -= 1;
                    while (pos > 0 and self.input.items[pos - 1] != ' ') pos -= 1;
                    deleteRange(&self.input, pos, self.cursor);
                    self.cursor = pos;
                }
            },
            .backspace => {
                if (self.cursor > 0) {
                    const prev = prevUtf8Pos(self.input.items, self.cursor);
                    deleteRange(&self.input, prev, self.cursor);
                    self.cursor = prev;
                }
            },
            .delete => {
                if (self.cursor < self.input.items.len) {
                    const next = nextUtf8Pos(self.input.items, self.cursor);
                    deleteRange(&self.input, self.cursor, next);
                }
            },
            .up => {
                if (self.scroll_offset > 0) {
                    self.scroll_offset += 3;
                } else if (self.history.items.len > 0) {
                    const next_idx = if (self.history_idx) |idx| (if (idx > 0) idx - 1 else 0) else self.history.items.len - 1;
                    self.history_idx = next_idx;
                    self.input.clearRetainingCapacity();
                    try self.input.appendSlice(gpa, self.history.items[next_idx]);
                    self.cursor = self.input.items.len;
                }
            },
            .down => {
                if (self.scroll_offset > 0) {
                    self.scroll_offset = if (self.scroll_offset > 3) self.scroll_offset - 3 else 0;
                } else if (self.history_idx) |idx| {
                    if (idx + 1 < self.history.items.len) {
                        self.history_idx = idx + 1;
                        self.input.clearRetainingCapacity();
                        try self.input.appendSlice(gpa, self.history.items[idx + 1]);
                        self.cursor = self.input.items.len;
                    } else {
                        self.history_idx = null;
                        self.input.clearRetainingCapacity();
                        self.cursor = 0;
                    }
                }
            },
            .ctrl_p => {
                if (self.history.items.len > 0) {
                    const next_idx = if (self.history_idx) |idx| (if (idx > 0) idx - 1 else 0) else self.history.items.len - 1;
                    self.history_idx = next_idx;
                    self.input.clearRetainingCapacity();
                    try self.input.appendSlice(gpa, self.history.items[next_idx]);
                    self.cursor = self.input.items.len;
                }
            },
            .ctrl_n => {
                if (self.history_idx) |idx| {
                    if (idx + 1 < self.history.items.len) {
                        self.history_idx = idx + 1;
                        self.input.clearRetainingCapacity();
                        try self.input.appendSlice(gpa, self.history.items[idx + 1]);
                        self.cursor = self.input.items.len;
                    } else {
                        self.history_idx = null;
                        self.input.clearRetainingCapacity();
                        self.cursor = 0;
                    }
                }
            },
            .newline => {
                try insertSlice(gpa, &self.input, self.cursor, "\n");
                self.cursor += 1;
            },
            .utf8 => |u| {
                try insertSlice(gpa, &self.input, self.cursor, u.bytes[0..u.len]);
                self.cursor += u.len;
            },
            .enter => {
                const raw = std.mem.trim(u8, self.input.items, " \t\r\n");
                if (raw.len == 0) return;
                const submitted = try gpa.dupe(u8, raw);
                try self.history.append(gpa, submitted);
                self.history_idx = null;
                self.input.clearRetainingCapacity();
                self.cursor = 0;
                self.scroll_offset = 0;

                if (submitted[0] == '/') {
                    try self.handleSlash(submitted);
                } else {
                    try self.submitPrompt(submitted);
                }
            },
            else => {},
        }
    }

    fn handleSlash(self: *UiState, cmdline: []const u8) !void {
        const gpa = self.ctx.gpa;
        var it = std.mem.tokenizeAny(u8, cmdline, " \t");
        const cmd = it.next() orelse return;
        const arg = it.rest();

        if (std.mem.eql(u8, cmd, "/exit") or std.mem.eql(u8, cmd, "/quit")) {
            self.should_quit = true;
            return;
        }
        if (std.mem.eql(u8, cmd, "/help")) {
            try self.addBlock(.notice, "Commands",
                \\/help                  Show this help
                \\/clear                 Clear conversation and start fresh
                \\/model [name|#|id]     List configured models or switch model/profile
                \\/param [k v | reset]   Show or tune active model parameters (temperature, top_p, max_tokens, ...)
                \\/mode [mode]           Switch policy: confirm | guarded | yolo | readonly
                \\/mcp                   List connected MCP servers and discovered tools
                \\/vault [list|set|rm]   Manage encrypted vault secrets (reference as vault:<name>)
                \\/usage                 Show session token usage, cache hits, and speed
                \\/think                 Toggle expanded reasoning trace (default: collapsed)
                \\/mouse                 Toggle mouse wheel scrolling (hold Option/Shift to select text)
                \\/skills                List loaded skills
                \\/sessions              List recent saved sessions
                \\/resume <id>           Load a saved session
                \\/exit                  Save session and quit
                \\
                \\Keys: Enter=send, Alt+Enter/Ctrl-J=newline, PgUp/PgDn=scroll, Ctrl-T=think, Up/Down=history, Ctrl-C=clear/quit
            );
            return;
        }
        if (std.mem.eql(u8, cmd, "/think")) {
            self.show_thinking = !self.show_thinking;
            self.status = if (self.show_thinking)
                "Thinking trace expanded (Ctrl-T or /think to collapse)"
            else
                "Thinking trace collapsed (Ctrl-T or /think to expand)";
            return;
        }
        if (std.mem.eql(u8, cmd, "/mouse")) {
            self.mouse_enabled = !self.mouse_enabled;
            if (self.mouse_enabled) {
                try self.out.writeAll("\x1b[?1000h\x1b[?1006h");
                self.status = "Mouse wheel scroll enabled (hold Option/Shift to select text)";
            } else {
                try self.out.writeAll("\x1b[?1006l\x1b[?1000l");
                self.status = "Mouse capture disabled (drag to select text; PgUp/PgDn to scroll)";
            }
            try self.out.flush();
            return;
        }
        if (std.mem.eql(u8, cmd, "/clear")) {
            self.ctx.sess.clear(gpa);
            self.ctx.ag.usage = .{};
            self.ctx.ag.last_turn_prompt_tokens = 0;
            try self.ctx.sess.append(gpa, .system, agent.system_prompt);
            self.clearBlocks();
            try self.addBlock(.notice, "Cleared", "Started a fresh conversation.");
            return;
        }
        if (std.mem.eql(u8, cmd, "/model")) {
            try self.handleModelSlash(arg);
            return;
        }
        if (std.mem.eql(u8, cmd, "/param") or std.mem.eql(u8, cmd, "/params")) {
            try self.handleParamSlash(arg);
            return;
        }
        if (std.mem.eql(u8, cmd, "/mode")) {
            const trimmed = std.mem.trim(u8, arg, " \t");
            if (trimmed.len == 0) {
                try self.addBlock(.notice, "Policy", @tagName(self.ctx.ag.policy_mode));
            } else {
                self.ctx.ag.policy_mode = policy.Mode.fromString(trimmed);
                self.ctx.ag.session_auto_approve = false;
                var buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "Policy mode set to: {s}", .{@tagName(self.ctx.ag.policy_mode)}) catch "Mode updated.";
                try self.addBlock(.notice, "Policy", msg);
            }
            return;
        }
        if (std.mem.eql(u8, cmd, "/mcp")) {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const mgr = self.ctx.ag.mcp orelse {
                try self.addBlock(.notice, "MCP", "No MCP servers configured.");
                return;
            };
            const stats = try mgr.statuses(arena);
            if (stats.len == 0) {
                try self.addBlock(.notice, "MCP", "No MCP servers configured in config.toml.");
                return;
            }
            var aw: std.Io.Writer.Allocating = .init(arena);
            const w = &aw.writer;
            for (stats) |st| {
                if (st.connected) {
                    try w.print("• {s} ({s}): connected, {d} tools\n", .{ st.name, st.transport, st.tool_count });
                } else {
                    try w.print("• {s} ({s}): failed ({s})\n", .{ st.name, st.transport, st.err_msg orelse "error" });
                }
            }
            for (mgr.tools.items) |t| {
                try w.print("  - {s}: {s}\n", .{ t.qualified_name, previewText(t.description, 72) });
            }
            try self.addBlock(.notice, "MCP", aw.written());
            return;
        }
        if (std.mem.eql(u8, cmd, "/vault")) {
            try self.handleVaultSlash(arg);
            return;
        }
        if (std.mem.eql(u8, cmd, "/usage")) {
            const u = self.ctx.ag.usage;
            if (!u.has_usage) {
                try self.addBlock(.notice, "Usage", "No token usage recorded yet in this session.");
                return;
            }
            var buf: [512]u8 = undefined;
            const cache_pct: u64 = if (u.prompt_tokens > 0) (u.cached_tokens * 100) / u.prompt_tokens else 0;
            var aw_u: std.Io.Writer.Allocating = .init(gpa);
            defer aw_u.deinit();
            const uw = &aw_u.writer;
            try uw.print(
                "Requests:   {d}\nPrompt:     {d} (cached: {d}, {d}%)\nCompletion: {d} (reasoning: {d})\nTotal:      {d}\n",
                .{ u.requests, u.prompt_tokens, u.cached_tokens, cache_pct, u.completion_tokens, u.reasoning_tokens, u.total_tokens },
            );
            if (self.ctx.client.params.context_window) |cw| {
                const ctx_pct: u64 = if (cw > 0) (self.ctx.ag.last_turn_prompt_tokens * 100) / cw else 0;
                try uw.print("Last ctx:   {d} / {d} tokens ({d}%)\n", .{ self.ctx.ag.last_turn_prompt_tokens, cw, ctx_pct });
            } else {
                try uw.print("Last ctx:   {d} tokens\n", .{self.ctx.ag.last_turn_prompt_tokens});
            }
            if (self.ctx.client.params.effectiveMaxOutputTokens()) |mo| {
                try uw.print("Max output: {d} tokens\n", .{mo});
            }
            try uw.print("Speed:      {d:.1} tok/s", .{u.tokens_per_sec});
            _ = &buf;
            try self.addBlock(.notice, "Usage", aw_u.written());
            return;
        }
        if (std.mem.eql(u8, cmd, "/skills")) {
            if (self.ctx.ag.skills.len == 0) {
                try self.addBlock(.notice, "Skills", "No skills loaded.");
                return;
            }
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            var aw: std.Io.Writer.Allocating = .init(arena_state.allocator());
            for (self.ctx.ag.skills) |s| {
                try aw.writer.print("• {s}  ({s})\n", .{ s.name, s.dir });
            }
            try self.addBlock(.notice, "Skills", aw.written());
            return;
        }
        if (std.mem.eql(u8, cmd, "/sessions")) {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const list = session.list(arena, self.ctx.io, self.ctx.sessions_dir) catch &.{};
            if (list.len == 0) {
                try self.addBlock(.notice, "Sessions", "No saved sessions found.");
                return;
            }
            var aw: std.Io.Writer.Allocating = .init(arena);
            const cap = @min(list.len, 15);
            for (list[0..cap]) |s| {
                try aw.writer.print("• {s} ({d} msgs): {s}\n", .{ s.id, s.message_count, s.first_user_summary });
            }
            try self.addBlock(.notice, "Sessions", aw.written());
            return;
        }
        if (std.mem.eql(u8, cmd, "/resume")) {
            const target = std.mem.trim(u8, arg, " \t");
            if (target.len == 0) {
                try self.addBlock(.err, "Resume", "Usage: /resume <session-id>");
                return;
            }
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const loaded = session.loadById(arena_state.allocator(), self.ctx.io, self.ctx.sessions_dir, target) catch |err| {
                var buf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "Cannot load session '{s}': {s}", .{ target, @errorName(err) }) catch "Failed to load session.";
                try self.addBlock(.err, "Resume", msg);
                return;
            };
            self.ctx.sess.clear(gpa);
            self.ctx.sess.id = try gpa.dupe(u8, loaded.id);
            for (loaded.messages) |m| try self.ctx.sess.appendMessage(gpa, m);
            self.clearBlocks();
            try self.seedFromSession();
            return;
        }

        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Unknown command '{s}'. Try /help.", .{cmd}) catch "Unknown command.";
        try self.addBlock(.err, "Command", msg);
    }

    fn handleModelSlash(self: *UiState, raw_arg: []const u8) !void {
        const trimmed = std.mem.trim(u8, raw_arg, " \t");
        if (trimmed.len == 0) {
            var arena_state = std.heap.ArenaAllocator.init(self.ctx.gpa);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            var aw: std.Io.Writer.Allocating = .init(a);
            const w = &aw.writer;

            if (self.ctx.cfg.active_model_profile) |ap| {
                try w.print("Active: [{s}] {s}  ({s})", .{ ap, self.ctx.client.model, self.ctx.client.base_url });
            } else {
                try w.print("Active: {s}  ({s})", .{ self.ctx.client.model, self.ctx.client.base_url });
            }
            if (self.ctx.client.params.hasAny()) {
                try w.writeAll("\nParams: ");
                try self.ctx.client.params.writeSummary(w);
            }
            try w.writeByte('\n');
            if (self.ctx.cfg.models.len == 0) {
                try w.writeAll("No [[models]] profiles in config.toml. Use `/model <model-id>` to switch on current endpoint, or add [[models]] entries.");
            } else {
                try w.writeAll("\nConfigured models:\n");
                for (self.ctx.cfg.models, 0..) |p, idx| {
                    const pname = p.effectiveName();
                    const pmodel = p.effectiveModel();
                    const purl = p.base_url orelse self.ctx.cfg.base_backend.base_url;
                    const is_active = if (self.ctx.cfg.active_model_profile) |ap|
                        std.mem.eql(u8, ap, pname)
                    else
                        std.mem.eql(u8, self.ctx.client.model, pmodel) and std.mem.eql(u8, self.ctx.client.base_url, purl);
                    const marker = if (is_active) "●" else " ";
                    if (p.vaultKeyName()) |vn| {
                        try w.print("{s} {d}. {s} -> {s}  ({s}, vault:{s})", .{ marker, idx + 1, pname, pmodel, purl, vn });
                    } else if (p.api_key_env) |ev| {
                        if (ev.len > 0) {
                            try w.print("{s} {d}. {s} -> {s}  ({s}, env:{s})", .{ marker, idx + 1, pname, pmodel, purl, ev });
                        } else {
                            try w.print("{s} {d}. {s} -> {s}  ({s})", .{ marker, idx + 1, pname, pmodel, purl });
                        }
                    } else {
                        try w.print("{s} {d}. {s} -> {s}  ({s})", .{ marker, idx + 1, pname, pmodel, purl });
                    }
                    const mp = p.modelParams();
                    if (mp.hasAny()) {
                        try w.writeAll("  [");
                        try mp.writeSummary(w);
                        try w.writeByte(']');
                    }
                    try w.writeByte('\n');
                }
                try w.writeAll("\nSwitch with: /model <name | # | model-id>");
            }
            try self.addBlock(.notice, "Models", aw.written());
            return;
        }

        if (self.ctx.cfg.findModelProfile(trimmed)) |prof| {
            const prev_backend = self.ctx.cfg.backend;
            const prev_active = self.ctx.cfg.active_model_profile;
            self.ctx.cfg.selectModelProfile(prof);

            const token = self.ctx.cfg.resolveTokenWithVault(
                self.ctx.arena,
                self.ctx.io,
                self.ctx.env,
                self.ctx.vault,
            ) catch |err| switch (err) {
                error.NoApiKey => secret.Secret{ .value = "", .source = .inline_value },
                error.SecretNotFound => {
                    self.ctx.cfg.backend = prev_backend;
                    self.ctx.cfg.active_model_profile = prev_active;
                    var ebuf: [256]u8 = undefined;
                    const emsg = if (prof.vaultKeyName()) |vn|
                        std.fmt.bufPrint(&ebuf, "Vault secret '{s}' not found for model '{s}'. Run `/vault set {s}` first.", .{ vn, prof.effectiveName(), vn }) catch "Vault secret not found."
                    else
                        std.fmt.bufPrint(&ebuf, "Missing secret for model '{s}'.", .{prof.effectiveName()}) catch "Missing secret.";
                    try self.addBlock(.err, "Model", emsg);
                    return;
                },
                else => {
                    self.ctx.cfg.backend = prev_backend;
                    self.ctx.cfg.active_model_profile = prev_active;
                    try self.addBlock(.err, "Model", @errorName(err));
                    return;
                },
            };

            self.ctx.client.base_url = self.ctx.cfg.backend.base_url;
            self.ctx.client.model = self.ctx.cfg.backend.model;
            self.ctx.client.api_key = token.value;
            self.ctx.client.timeout_ms = self.ctx.cfg.backend.timeout_ms;
            self.ctx.client.ca_file = self.ctx.cfg.backend.ca_file;
            self.ctx.client.params = self.ctx.cfg.backend.modelParams();
            self.ctx.client.extra_body = self.ctx.cfg.backend.extra_body;
            self.ctx.ag.syncModelParams(self.ctx.client.params);
            self.ctx.ag.redact_secret_values = self.ctx.cfg.redactSecretValues(
                self.ctx.arena,
                self.ctx.client.api_key,
                self.ctx.vault,
            ) catch self.ctx.ag.redact_secret_values;

            var buf: [320]u8 = undefined;
            const msg = std.fmt.bufPrint(
                &buf,
                "Switched to [{s}] {s} ({s})",
                .{ prof.effectiveName(), self.ctx.client.model, self.ctx.client.base_url },
            ) catch "Model switched.";
            try self.addBlock(.notice, "Model", msg);
            return;
        }

        const owned = try self.ctx.arena.dupe(u8, trimmed);
        self.ctx.cfg.backend.model = owned;
        self.ctx.cfg.active_model_profile = null;
        self.ctx.client.model = owned;
        var buf: [320]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Switched model to: {s} ({s})", .{ owned, self.ctx.client.base_url }) catch "Model updated.";
        try self.addBlock(.notice, "Model", msg);
    }

    fn handleParamSlash(self: *UiState, raw_arg: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.ctx.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        var it = std.mem.tokenizeAny(u8, raw_arg, " \t");
        const key = it.next() orelse {
            var aw: std.Io.Writer.Allocating = .init(a);
            const w = &aw.writer;
            if (self.ctx.client.params.hasAny()) {
                try w.writeAll("Active params: ");
                try self.ctx.client.params.writeSummary(w);
                try w.writeByte('\n');
            } else {
                try w.writeAll("Active params: (backend defaults)\n");
            }
            try w.writeAll(
                \\Set with: /param <key> <value|unset>   or   /param reset
                \\Keys: context_window (ctx), max_output_tokens (out), max_tokens, max_completion_tokens,
                \\      temperature, top_p, top_k, min_p, presence_penalty, frequency_penalty,
                \\      repetition_penalty, seed, reasoning_effort, enable_thinking
            );
            try self.addBlock(.notice, "Params", aw.written());
            return;
        };

        if (std.mem.eql(u8, key, "reset")) {
            self.ctx.client.params = .{};
            self.ctx.cfg.backend.setModelParams(.{});
            self.ctx.ag.syncModelParams(.{});
            try self.addBlock(.notice, "Params", "Cleared all active model parameter overrides.");
            return;
        }

        const val = std.mem.trim(u8, it.rest(), " \t");
        if (val.len == 0) {
            try self.addBlock(.err, "Params", "Usage: /param <key> <value|unset>  (e.g. /param temperature 0.3)");
            return;
        }

        self.ctx.client.params.setKeyValue(self.ctx.arena, key, val) catch |err| switch (err) {
            error.UnknownParam => {
                try self.addBlock(.err, "Params", "Unknown parameter. Run `/param` to see supported keys.");
                return;
            },
            error.InvalidParamValue => {
                try self.addBlock(.err, "Params", "Invalid value for parameter (expected number, boolean, or `unset`).");
                return;
            },
            else => return err,
        };
        self.ctx.cfg.backend.setModelParams(self.ctx.client.params);
        self.ctx.ag.syncModelParams(self.ctx.client.params);

        var aw: std.Io.Writer.Allocating = .init(a);
        try aw.writer.print("Updated {s} = {s}", .{ key, val });
        if (self.ctx.client.params.hasAny()) {
            try aw.writer.writeAll("  (");
            try self.ctx.client.params.writeSummary(&aw.writer);
            try aw.writer.writeByte(')');
        }
        try self.addBlock(.notice, "Params", aw.written());
    }

    fn handleVaultSlash(self: *UiState, raw_arg: []const u8) !void {
        const gpa = self.ctx.gpa;
        var it = std.mem.tokenizeAny(u8, raw_arg, " \t");
        const sub = it.next() orelse "list";

        if (std.mem.eql(u8, sub, "list")) {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const names = try self.ctx.vault.listNames(arena_state.allocator());
            if (names.len == 0) {
                try self.addBlock(.notice, "Vault", "Vault is empty. Use `/vault set <name>` to store a secret.");
                return;
            }
            var aw: std.Io.Writer.Allocating = .init(arena_state.allocator());
            for (names) |n| try aw.writer.print("• {s}  (ref: vault:{s})\n", .{ n, n });
            try self.addBlock(.notice, "Vault", aw.written());
            return;
        }
        if (std.mem.eql(u8, sub, "set")) {
            const name = it.next() orelse {
                try self.addBlock(.err, "Vault", "Usage: /vault set <name> [value]");
                return;
            };
            if (!vault_mod.isValidName(name)) {
                try self.addBlock(.err, "Vault", "Secret name must be 1-64 chars of [A-Za-z0-9._-].");
                return;
            }
            const rest = std.mem.trim(u8, it.rest(), " \t");
            if (rest.len > 0) {
                try self.saveVaultSecret(name, rest);
            } else {
                self.pending_vault_name = try gpa.dupe(u8, name);
                self.secret_buf.clearRetainingCapacity();
                self.status = "Masked vault input  ·  Type or paste secret  ·  Enter save  ·  Esc cancel";
            }
            return;
        }
        if (std.mem.eql(u8, sub, "rm") or std.mem.eql(u8, sub, "delete")) {
            const name = it.next() orelse {
                try self.addBlock(.err, "Vault", "Usage: /vault rm <name>");
                return;
            };
            if (!self.ctx.vault.remove(name)) {
                try self.addBlock(.err, "Vault", "Secret not found in vault.");
                return;
            }
            self.ctx.vault.save(
                self.ctx.arena,
                self.ctx.io,
                self.ctx.cfg.dirs.vault_file,
                self.ctx.cfg.dirs.vault_key_file,
                vault_mod.passphraseFromEnv(self.ctx.env),
            ) catch |err| {
                try self.addBlock(.err, "Vault", @errorName(err));
                return;
            };
            var buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "Removed vault secret '{s}'.", .{name}) catch "Removed.";
            try self.addBlock(.notice, "Vault", msg);
            return;
        }
        try self.addBlock(.err, "Vault", "Usage: /vault [list | set <name> [value] | rm <name>]");
    }

    fn handleSecretInputKey(self: *UiState, key: Key) !void {
        const gpa = self.ctx.gpa;
        switch (key) {
            .escape, .ctrl_c => {
                if (self.pending_vault_name) |n| gpa.free(n);
                self.pending_vault_name = null;
                if (self.secret_buf.items.len > 0) std.crypto.secureZero(u8, self.secret_buf.items);
                self.secret_buf.clearRetainingCapacity();
                self.status = "Cancelled vault input.";
            },
            .backspace => {
                if (self.secret_buf.items.len > 0) {
                    const prev = prevUtf8Pos(self.secret_buf.items, self.secret_buf.items.len);
                    self.secret_buf.shrinkRetainingCapacity(prev);
                }
            },
            .ctrl_u => {
                if (self.secret_buf.items.len > 0) std.crypto.secureZero(u8, self.secret_buf.items);
                self.secret_buf.clearRetainingCapacity();
            },
            .utf8 => |u| {
                try self.secret_buf.appendSlice(gpa, u.bytes[0..u.len]);
            },
            .enter => {
                const name = self.pending_vault_name orelse return;
                defer {
                    gpa.free(name);
                    self.pending_vault_name = null;
                    if (self.secret_buf.items.len > 0) std.crypto.secureZero(u8, self.secret_buf.items);
                    self.secret_buf.clearRetainingCapacity();
                    self.status = "Ready  ·  Enter send  ·  PgUp/PgDn scroll  ·  /help commands";
                }
                const val = std.mem.trim(u8, self.secret_buf.items, "\r\n");
                if (val.len == 0) {
                    try self.addBlock(.err, "Vault", "Empty secret value ignored.");
                    return;
                }
                try self.saveVaultSecret(name, val);
            },
            else => {},
        }
    }

    fn saveVaultSecret(self: *UiState, name: []const u8, value: []const u8) !void {
        try self.ctx.vault.set(self.ctx.arena, name, value);
        self.ctx.vault.save(
            self.ctx.arena,
            self.ctx.io,
            self.ctx.cfg.dirs.vault_file,
            self.ctx.cfg.dirs.vault_key_file,
            vault_mod.passphraseFromEnv(self.ctx.env),
        ) catch |err| {
            try self.addBlock(.err, "Vault", @errorName(err));
            return;
        };
        // Refresh redaction values so newly added secrets are never logged.
        self.ctx.ag.redact_secret_values = self.ctx.cfg.redactSecretValues(
            self.ctx.arena,
            self.ctx.client.api_key,
            self.ctx.vault,
        ) catch self.ctx.ag.redact_secret_values;
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Saved encrypted secret '{s}'. Reference as vault:{s} in config or tools.", .{ name, name }) catch "Saved secret.";
        try self.addBlock(.notice, "Vault", msg);
    }

    fn nowMs(self: *UiState) i64 {
        return std.Io.Timestamp.now(self.ctx.io, .awake).toMilliseconds();
    }

    fn finishActiveReasoning(self: *UiState) void {
        if (self.active_reasoning_idx) |idx| {
            if (idx < self.blocks.items.len) {
                const b = &self.blocks.items[idx];
                if (b.finished_ms == 0) b.finished_ms = self.nowMs();
            }
            self.active_reasoning_idx = null;
        }
    }

    fn submitPrompt(self: *UiState, prompt: []const u8) !void {
        const gpa = self.ctx.gpa;
        try self.addBlock(.user, "You", prompt);
        try self.ctx.sess.append(gpa, .user, prompt);
        self.busy = true;
        self.active_reasoning_idx = null;
        self.active_assistant_idx = null;
        self.status = "Thinking...";
        try self.render();

        const reply = self.ctx.ag.run(gpa, self.ctx.sess) catch |err| {
            self.busy = false;
            self.finishActiveReasoning();
            self.active_assistant_idx = null;
            var buf: [512]u8 = undefined;
            const detail = self.ctx.client.lastErrorBody();
            const msg = if (detail.len > 0)
                std.fmt.bufPrint(&buf, "{s} (HTTP {d}): {s}", .{ @errorName(err), self.ctx.client.last_error_status, previewText(detail, 200) }) catch @errorName(err)
            else
                std.fmt.bufPrint(&buf, "Error: {s}", .{@errorName(err)}) catch @errorName(err);
            try self.addBlock(.err, "Error", msg);
            self.status = "Ready  ·  Enter send  ·  Ctrl-T think  ·  /help commands";
            return;
        };
        defer gpa.free(reply);

        self.busy = false;
        self.finishActiveReasoning();
        self.active_assistant_idx = null;
        self.ctx.sess.persist(self.ctx.io, self.ctx.sessions_dir) catch {};
        self.status = "Ready  ·  Enter send  ·  PgUp/PgDn scroll  ·  Ctrl-T think  ·  /help commands";
    }

    fn onAgentEvent(raw_ctx: *anyopaque, ev: agent.Event) void {
        const self: *UiState = @ptrCast(@alignCast(raw_ctx));
        const gpa = self.ctx.gpa;
        switch (ev) {
            .thinking => {
                self.finishActiveReasoning();
                self.active_assistant_idx = null;
                self.status = "Thinking...";
                self.render() catch {};
            },
            .reasoning_delta => |d| {
                if (self.active_reasoning_idx == null) {
                    self.addBlock(.reasoning, "Thinking", "") catch return;
                    const idx = self.blocks.items.len - 1;
                    self.blocks.items[idx].started_ms = self.nowMs();
                    self.active_reasoning_idx = idx;
                }
                const b = &self.blocks.items[self.active_reasoning_idx.?];
                b.body.appendSlice(gpa, d.chunk) catch return;
                self.status = "Reasoning...  (Ctrl-T to toggle trace)";
                self.renderThrottled();
            },
            .content_delta => |d| {
                self.finishActiveReasoning();
                if (self.active_assistant_idx == null) {
                    self.addBlock(.assistant, "Scoot", "") catch return;
                    self.active_assistant_idx = self.blocks.items.len - 1;
                }
                const b = &self.blocks.items[self.active_assistant_idx.?];
                b.body.appendSlice(gpa, d.chunk) catch return;
                self.status = "Streaming...";
                self.renderThrottled();
            },
            .tool_start => |t| {
                self.finishActiveReasoning();
                self.active_assistant_idx = null;
                self.addBlock(.tool_call, t.name, previewText(t.arguments, 2048)) catch {};
                self.status = "Running tool...";
                self.render() catch {};
            },
            .tool_result => |r| {
                const kind: BlockKind = if (r.denied) .tool_denied else .tool_result;
                self.addBlock(kind, r.name, previewText(r.output, 320)) catch {};
                self.render() catch {};
            },
            .final => |f| {
                self.finishActiveReasoning();
                if (self.active_assistant_idx == null and f.reply.len > 0) {
                    self.addBlock(.assistant, "Scoot", f.reply) catch {};
                }
                self.render() catch {};
            },
            .usage => {},
            .compacted => {
                self.addBlock(.notice, "Context", "Compacted older conversation history to fit budget.") catch {};
                self.render() catch {};
            },
        }
    }

    fn onConfirm(raw_ctx: *anyopaque, tool_name: []const u8, arguments: []const u8) agent.ConfirmDecision {
        const self: *UiState = @ptrCast(@alignCast(raw_ctx));
        var arena_state = std.heap.ArenaAllocator.init(self.ctx.gpa);
        defer arena_state.deinit();
        const summary = formatToolArgsCompact(arena_state.allocator(), tool_name, arguments, 88) catch previewText(arguments, 80);

        var buf: [256]u8 = undefined;
        const prompt = std.fmt.bufPrint(
            &buf,
            "Allow {s}: {s}  [y] Yes  [a] Always  [n] No",
            .{ tool_name, summary },
        ) catch "Allow tool call? [y] Yes [a] Always [n] No";
        self.confirm_prompt = prompt;
        self.render() catch {};
        defer {
            self.confirm_prompt = null;
            self.render() catch {};
        }

        while (true) {
            const key = readKey(self.in_fd) catch return .deny;
            switch (key) {
                .enter => return .allow_once,
                .escape, .ctrl_c => return .deny,
                .scroll_up => {
                    self.scroll_offset += 3;
                    self.render() catch {};
                },
                .scroll_down => {
                    self.scroll_offset = if (self.scroll_offset > 3) self.scroll_offset - 3 else 0;
                    self.render() catch {};
                },
                .page_up => {
                    self.scroll_offset += 10;
                    self.render() catch {};
                },
                .page_down => {
                    self.scroll_offset = if (self.scroll_offset > 10) self.scroll_offset - 10 else 0;
                    self.render() catch {};
                },
                .utf8 => |u| {
                    if (u.len == 1) switch (u.bytes[0]) {
                        'y', 'Y' => return .allow_once,
                        'a', 'A' => return .allow_session,
                        'n', 'N' => return .deny,
                        else => {},
                    };
                },
                else => {},
            }
        }
    }

    fn renderThrottled(self: *UiState) void {
        const now_ms = std.Io.Timestamp.now(self.ctx.io, .awake).toMilliseconds();
        if (now_ms - self.last_render_ms < 30) return;
        self.last_render_ms = now_ms;
        self.render() catch {};
    }

    fn render(self: *UiState) !void {
        const size = queryTermSize(self.out_fd);
        const rows: usize = size.rows;
        const cols: usize = size.cols;
        const viewport_rows: usize = if (rows > 4) rows - 4 else 1;

        var frame_arena_state = std.heap.ArenaAllocator.init(self.ctx.gpa);
        defer frame_arena_state.deinit();
        const fa = frame_arena_state.allocator();

        // Build wrapped / Markdown-rendered lines for all blocks.
        const content_w = if (cols > 2) cols - 2 else cols;
        const now_ms = self.nowMs();
        var lines: std.ArrayList(WrappedLine) = .empty;
        for (self.blocks.items, 0..) |*b, bi| {
            switch (b.kind) {
                .user => {
                    // Compact agy-style prompt line: `❯ <prompt>`
                    const u_w = if (cols > 4) cols - 3 else 16;
                    var u_lines: std.ArrayList(WrappedLine) = .empty;
                    try wrapText(fa, &u_lines, .user, b.body.items, u_w);
                    for (u_lines.items, 0..) |ul, ui| {
                        var row: std.Io.Writer.Allocating = .init(fa);
                        if (ui == 0) {
                            try row.writer.print("\x1b[36;1m❯ \x1b[97;1m{s}\x1b[0m", .{ul.text});
                        } else {
                            try row.writer.print("  \x1b[97;1m{s}\x1b[0m", .{ul.text});
                        }
                        try lines.append(fa, .{ .kind = .user, .is_header = false, .preformatted = true, .text = row.written() });
                    }
                    try lines.append(fa, .{ .kind = .notice, .is_header = false, .text = "" });
                },
                .reasoning => {
                    const is_active = (self.active_reasoning_idx != null and self.active_reasoning_idx.? == bi);
                    const end_ms = if (is_active) now_ms else if (b.finished_ms > 0) b.finished_ms else now_ms;
                    const elapsed_ms = if (b.started_ms > 0 and end_ms > b.started_ms) end_ms - b.started_ms else 0;
                    const secs: u64 = @intCast(@divTrunc(elapsed_ms, 1000));
                    const label = if (is_active)
                        (if (secs > 0)
                            try std.fmt.allocPrint(fa, "\x1b[38;5;243mThinking… ({d}s)\x1b[0m", .{secs})
                        else
                            "\x1b[38;5;243mThinking…\x1b[0m")
                    else
                        (if (secs > 0)
                            try std.fmt.allocPrint(fa, "\x1b[38;5;243mThought for {d}s\x1b[0m", .{secs})
                        else
                            "\x1b[38;5;243mThought for <1s\x1b[0m");
                    try lines.append(fa, .{ .kind = .reasoning, .is_header = false, .preformatted = true, .text = label });

                    if (self.show_thinking or is_active) {
                        const r_w = if (cols > 6) cols - 5 else 16;
                        var r_lines: std.ArrayList(WrappedLine) = .empty;
                        try wrapText(fa, &r_lines, .reasoning, b.body.items, r_w);
                        const slice = if (!self.show_thinking and r_lines.items.len > 3)
                            r_lines.items[r_lines.items.len - 3 ..]
                        else
                            r_lines.items;
                        for (slice) |rl| {
                            if (rl.text.len == 0) continue;
                            const styled = try std.fmt.allocPrint(fa, "\x1b[38;5;240m│ \x1b[38;5;243;3m{s}\x1b[0m", .{rl.text});
                            try lines.append(fa, .{ .kind = .reasoning, .is_header = false, .preformatted = true, .text = styled });
                        }
                    }
                    // Keep `Thought for Xs` tight above the immediately following assistant reply (like agy).
                    const next_is_assistant = (bi + 1 < self.blocks.items.len and self.blocks.items[bi + 1].kind == .assistant);
                    if (!next_is_assistant) {
                        try lines.append(fa, .{ .kind = .notice, .is_header = false, .text = "" });
                    }
                },
                .assistant => {
                    const md_lines = try markdown.render(fa, b.body.items, content_w);
                    for (md_lines.items) |ml| {
                        try lines.append(fa, .{
                            .kind = .assistant,
                            .is_header = false,
                            .preformatted = true,
                            .text = ml,
                        });
                    }
                    try lines.append(fa, .{ .kind = .notice, .is_header = false, .text = "" });
                },
                .tool_call => {
                    const max_arg_b = @min(@max(content_w, 40), 160);
                    const one = try formatToolArgsCompact(fa, b.title, b.body.items, max_arg_b);
                    const styled = if (one.len > 0)
                        try std.fmt.allocPrint(fa, "\x1b[38;5;214m⚙ {s}\x1b[38;5;244m  {s}\x1b[0m", .{ b.title, one })
                    else
                        try std.fmt.allocPrint(fa, "\x1b[38;5;214m⚙ {s}\x1b[0m", .{b.title});
                    try lines.append(fa, .{ .kind = .tool_call, .is_header = false, .preformatted = true, .text = styled });
                },
                .tool_result => {
                    const max_res_w = if (content_w > 6) content_w - 5 else 24;
                    const summary = try formatToolResultCompact(fa, b.body.items, max_res_w);
                    const styled = try std.fmt.allocPrint(fa, "\x1b[38;5;240m  ↳ {s}\x1b[0m", .{summary});
                    try lines.append(fa, .{ .kind = .tool_result, .is_header = false, .preformatted = true, .text = styled });
                    const next_is_tool = (bi + 1 < self.blocks.items.len and
                        (self.blocks.items[bi + 1].kind == .tool_call or self.blocks.items[bi + 1].kind == .tool_result));
                    if (!next_is_tool) {
                        try lines.append(fa, .{ .kind = .notice, .is_header = false, .text = "" });
                    }
                },
                .tool_denied => {
                    const styled = try std.fmt.allocPrint(fa, "\x1b[31m  ✕ {s} (denied)\x1b[0m", .{b.title});
                    try lines.append(fa, .{ .kind = .tool_denied, .is_header = false, .preformatted = true, .text = styled });
                    try lines.append(fa, .{ .kind = .notice, .is_header = false, .text = "" });
                },
                .notice, .err => {
                    try lines.append(fa, .{ .kind = b.kind, .is_header = true, .text = b.title });
                    const max_w = if (cols > 5) cols - 4 else 16;
                    try wrapText(fa, &lines, b.kind, b.body.items, max_w);
                    try lines.append(fa, .{ .kind = .notice, .is_header = false, .text = "" });
                },
            }
        }

        const total = lines.items.len;
        const max_scroll = if (total > viewport_rows) total - viewport_rows else 0;
        if (self.scroll_offset > max_scroll) self.scroll_offset = max_scroll;
        const end_idx = total - self.scroll_offset;
        const start_idx = if (end_idx > viewport_rows) end_idx - viewport_rows else 0;

        const w = self.out;
        try w.writeAll("\x1b[?25l\x1b[H"); // Hide cursor, jump top-left.

        // Row 1: Header bar
        const mcp_tools = if (self.ctx.ag.mcp) |m| m.tools.items.len else 0;
        const u = self.ctx.ag.usage;
        var hdr_buf: [256]u8 = undefined;
        var in_buf: [24]u8 = undefined;
        var out_buf2: [24]u8 = undefined;
        const hdr = if (u.has_usage) blk: {
            if (self.ctx.client.params.context_window) |cw| {
                const ctx_pct: u64 = if (cw > 0) (self.ctx.ag.last_turn_prompt_tokens * 100) / cw else 0;
                break :blk std.fmt.bufPrint(
                    &hdr_buf,
                    " Scoot │ {s} │ {s} │ MCP:{d} │ tok:{s}/{s} │ ctx:{d}% │ {d:.0}t/s",
                    .{
                        self.ctx.client.model,
                        @tagName(self.ctx.ag.policy_mode),
                        mcp_tools,
                        formatCompactTokens(&in_buf, u.prompt_tokens),
                        formatCompactTokens(&out_buf2, u.completion_tokens),
                        ctx_pct,
                        u.tokens_per_sec,
                    },
                ) catch " Scoot";
            }
            break :blk std.fmt.bufPrint(
                &hdr_buf,
                " Scoot │ {s} │ {s} │ MCP:{d} │ tok:{s}/{s} │ {d:.0}t/s",
                .{
                    self.ctx.client.model,
                    @tagName(self.ctx.ag.policy_mode),
                    mcp_tools,
                    formatCompactTokens(&in_buf, u.prompt_tokens),
                    formatCompactTokens(&out_buf2, u.completion_tokens),
                    u.tokens_per_sec,
                },
            ) catch " Scoot";
        } else std.fmt.bufPrint(
            &hdr_buf,
            " Scoot │ {s} │ {s} │ MCP:{d} │ {s}",
            .{ self.ctx.client.model, @tagName(self.ctx.ag.policy_mode), mcp_tools, self.ctx.sess.id },
        ) catch " Scoot";
        try w.writeAll("\x1b[48;5;236m\x1b[97;1m");
        try writeClippedWidth(w, hdr, cols);
        const hdr_w = displayWidth(hdr);
        if (hdr_w < cols) try writeSpaces(w, cols - hdr_w);
        try w.writeAll("\x1b[0m\r\n");

        // Rows 2 .. 1+viewport_rows: Conversation viewport
        var painted: usize = 0;
        var idx = start_idx;
        while (idx < end_idx and painted < viewport_rows) : ({
            idx += 1;
            painted += 1;
        }) {
            const wl = lines.items[idx];
            try w.writeAll("\x1b[2K");
            if (wl.preformatted) {
                if (wl.text.len > 0) {
                    try w.writeByte(' ');
                    try markdown.writeClippedAnsi(w, wl.text, content_w);
                }
            } else if (wl.is_header) {
                switch (wl.kind) {
                    .notice => try w.print(" \x1b[38;5;75;1m• {s}\x1b[0m", .{wl.text}),
                    .err => try w.print(" \x1b[31;1m✕ {s}\x1b[0m", .{wl.text}),
                    else => try w.print(" \x1b[97;1m{s}\x1b[0m", .{wl.text}),
                }
            } else if (wl.text.len > 0) {
                switch (wl.kind) {
                    .notice => try w.writeAll("   \x1b[38;5;246m"),
                    .err => try w.writeAll("   \x1b[31m"),
                    else => try w.writeAll("   \x1b[0m"),
                }
                try writeClippedWidth(w, wl.text, if (cols > 4) cols - 4 else cols);
                try w.writeAll("\x1b[0m");
            }
            try w.writeAll("\r\n");
        }
        while (painted < viewport_rows) : (painted += 1) {
            try w.writeAll("\x1b[2K\r\n");
        }

        // Row rows-2: Status or confirmation bar
        try w.writeAll("\x1b[2K");
        if (self.confirm_prompt) |cp| {
            try w.writeAll("\x1b[43;30;1m ");
            try writeClippedWidth(w, cp, if (cols > 2) cols - 2 else cols);
            const cw = displayWidth(cp) + 1;
            if (cw < cols) try writeSpaces(w, cols - cw);
            try w.writeAll("\x1b[0m\r\n");
        } else {
            try w.writeAll("\x1b[90m");
            if (self.scroll_offset > 0) {
                var sb: [128]u8 = undefined;
                const s = std.fmt.bufPrint(&sb, " [↑ {d} lines] {s}", .{ self.scroll_offset, self.status }) catch self.status;
                try writeClippedWidth(w, s, cols);
            } else {
                try w.writeByte(' ');
                try writeClippedWidth(w, self.status, if (cols > 1) cols - 1 else cols);
            }
            try w.writeAll("\x1b[0m\r\n");
        }

        // Row rows-1: Horizontal separator
        try w.writeAll("\x1b[2K\x1b[90m");
        var s_i: usize = 0;
        while (s_i < cols) : (s_i += 1) try w.writeAll("─");
        try w.writeAll("\x1b[0m\r\n");

        // Row rows: Input box
        try w.writeAll("\x1b[2K");
        if (self.pending_vault_name) |vname| {
            try w.print("\x1b[35;1m🔐 {s}: \x1b[0m", .{vname});
            var mask_count: usize = 0;
            var bi: usize = 0;
            while (bi < self.secret_buf.items.len) {
                const cp_len = std.unicode.utf8ByteSequenceLength(self.secret_buf.items[bi]) catch 1;
                bi = @min(bi + cp_len, self.secret_buf.items.len);
                mask_count += 1;
            }
            const show_dots = @min(mask_count, if (cols > vname.len + 6) cols - vname.len - 6 else 4);
            var di: usize = 0;
            while (di < show_dots) : (di += 1) try w.writeAll("•");
            const cursor_col = 4 + displayWidth(vname) + show_dots;
            try w.print("\x1b[{d};{d}H\x1b[?25h", .{ rows, @min(cursor_col, cols) });
        } else if (self.busy) {
            try w.writeAll("\x1b[90m❯ (waiting for response...)\x1b[0m");
        } else {
            try w.writeAll("\x1b[36;1m❯ \x1b[0m");
            const avail = if (cols > 3) cols - 3 else 1;
            // Render visible window around cursor on single-line display (newlines shown as ↵).
            const flat = try flattenInputForDisplay(fa, self.input.items);
            const cur_w = displayWidth(flat[0..@min(self.cursor, flat.len)]);
            var view_start: usize = 0;
            if (cur_w >= avail) {
                const target_skip = cur_w - avail + 4;
                var skipped: usize = 0;
                while (view_start < flat.len and skipped < target_skip) {
                    const cp_len = std.unicode.utf8ByteSequenceLength(flat[view_start]) catch 1;
                    const end = @min(view_start + cp_len, flat.len);
                    skipped += utf8CharWidth(flat[view_start..end]);
                    view_start = end;
                }
            }
            const visible = flat[view_start..];
            try writeClippedWidth(w, visible, avail);

            const rel_cursor_w = displayWidth(flat[view_start..@min(self.cursor, flat.len)]);
            const cursor_col = 3 + @min(rel_cursor_w, avail);
            try w.print("\x1b[{d};{d}H\x1b[?25h", .{ rows, cursor_col });
        }
        try w.flush();
    }
};

fn flattenInputForDisplay(arena: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = try arena.alloc(u8, input.len);
    for (input, 0..) |c, i| {
        out[i] = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
    }
    return out;
}

fn wrapText(
    arena: std.mem.Allocator,
    out: *std.ArrayList(WrappedLine),
    kind: BlockKind,
    text: []const u8,
    max_width: usize,
) !void {
    if (text.len == 0) return;
    var raw_lines = std.mem.splitScalar(u8, text, '\n');
    while (raw_lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) {
            try out.append(arena, .{ .kind = kind, .is_header = false, .text = "" });
            continue;
        }
        var start: usize = 0;
        while (start < line.len) {
            var pos = start;
            var width: usize = 0;
            while (pos < line.len) {
                const cp_len = std.unicode.utf8ByteSequenceLength(line[pos]) catch 1;
                const end = @min(pos + cp_len, line.len);
                const cw = utf8CharWidth(line[pos..end]);
                if (width + cw > max_width and pos > start) break;
                width += cw;
                pos = end;
            }
            try out.append(arena, .{ .kind = kind, .is_header = false, .text = line[start..pos] });
            start = pos;
        }
    }
}

fn displayWidth(s: []const u8) usize {
    return markdown.displayWidth(s);
}

fn utf8CharWidth(bytes: []const u8) usize {
    return markdown.utf8CharWidth(bytes);
}

fn singleLineCompact(arena: std.mem.Allocator, s: []const u8, max_bytes: usize) ![]u8 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    var prev_space = false;
    var i: usize = 0;
    while (i < trimmed.len and out.items.len < max_bytes) {
        const c = trimmed[i];
        if (c == '\r' or c == '\n' or c == '\t' or c == ' ') {
            if (!prev_space) {
                try out.append(arena, ' ');
                prev_space = true;
            }
            i += 1;
        } else {
            const cp_len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            const end = @min(i + cp_len, trimmed.len);
            if (out.items.len + (end - i) > max_bytes) break;
            try out.appendSlice(arena, trimmed[i..end]);
            prev_space = false;
            i = end;
        }
    }
    if (i < trimmed.len) try out.appendSlice(arena, "…");
    return out.items;
}

fn writeClippedWidth(w: *std.Io.Writer, s: []const u8, max_width: usize) !void {
    var i: usize = 0;
    var used: usize = 0;
    while (i < s.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + cp_len, s.len);
        const cw = utf8CharWidth(s[i..end]);
        if (used + cw > max_width) break;
        try w.writeAll(s[i..end]);
        used += cw;
        i = end;
    }
}

fn writeSpaces(w: *std.Io.Writer, count: usize) !void {
    const chunk = "                                ";
    var rem = count;
    while (rem > 0) {
        const n = @min(rem, chunk.len);
        try w.writeAll(chunk[0..n]);
        rem -= n;
    }
}

fn prevUtf8Pos(s: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var p = pos - 1;
    while (p > 0 and (s[p] & 0xC0) == 0x80) : (p -= 1) {}
    return p;
}

fn nextUtf8Pos(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    const cp_len = std.unicode.utf8ByteSequenceLength(s[pos]) catch 1;
    return @min(pos + cp_len, s.len);
}

fn insertSlice(gpa: std.mem.Allocator, list: *std.ArrayList(u8), pos: usize, data: []const u8) !void {
    const old_len = list.items.len;
    try list.resize(gpa, old_len + data.len);
    if (pos < old_len) {
        std.mem.copyBackwards(u8, list.items[pos + data.len ..], list.items[pos..old_len]);
    }
    @memcpy(list.items[pos .. pos + data.len], data);
}

fn deleteRange(list: *std.ArrayList(u8), start: usize, end: usize) void {
    if (end <= start or end > list.items.len) return;
    const tail = list.items.len - end;
    if (tail > 0) {
        std.mem.copyForwards(u8, list.items[start .. start + tail], list.items[end..]);
    }
    list.shrinkRetainingCapacity(list.items.len - (end - start));
}

fn formatCompactTokens(buf: []u8, n: u64) []const u8 {
    if (n >= 1_000_000) return std.fmt.bufPrint(buf, "{d:.1}M", .{@as(f64, @floatFromInt(n)) / 1_000_000.0}) catch "?";
    if (n >= 1_000) return std.fmt.bufPrint(buf, "{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1_000.0}) catch "?";
    return std.fmt.bufPrint(buf, "{d}", .{n}) catch "?";
}

fn previewText(s: []const u8, max_bytes: usize) []const u8 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    if (trimmed.len <= max_bytes) return trimmed;
    var cut = max_bytes;
    while (cut > 0 and (trimmed[cut] & 0xC0) == 0x80) : (cut -= 1) {}
    return trimmed[0..cut];
}

fn formatToolArgsCompact(arena: std.mem.Allocator, tool_name: []const u8, raw_args: []const u8, max_bytes: usize) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw_args, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (trimmed[0] == '{') {
        if (std.json.parseFromSlice(std.json.Value, arena, trimmed, .{})) |parsed| {
            if (parsed.value == .object) {
                const obj = parsed.value.object;
                const primary_key: ?[]const u8 = if (std.mem.eql(u8, tool_name, "bash"))
                    "command"
                else if (std.mem.eql(u8, tool_name, "file_read") or
                    std.mem.eql(u8, tool_name, "file_write") or
                    std.mem.eql(u8, tool_name, "file_edit") or
                    std.mem.eql(u8, tool_name, "list_dir"))
                    "path"
                else if (std.mem.eql(u8, tool_name, "http"))
                    "url"
                else if (std.mem.eql(u8, tool_name, "grep") or std.mem.eql(u8, tool_name, "glob"))
                    "pattern"
                else
                    null;

                if (primary_key) |k| {
                    if (obj.get(k)) |v| {
                        if (v == .string and v.string.len > 0) {
                            if ((std.mem.eql(u8, tool_name, "grep") or std.mem.eql(u8, tool_name, "glob"))) {
                                if (obj.get("path")) |pv| {
                                    if (pv == .string and pv.string.len > 0) {
                                        const combined = try std.fmt.allocPrint(arena, "{s} in {s}", .{ v.string, pv.string });
                                        return try singleLineCompact(arena, combined, max_bytes);
                                    }
                                }
                            }
                            return try singleLineCompact(arena, v.string, max_bytes);
                        }
                    }
                }
            }
        } else |_| {}
    }
    return try singleLineCompact(arena, trimmed, max_bytes);
}

fn formatToolResultCompact(arena: std.mem.Allocator, raw_out: []const u8, max_width: usize) ![]const u8 {
    var trimmed = std.mem.trim(u8, raw_out, " \t\r\n");
    if (trimmed.len == 0) return "ok";
    var prefix: []const u8 = "";
    if (std.mem.startsWith(u8, trimmed, "exit_code=0")) {
        trimmed = std.mem.trimStart(u8, trimmed["exit_code=0".len..], " \t\r\n");
        if (trimmed.len == 0) return "ok";
        prefix = "ok · ";
    }
    const max_b = @max(max_width * 2, 48);
    const compact = try singleLineCompact(arena, trimmed, max_b);
    const full = if (prefix.len > 0)
        try std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, compact })
    else
        compact;
    if (displayWidth(full) <= max_width) return full;
    // Clip cleanly by display width and append ellipsis
    var out: std.ArrayList(u8) = .empty;
    const budget = if (max_width > 2) max_width - 1 else 1;
    var i: usize = 0;
    var used: usize = 0;
    while (i < full.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(full[i]) catch 1;
        const end = @min(i + cp_len, full.len);
        const cw = utf8CharWidth(full[i..end]);
        if (used + cw > budget) break;
        try out.appendSlice(arena, full[i..end]);
        used += cw;
        i = end;
    }
    try out.appendSlice(arena, "…");
    return out.items;
}

test "tui: utf8 display width and wrapping handle ASCII and CJK cleanly" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqual(@as(usize, 5), displayWidth("hello"));
    try std.testing.expectEqual(@as(usize, 4), displayWidth("你好"));
    try std.testing.expectEqual(@as(usize, 6), displayWidth("hi你好"));

    var lines: std.ArrayList(WrappedLine) = .empty;
    try wrapText(a, &lines, .assistant, "你好世界test", 6);
    try std.testing.expectEqual(@as(usize, 2), lines.items.len);
    try std.testing.expectEqualStrings("你好世", lines.items[0].text);
    try std.testing.expectEqualStrings("界test", lines.items[1].text);
}

test "tui: escape decoder handles SS3, SGR mouse wheel, modified arrows, and bracketed paste" {
    try std.testing.expectEqual(Key.up, decodeSs3('A'));
    try std.testing.expectEqual(Key.down, decodeSs3('B'));
    try std.testing.expectEqual(Key.scroll_up, decodeCsi("<64;12;5M"));
    try std.testing.expectEqual(Key.scroll_down, decodeCsi("<65;12;5M"));
    try std.testing.expectEqual(Key.none, decodeCsi("<0;12;5m"));
    try std.testing.expectEqual(Key.scroll_up, decodeCsi("1;2A"));
    try std.testing.expectEqual(Key.scroll_down, decodeCsi("1;5B"));
    try std.testing.expectEqual(Key.page_up, decodeCsi("5~"));
    try std.testing.expectEqual(Key.page_down, decodeCsi("6~"));
    try std.testing.expectEqual(Key.none, decodeCsi("200~"));
    try std.testing.expectEqual(Key.none, decodeCsi("201~"));
}

test "tui: tool args and result summaries strip raw JSON and clip cleanly" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const bash_sum = try formatToolArgsCompact(a, "bash", "{\"command\": \"df -h | head -5\"}", 80);
    try std.testing.expectEqualStrings("df -h | head -5", bash_sum);

    const grep_sum = try formatToolArgsCompact(a, "grep", "{\"pattern\": \"renderTable\", \"path\": \"src\"}", 80);
    try std.testing.expectEqualStrings("renderTable in src", grep_sum);

    const res_sum = try formatToolResultCompact(a, "exit_code=0\nFilesystem Size Used\n/dev/disk3 926Gi 470Gi", 28);
    try std.testing.expect(std.mem.startsWith(u8, res_sum, "ok · Filesystem"));
    try std.testing.expect(displayWidth(res_sum) <= 28);
}
