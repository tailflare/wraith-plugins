//! Each character's clips and slots, played as dynamic montages. Ported from wraith1's.

const std = @import("std");
const log = @import("log.zig");
const memory = @import("memory.zig");
const Posing = @import("Posing.zig");
const Reflection = @import("Reflection.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unreal").Unreal;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const gpa = memory.allocator;
const io = @import("io.zig").io;

/// Kept off a clip's end, where a montage would finish.
const end_margin = 1e-3;

const default_slot = "DefaultSlot";

var api: W.Api = .none;
var scene: W.Scene = .none;
var ue: *const Reflection = undefined;
var maps: [2]Skry.Owned = @splat(.none);
var applied: Skry.Owned = .none;
var found: Found = .{};

/// Entries and those overridden, under `lock`. Only the game thread adds or removes.
var lock: std.Io.Mutex = .init;

var entries: std.AutoHashMapUnmanaged(W.EntityId, *Entry) = .empty;
var overridden: std.array_hash_map.Auto(W.EntityId, void) = .empty;

/// Something's overridden or still playing, so each update wakes Posing's `between`.
var active: bool = false;

// Game thread only from here down

var ids: std.ArrayList(W.EntityId) = .empty;

const Found = struct {
    anim_instance: usize = 0,
    asset: usize = 0,
    sequence: usize = 0,
    montage: usize = 0,

    /// `bLoop`, which some games don't reflect, on `AnimSequenceBase` or before UE5 `AnimSequence`.
    loops: ?Reflection.Bit = null,

    loops_in: usize = 0,

    /// `AnimNode_Slot`.
    slot_node: usize = 0,
};

const Live = Posing.Live;

const Entry = struct {
    /// What's listed, listed again into the other while the last is read.
    built_in: [2]std.heap.ArenaAllocator,

    side: u1 = 0,

    entity: W.EntityId,
    mesh: Live,
    clips: []const W.AnimationClip = &.{},

    /// Each clip's asset, in order.
    assets: []const Live = &.{},

    slots: []const W.AnimationSlot = &.{},

    /// Which of `slots` is the whole body's.
    whole: usize = 0,

    listed: bool = false,

    /// Its clips or slots were read before they were listed.
    asked: bool = false,

    /// A clip on its skeleton has loaded since it was listed.
    stale: bool = false,

    /// By play, in order. Game thread only.
    playing: std.ArrayList(Playing) = .empty,

    fn destroy(e: *Entry) void {
        e.playing.deinit(gpa);
        for (&e.built_in) |*x| x.deinit();
        gpa.destroy(e);
    }
};

const Playing = struct { anim: usize, clip: usize, slot: usize, montage: ?Live };

/// From Posing's start, with where a mesh's anim instance is.
pub fn start(given: W.Api, reflection: *const Reflection, anim_instance: usize) void {
    api = given;
    scene = given.scene();
    ue = reflection;
    var classes: [4]usize = undefined;
    ue.findIn("/Script/Engine", &.{ "AnimSequenceBase", "AnimMontage", "AnimationAsset", "AnimSequence" }, &classes);
    var node: [1]usize = undefined;
    ue.findIn("/Script/AnimGraphRuntime", &.{"AnimNode_Slot"}, &node);
    found = .{ .anim_instance = anim_instance, .sequence = classes[0], .montage = classes[1], .asset = classes[2], .slot_node = node[0] };
    if (classes[0] != 0) found.loops = ue.bitOf(classes[0], "bLoop");
    if (found.loops == null and classes[3] != 0) if (ue.bitOf(classes[3], "bLoop")) |b| {
        found.loops = b;
        found.loops_in = classes[3];
    };
    if (found.loops == null) log.write(.info, "Unreal's clips have no bLoop, so none shows as looping", .{});
    if (!canList()) return log.write(.info, "Unreal's clips can't be listed, so none can be played", .{});
    maps = .{
        scene.components(W.AnimationClips).map(.from(readClips), .none, .none),
        scene.components(W.AnimationSlots).map(.from(readSlots), .none, .none),
    };
    if (canPlay()) {
        applied = scene.components(W.AnimationOverride).apply(.from(animate));
    } else log.write(.info, "Unreal's montages can't be played, so clips can't be", .{});
    if (found.slot_node == 0 or declared(U.Animation.slotName_find) == null) log.write(.info, "Unreal's slot nodes aren't there, so clips play in {s}", .{default_slot});
}

fn canList() bool {
    return found.sequence != 0 and found.montage != 0 and declared(U.Posing.asset_find) != null and declared(U.Animation.meshSkeleton_find) != null and
        declared(U.Animation.assetSkeleton_find) != null and (declared(U.Animation.sequenceLength_find) != null or U.AnimSequenceBase.GetPlayLength_find() != null);
}

fn canPlay() bool {
    const a = U.AnimInstance;
    return a.PlaySlotAnimationAsDynamicMontage_find() != null and a.Montage_SetPosition_find() != null and a.Montage_SetPlayRate_find() != null and
        a.Montage_IsPlaying_find() != null and a.Montage_Stop_find() != null;
}

/// Stops applying, before Posing puts back what it wrote.
pub fn drop() void {
    if (applied.table != null) applied.drop();
    applied = .none;
    for (&maps) |*m| {
        if (m.table != null) m.drop();
        m.* = .none;
    }
}

/// Whether a montage's still ours. Game thread, or once it's stopped.
pub fn anyPlaying() bool {
    var each = entries.valueIterator();
    while (each.next()) |e| for (e.*.playing.items) |p| if (p.montage != null) return true;
    return false;
}

/// Every montage stopped. Game thread.
pub fn putBack() void {
    var each = entries.valueIterator();
    while (each.next()) |e| stopAll(e.*);
}

/// After `putBack`.
pub fn stop() void {
    var each = entries.valueIterator();
    while (each.next()) |e| e.*.destroy();
    entries.deinit(gpa);
    entries = .empty;
    overridden.deinit(gpa);
    overridden = .empty;
    ids.deinit(gpa);
    ids = .empty;
    @atomicStore(bool, &active, false, .release);
    lock.lockUncancelable(io);
    made_since.deinit(gpa);
    made_since = .empty;
    lock.unlock(io);
    found = .{};
}

pub fn isActive() bool {
    return @atomicLoad(bool, &active, .acquire);
}

// Characters

/// From Posing, as `mesh` becomes the entity's skeleton. Game thread.
pub fn joined(entity: W.EntityId, mesh: Live) void {
    if (maps[0].table == null) return;
    const e = gpa.create(Entry) catch return;
    e.* = .{ .built_in = .{ .init(gpa), .init(gpa) }, .entity = entity, .mesh = mesh };
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const got = entries.getOrPut(gpa, entity) catch return e.destroy();
        if (got.found_existing) got.value_ptr.*.destroy();
        got.value_ptr.* = e;
    }
    _ = scene.components(W.AnimationClips).add(entity, .{});
    _ = scene.components(W.AnimationSlots).add(entity, .{});
}

/// From Posing, as its mesh has gone. Game thread.
pub fn forget(entity: W.EntityId) void {
    const e = e: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        _ = overridden.swapRemove(entity);
        const kv = entries.fetchRemove(entity) orelse return;
        break :e kv.value;
    };
    e.destroy();
}

// Listing

/// Before an update: lists what was asked for, plays what's overridden.
pub fn between() void {
    loadedSince();
    listAsked();
    drive();
}

/// Clips made but without their skeleton yet, under `lock`.
var made_since: std.ArrayList(Made) = .empty;

const Made = struct { clip: usize, slot: u32, looks: u32 = 0 };

/// Updates a clip's looked at before taking it has no skeleton.
const most_looks = 600;

/// From the object listener as `obj` is made, any thread.
pub fn made(obj: usize) void {
    if (!isActive()) return;
    if (!isA(obj, found.sequence) or isA(obj, found.montage)) return;
    const slot = @import("objects.zig").slotAt(ue.mem, obj) orelse return;
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (!isActive()) return;
        made_since.append(gpa, .{ .clip = obj, .slot = slot }) catch return;
    }
    Posing.wake();
}

/// Read carefully, as it's being made on another thread.
fn isA(obj: usize, class: usize) bool {
    var at = ue.mem.ptr(obj + Reflection.object.class);
    var depth: usize = 0;
    while (at) |c| : (at = ue.mem.ptr(c + ue.layout.super)) {
        depth += 1;
        if (depth > 64) return false;
        if (c == class) return true;
    }
    return false;
}

/// Characters on the skeletons of clips loaded since are listed again.
fn loadedSince() void {
    const clip_skeleton = declared(U.Animation.assetSkeleton_find) orelse return;
    const asset_at = declared(U.Posing.asset_find) orelse return;
    const mesh_skeleton = declared(U.Animation.meshSkeleton_find) orelse return;
    var skeletons: std.ArrayList(usize) = .empty;
    defer skeletons.deinit(gpa);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (made_since.items.len == 0) return;
    var left: usize = 0;
    for (made_since.items) |m| {
        if (!ue.objects.isAt(m.clip, m.slot)) continue;
        const skeleton = ue.mem.live(usize, m.clip + clip_skeleton);
        if (skeleton != 0) {
            skeletons.append(gpa, skeleton) catch {};
            continue;
        }
        if (m.looks + 1 >= most_looks) continue;
        made_since.items[left] = .{ .clip = m.clip, .slot = m.slot, .looks = m.looks + 1 };
        left += 1;
    }
    made_since.shrinkRetainingCapacity(left);
    // Still loading, so looked at again next update
    if (left > 0) Posing.wake();
    if (skeletons.items.len == 0) return;
    var each = entries.valueIterator();
    while (each.next()) |e| {
        if (!e.*.listed or !ue.objects.isAt(e.*.mesh.component, e.*.mesh.slot)) continue;
        const asset = ue.mem.live(usize, e.*.mesh.component + asset_at);
        const skeleton = if (asset != 0) ue.mem.live(usize, asset + mesh_skeleton) else 0;
        if (skeleton != 0 and std.mem.findScalar(usize, skeletons.items, skeleton) != null) e.*.stale = true;
    }
}

fn listAsked() void {
    var asked: std.ArrayList(*Entry) = .empty;
    defer asked.deinit(gpa);
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        var each = entries.valueIterator();
        while (each.next()) |e| if ((e.*.asked and !e.*.listed) or e.*.stale) asked.append(gpa, e.*) catch break;
    }
    if (asked.items.len == 0) return;
    list(asked.items) catch |err| log.write(.warn, "Can't list clips: {t}", .{err});
    for (asked.items) |e| {
        scene.components(W.AnimationClips).reread(e.entity);
        scene.components(W.AnimationSlots).reread(e.entity);
    }
}

/// Clips for each of `asked`, in one look through every object.
fn list(asked: []const *Entry) error{OutOfMemory}!void {
    const mem = ue.mem;
    const asset_at = declared(U.Posing.asset_find).?;
    const mesh_skeleton = declared(U.Animation.meshSkeleton_find).?;
    const clip_skeleton = declared(U.Animation.assetSkeleton_find).?;
    const skeletons = try gpa.alloc(usize, asked.len);
    defer gpa.free(skeletons);
    const clips = try gpa.alloc(std.ArrayList(Clip), asked.len);
    defer gpa.free(clips);
    @memset(clips, .empty);
    defer for (clips) |*l| l.deinit(gpa);
    for (asked, skeletons) |e, *s| {
        const asset = if (ue.objects.isAt(e.mesh.component, e.mesh.slot)) mem.live(usize, e.mesh.component + asset_at) else 0;
        s.* = if (asset != 0) mem.live(usize, asset + mesh_skeleton) else 0;
    }
    for (0..ue.objects.countPlain()) |i| {
        const obj = ue.objects.getPlain(i);
        if (!ue.isLive(obj, found.sequence) or ue.isLive(obj, found.montage)) continue;
        const skeleton = mem.live(usize, obj + clip_skeleton);
        if (skeleton == 0) continue;
        for (skeletons, clips) |s, *l| if (s == skeleton) try l.append(gpa, .{ .object = obj, .slot = @intCast(i) });
    }
    var buf: [Reflection.Names.text_most]u8 = undefined;
    const parts = scene.components(W.AnimationClips);
    for (asked, clips) |e, l| {
        const fresh = &e.built_in[e.side ^ 1];
        _ = fresh.reset(.retain_capacity);
        const a = fresh.allocator();
        var listed: std.ArrayList(W.AnimationClip) = .empty;
        var assets: std.ArrayList(Live) = .empty;
        for (l.items) |c| {
            const path = try ue.pathOf(a, c.object) orelse continue;
            try listed.append(a, .{
                .id = parts.addPart(e.entity, .of(.{ .text = .from(path) })),
                .name = .from(try a.dupe(u8, ue.nameOfLive(c.object, &buf) orelse path)),
                .length = lengthOf(c.object),
                .loops = loops(c.object),
            });
            try assets.append(a, .{ .component = c.object, .slot = c.slot });
        }
        sortByName(listed.items, assets.items);
        const slots, const whole = try slotsOf(e, a);
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        e.clips = listed.items;
        e.assets = assets.items;
        e.slots = slots;
        e.whole = whole;
        e.side ^= 1;
        e.listed = true;
        e.stale = false;
    }
}

const Clip = struct { object: usize, slot: u32 };

fn lengthOf(clip: usize) f64 {
    if (declared(U.Animation.sequenceLength_find)) |at| return ue.mem.live(f32, clip + at);
    return U.AnimSequenceBase.GetPlayLength(@ptrFromInt(clip)).get() catch 0;
}

fn loops(clip: usize) bool {
    const bit = found.loops orelse return false;
    if (found.loops_in != 0 and !ue.isLive(clip, found.loops_in)) return false;
    return ue.mem.live(u8, clip + bit.offset) & bit.mask != 0;
}

/// Insertion, keeping each clip's asset beside it. Lists are short.
fn sortByName(clips: []W.AnimationClip, assets: []Live) void {
    if (clips.len < 2) return;
    for (1..clips.len) |i| {
        var j = i;
        while (j > 0 and std.ascii.lessThanIgnoreCase(clips[j].name.slice(), clips[j - 1].name.slice())) : (j -= 1) {
            std.mem.swap(W.AnimationClip, &clips[j], &clips[j - 1]);
            std.mem.swap(Live, &assets[j], &assets[j - 1]);
        }
    }
}

/// Its anim blueprint's slots, and which is the whole body's.
fn slotsOf(e: *Entry, a: std.mem.Allocator) error{OutOfMemory}!struct { []const W.AnimationSlot, usize } {
    var names: std.ArrayList([]const u8) = .empty;
    const name_at = declared(U.Animation.slotName_find);
    const anim = if (ue.objects.isAt(e.mesh.component, e.mesh.slot)) ue.mem.live(usize, e.mesh.component + found.anim_instance) else 0;
    if (anim != 0 and found.slot_node != 0 and name_at != null) {
        var buf: [Reflection.Names.text_most]u8 = undefined;
        var class = ue.classOf(anim);
        var depth: usize = 0;
        while (class) |k| : (class = ue.superOf(k)) {
            depth += 1;
            if (depth > 64) break;
            var field = ue.firstField(k);
            while (field) |f| : (field = ue.nextField(f)) {
                const p = ue.property(f) orelse continue;
                if (p.type != found.slot_node or p.offset < 0) continue;
                const name = ue.readName(anim + @as(usize, @intCast(p.offset)) + name_at.?) orelse continue;
                const text = ue.nameText(name, &buf) orelse continue;
                const seen = for (names.items) |x| {
                    if (std.mem.eql(u8, x, text)) break true;
                } else false;
                if (!seen) try names.append(a, try a.dupe(u8, text));
            }
        }
    }
    if (names.items.len == 0) try names.append(a, default_slot);
    const parts = scene.components(W.AnimationSlots);
    const slots = try a.alloc(W.AnimationSlot, names.items.len);
    for (slots, names.items) |*s, name| s.* = .{ .id = parts.addPart(e.entity, .of(.{ .text = .from(name) })), .name = .from(name) };
    return .{ slots, wholeOf(names.items) };
}

fn wholeOf(names: []const []const u8) usize {
    for (names, 0..) |x, i| if (std.mem.eql(u8, x, default_slot)) return i;
    for (names, 0..) |x, i| for ([_][]const u8{ "full", "body", "default", "base" }) |like| {
        if (std.ascii.findIgnoreCase(x, like) != null) return i;
    };
    return 0;
}

// Playing

fn animate(entity: W.EntityId, to: skry.Opt(W.AnimationOverride)) W.SceneError.Error!void {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (to.get() != null) overridden.put(gpa, entity, {}) catch log.write(.warn, "Out of memory to animate entity {d}", .{@backingInt(entity)}) else _ = overridden.swapRemove(entity);
    }
    // Woken once more after the last, to stop it
    @atomicStore(bool, &active, true, .release);
    Posing.wake();
}

/// Plays what's overridden, and stops what no longer is.
fn drive() void {
    ids.clearRetainingCapacity();
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        var each = entries.valueIterator();
        while (each.next()) |e| if (e.*.playing.items.len > 0 or overridden.contains(e.*.entity)) ids.append(gpa, e.*.entity) catch break;
    }
    if (ids.items.len == 0) return @atomicStore(bool, &active, overriddenAny(), .release);
    const v = scene.view();
    defer if (v.table != null) v.drop();
    const overrides = scene.components(W.AnimationOverride);
    for (ids.items) |id| {
        const e = entry(id) orelse continue;
        const o = if (v.table != null) overrides.read(v, id) else null;
        drivePlays(e, if (o) |x| x.plays.slice() else &.{});
    }
    @atomicStore(bool, &active, overriddenAny() or anyPlaying(), .release);
}

fn overriddenAny() bool {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return overridden.count() > 0;
}

/// Once its clips are listed, which being played asks for.
fn entry(id: W.EntityId) ?*Entry {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const e = entries.get(id) orelse return null;
        if (e.listed) return e;
        e.asked = true;
    }
    Posing.wake();
    return null;
}

fn drivePlays(e: *Entry, plays: []const W.AnimationPlay) void {
    if (!ue.objects.isAt(e.mesh.component, e.mesh.slot)) return;
    const anim = ue.mem.live(usize, e.mesh.component + found.anim_instance);
    for (plays, 0..) |play, k| {
        const clip = clipIndex(e, play.clip);
        const slot = slotIndex(e, play);
        if (k == e.playing.items.len) e.playing.append(gpa, .{ .anim = 0, .clip = 0, .slot = 0, .montage = null }) catch return;
        const p = &e.playing.items[k];
        const going = p.montage != null and p.anim == anim and ue.objects.isAt(p.montage.?.component, p.montage.?.slot) and
            (U.AnimInstance.Montage_IsPlaying(@ptrFromInt(anim), @ptrFromInt(p.montage.?.component)).get() catch false);
        // One the game wouldn't play isn't asked again till the play changes
        const refused = p.montage == null and p.anim == anim and anim != 0 and clip != null and p.clip == clip.? and p.slot == slot;
        // The game can stop it with a montage of its own
        if (!refused and (!going or clip == null or p.clip != clip.? or p.slot != slot)) {
            stopOne(e, p);
            const i = clip orelse continue;
            if (anim == 0 or !ue.objects.isAt(e.assets[i].component, e.assets[i].slot)) continue;
            p.* = .{ .anim = anim, .clip = i, .slot = slot, .montage = startOne(anim, e.assets[i].component, e.slots[slot].name.slice(), play) };
        }
        const m = p.montage orelse continue;
        const length = e.clips[p.clip].length;
        const at: f32 = @floatCast(std.math.clamp(scene.played(e.entity, play), 0, @max(0, length - end_margin)));
        U.AnimInstance.Montage_SetPosition(@ptrFromInt(anim), @ptrFromInt(m.component), at).check() catch {};
    }
    for (e.playing.items[@min(plays.len, e.playing.items.len)..]) |*p| stopOne(e, p);
    e.playing.shrinkRetainingCapacity(@min(plays.len, e.playing.items.len));
}

fn clipIndex(e: *const Entry, id: W.PartId) ?usize {
    for (e.clips, 0..) |c, i| if (c.id == id) return i;
    return null;
}

fn slotIndex(e: *const Entry, play: W.AnimationPlay) usize {
    const id = play.slot.get() orelse return e.whole;
    for (e.slots, 0..) |s, i| if (s.id == id) return i;
    return e.whole;
}

/// Held still, so it's only where it's put.
fn startOne(anim: usize, asset: usize, slot: []const u8, play: W.AnimationPlay) ?Live {
    const got = U.AnimInstance.PlaySlotAnimationAsDynamicMontage(@ptrFromInt(anim), @ptrFromInt(asset), .from(slot), @floatCast(play.blendIn), 0, 1, 1, -1).get() catch null;
    const montage = @intFromPtr(got orelse {
        log.write(.warn, "The game wouldn't play a clip as a montage in {s}", .{slot});
        return null;
    });
    U.AnimInstance.Montage_SetPlayRate(@ptrFromInt(anim), @ptrFromInt(montage), 0).check() catch {};
    return .{ .component = montage, .slot = ue.objects.slotOf(montage) };
}

fn stopAll(e: *Entry) void {
    for (e.playing.items) |*p| stopOne(e, p);
    e.playing.clearRetainingCapacity();
}

/// At once, as a blend never ends in a paused world.
fn stopOne(e: *const Entry, p: *Playing) void {
    const m = p.montage orelse return;
    p.montage = null;
    if (!ue.objects.isAt(e.mesh.component, e.mesh.slot) or !ue.objects.isAt(m.component, m.slot)) return;
    if (ue.mem.live(usize, e.mesh.component + found.anim_instance) != p.anim) return;
    U.AnimInstance.Montage_Stop(@ptrFromInt(p.anim), 0, @ptrFromInt(m.component)).check() catch {};
}

// Reading

fn readClips(entity: W.EntityId, into: *W.AnimationClips) bool {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const e = entries.get(entity) orelse return false;
        if (e.listed) {
            if (e.clips.len == 0) return false;
            into.clips = .from(e.clips);
            return true;
        }
        e.asked = true;
    }
    Posing.wake();
    return false;
}

fn readSlots(entity: W.EntityId, into: *W.AnimationSlots) bool {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const e = entries.get(entity) orelse return false;
        if (e.listed) {
            into.slots = .from(e.slots);
            return true;
        }
        e.asked = true;
    }
    Posing.wake();
    return false;
}

fn declared(find: anytype) ?usize {
    const o = find() orelse return null;
    return if (o.* == 0) null else o.*;
}
