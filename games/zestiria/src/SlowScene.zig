//! Knows when the scene that never ends at 60 frames a second is on.

const std = @import("std");
const wraith = @import("wraith");
const Z = @import("zestiria").Zestiria;
const W = wraith.Wraith;

const SlowScene = @This();

/// The priest's, whose walks don't get where they're going.
const name = "MEP_100_130_010";

made: W.Hook = .none,
gone: W.Hook = .none,

/// Its script's address, or 0.
script: usize = 0,

pub fn start(s: *SlowScene, api: W.Api) void {
    s.hook(api.hooks()) catch {
        api.log().failed("can't tell when the priest's scene is on, so it may never end at 60 frames a second");
        s.stop();
    };
}

fn hook(s: *SlowScene, hooks: W.Hooks) !void {
    s.gone = try hooks.mid(Z.scriptGone_find(), .init(s, onGone), .{});
    s.made = try hooks.mid(Z.scriptMade_find(), .init(s, onMade), .{});
}

pub fn stop(s: *SlowScene) void {
    for ([_]*W.Hook{ &s.made, &s.gone }) |h| {
        h.drop();
        h.* = .none;
    }
    @atomicStore(usize, &s.script, 0, .monotonic);
}

pub fn isOn(s: *const SlowScene) bool {
    return @atomicLoad(usize, &s.script, .monotonic) != 0;
}

fn onMade(s: *SlowScene, cpu: *W.Cpu) void {
    const script: *const Z.EventScript = @ptrFromInt(cpu.ebx);
    if (isIt(&script.name)) @atomicStore(usize, &s.script, cpu.ebx, .monotonic);
}

fn onGone(s: *SlowScene, cpu: *W.Cpu) void {
    if (@atomicLoad(usize, &s.script, .monotonic) == cpu.ebx) @atomicStore(usize, &s.script, 0, .monotonic);
}

fn isIt(script: []const u8) bool {
    return std.mem.find(u8, std.mem.sliceTo(script, 0), name) != null;
}

const tests = struct {
    test "only the priest's scene is slow" {
        try std.testing.expect(isIt("MEP_100_130_010_PF_Script\x00MEP"));
        try std.testing.expect(!isIt("MEP_100_130_020_PF_Script\x00"));
        try std.testing.expect(!isIt("MEP_100\x00_130_010 MEP_100_130_010"));
    }
};

test {
    _ = tests;
}
