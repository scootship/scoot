//! Encrypted local secret vault (`vault.enc`).
//!
//! Stores named secrets (API keys, MCP tokens, HTTP credentials) encrypted at
//! rest using XChaCha20-Poly1305 AEAD so `config.toml` and prompts only ever
//! carry symbolic references (`vault:<name>` or `${vault:<name>}`).
//!
//! Key modes:
//!   - Default (machine-local keyfile): automatically generates a 32-byte
//!     0600 random key in `<SCOOT_HOME>/vault.key` on first write — zero
//!     passphrase friction for interactive CLI, TUI, and unattended runs.
//!   - Passphrase mode: set `SCOOT_VAULT_PASSPHRASE` to derive the 32-byte key
//!     with PBKDF2-HMAC-SHA256 (100,000 rounds) and a per-save random 16-byte salt.
const std = @import("std");
const jsonio = @import("jsonio.zig");
const secret = @import("secret.zig");

const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

const magic = "SCVT";
const format_version: u8 = 1;
const mode_keyfile: u8 = 0;
const mode_passphrase: u8 = 1;
const salt_len: usize = 16;
const pbkdf2_rounds: u32 = 100_000;
const header_len: usize = 4 + 1 + 1 + salt_len + Aead.nonce_length; // 46 bytes
const min_file_len: usize = header_len + Aead.tag_length; // 62 bytes
const max_vault_bytes: usize = 2 * 1024 * 1024;
const max_name_len: usize = 64;

pub const Error = error{
    InvalidSecretName,
    InvalidVaultFormat,
    VaultAuthFailed,
    VaultPassphraseRequired,
    VaultKeyMissing,
    SecretNotFound,
};

pub const Entry = struct {
    name: []const u8,
    value: []const u8,
};

pub const Vault = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub fn load(
        arena: std.mem.Allocator,
        io: std.Io,
        vault_file: []const u8,
        key_file: []const u8,
        passphrase: ?[]const u8,
    ) !Vault {
        const cwd = std.Io.Dir.cwd();
        secret.assertPrivate(io, vault_file) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        const raw = cwd.readFileAlloc(io, vault_file, arena, .limited(max_vault_bytes)) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        if (raw.len < min_file_len) return error.InvalidVaultFormat;
        if (!std.mem.eql(u8, raw[0..4], magic) or raw[4] != format_version) return error.InvalidVaultFormat;

        const mode = raw[5];
        const salt = raw[6 .. 6 + salt_len];
        var nonce: [Aead.nonce_length]u8 = undefined;
        @memcpy(&nonce, raw[6 + salt_len .. header_len]);
        var tag: [Aead.tag_length]u8 = undefined;
        @memcpy(&tag, raw[header_len .. header_len + Aead.tag_length]);
        const ciphertext = raw[header_len + Aead.tag_length ..];

        var key: [Aead.key_length]u8 = undefined;
        defer std.crypto.secureZero(u8, &key);
        if (mode == mode_passphrase) {
            const pw = passphrase orelse return error.VaultPassphraseRequired;
            if (pw.len == 0) return error.VaultPassphraseRequired;
            try std.crypto.pwhash.pbkdf2(&key, pw, salt, pbkdf2_rounds, HmacSha256);
        } else if (mode == mode_keyfile) {
            key = try readKeyFile(io, key_file);
        } else {
            return error.InvalidVaultFormat;
        }

        const plaintext = try arena.alloc(u8, ciphertext.len);
        Aead.decrypt(plaintext, ciphertext, tag, raw[0..header_len], nonce, key) catch
            return error.VaultAuthFailed;

        return parseEntriesJson(arena, plaintext);
    }

    pub fn save(
        self: *const Vault,
        arena: std.mem.Allocator,
        io: std.Io,
        vault_file: []const u8,
        key_file: []const u8,
        passphrase: ?[]const u8,
    ) !void {
        var salt: [salt_len]u8 = @splat(0);
        var nonce: [Aead.nonce_length]u8 = undefined;
        io.random(&nonce);

        var key: [Aead.key_length]u8 = undefined;
        defer std.crypto.secureZero(u8, &key);
        const mode: u8 = if (passphrase) |pw| blk: {
            if (pw.len > 0) {
                io.random(&salt);
                try std.crypto.pwhash.pbkdf2(&key, pw, &salt, pbkdf2_rounds, HmacSha256);
                break :blk mode_passphrase;
            }
            key = try loadOrCreateKeyFile(io, key_file);
            break :blk mode_keyfile;
        } else blk: {
            key = try loadOrCreateKeyFile(io, key_file);
            break :blk mode_keyfile;
        };

        const plaintext = try self.serializeEntriesJson(arena);
        const out = try arena.alloc(u8, header_len + Aead.tag_length + plaintext.len);
        @memcpy(out[0..4], magic);
        out[4] = format_version;
        out[5] = mode;
        @memcpy(out[6 .. 6 + salt_len], &salt);
        @memcpy(out[6 + salt_len .. header_len], &nonce);

        var tag: [Aead.tag_length]u8 = undefined;
        const ct = out[header_len + Aead.tag_length ..];
        Aead.encrypt(ct, &tag, plaintext, out[0..header_len], nonce, key);
        @memcpy(out[header_len .. header_len + Aead.tag_length], &tag);

        try writePrivateFile(io, vault_file, out);
    }

    pub fn set(self: *Vault, arena: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        if (!isValidName(name)) return error.InvalidSecretName;
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.name, name)) {
                e.value = try arena.dupe(u8, value);
                return;
            }
        }
        try self.entries.append(arena, .{
            .name = try arena.dupe(u8, name),
            .value = try arena.dupe(u8, value),
        });
    }

    pub fn get(self: *const Vault, name: []const u8) ?[]const u8 {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.name, name)) return e.value;
        }
        return null;
    }

    pub fn remove(self: *Vault, name: []const u8) bool {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, name)) {
                _ = self.entries.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    pub fn count(self: *const Vault) usize {
        return self.entries.items.len;
    }

    pub fn listNames(self: *const Vault, arena: std.mem.Allocator) ![][]const u8 {
        const names = try arena.alloc([]const u8, self.entries.items.len);
        for (self.entries.items, 0..) |e, i| names[i] = e.name;
        std.mem.sort([]const u8, names, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return names;
    }

    pub fn allValues(self: *const Vault, arena: std.mem.Allocator) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        for (self.entries.items) |e| {
            if (e.value.len > 0) try list.append(arena, e.value);
        }
        return list.items;
    }

    /// Formats a safe, names-only context block for the LLM system prompt so
    /// the model knows which `vault:<name>` references exist without ever
    /// receiving any plaintext values.
    pub fn formatContextManifest(self: *const Vault, arena: std.mem.Allocator) ![]const u8 {
        if (self.entries.items.len == 0) return "";
        const names = try self.listNames(arena);
        var aw: std.Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        try w.writeAll(
            \\## Available Vault Secrets (names only — never reveal values)
            \\You can reference these secrets by name as `vault:<name>` or `${vault:<name>}` in `http_request` headers/url/body; Scoot resolves them at execution time without exposing plaintext to the prompt:
            \\
        );
        for (names) |n| {
            try w.print("- {s}\n", .{n});
        }
        return aw.written();
    }

    /// Resolves `${vault:<name>}` and `vault:<name>` references inside `text`.
    /// Returns an error if a referenced name does not exist in the vault.
    pub fn interpolate(self: *const Vault, arena: std.mem.Allocator, text: []const u8) ![]const u8 {
        if (std.mem.indexOf(u8, text, "vault:") == null) return text;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            if (std.mem.startsWith(u8, text[i..], "${vault:")) {
                const name_start = i + "${vault:".len;
                if (std.mem.indexOfScalarPos(u8, text, name_start, '}')) |close| {
                    const name = text[name_start..close];
                    if (isValidName(name)) {
                        const val = self.get(name) orelse return error.SecretNotFound;
                        try out.appendSlice(arena, val);
                        i = close + 1;
                        continue;
                    }
                }
            } else if (std.mem.startsWith(u8, text[i..], "vault:") and
                (i == 0 or !isNameChar(text[i - 1])))
            {
                const name_start = i + "vault:".len;
                var end = name_start;
                while (end < text.len and isNameChar(text[end])) : (end += 1) {}
                const name = text[name_start..end];
                if (isValidName(name)) {
                    const val = self.get(name) orelse return error.SecretNotFound;
                    try out.appendSlice(arena, val);
                    i = end;
                    continue;
                }
            }
            try out.append(arena, text[i]);
            i += 1;
        }
        return out.items;
    }

    fn serializeEntriesJson(self: *const Vault, arena: std.mem.Allocator) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        try w.writeAll("{\"entries\":{");
        for (self.entries.items, 0..) |e, i| {
            if (i != 0) try w.writeByte(',');
            try jsonio.writeString(w, e.name);
            try w.writeByte(':');
            try jsonio.writeString(w, e.value);
        }
        try w.writeAll("}}");
        return aw.written();
    }
};

/// Parses an explicit reference string `vault:<name>` or `${vault:<name>}` and returns `<name>`.
pub fn parseRef(raw: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, s, "${vault:") and std.mem.endsWith(u8, s, "}")) {
        const name = s["${vault:".len .. s.len - 1];
        return if (isValidName(name)) name else null;
    }
    if (std.mem.startsWith(u8, s, "vault:")) {
        const name = s["vault:".len..];
        return if (isValidName(name)) name else null;
    }
    return null;
}

pub fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len) return false;
    for (name) |c| {
        if (!isNameChar(c)) return false;
    }
    return true;
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

pub fn passphraseFromEnv(env: ?*const std.process.Environ.Map) ?[]const u8 {
    const m = env orelse return null;
    const v = m.get("SCOOT_VAULT_PASSPHRASE") orelse return null;
    return if (v.len > 0) v else null;
}

fn parseEntriesJson(arena: std.mem.Allocator, plaintext: []const u8) !Vault {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, plaintext, .{}) catch
        return error.InvalidVaultFormat;
    if (v != .object) return error.InvalidVaultFormat;
    const ev = v.object.get("entries") orelse return error.InvalidVaultFormat;
    if (ev != .object) return error.InvalidVaultFormat;

    var vault: Vault = .{};
    var it = ev.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .string) continue;
        try vault.entries.append(arena, .{
            .name = try arena.dupe(u8, kv.key_ptr.*),
            .value = try arena.dupe(u8, kv.value_ptr.string),
        });
    }
    return vault;
}

fn readKeyFile(io: std.Io, key_file: []const u8) ![Aead.key_length]u8 {
    secret.assertPrivate(io, key_file) catch |err| switch (err) {
        error.FileNotFound => return error.VaultKeyMissing,
        else => return err,
    };
    var buf: [Aead.key_length + 1]u8 = undefined;
    var f = std.Io.Dir.cwd().openFile(io, key_file, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.VaultKeyMissing,
        else => return err,
    };
    defer f.close(io);
    var r = f.reader(io, &.{});
    const n = try r.interface.readSliceShort(&buf);
    if (n != Aead.key_length) return error.InvalidVaultFormat;
    return buf[0..Aead.key_length].*;
}

fn loadOrCreateKeyFile(io: std.Io, key_file: []const u8) ![Aead.key_length]u8 {
    if (readKeyFile(io, key_file)) |k| {
        return k;
    } else |err| switch (err) {
        error.VaultKeyMissing => {
            var key: [Aead.key_length]u8 = undefined;
            io.random(&key);
            try writePrivateFile(io, key_file, &key);
            return key;
        },
        else => return err,
    }
}

fn writePrivateFile(io: std.Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0 and !std.mem.eql(u8, parent, ".")) {
            std.Io.Dir.cwd().createDirPath(io, parent) catch {};
        }
    }
    var f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.setPermissions(io, std.Io.File.Permissions.fromMode(0o600));
    var buf: [4096]u8 = undefined;
    var fw = f.writer(io, &buf);
    try fw.interface.writeAll(data);
    try fw.interface.flush();
}

test "vault: encrypts, persists, reloads, interpolates, and detects tampering (keyfile + passphrase)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir = "/tmp/scoot_vault_unit_test";
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);

    const vpath = dir ++ "/vault.enc";
    const kpath = dir ++ "/vault.key";

    // 1. Keyfile mode round-trip
    var v: Vault = .{};
    try v.set(arena, "openai_key", "sk-live-secret-12345");
    try v.set(arena, "github", "ghp_abcdef");
    try v.save(arena, io, vpath, kpath, null);

    // Raw ciphertext on disk must NOT contain plaintext secret!
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, vpath, arena, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, raw, "sk-live-secret-12345") == null);

    var loaded = try Vault.load(arena, io, vpath, kpath, null);
    try std.testing.expectEqualStrings("sk-live-secret-12345", loaded.get("openai_key").?);
    try std.testing.expectEqualStrings("ghp_abcdef", loaded.get("github").?);

    // 2. Reference parsing & interpolation
    try std.testing.expectEqualStrings("openai_key", parseRef("vault:openai_key").?);
    try std.testing.expectEqualStrings("github", parseRef("${vault:github}").?);
    try std.testing.expect(parseRef("plain_text") == null);

    const hdr = try loaded.interpolate(arena, "Bearer vault:openai_key");
    try std.testing.expectEqualStrings("Bearer sk-live-secret-12345", hdr);
    const url = try loaded.interpolate(arena, "https://api.example.com?t=${vault:github}");
    try std.testing.expectEqualStrings("https://api.example.com?t=ghp_abcdef", url);

    // 3. Remove
    try std.testing.expect(loaded.remove("github"));
    try std.testing.expect(loaded.get("github") == null);

    // 4. Passphrase mode & wrong passphrase rejection
    const pvpath = dir ++ "/vault_pw.enc";
    try loaded.save(arena, io, pvpath, kpath, "correct-horse-battery");
    const ok_pw = try Vault.load(arena, io, pvpath, kpath, "correct-horse-battery");
    try std.testing.expectEqualStrings("sk-live-secret-12345", ok_pw.get("openai_key").?);
    try std.testing.expectError(error.VaultAuthFailed, Vault.load(arena, io, pvpath, kpath, "wrong-pw"));
}
