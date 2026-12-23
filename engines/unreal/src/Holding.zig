//! Keeps posed meshes animating at full detail, paused too. Game thread only.

const std = @import("std");
const Reflection = @import("Reflection.zig");
const LaterTicks = @import("LaterTicks.zig");
const Mem = @import("Mem.zig");
const log = @import("log.zig");
const memory = @import("memory.zig");
const U = @import("unrealplugin").UnrealPlugin;

const gpa = memory.allocator;

/// A component, and its slot in the object array.
pub const Live = struct { component: usize, slot: u32 };

/// Updates a let go mesh ticks in a paused world, to drop our edits.
const release_after = 3;

/// A mesh being held, and what to put back.
const Held = struct {
    mesh: Live,

    /// The held mesh it copies bones from, by slot.
    leader: ?u32 = null,

    uro: bool = false,
    interval: f32 = 0,
    lod: i32 = 0,

    /// Set while it ticks through a pause.
    frozen: ?struct { rate: f32, tickable: bool } = null,

    /// The ticks after its own that didn't tick while paused, by offset.
    later: std.ArrayList(u32) = .empty,

    /// Updates left before it's let go, once it isn't wanted.
    left: u8 = release_after,
};

/// What this Unreal has.
const Has = struct {
    leader: bool = false,
    uro: bool = false,
    lod: bool = false,
    rate: bool = false,
    interval: bool = false,
    tick_paused: bool = false,
};

var ue: *const Reflection = undefined;
var skinned: usize = 0;
var has: Has = .{};
var held: std.ArrayList(Held) = .empty;
var was_paused = false;

/// The game's exe, where vtables are.
var exe: Mem.Range = undefined;

/// The size of a skeletal mesh component, and whether its later ticks were logged.
var skeletal_size: usize = 0;
var told_later = false;

pub fn start(reflection: *const Reflection, skinned_class: usize, skeletal_class_size: usize, main: Mem.Range) void {
    ue = reflection;
    skinned = skinned_class;
    skeletal_size = skeletal_class_size;
    exe = main;
    told_later = false;
    const tick = U.ActorComponent.PrimaryComponentTick_place_find() != null;
    has = .{
        .leader = U.SkinnedMeshComponent.LeaderPoseComponent_place_find() != null,
        .uro = U.SkinnedMeshComponent.bEnableUpdateRateOptimizations_place_find() != null,
        .lod = U.SkinnedMeshComponent.ForcedLodModel_place_find() != null,
        .rate = U.SkeletalMeshComponent.GlobalAnimRateScale_place_find() != null,
        .interval = tick and U.TickFunction.TickInterval_place_find() != null,
        .tick_paused = tick and U.TickFunction.bTickEvenWhenPaused_place_find() != null,
    };
}

pub fn any() bool {
    return held.items.len > 0;
}

/// Holds `wanted`, and lets go of the rest. Once an update.
pub fn hold(wanted: []const Live, paused: bool) void {
    var added = false;
    for (wanted) |m| {
        if (!ue.objects.isAt(m.component, m.slot)) continue;
        added = holdOne(m) or added;
    }
    if (paused and (added or !was_paused)) holdFollowers();
    var i: usize = 0;
    while (i < held.items.len) {
        const h = &held.items[i];
        if (!ue.objects.isAt(h.mesh.component, h.mesh.slot)) {
            forget(i);
            continue;
        }
        const keep = if (h.leader) |l| paused and isWanted(wanted, l) else isWanted(wanted, h.mesh.slot);
        if (keep) h.left = release_after else if (paused and h.left > 0) h.left -= 1 else {
            release(h);
            forget(i);
            continue;
        }
        if (paused) freeze(h) else thaw(h);
        i += 1;
    }
    was_paused = paused;
}

/// Every held mesh back as it was.
pub fn releaseAll() void {
    for (held.items) |*h| if (ue.objects.isAt(h.mesh.component, h.mesh.slot)) release(h);
    for (held.items) |*h| h.later.deinit(gpa);
    held.clearRetainingCapacity();
}

fn forget(i: usize) void {
    var h = held.swapRemove(i);
    h.later.deinit(gpa);
}

pub fn deinit() void {
    for (held.items) |*h| h.later.deinit(gpa);
    held.deinit(gpa);
    held = .empty;
    was_paused = false;
}

fn skinnedAt(c: usize) *U.SkinnedMeshComponent {
    return @ptrFromInt(c);
}

fn skeletalAt(c: usize) *U.SkeletalMeshComponent {
    return @ptrFromInt(c);
}

fn tickOf(c: usize) *U.TickFunction {
    return U.ActorComponent.PrimaryComponentTick(@ptrFromInt(c));
}

/// The mesh a skinned one copies its bones from.
pub fn leaderOf(c: usize) ?U.WeakObjectPtr {
    return if (has.leader) skinnedAt(c).LeaderPoseComponent() else null;
}

/// The skinned meshes copying bones from the one in `slot`.
pub fn followersOf(slot: u32, out: *std.ArrayList(Live)) error{OutOfMemory}!void {
    if (!has.leader) return;
    for (0..ue.objects.countPlain()) |i| {
        const obj = ue.objects.getPlain(i);
        if (!ue.isLive(obj, skinned)) continue;
        if (skinnedAt(obj).LeaderPoseComponent().index != @as(i32, @bitCast(slot))) continue;
        try out.append(gpa, .{ .component = obj, .slot = @intCast(i) });
    }
}

fn isWanted(wanted: []const Live, slot: u32) bool {
    for (wanted) |m| if (m.slot == slot) return true;
    return false;
}

/// Every bone, every frame, at full detail, set each update. True if new.
fn holdOne(m: Live) bool {
    const c = m.component;
    const mesh = skinnedAt(c);
    var new = false;
    const h = for (held.items) |*h| {
        if (h.mesh.component == c and h.leader == null) break h;
    } else blk: {
        held.append(gpa, .{
            .mesh = m,
            .uro = has.uro and mesh.bEnableUpdateRateOptimizations(),
            .interval = if (has.interval) tickOf(c).TickInterval() else 0,
            .lod = if (has.lod) mesh.ForcedLodModel() else 0,
        }) catch return false;
        new = true;
        break :blk &held.items[held.items.len - 1];
    };
    h.leader = null;
    if (has.uro and mesh.bEnableUpdateRateOptimizations()) mesh.bEnableUpdateRateOptimizations_set(false);
    if (has.interval and tickOf(c).TickInterval() != 0) tickOf(c).TickInterval_set(0);
    if (has.lod and mesh.ForcedLodModel() != 1) mesh.SetForcedLOD(1).check() catch {};
    return new;
}

/// Meshes copying a held one's bones, ticked through a pause.
fn holdFollowers() void {
    var found: std.ArrayList(Live) = .empty;
    defer found.deinit(gpa);
    const n = held.items.len;
    for (0..n) |k| {
        const h = held.items[k];
        if (h.leader != null) continue;
        found.clearRetainingCapacity();
        followersOf(h.mesh.slot, &found) catch return;
        for (found.items) |f| {
            const known = for (held.items) |x| {
                if (x.mesh.component == f.component) break true;
            } else false;
            if (!known) held.append(gpa, .{ .mesh = f, .leader = h.mesh.slot }) catch return;
        }
    }
}

fn freeze(h: *Held) void {
    if (h.frozen != null or !has.rate) return;
    const c = h.mesh.component;
    const follows = h.leader != null;
    const tickable = has.tick_paused and tickOf(c).bTickEvenWhenPaused();
    h.frozen = .{ .rate = if (follows) 0 else skeletalAt(c).GlobalAnimRateScale(), .tickable = tickable };
    if (!follows) skeletalAt(c).GlobalAnimRateScale_set(0);
    if (!tickable) U.ActorComponent.SetTickableWhenPaused(@ptrFromInt(c), true).check() catch |err| log.write(.warn, "A posed mesh can't tick while paused: {s}", .{log.explain(err)});
    if (has.tick_paused) freezeLater(h);
}

/// Some games finish a mesh's bones in a tick after its own, so that has to tick too.
fn freezeLater(h: *Held) void {
    const c = h.mesh.component;
    // A follower may not be a skeletal mesh, so may be smaller
    if (h.leader != null) return;
    const main = U.ActorComponent.PrimaryComponentTick_place_find().?.offset;
    LaterTicks.find(gpa, ue.mem, c, skeletal_size, main, exe, &h.later) catch return;
    if (!told_later) {
        told_later = true;
        log.write(.info, "Ticks after a mesh's own, at {any}, tick while it's posed and paused", .{h.later.items});
    }
    var n: usize = 0;
    for (h.later.items) |o| {
        const tick: *U.TickFunction = @ptrFromInt(c + o);
        if (tick.bTickEvenWhenPaused()) continue;
        tick.bTickEvenWhenPaused_set(true);
        h.later.items[n] = o;
        n += 1;
    }
    h.later.shrinkRetainingCapacity(n);
}

fn thaw(h: *Held) void {
    const was = h.frozen orelse return;
    h.frozen = null;
    const c = h.mesh.component;
    if (h.leader == null) skeletalAt(c).GlobalAnimRateScale_set(was.rate);
    if (!was.tickable) U.ActorComponent.SetTickableWhenPaused(@ptrFromInt(c), false).check() catch {};
    for (h.later.items) |o| @as(*U.TickFunction, @ptrFromInt(c + o)).bTickEvenWhenPaused_set(false);
    h.later.clearRetainingCapacity();
}

fn release(h: *Held) void {
    thaw(h);
    if (h.leader != null) return;
    const c = h.mesh.component;
    const mesh = skinnedAt(c);
    if (has.uro) mesh.bEnableUpdateRateOptimizations_set(h.uro);
    if (has.interval) tickOf(c).TickInterval_set(h.interval);
    if (has.lod and mesh.ForcedLodModel() != h.lod) mesh.SetForcedLOD(h.lod).check() catch {};
}
