//! Scoot stable library API.
const std = @import("std");
const api = @import("api.zig");

pub const version = api.version;
pub const Runtime = api.Runtime;
pub const Options = api.Options;
pub const start = api.start;
pub const run = api.run;
pub const stop = api.stop;

test {
    std.testing.refAllDecls(@This());
}
