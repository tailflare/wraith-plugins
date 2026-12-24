//! Each character's clips and slots, played as dynamic montages.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Posing = @import("Posing.zig");
const Reflection = @import("Reflection.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const gpa = sdk.allocator;
const io = sdk.io;

/// Kept off a clip's end, where a montage would finish.
const end_margin = 1e-3;

const default_slot = "DefaultSlot";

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
    sequence: usize = 0,
    montage: usize = 0,

    /// `AnimSequence`, `sequence` being any that plays.
    sequence_own: usize = 0,

    /// `AnimNode_Slot`.
    slot_node: usize = 0,
};

const Live = Reflection.Live;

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
pub fn start(given: W.Api, reflection: *const Reflection) void {
    scene = given.scene();
    ue = reflection;
    var classes: [3]usize = undefined;
    ue.findIn("/Script/Engine", &.{ "AnimSequenceBase", "AnimMontage", "AnimSequence" }, &classes);
    found = .{ .sequence = classes[0], .montage = classes[1], .sequence_own = classes[2], .slot_node = ue.objectIn("/Script/AnimGraphRuntime", "AnimNode_Slot") };
    if (U.AnimSequenceBase.bLoop_place_find() == null and U.AnimSequence.bLoop_place_find() == null) sdk.log.write(.info, "Unreal's clips have no bLoop, so none shows as looping", .{});
    if (!canList()) return sdk.log.write(.info, "Unreal's clips can't be listed, so none can be played", .{});
    maps = .{
        scene.components(W.AnimationClips).map(.from(readClips)).asOwned(),
        scene.components(W.AnimationSlots).map(.from(readSlots)).asOwned(),
    };
    if (canPlay()) {
        applied = scene.components(W.AnimationOverride).apply(.from(animate));
    } else sdk.log.write(.info, "Unreal's montages can't be played, so clips can't be", .{});
    if (found.slot_node == 0 or U.AnimNode_Slot.SlotName_place_find() == null) sdk.log.write(.info, "Unreal's slot nodes aren't there, so clips play in {s}", .{default_slot});
}

fn canList() bool {
    return found.sequence != 0 and found.montage != 0 and U.SkinnedMeshComponent.SkinnedAsset_place_find() != null and U.SkeletalMesh.Skeleton_place_find() != null and
        U.AnimationAsset.Skeleton_place_find() != null and (U.AnimSequenceBase.SequenceLength_place_find() != null or U.AnimSequenceBase.GetPlayLength_find() != null);
}

fn canPlay() bool {
    const a = U.AnimInstance;
    return a.PlaySlotAnimationAsDynamicMontage_find() != null and a.Montage_SetPosition_find() != null and a.Montage_SetPlayRate_find() != null and
        a.Montage_IsPlaying_find() != null and a.Montage_Stop_find() != null;
}

/// Stops applying, before Posing puts back what it wrote.
pub fn drop() void {
    sdk.drop(&applied);
    for (&maps) |*m| sdk.drop(m);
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
    scene.components(W.AnimationClips).add(entity, .{}) catch {};
    scene.components(W.AnimationSlots).add(entity, .{}) catch {};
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

const Made = struct { clip: Live, looks: u32 = 0 };

/// Updates a clip's looked at before taking it has no skeleton.
const most_looks = 600;

/// From the object listener as `obj` is made, any thread.
pub fn made(obj: usize) void {
    if (!isActive()) return;
    if (!ue.derives(obj, found.sequence) or ue.derives(obj, found.montage)) return;
    const slot = @import("objects.zig").slotAt(ue.mem, obj) orelse return;
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (!isActive()) return;
        made_since.append(gpa, .{ .clip = .{ .object = obj, .slot = slot } }) catch return;
    }
    Posing.wake();
}

/// Characters on the skeletons of clips loaded since are listed again.
fn loadedSince() void {
    if (!canList()) return;
    var skeletons: std.ArrayList(*U.Object) = .empty;
    defer skeletons.deinit(gpa);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (made_since.items.len == 0) return;
    var left: usize = 0;
    for (made_since.items) |m| {
        if (!ue.objects.has(m.clip)) continue;
        if (clipAt(m.clip.object).Skeleton()) |skeleton| {
            skeletons.append(gpa, skeleton) catch {};
            continue;
        }
        if (m.looks + 1 >= most_looks) continue;
        made_since.items[left] = .{ .clip = m.clip, .looks = m.looks + 1 };
        left += 1;
    }
    made_since.shrinkRetainingCapacity(left);
    // Still loading, so looked at again next update
    if (left > 0) Posing.wake();
    if (skeletons.items.len == 0) return;
    var each = entries.valueIterator();
    while (each.next()) |e| {
        if (!e.*.listed) continue;
        const skeleton = skeletonOf(e.*.mesh) orelse continue;
        if (std.mem.findScalar(*U.Object, skeletons.items, skeleton) != null) e.*.stale = true;
    }
}

fn clipAt(clip: usize) *U.AnimationAsset {
    return @ptrFromInt(clip);
}

/// Its mesh's, or null if it's gone. Game thread only.
fn skeletonOf(mesh: Live) ?*U.Object {
    if (!ue.objects.has(mesh)) return null;
    const asset = U.SkinnedMeshComponent.SkinnedAsset(@ptrFromInt(mesh.object)) orelse return null;
    return asset.Skeleton();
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
    list(asked.items) catch |err| sdk.log.write(.warn, "Can't list clips: {t}", .{err});
    for (asked.items) |e| {
        scene.components(W.AnimationClips).reread(e.entity);
        scene.components(W.AnimationSlots).reread(e.entity);
    }
}

/// Clips for each of `asked`, in one look through every object.
fn list(asked: []const *Entry) error{OutOfMemory}!void {
    const skeletons = try gpa.alloc(?*U.Object, asked.len);
    defer gpa.free(skeletons);
    const clips = try gpa.alloc(std.ArrayList(Live), asked.len);
    defer gpa.free(clips);
    @memset(clips, .empty);
    defer for (clips) |*l| l.deinit(gpa);
    for (asked, skeletons) |e, *s| s.* = skeletonOf(e.mesh);
    for (0..ue.objects.countPlain()) |i| {
        const obj = ue.objects.getPlain(i);
        if (!ue.isLive(obj, found.sequence) or ue.isLive(obj, found.montage)) continue;
        const skeleton = clipAt(obj).Skeleton() orelse continue;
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
            try assets.append(a, c);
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

fn lengthOf(clip: usize) f64 {
    const of: *U.AnimSequenceBase = @ptrFromInt(clip);
    return if (U.AnimSequenceBase.SequenceLength_place_find() != null) of.SequenceLength() else of.GetPlayLength().get() catch 0;
}

fn loops(clip: usize) bool {
    if (U.AnimSequenceBase.bLoop_place_find() != null) return U.AnimSequenceBase.bLoop(@ptrFromInt(clip));
    return U.AnimSequence.bLoop_place_find() != null and ue.isLive(clip, found.sequence_own) and U.AnimSequence.bLoop(@ptrFromInt(clip));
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
    const anim = Posing.animOf(e.mesh);
    if (anim != 0 and found.slot_node != 0 and U.AnimNode_Slot.SlotName_place_find() != null) {
        var buf: [Reflection.Names.text_most]u8 = undefined;
        var supers = ue.supersOf(ue.classOf(anim));
        while (supers.next()) |k| {
            var field = ue.firstField(k);
            while (field) |f| : (field = ue.nextField(f)) {
                const p = ue.property(f) orelse continue;
                if (p.type != found.slot_node or p.offset < 0) continue;
                const node: *U.AnimNode_Slot = @ptrFromInt(anim + @as(usize, @intCast(p.offset)));
                const name = ue.readName(@intFromPtr(node.SlotName())) orelse continue;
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

fn animate(entity: W.EntityId, to: ?W.AnimationOverride) W.SceneError.Error!void {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (to != null) overridden.put(gpa, entity, {}) catch sdk.log.write(.warn, "Out of memory to animate entity {d}", .{@backingInt(entity)}) else _ = overridden.swapRemove(entity);
    }
    // Woken once more after the last, to stop it
    @atomicStore(bool, &active, true, .release);
    Posing.wake();
}

/// Plays what's overridden, and stops the rest.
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
    defer v.drop();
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
    if (!ue.objects.has(e.mesh)) return;
    const anim = Posing.animOf(e.mesh);
    for (plays, 0..) |play, k| {
        const clip = clipIndex(e, play.clip);
        const slot = slotIndex(e, play);
        if (k == e.playing.items.len) e.playing.append(gpa, .{ .anim = 0, .clip = 0, .slot = 0, .montage = null }) catch return;
        const p = &e.playing.items[k];
        const going = p.montage != null and p.anim == anim and ue.objects.has(p.montage.?) and
            (U.AnimInstance.Montage_IsPlaying(@ptrFromInt(anim), @ptrFromInt(p.montage.?.object)).get() catch false);
        // One the game wouldn't play isn't asked again till the play changes
        const refused = p.montage == null and p.anim == anim and anim != 0 and clip != null and p.clip == clip.? and p.slot == slot;
        // The game can stop it with a montage of its own
        if (!refused and (!going or clip == null or p.clip != clip.? or p.slot != slot)) {
            stopOne(e, p);
            const i = clip orelse continue;
            if (anim == 0 or !ue.objects.has(e.assets[i])) continue;
            p.* = .{ .anim = anim, .clip = i, .slot = slot, .montage = startOne(anim, e.assets[i].object, e.slots[slot].name.slice(), play) };
        }
        const m = p.montage orelse continue;
        const length = e.clips[p.clip].length;
        const at: f32 = @floatCast(std.math.clamp(scene.played(e.entity, play), 0, @max(0, length - end_margin)));
        U.AnimInstance.Montage_SetPosition(@ptrFromInt(anim), @ptrFromInt(m.object), at).check() catch {};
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
        sdk.log.write(.warn, "The game wouldn't play a clip as a montage in {s}", .{slot});
        return null;
    });
    U.AnimInstance.Montage_SetPlayRate(@ptrFromInt(anim), @ptrFromInt(montage), 0).check() catch {};
    return ue.objects.liveOf(montage);
}

fn stopAll(e: *Entry) void {
    for (e.playing.items) |*p| stopOne(e, p);
    e.playing.clearRetainingCapacity();
}

/// At once, as a blend never ends in a paused world.
fn stopOne(e: *const Entry, p: *Playing) void {
    const m = p.montage orelse return;
    p.montage = null;
    if (!ue.objects.has(e.mesh) or !ue.objects.has(m)) return;
    if (Posing.animOf(e.mesh) != p.anim) return;
    U.AnimInstance.Montage_Stop(@ptrFromInt(p.anim), 0, @ptrFromInt(m.object)).check() catch {};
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
