//! Zero-dependency Markdown-to-ANSI terminal renderer for Scoot TUI.
//!
//! Styled after modern agent CLIs (clean borderless tables with `│` / `─┼─`,
//! CJK-accurate display widths, bold bright headings, sky-blue inline code,
//! hanging-indent lists, left-gutter code blocks, and streaming resilience).
const std = @import("std");

// ANSI palette (tuned for dark terminals, readable on light terminals too)
const S_RESET = "\x1b[0m";
const S_BOLD = "\x1b[1;97m";
const S_H1 = "\x1b[1;97m";
const S_H2 = "\x1b[1;97m";
const S_H3 = "\x1b[1;38;5;254m";
const S_ITALIC = "\x1b[3m";
const S_STRIKE = "\x1b[2;9m";
const S_CODE = "\x1b[38;5;75m"; // soft sky-blue matching agy inline code
const S_LINK = "\x1b[4;38;5;75m";
const S_DIM = "\x1b[38;5;244m";
const S_RULE = "\x1b[38;5;240m"; // subtle box-drawing / rule gray
const S_CODE_BODY = "\x1b[38;5;252m";
const S_BULLET = "\x1b[38;5;246m";
const S_CHECK_OK = "\x1b[32m";
const S_TH = "\x1b[38;5;252m";

pub const Style = struct {
    bold: bool = false,
    italic: bool = false,
    strike: bool = false,
    code: bool = false,
    link: bool = false,
    dim: bool = false,
    heading: u8 = 0, // 0 = none, 1..6 = heading level

    fn writeOpen(self: Style, w: *std.Io.Writer) !void {
        if (self.code) {
            try w.writeAll(S_CODE);
            return;
        }
        if (self.link) {
            try w.writeAll(S_LINK);
            return;
        }
        if (self.heading == 1) try w.writeAll(S_H1) else if (self.heading == 2) try w.writeAll(S_H2) else if (self.heading >= 3) try w.writeAll(S_H3);
        if (self.bold and self.heading == 0) try w.writeAll(S_BOLD);
        if (self.italic) try w.writeAll(S_ITALIC);
        if (self.strike) try w.writeAll(S_STRIKE);
        if (self.dim) try w.writeAll(S_DIM);
    }

    fn isPlain(self: Style) bool {
        return !self.bold and !self.italic and !self.strike and !self.code and !self.link and !self.dim and self.heading == 0;
    }
};

const Span = struct {
    text: []const u8,
    style: Style,
};

const Align = enum { left, center, right };

/// Renders Markdown `input` into a list of ANSI-styled display lines,
/// each guaranteed to fit within `max_width` terminal columns (CJK-aware).
/// All returned slices are allocated from `arena`.
pub fn render(
    arena: std.mem.Allocator,
    input: []const u8,
    max_width: usize,
) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    if (input.len == 0) return out;
    const width = @max(max_width, 16);

    // Split input into logical lines (preserving slices).
    var raw_lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, input, '\n');
    while (it.next()) |raw| {
        try raw_lines.append(arena, std.mem.trimEnd(u8, raw, "\r"));
    }

    var i: usize = 0;
    while (i < raw_lines.items.len) {
        const line = raw_lines.items[i];
        const trimmed = std.mem.trim(u8, line, " \t");

        // 1. Blank line (collapse consecutive blank lines to at most 1)
        if (trimmed.len == 0) {
            if (out.items.len > 0 and out.items[out.items.len - 1].len != 0) {
                try out.append(arena, "");
            }
            i += 1;
            continue;
        }

        // 2. Fenced code block (``` or ~~~)
        if (parseFenceOpen(trimmed)) |fence| {
            i += 1;
            var code_lines: std.ArrayList([]const u8) = .empty;
            while (i < raw_lines.items.len) : (i += 1) {
                const cl = raw_lines.items[i];
                if (isFenceClose(std.mem.trim(u8, cl, " \t"), fence.ch, fence.len)) {
                    i += 1;
                    break;
                }
                try code_lines.append(arena, cl);
            }
            try renderCodeBlock(arena, &out, fence.lang, code_lines.items, width);
            continue;
        }

        // 3. Horizontal rule (---, ***, ___) — must check before list items
        if (isHorizontalRule(trimmed)) {
            const rule_w = @min(width, 64);
            var aw: std.Io.Writer.Allocating = .init(arena);
            try aw.writer.writeAll(S_RULE);
            try writeRepeat(&aw.writer, "─", rule_w);
            try aw.writer.writeAll(S_RESET);
            try out.append(arena, aw.written());
            i += 1;
            continue;
        }

        // 4. GFM Table: current line has '|' and next line is a valid table separator
        if (i + 1 < raw_lines.items.len and looksLikeTableRow(trimmed)) {
            if (try parseTableSeparator(arena, std.mem.trim(u8, raw_lines.items[i + 1], " \t"))) |aligns| {
                const header_cells = try splitTableRow(arena, trimmed);
                var body_rows: std.ArrayList([]const []const u8) = .empty;
                i += 2;
                while (i < raw_lines.items.len) {
                    const row_trim = std.mem.trim(u8, raw_lines.items[i], " \t");
                    if (row_trim.len == 0 or !looksLikeTableRow(row_trim)) break;
                    // Guard against a separator line starting a new table or horizontal rule
                    if (isHorizontalRule(row_trim)) break;
                    const cells = try splitTableRow(arena, row_trim);
                    try body_rows.append(arena, cells);
                    i += 1;
                }
                try renderTable(arena, &out, header_cells, aligns, body_rows.items, width);
                continue;
            }
        }

        // 5. ATX Heading (# .. ######)
        if (parseHeading(trimmed)) |h| {
            // Subtle breathing room before major headings if previous line wasn't blank
            if (h.level <= 3 and out.items.len > 0 and out.items[out.items.len - 1].len != 0) {
                try out.append(arena, "");
            }
            const base = Style{ .heading = h.level, .bold = true };
            const spans = try parseInline(arena, h.text, base);
            try wrapSpans(arena, &out, spans, width, "", "", 0, 0);
            i += 1;
            continue;
        }

        // 6. Blockquote (> ...)
        if (trimmed[0] == '>') {
            var content = trimmed[1..];
            if (content.len > 0 and content[0] == ' ') content = content[1..];
            const bar = S_RULE ++ "│ " ++ S_RESET;
            const spans = try parseInline(arena, content, .{ .dim = true, .italic = true });
            try wrapSpans(arena, &out, spans, width, bar, bar, 2, 2);
            i += 1;
            continue;
        }

        // 7. Unordered list (- , * , + ) or task list (- [ ] / - [x])
        if (parseUnorderedList(line)) |li| {
            const indent_cols = @min((li.indent / 2) * 2, 8);
            var first_buf: std.Io.Writer.Allocating = .init(arena);
            var cont_buf: std.Io.Writer.Allocating = .init(arena);
            try writeSpaces(&first_buf.writer, indent_cols);
            try writeSpaces(&cont_buf.writer, indent_cols);

            var prefix_w: usize = indent_cols;
            if (li.checkbox) |checked| {
                if (checked) {
                    try first_buf.writer.writeAll(S_CHECK_OK ++ "☑ " ++ S_RESET);
                } else {
                    try first_buf.writer.writeAll(S_BULLET ++ "☐ " ++ S_RESET);
                }
                try writeSpaces(&cont_buf.writer, 2);
                prefix_w += 2;
            } else {
                const bullet = switch ((li.indent / 2) % 3) {
                    0 => "• ",
                    1 => "◦ ",
                    else => "▪ ",
                };
                try first_buf.writer.writeAll(S_BULLET);
                try first_buf.writer.writeAll(bullet);
                try first_buf.writer.writeAll(S_RESET);
                try writeSpaces(&cont_buf.writer, 2);
                prefix_w += 2;
            }

            const spans = try parseInline(arena, li.text, .{});
            try wrapSpans(arena, &out, spans, width, first_buf.written(), cont_buf.written(), prefix_w, prefix_w);
            i += 1;
            continue;
        }

        // 8. Ordered list (1. , 2. )
        if (parseOrderedList(line)) |ol| {
            const indent_cols = @min((ol.indent / 2) * 2, 8);
            var first_buf: std.Io.Writer.Allocating = .init(arena);
            var cont_buf: std.Io.Writer.Allocating = .init(arena);
            try writeSpaces(&first_buf.writer, indent_cols);
            try first_buf.writer.print("{s}{s}.{s} ", .{ S_BULLET, ol.num, S_RESET });
            const marker_w = ol.num.len + 2;
            try writeSpaces(&cont_buf.writer, indent_cols + marker_w);
            const prefix_w = indent_cols + marker_w;

            const spans = try parseInline(arena, ol.text, .{});
            try wrapSpans(arena, &out, spans, width, first_buf.written(), cont_buf.written(), prefix_w, prefix_w);
            i += 1;
            continue;
        }

        // 9. Regular paragraph line (with inline markdown)
        const spans = try parseInline(arena, line, .{});
        try wrapSpans(arena, &out, spans, width, "", "", 0, 0);
        i += 1;
    }

    // Trim trailing empty lines
    while (out.items.len > 0 and out.items[out.items.len - 1].len == 0) {
        _ = out.pop();
    }
    return out;
}

// ---------------------------------------------------------------------------
// Block parsers
// ---------------------------------------------------------------------------

const FenceInfo = struct { ch: u8, len: usize, lang: []const u8 };

fn parseFenceOpen(trimmed: []const u8) ?FenceInfo {
    if (trimmed.len < 3) return null;
    const ch = trimmed[0];
    if (ch != '`' and ch != '~') return null;
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == ch) : (n += 1) {}
    if (n < 3) return null;
    const rest = std.mem.trim(u8, trimmed[n..], " \t");
    // For backtick fences, info string cannot contain backticks (otherwise it's inline code).
    if (ch == '`' and std.mem.indexOfScalar(u8, rest, '`') != null) return null;
    // Language token is first whitespace-separated word.
    var lang_end: usize = 0;
    while (lang_end < rest.len and rest[lang_end] != ' ' and rest[lang_end] != '\t') : (lang_end += 1) {}
    return .{ .ch = ch, .len = n, .lang = rest[0..lang_end] };
}

fn isFenceClose(trimmed: []const u8, ch: u8, min_len: usize) bool {
    if (trimmed.len < min_len) return false;
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == ch) : (n += 1) {}
    if (n < min_len) return false;
    return std.mem.trim(u8, trimmed[n..], " \t").len == 0;
}

fn renderCodeBlock(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    lang: []const u8,
    code_lines: []const []const u8,
    max_width: usize,
) !void {
    const inner_w = if (max_width > 3) max_width - 2 else 1;
    if (lang.len > 0) {
        var hdr: std.Io.Writer.Allocating = .init(arena);
        try hdr.writer.print("{s}╭─ {s}{s}", .{ S_RULE, lang, S_RESET });
        try out.append(arena, hdr.written());
    }
    if (code_lines.len == 0) {
        try out.append(arena, S_RULE ++ "│ " ++ S_RESET);
        return;
    }
    for (code_lines) |cl| {
        if (cl.len == 0) {
            try out.append(arena, S_RULE ++ "│" ++ S_RESET);
            continue;
        }
        // Expand tabs to 4 spaces for deterministic alignment.
        const expanded = try expandTabs(arena, cl);
        var start: usize = 0;
        while (start < expanded.len) {
            var pos = start;
            var w_acc: usize = 0;
            while (pos < expanded.len) {
                const cp_len = std.unicode.utf8ByteSequenceLength(expanded[pos]) catch 1;
                const end = @min(pos + cp_len, expanded.len);
                const cw = utf8CharWidth(expanded[pos..end]);
                if (w_acc + cw > inner_w and pos > start) break;
                w_acc += cw;
                pos = end;
            }
            var row: std.Io.Writer.Allocating = .init(arena);
            try row.writer.writeAll(S_RULE ++ "│ " ++ S_CODE_BODY);
            try row.writer.writeAll(expanded[start..pos]);
            try row.writer.writeAll(S_RESET);
            try out.append(arena, row.written());
            start = pos;
        }
    }
}

fn expandTabs(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\t') == null) return s;
    var aw: std.Io.Writer.Allocating = .init(arena);
    var col: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\t') {
            const spaces = 4 - (col % 4);
            try writeSpaces(&aw.writer, spaces);
            col += spaces;
            i += 1;
        } else {
            const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const end = @min(i + cp_len, s.len);
            try aw.writer.writeAll(s[i..end]);
            col += utf8CharWidth(s[i..end]);
            i = end;
        }
    }
    return aw.written();
}

fn isHorizontalRule(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    var ch: u8 = 0;
    var count: usize = 0;
    for (trimmed) |c| {
        if (c == ' ' or c == '\t') continue;
        if (c != '-' and c != '*' and c != '_') return false;
        if (ch == 0) ch = c else if (c != ch) return false;
        count += 1;
    }
    return count >= 3;
}

const Heading = struct { level: u8, text: []const u8 };

fn parseHeading(trimmed: []const u8) ?Heading {
    if (trimmed.len < 2 or trimmed[0] != '#') return null;
    var n: usize = 0;
    while (n < trimmed.len and n < 6 and trimmed[n] == '#') : (n += 1) {}
    if (n >= trimmed.len or (trimmed[n] != ' ' and trimmed[n] != '\t')) return null;
    var text = std.mem.trim(u8, trimmed[n + 1 ..], " \t");
    // Strip optional closing hashes (`### Title ###`)
    while (text.len > 0 and text[text.len - 1] == '#') {
        const before = std.mem.trimEnd(u8, text, "#");
        if (before.len == 0 or before[before.len - 1] == ' ' or before[before.len - 1] == '\t') {
            text = std.mem.trimEnd(u8, before, " \t");
        } else break;
    }
    return .{ .level = @intCast(n), .text = text };
}

const UnorderedItem = struct { indent: usize, checkbox: ?bool, text: []const u8 };

fn parseUnorderedList(line: []const u8) ?UnorderedItem {
    var indent: usize = 0;
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {
        indent += if (line[i] == '\t') 2 else 1;
    }
    if (i + 1 >= line.len) return null;
    const m = line[i];
    if ((m != '-' and m != '*' and m != '+') or (line[i + 1] != ' ' and line[i + 1] != '\t')) return null;
    const rest = std.mem.trimStart(u8, line[i + 2 ..], " \t");
    if (rest.len >= 4 and rest[0] == '[' and rest[2] == ']' and rest[3] == ' ') {
        if (rest[1] == ' ') return .{ .indent = indent, .checkbox = false, .text = rest[4..] };
        if (rest[1] == 'x' or rest[1] == 'X') return .{ .indent = indent, .checkbox = true, .text = rest[4..] };
    }
    return .{ .indent = indent, .checkbox = null, .text = rest };
}

const OrderedItem = struct { indent: usize, num: []const u8, text: []const u8 };

fn parseOrderedList(line: []const u8) ?OrderedItem {
    var indent: usize = 0;
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {
        indent += if (line[i] == '\t') 2 else 1;
    }
    const num_start = i;
    while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {}
    if (i == num_start or i - num_start > 5) return null;
    if (i + 1 >= line.len) return null;
    if ((line[i] != '.' and line[i] != ')') or (line[i + 1] != ' ' and line[i + 1] != '\t')) return null;
    return .{
        .indent = indent,
        .num = line[num_start..i],
        .text = std.mem.trimStart(u8, line[i + 2 ..], " \t"),
    };
}

// ---------------------------------------------------------------------------
// GFM Table parser & borderless agy-style renderer
// ---------------------------------------------------------------------------

fn looksLikeTableRow(trimmed: []const u8) bool {
    return std.mem.indexOfScalar(u8, trimmed, '|') != null;
}

fn splitTableRow(arena: std.mem.Allocator, trimmed: []const u8) ![]const []const u8 {
    var s = trimmed;
    if (s.len > 0 and s[0] == '|') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '|') {
        // Don't strip escaped trailing pipe `\|`
        if (s.len < 2 or s[s.len - 2] != '\\') s = s[0 .. s.len - 1];
    }

    var cells: std.ArrayList([]const u8) = .empty;
    var cell_buf: std.Io.Writer.Allocating = .init(arena);
    var in_code = false;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len and s[i + 1] == '|') {
            try cell_buf.writer.writeByte('|');
            i += 2;
            continue;
        }
        if (s[i] == '`') {
            in_code = !in_code;
            try cell_buf.writer.writeByte('`');
            i += 1;
            continue;
        }
        if (s[i] == '|' and !in_code) {
            try cells.append(arena, std.mem.trim(u8, cell_buf.written(), " \t"));
            cell_buf = .init(arena);
            i += 1;
            continue;
        }
        try cell_buf.writer.writeByte(s[i]);
        i += 1;
    }
    try cells.append(arena, std.mem.trim(u8, cell_buf.written(), " \t"));
    return cells.items;
}

fn parseTableSeparator(arena: std.mem.Allocator, trimmed: []const u8) !?[]const Align {
    if (!looksLikeTableRow(trimmed)) return null;
    const raw_cells = try splitTableRow(arena, trimmed);
    if (raw_cells.len == 0) return null;
    var aligns: std.ArrayList(Align) = .empty;
    for (raw_cells) |c| {
        const t = std.mem.trim(u8, c, " \t");
        if (t.len == 0) return null;
        var left_colon = false;
        var right_colon = false;
        var start: usize = 0;
        var end: usize = t.len;
        if (t[start] == ':') {
            left_colon = true;
            start += 1;
        }
        if (end > start and t[end - 1] == ':') {
            right_colon = true;
            end -= 1;
        }
        if (end <= start) return null; // need at least one '-'
        for (t[start..end]) |ch| {
            if (ch != '-') return null;
        }
        const al: Align = if (left_colon and right_colon)
            .center
        else if (right_colon)
            .right
        else
            .left;
        try aligns.append(arena, al);
    }
    return aligns.items;
}

fn renderTable(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    header: []const []const u8,
    aligns: []const Align,
    rows: []const []const []const u8,
    max_width: usize,
) !void {
    const col_count = @max(header.len, aligns.len);
    if (col_count == 0) return;

    // 1. Parse inline spans for every cell so we know exact rendered width (without Markdown markers).
    var header_spans = try arena.alloc([]const Span, col_count);
    var natural_w = try arena.alloc(usize, col_count);
    @memset(natural_w, 3);

    for (0..col_count) |c| {
        const raw = if (c < header.len) header[c] else "";
        header_spans[c] = try parseInline(arena, raw, .{});
        natural_w[c] = @max(natural_w[c], spansDisplayWidth(header_spans[c]));
    }

    var body_spans = try arena.alloc([]const []const Span, rows.len);
    for (rows, 0..) |row, r| {
        var row_sp = try arena.alloc([]const Span, col_count);
        for (0..col_count) |c| {
            const raw = if (c < row.len) row[c] else "";
            row_sp[c] = try parseInline(arena, raw, .{});
            natural_w[c] = @max(natural_w[c], spansDisplayWidth(row_sp[c]));
        }
        body_spans[r] = row_sp;
    }

    // 2. Fit column widths into `max_width` (clean borderless style: ` │ ` = 3 cols between cols).
    const sep_total = if (col_count > 1) (col_count - 1) * 3 else 0;
    const avail_for_cells = if (max_width > sep_total + col_count) max_width - sep_total else col_count * 4;

    var col_w = try arena.alloc(usize, col_count);
    @memcpy(col_w, natural_w);

    var sum_w: usize = 0;
    for (col_w) |w| sum_w += w;

    // Iteratively shrink the widest columns if total exceeds available width.
    const min_col_w: usize = if (avail_for_cells / col_count < 6) @max(avail_for_cells / col_count, 3) else 6;
    while (sum_w > avail_for_cells) {
        var widest_idx: usize = 0;
        var widest_val: usize = 0;
        for (col_w, 0..) |w, c| {
            if (w > widest_val) {
                widest_val = w;
                widest_idx = c;
            }
        }
        if (widest_val <= min_col_w) break;
        col_w[widest_idx] -= 1;
        sum_w -= 1;
    }

    // 3. Render header row (wrapped if needed).
    try renderTableRow(arena, out, header_spans, col_w, aligns, true);

    // 4. Render crisp agy-style header divider: ───────┼───────┼───────
    {
        var sep: std.Io.Writer.Allocating = .init(arena);
        try sep.writer.writeAll(S_RULE);
        for (col_w, 0..) |cw, c| {
            if (c > 0) try sep.writer.writeAll("─┼─");
            try writeRepeat(&sep.writer, "─", cw);
        }
        try sep.writer.writeAll(S_RESET);
        try out.append(arena, sep.written());
    }

    // 5. Render body rows.
    for (body_spans) |row_sp| {
        try renderTableRow(arena, out, row_sp, col_w, aligns, false);
    }
}

fn renderTableRow(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    cell_spans: []const []const Span,
    col_w: []const usize,
    aligns: []const Align,
    is_header: bool,
) !void {
    const col_count = col_w.len;
    var wrapped_cells = try arena.alloc(std.ArrayList(StyledLine), col_count);
    var max_lines: usize = 1;

    for (0..col_count) |c| {
        wrapped_cells[c] = try wrapSpansRaw(arena, cell_spans[c], col_w[c]);
        if (wrapped_cells[c].items.len > max_lines) max_lines = wrapped_cells[c].items.len;
    }

    for (0..max_lines) |line_idx| {
        var row: std.Io.Writer.Allocating = .init(arena);
        for (0..col_count) |c| {
            if (c > 0) try row.writer.writeAll(S_RULE ++ " │ " ++ S_RESET);
            const al: Align = if (c < aligns.len) aligns[c] else .left;
            const cw = col_w[c];
            const cell_line = if (line_idx < wrapped_cells[c].items.len)
                wrapped_cells[c].items[line_idx]
            else
                StyledLine{ .ansi = "", .width = 0 };

            const pad = if (cw > cell_line.width) cw - cell_line.width else 0;
            const left_pad = switch (al) {
                .left => 0,
                .right => pad,
                .center => pad / 2,
            };
            const right_pad = pad - left_pad;

            if (left_pad > 0) try writeSpaces(&row.writer, left_pad);
            if (is_header and cell_line.ansi.len > 0) try row.writer.writeAll(S_TH);
            try row.writer.writeAll(cell_line.ansi);
            if (is_header and cell_line.ansi.len > 0) try row.writer.writeAll(S_RESET);
            if (right_pad > 0) try writeSpaces(&row.writer, right_pad);
        }
        try out.append(arena, row.written());
    }
}

// ---------------------------------------------------------------------------
// Inline Markdown parser (`code`, **bold**, *italic*, ~~strike~~, [label](url))
// ---------------------------------------------------------------------------

fn parseInline(arena: std.mem.Allocator, text: []const u8, base: Style) ![]const Span {
    var spans: std.ArrayList(Span) = .empty;
    var plain: std.ArrayList(u8) = .empty;

    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];

        // Backslash escape for ASCII punctuation
        if (ch == '\\' and i + 1 < text.len and isEscapablePunct(text[i + 1])) {
            try plain.append(arena, text[i + 1]);
            i += 2;
            continue;
        }

        // Inline code: `...` or ``...``
        if (ch == '`') {
            var ticks: usize = 0;
            while (i + ticks < text.len and text[i + ticks] == '`') : (ticks += 1) {}
            if (findClosingTicks(text, i + ticks, ticks)) |close_pos| {
                try flushPlain(arena, &spans, &plain, base);
                var code_inner = text[i + ticks .. close_pos];
                // CommonMark rule: strip one leading & trailing space if both present and not all spaces
                if (code_inner.len >= 2 and code_inner[0] == ' ' and code_inner[code_inner.len - 1] == ' ') {
                    if (std.mem.trim(u8, code_inner, " ").len > 0) {
                        code_inner = code_inner[1 .. code_inner.len - 1];
                    }
                }
                var st = base;
                st.code = true;
                try spans.append(arena, .{ .text = code_inner, .style = st });
                i = close_pos + ticks;
                continue;
            }
        }

        // Bold: **...** or __...__
        if ((ch == '*' or ch == '_') and i + 1 < text.len and text[i + 1] == ch) {
            // Avoid triggering `__` in snake_case identifiers like `foo__bar`
            const boundary_ok = (ch == '*') or (i == 0 or !isWordChar(text[i - 1]));
            if (boundary_ok) {
                const delim = text[i .. i + 2];
                if (findClosingDelim(text, i + 2, delim)) |close_pos| {
                    if (close_pos > i + 2) {
                        try flushPlain(arena, &spans, &plain, base);
                        var inner_style = base;
                        inner_style.bold = true;
                        const inner = try parseInline(arena, text[i + 2 .. close_pos], inner_style);
                        try spans.appendSlice(arena, inner);
                        i = close_pos + 2;
                        continue;
                    }
                }
            }
        }

        // Strikethrough: ~~...~~
        if (ch == '~' and i + 1 < text.len and text[i + 1] == '~') {
            if (findClosingDelim(text, i + 2, "~~")) |close_pos| {
                if (close_pos > i + 2) {
                    try flushPlain(arena, &spans, &plain, base);
                    var inner_style = base;
                    inner_style.strike = true;
                    const inner = try parseInline(arena, text[i + 2 .. close_pos], inner_style);
                    try spans.appendSlice(arena, inner);
                    i = close_pos + 2;
                    continue;
                }
            }
        }

        // Link: [label](url)
        if (ch == '[') {
            if (parseLink(text, i)) |lnk| {
                try flushPlain(arena, &spans, &plain, base);
                var lst = base;
                lst.link = true;
                try spans.append(arena, .{ .text = lnk.label, .style = lst });
                if (lnk.url.len > 0 and !std.mem.eql(u8, lnk.label, lnk.url)) {
                    var dst = base;
                    dst.dim = true;
                    const url_tail = try std.fmt.allocPrint(arena, " ({s})", .{lnk.url});
                    try spans.append(arena, .{ .text = url_tail, .style = dst });
                }
                i = lnk.next_idx;
                continue;
            }
        }

        // Italic: *...* (single asterisk; skip if space immediately follows opening `*`)
        if (ch == '*' and i + 1 < text.len and text[i + 1] != '*' and text[i + 1] != ' ') {
            if (findClosingSingleStar(text, i + 1)) |close_pos| {
                if (close_pos > i + 1) {
                    try flushPlain(arena, &spans, &plain, base);
                    var inner_style = base;
                    inner_style.italic = true;
                    const inner = try parseInline(arena, text[i + 1 .. close_pos], inner_style);
                    try spans.appendSlice(arena, inner);
                    i = close_pos + 1;
                    continue;
                }
            }
        }

        try plain.append(arena, ch);
        i += 1;
    }

    try flushPlain(arena, &spans, &plain, base);
    return spans.items;
}

fn flushPlain(arena: std.mem.Allocator, spans: *std.ArrayList(Span), plain: *std.ArrayList(u8), style: Style) !void {
    if (plain.items.len == 0) return;
    const dup = try arena.dupe(u8, plain.items);
    plain.clearRetainingCapacity();
    try spans.append(arena, .{ .text = dup, .style = style });
}

fn isEscapablePunct(c: u8) bool {
    return switch (c) {
        '\\', '`', '*', '_', '{', '}', '[', ']', '(', ')', '#', '+', '-', '.', '!', '|' => true,
        else => false,
    };
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

fn findClosingTicks(text: []const u8, start: usize, count: usize) ?usize {
    var i = start;
    while (i < text.len) {
        if (text[i] == '`') {
            var n: usize = 0;
            while (i + n < text.len and text[i + n] == '`') : (n += 1) {}
            if (n == count) return i;
            i += n;
        } else {
            i += 1;
        }
    }
    return null;
}

fn findClosingDelim(text: []const u8, start: usize, delim: []const u8) ?usize {
    var i = start;
    var in_code = false;
    while (i + delim.len <= text.len) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 2;
            continue;
        }
        if (text[i] == '`') {
            in_code = !in_code;
            i += 1;
            continue;
        }
        if (!in_code and std.mem.eql(u8, text[i .. i + delim.len], delim)) {
            return i;
        }
        i += 1;
    }
    return null;
}

fn findClosingSingleStar(text: []const u8, start: usize) ?usize {
    var i = start;
    var in_code = false;
    while (i < text.len) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 2;
            continue;
        }
        if (text[i] == '`') {
            in_code = !in_code;
            i += 1;
            continue;
        }
        if (!in_code and text[i] == '*') {
            // Skip `**`
            if (i + 1 < text.len and text[i + 1] == '*') {
                i += 2;
                continue;
            }
            if (i > start and text[i - 1] != ' ') return i;
        }
        i += 1;
    }
    return null;
}

const LinkMatch = struct { label: []const u8, url: []const u8, next_idx: usize };

fn parseLink(text: []const u8, start: usize) ?LinkMatch {
    if (start >= text.len or text[start] != '[') return null;
    const close_br = std.mem.indexOfScalarPos(u8, text, start + 1, ']') orelse return null;
    if (close_br + 1 >= text.len or text[close_br + 1] != '(') return null;
    const close_pa = std.mem.indexOfScalarPos(u8, text, close_br + 2, ')') orelse return null;
    const label = text[start + 1 .. close_br];
    const url = std.mem.trim(u8, text[close_br + 2 .. close_pa], " \t");
    if (label.len == 0) return null;
    return .{ .label = label, .url = url, .next_idx = close_pa + 1 };
}

// ---------------------------------------------------------------------------
// Width-aware styled span wrapping (CJK + ASCII word boundary friendly)
// ---------------------------------------------------------------------------

const StyledLine = struct {
    ansi: []const u8,
    width: usize,
};

fn spansDisplayWidth(spans: []const Span) usize {
    var w: usize = 0;
    for (spans) |sp| w += displayWidth(sp.text);
    return w;
}

fn wrapSpans(
    arena: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    spans: []const Span,
    max_width: usize,
    first_prefix: []const u8,
    cont_prefix: []const u8,
    first_prefix_w: usize,
    cont_prefix_w: usize,
) !void {
    const first_avail = if (max_width > first_prefix_w + 1) max_width - first_prefix_w else 1;
    const cont_avail = if (max_width > cont_prefix_w + 1) max_width - cont_prefix_w else 1;

    var line_idx: usize = 0;
    var cur: std.Io.Writer.Allocating = .init(arena);
    var cur_w: usize = 0;
    var cur_limit: usize = first_avail;
    try cur.writer.writeAll(first_prefix);

    for (spans) |sp| {
        var pos: usize = 0;
        while (pos < sp.text.len) {
            const avail = if (cur_limit > cur_w) cur_limit - cur_w else 0;
            if (avail == 0) {
                try out.append(arena, cur.written());
                line_idx += 1;
                cur = .init(arena);
                try cur.writer.writeAll(cont_prefix);
                cur_w = 0;
                cur_limit = cont_avail;
                // Trim leading single space after soft wrap
                if (sp.text[pos] == ' ') {
                    pos += 1;
                    continue;
                }
            }

            const take = takeFittingChunk(sp.text[pos..], cur_limit - cur_w, cur_w == 0);
            if (take.bytes == 0) {
                // Current word didn't fit on non-empty line; wrap now and retry on next line.
                try out.append(arena, cur.written());
                line_idx += 1;
                cur = .init(arena);
                try cur.writer.writeAll(cont_prefix);
                cur_w = 0;
                cur_limit = cont_avail;
                if (sp.text[pos] == ' ') pos += 1;
                continue;
            }

            var slice = sp.text[pos .. pos + take.bytes];
            var slice_w = take.width;
            const wrapping_mid_span = (pos + take.bytes < sp.text.len);
            if (wrapping_mid_span and slice.len > 0 and slice[slice.len - 1] == ' ') {
                slice = slice[0 .. slice.len - 1];
                if (slice_w > 0) slice_w -= 1;
            }
            if (!sp.style.isPlain()) {
                try sp.style.writeOpen(&cur.writer);
                try cur.writer.writeAll(slice);
                try cur.writer.writeAll(S_RESET);
            } else {
                try cur.writer.writeAll(slice);
            }
            cur_w += slice_w;
            pos += take.bytes;
            if (wrapping_mid_span) {
                try out.append(arena, cur.written());
                line_idx += 1;
                cur = .init(arena);
                try cur.writer.writeAll(cont_prefix);
                cur_w = 0;
                cur_limit = cont_avail;
                if (pos < sp.text.len and sp.text[pos] == ' ') pos += 1;
            }
        }
    }

    try out.append(arena, cur.written());
}

fn wrapSpansRaw(
    arena: std.mem.Allocator,
    spans: []const Span,
    max_width: usize,
) !std.ArrayList(StyledLine) {
    var out: std.ArrayList(StyledLine) = .empty;
    const limit = @max(max_width, 1);

    var cur: std.Io.Writer.Allocating = .init(arena);
    var cur_w: usize = 0;

    for (spans) |sp| {
        var pos: usize = 0;
        while (pos < sp.text.len) {
            if (cur_w >= limit) {
                try out.append(arena, .{ .ansi = cur.written(), .width = cur_w });
                cur = .init(arena);
                cur_w = 0;
                if (sp.text[pos] == ' ') {
                    pos += 1;
                    continue;
                }
            }

            const take = takeFittingChunk(sp.text[pos..], limit - cur_w, cur_w == 0);
            if (take.bytes == 0) {
                try out.append(arena, .{ .ansi = cur.written(), .width = cur_w });
                cur = .init(arena);
                cur_w = 0;
                if (sp.text[pos] == ' ') pos += 1;
                continue;
            }

            var slice = sp.text[pos .. pos + take.bytes];
            var slice_w = take.width;
            const wrapping_mid_span = (pos + take.bytes < sp.text.len);
            if (wrapping_mid_span and slice.len > 0 and slice[slice.len - 1] == ' ') {
                slice = slice[0 .. slice.len - 1];
                if (slice_w > 0) slice_w -= 1;
            }
            if (!sp.style.isPlain()) {
                try sp.style.writeOpen(&cur.writer);
                try cur.writer.writeAll(slice);
                try cur.writer.writeAll(S_RESET);
            } else {
                try cur.writer.writeAll(slice);
            }
            cur_w += slice_w;
            pos += take.bytes;
            if (wrapping_mid_span) {
                try out.append(arena, .{ .ansi = cur.written(), .width = cur_w });
                cur = .init(arena);
                cur_w = 0;
                if (pos < sp.text.len and sp.text[pos] == ' ') pos += 1;
            }
        }
    }

    if (cur_w > 0 or out.items.len == 0) {
        try out.append(arena, .{ .ansi = cur.written(), .width = cur_w });
    }
    return out;
}

const FitChunk = struct { bytes: usize, width: usize };

/// Picks the longest prefix of `s` fitting within `avail` display columns,
/// preferring word/space boundaries for ASCII runs while breaking cleanly between CJK chars.
fn takeFittingChunk(s: []const u8, avail: usize, at_line_start: bool) FitChunk {
    var pos: usize = 0;
    var w: usize = 0;
    var last_break_pos: usize = 0;
    var last_break_w: usize = 0;

    while (pos < s.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(s[pos]) catch 1;
        const end = @min(pos + cp_len, s.len);
        const cw = utf8CharWidth(s[pos..end]);
        if (w + cw > avail) {
            // If we have a clean earlier break (space or after a CJK wide char), prefer it.
            if (last_break_pos > 0) {
                return .{ .bytes = last_break_pos, .width = last_break_w };
            }
            // If we're mid-line and hit a single ASCII word that doesn't fit, defer to next line.
            if (!at_line_start and pos > 0 and s[0] < 0x80 and s[0] != ' ') {
                return .{ .bytes = 0, .width = 0 };
            }
            // If nothing fit yet and we're mid-line, defer to next line rather than overflowing.
            if (pos == 0) {
                if (!at_line_start) return .{ .bytes = 0, .width = 0 };
                return .{ .bytes = end, .width = cw };
            }
            return .{ .bytes = pos, .width = w };
        }
        w += cw;
        pos = end;
        // Spaces and wide (CJK) characters are natural break opportunities.
        if (cw >= 2 or (cp_len == 1 and (s[end - 1] == ' ' or s[end - 1] == '/' or s[end - 1] == '-'))) {
            last_break_pos = pos;
            last_break_w = w;
        }
    }
    return .{ .bytes = pos, .width = w };
}

// ---------------------------------------------------------------------------
// UTF-8 / CJK display width & ANSI-aware utilities (shared with tui.zig)
// ---------------------------------------------------------------------------

pub fn displayWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + cp_len, s.len);
        w += utf8CharWidth(s[i..end]);
        i = end;
    }
    return w;
}

/// Computes visible terminal columns of a string that may contain ANSI CSI escapes (`\x1b[...m`).
pub fn visibleWidthAnsi(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and (s[i] < 0x40 or s[i] > 0x7E)) : (i += 1) {}
            if (i < s.len) i += 1;
            continue;
        }
        const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + cp_len, s.len);
        w += utf8CharWidth(s[i..end]);
        i = end;
    }
    return w;
}

/// Writes an ANSI-styled string clipped safely to `max_width` visible columns,
/// never splitting an escape sequence and always resetting SGR if clipped.
pub fn writeClippedAnsi(w: *std.Io.Writer, s: []const u8, max_width: usize) !void {
    var i: usize = 0;
    var used: usize = 0;
    var had_ansi = false;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            const esc_start = i;
            i += 2;
            while (i < s.len and (s[i] < 0x40 or s[i] > 0x7E)) : (i += 1) {}
            if (i < s.len) i += 1;
            try w.writeAll(s[esc_start..i]);
            had_ansi = true;
            continue;
        }
        const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + cp_len, s.len);
        const cw = utf8CharWidth(s[i..end]);
        if (used + cw > max_width) break;
        try w.writeAll(s[i..end]);
        used += cw;
        i = end;
    }
    if (had_ansi) try w.writeAll(S_RESET);
}

pub fn utf8CharWidth(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    if (bytes.len == 1) return if (bytes[0] < 0x20 or bytes[0] == 0x7f) 0 else 1;
    const cp = std.unicode.utf8Decode(bytes) catch return 1;
    // Combining marks (zero width)
    if ((cp >= 0x0300 and cp <= 0x036F) or
        (cp >= 0x1AB0 and cp <= 0x1AFF) or
        (cp >= 0x20D0 and cp <= 0x20FF) or
        (cp >= 0xFE00 and cp <= 0xFE0F))
        return 0;
    // East Asian Wide / Fullwidth + common emoji ranges
    if ((cp >= 0x1100 and cp <= 0x115F) or
        (cp >= 0x2E80 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE6F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x20000 and cp <= 0x2FFFD) or
        (cp >= 0x1F300 and cp <= 0x1FAFF))
        return 2;
    return 1;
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

fn writeRepeat(w: *std.Io.Writer, s: []const u8, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) try w.writeAll(s);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn stripAnsiForTest(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '[') {
            i += 2;
            while (i < s.len and (s[i] < 0x40 or s[i] > 0x7E)) : (i += 1) {}
            if (i < s.len) i += 1;
            continue;
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

test "markdown: renders GFM table with CJK alignment, inline bold/code, and box divider" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const md =
        \\### 一、总体健康度速览
        \\
        \\| 维度 | 状态 | 关键指标 |
        \\| :--- | :---: | ---: |
        \\| CPU | 充裕 | **85%-91%**, `Load Avg` |
        \\| 物理内存 | 偏满 | **58 GiB** / 64 GiB |
    ;

    const lines = try render(a, md, 80);
    // Heading rendered without raw '###'
    const h_plain = try stripAnsiForTest(a, lines.items[0]);
    try std.testing.expectEqualStrings("一、总体健康度速览", h_plain);
    try std.testing.expect(std.mem.indexOf(u8, lines.items[0], "\x1b[1;") != null);

    // Find table divider line (contains ─┼─)
    var sep_idx: ?usize = null;
    for (lines.items, 0..) |ln, idx| {
        const plain = try stripAnsiForTest(a, ln);
        if (std.mem.indexOf(u8, plain, "─┼─") != null) {
            sep_idx = idx;
            break;
        }
    }
    try std.testing.expect(sep_idx != null);
    const si = sep_idx.?;

    // Header, separator, and both body rows must share exact same visible width & │ column positions!
    const w_hdr = visibleWidthAnsi(lines.items[si - 1]);
    const w_sep = visibleWidthAnsi(lines.items[si]);
    const w_r1 = visibleWidthAnsi(lines.items[si + 1]);
    const w_r2 = visibleWidthAnsi(lines.items[si + 2]);
    try std.testing.expectEqual(w_sep, w_hdr);
    try std.testing.expectEqual(w_sep, w_r1);
    try std.testing.expectEqual(w_sep, w_r2);

    // Raw markdown tokens (`**`, `` ` ``) must be stripped from rendered cells.
    const r1_plain = try stripAnsiForTest(a, lines.items[si + 1]);
    try std.testing.expect(std.mem.indexOf(u8, r1_plain, "**") == null);
    try std.testing.expect(std.mem.indexOf(u8, r1_plain, "`") == null);
    try std.testing.expect(std.mem.indexOf(u8, r1_plain, "85%-91%") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1_plain, "Load Avg") != null);
    // Inline code color S_CODE should be present in ANSI output
    try std.testing.expect(std.mem.indexOf(u8, lines.items[si + 1], S_CODE) != null);
}

test "markdown: narrow terminal wraps table cells cleanly within max_width" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const md =
        \\| 应用 | 说明 |
        \\| --- | --- |
        \\| oMLX | 头号大户，独占近 1/3 内存且锁住大量 Wired/统一内存，当前空闲 |
    ;
    const lines = try render(a, md, 40);
    // Should produce header + divider + at least 2 wrapped body sub-lines, all <= 40 cols
    try std.testing.expect(lines.items.len >= 4);
    for (lines.items) |ln| {
        try std.testing.expect(visibleWidthAnsi(ln) <= 40);
    }
}

test "markdown: fenced code, lists, checkboxes, blockquotes, links stay within width" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const md =
        \\> Quoted **note** with [docs](https://example.com)
        \\
        \\- [x] Done item
        \\- [ ] Pending item with `code_span`
        \\  - Nested item
        \\1. First numbered item
        \\
        \\```zig
        \\const x = "**not_bold**";
        \\```
    ;
    const lines = try render(a, md, 48);
    var saw_quote = false;
    var saw_check = false;
    var saw_code_literal = false;
    var saw_lang = false;
    for (lines.items) |ln| {
        try std.testing.expect(visibleWidthAnsi(ln) <= 48);
        const plain = try stripAnsiForTest(a, ln);
        if (std.mem.startsWith(u8, plain, "│ Quoted note")) saw_quote = true;
        if (std.mem.indexOf(u8, plain, "☑ Done item") != null) saw_check = true;
        if (std.mem.indexOf(u8, plain, "╭─ zig") != null) saw_lang = true;
        if (std.mem.indexOf(u8, plain, "**not_bold**") != null) saw_code_literal = true;
    }
    try std.testing.expect(saw_quote);
    try std.testing.expect(saw_check);
    try std.testing.expect(saw_lang);
    try std.testing.expect(saw_code_literal);
}

test "markdown: CJK wide char at 1-col remainder and multi-span table wrap never overflow" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const md =
        \\| 维度 | 当前状态 | 关键指标 | 评估 |
        \\| :--- | :---: | :--- | :--- |
        \\| **CPU / 负载** | 充裕 | 空闲率 **85%-91%**，Load Avg `3.45 / 3.10` | 整体轻松，仅有短时 `zig` 编译突发 |
        \\| **物理内存** | 偏满 | **58-59 GiB / 64 GiB** 已用（Wired **24 GiB**） | `memory_pressure` 空闲余量 **48%** |
    ;

    for ([_]usize{ 120, 76, 54 }) |cols| {
        const lines = try render(a, md, cols);
        try std.testing.expect(lines.items.len >= 4);
        const expected_w = visibleWidthAnsi(lines.items[1]); // divider width
        try std.testing.expect(expected_w <= cols);
        for (lines.items) |ln| {
            const vw = visibleWidthAnsi(ln);
            try std.testing.expect(vw <= cols);
            try std.testing.expectEqual(expected_w, vw);
        }
    }
}
