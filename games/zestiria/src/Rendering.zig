//! Sharper shadows and effects: what the game draws them into is made bigger. The game works out the rest from its size.
const wraith = @import("wraith");
const Z = @import("zestiria").Zestiria;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Rendering = @This();

api: W.Api = .none,
changes: Skry.Owned = .none,
made: W.Hook = .none,

/// What's picked, read as the game makes a target.
character: u32 = 0,
scene: u32 = 0,
effects: u32 = 0,

/// The game's own size for the world's shadow map, once it's changed, or 0.
was: u32 = 0,

const Size = struct { width: u32, height: u32 };

/// `makeTarget`'s stack as it's called.
const Call = extern struct {
    returns_to: u32,
    target: u32,
    width: u32,
    height: u32,
    flags: u32,
};

pub fn start(r: *Rendering, given: W.Api) void {
    r.api = given;
    const settings = given.settings().of(Z.Rendering);
    r.follow(settings.get());
    r.changes = settings.changed(.init(r, follow));
}

pub fn stop(r: *Rendering) void {
    r.changes.drop();
    r.changes = .none;
    r.follow(.{});
}

fn follow(r: *Rendering, to: Z.Rendering) void {
    @atomicStore(u32, &r.character, switch (to.character_shadows) {
        .x256 => 256,
        .x512 => 512,
        .x1024 => 1024,
        else => 0,
    }, .monotonic);
    @atomicStore(u32, &r.scene, switch (to.scene_shadows) {
        .x4096 => 4096,
        .x8192 => 8192,
        else => 0,
    }, .monotonic);
    @atomicStore(u32, &r.effects, switch (to.effects) {
        .half => 2,
        .full => 1,
        else => 0,
    }, .monotonic);

    const is_on = r.character != 0 or r.scene != 0 or r.effects != 0;
    if (is_on and r.made.table == null) {
        if (Z.remake_find() == null or Z.screen_target_find() == null or Z.shadow_size_find() == null or Z.Screen.instance() == null) {
            r.api.log().failed("can't find how the game makes its shadows, so they stay as they are");
            return;
        }
        r.made = r.api.hooks().mid(Z.makeTarget_find(), .init(r, onMake), .{ .direct = true }) catch {
            r.api.log().failed("can't hook the game, so its shadows stay as they are");
            return;
        };
    } else if (!is_on) {
        if (r.made.table == null) return;
        r.made.drop();
        r.made = .none;
    }
    r.remake();
}

fn remake(r: *Rendering) void {
    // With its shadows off, the game goes by what's there
    const was = @atomicLoad(u32, &r.was, .monotonic);
    if (was != 0) volatileOf(Z.shadow_size_find().?).* = was;
    // Before it's made any, there's nothing to make again
    if (volatileOf(Z.screen_target_find().?).* != 0) volatileOf(Z.remake_find().?).* = true;
}

fn onMake(r: *Rendering, cpu: *W.Cpu) void {
    const call: *Call = @ptrFromInt(cpu.esp);
    const screen = Z.Screen.instance() orelse return;
    const size = r.sizeOf(call.*, .{ .width = screen.width, .height = screen.height }) orelse return;
    if (isScene(call.*)) {
        if (call.width != size.width) @atomicStore(u32, &r.was, call.width, .monotonic);
        if (Z.shadow_size_find()) |at| volatileOf(at).* = size.width;
    }
    call.width = size.width;
    call.height = size.height;
}

/// What to make it instead, if it's to change.
fn sizeOf(r: *const Rendering, call: Call, screen: Size) ?Size {
    if (isScene(call)) return square(@atomicLoad(u32, &r.scene, .monotonic));
    if (isCharacter(call)) return square(@atomicLoad(u32, &r.character, .monotonic));
    if (isEffect(call)) {
        const part = @atomicLoad(u32, &r.effects, .monotonic);
        if (part == 0) return null;
        // Never smaller than the game's
        return .{ .width = @max(screen.width / part, call.width), .height = @max(screen.height / part, call.height) };
    }
    return null;
}

fn square(across: u32) ?Size {
    return if (across == 0) null else .{ .width = across, .height = across };
}

fn isScene(call: Call) bool {
    return call.flags == 0x1041 and call.width == call.height;
}

fn isCharacter(call: Call) bool {
    return (call.flags == 0x20 or call.flags == 0x420) and call.width == call.height and (call.width == 64 or call.width == 128);
}

fn isEffect(call: Call) bool {
    return call.flags == 0x1020 and call.width == 512 and call.height == 256;
}

/// Something the game's other threads use.
fn volatileOf(at: anytype) *volatile @typeInfo(@TypeOf(at)).pointer.child {
    return @constCast(at);
}

const tests = struct {
    const std = @import("std");

    test "only shadows and effects change size" {
        const testing = std.testing;
        const screen: Size = .{ .width = 3840, .height = 2160 };
        const r: Rendering = .{ .character = 512, .scene = 4096, .effects = 2 };
        const call = struct {
            fn of(width: u32, height: u32, flags: u32) Call {
                return .{ .returns_to = 0, .target = 0, .width = width, .height = height, .flags = flags };
            }
        }.of;
        try testing.expectEqual(Size{ .width = 512, .height = 512 }, r.sizeOf(call(64, 64, 0x20), screen).?);
        try testing.expectEqual(Size{ .width = 512, .height = 512 }, r.sizeOf(call(128, 128, 0x420), screen).?);
        try testing.expectEqual(Size{ .width = 4096, .height = 4096 }, r.sizeOf(call(2048, 2048, 0x1041), screen).?);
        try testing.expectEqual(Size{ .width = 1920, .height = 1080 }, r.sizeOf(call(512, 256, 0x1020), screen).?);
        // The blur's own copies of a shadow
        try testing.expectEqual(null, r.sizeOf(call(128, 128, 0x1020), screen));
        try testing.expectEqual(null, r.sizeOf(call(3840, 2160, 0x30), screen));
        const off: Rendering = .{};
        try testing.expectEqual(null, off.sizeOf(call(64, 64, 0x20), screen));
        try testing.expectEqual(null, off.sizeOf(call(512, 256, 0x1020), screen));
    }
};

test {
    _ = tests;
}
