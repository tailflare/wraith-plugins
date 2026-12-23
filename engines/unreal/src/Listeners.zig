//! `GUObjectArray`'s listeners for objects made and freed, learned by making and freeing an actor.

const std = @import("std");
const log = @import("log.zig");
const Animation = @import("Animation.zig");
const Assets = @import("Assets.zig");
const Loop = @import("Loop.zig");
const Reflection = @import("Reflection.zig");
const skry = @import("skry").skry;
const U = @import("unrealplugin").UnrealPlugin;

const P = @import("Mem.zig").ptr_size;
const TArray = Reflection.TArray;

/// More than the few a listener's table has.
const slots = 8;

/// The most listeners an array that's one is thought to have.
const most_listeners = 1024;

/// A listener, as the engine calls it.
const Learner = extern struct {
    table: *const [slots]Stub = &table,

    /// The array it's in, or 0.
    array: usize = 0,

    /// Slots called while learning, a bit each.
    made: u32 = 0,

    freed: u32 = 0,
};

const Stub = *const fn (*Learner, usize, i32) callconv(skry.thiscall) usize;

const table: [slots]Stub = made: {
    var out: [slots]Stub = undefined;
    for (0..slots) |i| out[i] = stubFor(i);
    break :made out;
};

fn stubFor(comptime slot: u5) Stub {
    return &struct {
        fn called(l: *Learner, obj: usize, _: i32) callconv(skry.thiscall) usize {
            heard(l, slot, obj);
            return 0;
        }
    }.called;
}

/// For slots taking no args, as a 32-bit thiscall pops what it takes.
const quiet: [slots]Stub = made: {
    var out: [slots]Stub = undefined;
    for (0..slots) |i| out[i] = @ptrCast(quietFor(i));
    break :made out;
};

fn quietFor(comptime slot: u5) *const fn (*Learner) callconv(skry.thiscall) usize {
    return &struct {
        fn called(l: *Learner) callconv(skry.thiscall) usize {
            heard(l, slot, 0);
            return 0;
        }
    }.called;
}

/// Each learner's table, made quiet but for its slot once it's learned.
var tables: [2][slots]Stub = @splat(table);

/// `waiting` is between the dummy's spawning and its freeing.
const State = enum(u8) { idle, spawning, waiting, freeing, live, failed };

var state: State = .idle;
var ue: *const Reflection = undefined;
var actor_class: usize = 0;
var changed: *const fn () void = undefined;

/// A class was made or freed since `takeClasses`.
var classes: bool = false;

/// One in each array that may be a listeners' array.
var learners: [2]Learner = @splat(.{});

/// The actor made to learn from, while it's freed.
var dummy: usize = 0;

/// What's heard once it's learned.
var made_by: ?*Learner = null;

var made_slot: u5 = 0;
var freed_by: ?*Learner = null;
var freed_slot: u5 = 0;

/// `changed` is called on any thread when an actor's made or freed.
pub fn start(reflection: *const Reflection, actor: usize, on_change: *const fn () void) void {
    ue = reflection;
    actor_class = actor;
    changed = on_change;
}

pub fn isLive() bool {
    return @atomicLoad(State, &state, .acquire) == .live;
}

/// Learns them in `world`, a step each round after an update. Game thread only.
pub fn step(world: usize) void {
    switch (@atomicLoad(State, &state, .acquire)) {
        .idle => if (world != 0) learn(world),
        .freeing => settle(),
        else => {},
    }
}

/// Whether a class was made or freed since it was last asked.
pub fn takeClasses() bool {
    return @atomicRmw(bool, &classes, .Xchg, false, .acq_rel);
}

/// Takes ours out. After the loop's stopped.
pub fn stop() void {
    for (&learners) |*l| {
        if (l.array != 0) remove(l.array, @intFromPtr(l));
        l.* = .{};
    }
    @atomicStore(State, &state, .idle, .release);
    dummy = 0;
    classes = false;
    made_by = null;
    freed_by = null;
}

fn heard(l: *Learner, slot: u5, obj: usize) void {
    const bit = @as(u32, 1) << slot;
    switch (@atomicLoad(State, &state, .acquire)) {
        // What the game thread makes now is the dummy
        .spawning => if (Loop.onGameThread()) {
            _ = @atomicRmw(u32, &l.made, .Or, bit, .acq_rel);
        },
        // Not one made at the freed dummy's address
        .freeing => if (obj == @atomicLoad(usize, &dummy, .acquire) and !(l == made_by and slot == made_slot)) {
            _ = @atomicRmw(u32, &l.freed, .Or, bit, .acq_rel);
            changed();
        },
        .live => {
            const learned = if (l == made_by) made_slot else if (l == freed_by) freed_slot else return;
            if (slot == learned) {
                if (l == made_by) {
                    Assets.made(obj);
                    Animation.made(obj);
                } else Assets.freed(obj);
                if (isActor(obj)) changed() else if (ue.isClass(obj)) {
                    @atomicStore(bool, &classes, true, .release);
                    changed();
                }
            } else if (slot == learned + 1 and l.array != 0) {
                // OnUObjectArrayShutdown, where each must take itself out
                remove(l.array, @intFromPtr(l));
                l.array = 0;
            }
        },
        else => {},
    }
}

/// An actor that's not a template, read carefully as it may be freed.
fn isActor(obj: usize) bool {
    const flags = ue.mem.read(u32, obj + Reflection.object.flags) orelse return false;
    if (flags & (Reflection.class_default | 0x20) != 0) return false;
    var at = ue.mem.ptr(obj + Reflection.object.class);
    var depth: usize = 0;
    while (at) |c| : (at = ue.mem.ptr(c + ue.layout.super)) {
        depth += 1;
        if (depth > 64) return false;
        if (c == actor_class) return true;
    }
    return false;
}

fn learn(world: usize) void {
    if (U.GameplayStatics.BeginDeferredActorSpawnFromClass_find() == null or U.GameplayStatics.FinishSpawningActor_find() == null or U.Actor.K2_DestroyActor_find() == null or
        U.KismetSystemLibrary.CollectGarbage_find() == null or U.KismetStringLibrary.LeftPad_find() == null) return fail("This Unreal can't make an actor to learn GUObjectArray's listeners from");
    const found = arrays() orelse return fail("Can't find GUObjectArray's listeners");
    for (found, &learners, &tables) |array, *l, *t| {
        t.* = table;
        l.table = t;
        if (array == 0) continue;
        if (!insert(array, @intFromPtr(l))) return fail("Can't join GUObjectArray's listeners");
        l.array = array;
    }
    const at: U.Transform = .{ .rotation = .identity, .translation = .zero, .scale = .one };
    @atomicStore(State, &state, .spawning, .release);
    const actor = spawned: {
        // Spawned whatever's in the way
        const begun = (U.GameplayStatics.BeginDeferredActorSpawnFromClass(@ptrFromInt(world), @ptrFromInt(actor_class), at, 1, null).get() catch null) orelse break :spawned null;
        break :spawned U.GameplayStatics.FinishSpawningActor(begun, at).get() catch null;
    };
    @atomicStore(State, &state, .waiting, .release);
    const a = actor orelse return fail("Can't spawn an actor to learn GUObjectArray's listeners from");
    var heard_made: usize = 0;
    for (&learners) |*l| if (l.made != 0) {
        heard_made += 1;
        made_by = l;
        made_slot = @intCast(@ctz(l.made));
    };
    @atomicStore(usize, &dummy, @intFromPtr(a), .release);
    if (heard_made == 1) @atomicStore(State, &state, .freeing, .release);
    U.Actor.K2_DestroyActor(a).check() catch {};
    U.KismetSystemLibrary.CollectGarbage().check() catch {};
    if (heard_made != 1) fail(if (heard_made == 0) "Nothing heard of an actor made" else "More than one listener heard an actor made");
}

fn fail(why: []const u8) void {
    log.write(.warn, "{s}, so native actors made or freed after a level loads aren't seen till the next look", .{why});
    for (&learners) |*l| {
        if (l.array != 0) remove(l.array, @intFromPtr(l));
        l.array = 0;
    }
    @atomicStore(State, &state, .failed, .release);
}

/// Once the dummy's freed, which is on the update after `CollectGarbage`.
fn settle() void {
    const freed = for (&learners) |*l| {
        if (@atomicLoad(u32, &l.freed, .acquire) != 0) break l;
    } else return;
    if (freed == made_by) return fail("The same listener heard an actor made and freed");
    freed_by = freed;
    freed_slot = @intCast(@ctz(freed.freed));
    for (&learners, &tables) |*l, *t| {
        const learned = if (l == made_by) made_slot else if (l == freed) freed_slot else {
            if (l.array != 0) remove(l.array, @intFromPtr(l));
            l.array = 0;
            continue;
        };
        for (t, quiet, 0..) |*stub, q, i| if (i != learned) @atomicStore(Stub, stub, q, .release);
    }
    @atomicStore(State, &state, .live, .release);
    log.write(.info, "Hearing of objects made through slot {d} and freed through slot {d} of GUObjectArray's listeners", .{ made_slot, freed_slot });
}

/// The listeners' arrays, made then freed. Either may be 0, not both.
fn arrays() ?[2]usize {
    const from = ue.objects.table + ue.objects.size();
    const step_by = @sizeOf(TArray);
    var at = from;
    // The first with listeners, then the next, else the one before
    const first = while (at < from + 0x200) : (at += P) {
        if (hasListeners(at)) break at;
    } else return byLock(from);
    if (isArray(first + step_by)) return .{ first, first + step_by };
    if (first - step_by >= from and isArray(first - step_by)) return .{ first - step_by, first };
    return null;
}

/// With neither in use, the two before `UObjectDeleteListenersCritical`, the lock after `ObjObjectsCritical`.
fn byLock(from: usize) ?[2]usize {
    const lock_size: usize = if (P == 8) 40 else 24;
    var locks: usize = 0;
    var at = from;
    while (at < from + 0x200) : (at += P) {
        if (!isLock(at)) continue;
        locks += 1;
        if (locks == 1) {
            at += lock_size - P;
            continue;
        }
        const made = at - 2 * @sizeOf(TArray);
        if (made < from or !isArray(made) or !isArray(made + @sizeOf(TArray))) return null;
        return .{ made, made + @sizeOf(TArray) };
    }
    return null;
}

/// A free `CRITICAL_SECTION`, its `DebugInfo` all ones.
fn isLock(at: usize) bool {
    if ((ue.mem.read(usize, at) orelse return false) != std.math.maxInt(usize)) return false;
    return (ue.mem.read(i32, at + P) orelse return false) == -1;
}

fn hasListeners(at: usize) bool {
    const list = ue.mem.read(TArray, at) orelse return false;
    return list.num > 0 and isArray(at);
}

/// An array of listeners, empty or each item with a vtable.
fn isArray(at: usize) bool {
    const list = ue.mem.read(TArray, at) orelse return false;
    if (list.num < 0 or list.num > list.max or list.max > most_listeners) return false;
    if (list.max == 0) return list.data == null;
    const data = @intFromPtr(list.data orelse return false);
    if (!ue.mem.readableNow(data, @as(usize, @intCast(list.max)) * P)) return false;
    for (0..@intCast(list.num)) |i| {
        const item = ue.mem.ptr(data + i * P) orelse return false;
        const vtable = ue.mem.ptr(item) orelse return false;
        // A function, which needn't be aligned
        if ((ue.mem.read(usize, vtable) orelse 0) == 0) return false;
    }
    return true;
}

/// Adds `item` to the engine's array, growing it if full. Game thread only.
fn insert(array: usize, item: usize) bool {
    const list: *align(1) U.TArray(i32) = @ptrFromInt(array);
    const num: usize = @intCast(list.num);
    if (list.num < list.max) {
        @as([*]align(1) usize, @ptrCast(list.data.?))[num] = item;
        list.num += 1;
        return true;
    }
    // An FString's buffer is the engine's to free. The old one leaks
    const room = U.KismetStringLibrary.LeftPad(.{ .data = null, .num = 0, .max = 0 }, @intCast((num + 1) * P / 2)).get() catch return false;
    const to: [*]align(1) usize = @ptrCast(room.data orelse return false);
    const max = @as(usize, @intCast(room.max)) * 2 / P;
    if (max <= num) return false;
    if (list.data) |data| @memcpy(to[0..num], @as([*]align(1) const usize, @ptrCast(data))[0..num]);
    to[num] = item;
    list.* = .{ .data = @ptrFromInt(@intFromPtr(to)), .num = @intCast(num + 1), .max = @intCast(max) };
    return true;
}

/// Takes `item` out of the array of pointers at `array`, keeping the others' order.
fn remove(array: usize, item: usize) void {
    const list: *align(1) U.TArray(i32) = @ptrFromInt(array);
    const data: [*]align(1) usize = @ptrCast(list.data orelse return);
    const num: usize = @intCast(@max(list.num, 0));
    const i = for (0..num) |i| {
        if (data[i] == item) break i;
    } else return;
    for (i..num - 1) |k| data[k] = data[k + 1];
    list.num -= 1;
}

test "one's put in an array with room, and taken out keeping the others' order" {
    var items = [_]usize{ 1, 2, 3, 0 };
    var list: U.TArray(i32) = .{ .data = @ptrCast(&items), .num = 3, .max = 4 };
    try std.testing.expect(insert(@intFromPtr(&list), 9));
    try std.testing.expectEqual(4, list.num);
    try std.testing.expectEqual([_]usize{ 1, 2, 3, 9 }, items);
    remove(@intFromPtr(&list), 2);
    try std.testing.expectEqual(3, list.num);
    try std.testing.expectEqualSlices(usize, &.{ 1, 3, 9 }, items[0..3]);
}
