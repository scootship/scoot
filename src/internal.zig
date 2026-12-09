//! Internal module root for the Scoot CLI and repository tests.
const std = @import("std");

pub const api = @import("api.zig");
pub const version = api.version;

pub const paths = @import("paths.zig");
pub const config = @import("config.zig");
pub const toml = @import("toml.zig");
pub const secret = @import("secret.zig");
pub const vault = @import("vault.zig");
pub const jsonio = @import("jsonio.zig");
pub const llm = @import("llm.zig");
pub const tools = @import("tools/tools.zig");
pub const skill = @import("skill.zig");
pub const session = @import("session.zig");
pub const compressor = @import("compressor.zig");
pub const agent = @import("agent.zig");
pub const obs = @import("obs.zig");
pub const schedule = @import("schedule.zig");
pub const daemon = @import("daemon.zig");
pub const audit = @import("audit.zig");
pub const policy = @import("policy.zig");
pub const regex = @import("regex.zig");
pub const markdown = @import("markdown.zig");
pub const tui = @import("tui.zig");

test {
    std.testing.refAllDecls(@This());
}
