//! Each model's animations, and playing any in place of the game's. The game's move on first with nothing written, as its scripts wait for them. Then ours take their voices for the blend, and all's put back.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const names = @import("names.zig");
const F = @import("ed8plugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Ed8 = F.Ed8Plugin;
const io = sdk.io;

/// Of the whole, too little to see.
const least = 1e-4;

/// Longer than any blend, so no weight moves.
const forever = 1e30;

pub fn Clips(comptime tag: F.FalcomEd8) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const has_layers = base != .Cs1;

        /// What fades has where it fades from.
        const has_froms = switch (base) {
            .Cs1, .Cs2, .TokyoXanadu => false,
            else => true,
        };

        /// Characters list all of theirs, loaded or not.
        const has_table = base != .Cs1;

        const Models = @import("models.zig").Models(tag);
        const Model = Ed8.Model(tag);
        const Character = Ed8.Character(tag);
        const Animator = Ed8.Animator(tag);
        const Voice = Ed8.Voice(tag);
        const Clip = Ed8.Clip(tag);
        const ClipSet = Ed8.ClipSet(tag);
        const Layer = if (has_layers) Ed8.Layer(tag) else void;

        const Advance = sdk.hooks.FnOf(@TypeOf(Animator.advance_find()));

        /// One whose clips are ours. Only its model's update uses what's after `is_over`.
        const Entry = struct {
            entity: W.EntityId,

            /// Its model's, once that's updated.
            animator: ?*Animator = null,

            is_over: bool = false,

            wants: std.ArrayList(Want) = .empty,
            slots: std.ArrayList(Slot) = .empty,

            /// As they were.
            layers: std.ArrayList(Layer) = .empty,

            fn destroy(x: *Entry) void {
                x.wants.deinit(sdk.allocator);
                x.slots.deinit(sdk.allocator);
                x.layers.deinit(sdk.allocator);
                sdk.allocator.destroy(x);
            }
        };

        /// What a voice is to play.
        const Want = struct { clip: *Clip, start: f32, length: f32, at: f32, weight: f64 };

        /// What says where a voice is in its clip.
        const Clock = if (has_layers) struct { time: *Ed8.ClipTime(tag) } else struct { interval: *Ed8.Interval, scaler: *Ed8.Scaler };

        const ClockWas = if (has_layers) Ed8.ClipTime(tag) else struct { interval: Ed8.Interval, scaler: Ed8.Scaler };

        /// A voice, with what it was.
        const Slot = struct {
            voice: *Voice,
            clock: Clock,
            weight: *f32,
            from: if (has_froms) *f32 else void,

            /// What the game gives it.
            theirs: f64,

            want: ?Want = null,

            clip_was: ?*Clip,
            clock_was: ClockWas,
            weight_was: f32,
            from_was: if (has_froms) f32 else void,
        };

        /// A clip that couldn't be loaded, so it's only tried once.
        const Unloadable = struct { entity: W.EntityId, clip: W.PartId };

        // Hooks run with no context, so there's one of each

        var advance: W.Detour(Advance) = .{ .hook = .none, .original = undefined };

        var scene: W.Scene = .none;
        var time: W.Time = .none;
        var applied: Skry.Owned = .none;

        /// Under `lock`, which nothing of Wraith's is called with.
        var entries: std.ArrayList(*Entry) = .empty;

        var lock: std.Io.Mutex = .init;

        /// How many of `entries` there are, to look at without the lock.
        var count: usize = 0;

        // Game thread only

        var loading: std.ArrayList(W.EntityId) = .empty;
        var unloadable: std.hash_map.Auto(Unloadable, void) = .empty;

        pub fn start(given: W.Api) void {
            scene = given.scene();
            time = given.time();
            if (!sdk.hooks.add(Advance, Animator.advance_find(), advanced, &advance, "animations can't be played", .{})) return;
            applied = scene.components(W.AnimationOverride).apply(.from(animate));
        }

        pub fn stop() void {
            sdk.drop(&applied);
            sdk.drop(&advance.hook);
            for (entries.items) |x| x.destroy();
            entries.clearAndFree(sdk.allocator);
            @atomicStore(usize, &count, 0, .release);
            loading.clearAndFree(sdk.allocator);
            unloadable.clearAndFree(sdk.allocator);
        }

        /// Its model's about to update.
        pub fn note(entity: W.EntityId, model: *const Model) void {
            if (!isAny()) return;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            if (indexOf(entity)) |i| entries.items[i].animator = model.animator;
        }

        /// Its model's going.
        pub fn forget(entity: W.EntityId) void {
            if (!isAny()) return;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const i = indexOf(entity) orelse return;
            entries.items[i].animator = null;
            if (entries.items[i].is_over) removeAt(i);
        }

        fn animate(entity: W.EntityId, to: ?W.AnimationOverride) W.SceneError.Error!void {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            if (indexOf(entity)) |i| {
                const x = entries.items[i];
                x.is_over = to == null;
                // Its next update removes one with a model
                if (x.is_over and x.animator == null) removeAt(i);
                return;
            }
            if (to == null) return;
            const x = sdk.allocator.create(Entry) catch return error.Failed;
            x.* = .{ .entity = entity };
            entries.append(sdk.allocator, x) catch {
                x.destroy();
                return error.Failed;
            };
            @atomicStore(usize, &count, entries.items.len, .release);
        }

        fn isAny() bool {
            return @atomicLoad(usize, &count, .acquire) != 0;
        }

        fn indexOf(entity: W.EntityId) ?usize {
            return for (entries.items, 0..) |x, i| {
                if (x.entity == entity) break i;
            } else null;
        }

        fn removeAt(i: usize) void {
            entries.swapRemove(i).destroy();
            @atomicStore(usize, &count, entries.items.len, .release);
        }

        fn advanced(animator: *Animator, dt: f32) callconv(skry.thiscall) void {
            const x = playing(animator) orelse return advance.original(animator, dt);
            const view = scene.view();
            if (view.table == null) return advance.original(animator, dt);
            defer view.drop();
            const to = scene.components(W.AnimationOverride).read(view, x.entity) orelse return advance.original(animator, dt);
            const network = animator.network orelse return advance.original(animator, dt);
            animator.network = null;
            advance.original(animator, dt);
            animator.network = network;
            const is_ours = blend(x, animator, to.plays.slice()) catch no: {
                sdk.log.write(.warn, "Out of memory to play an animation", .{});
                break :no false;
            };
            if (!is_ours) advance.original(animator, 0);
        }

        /// Whose it is, if its clips are ours.
        fn playing(animator: *const Animator) ?*Entry {
            if (!isAny()) return null;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            for (entries.items, 0..) |x, i| {
                if (x.animator != animator) continue;
                if (!x.is_over) return x;
                removeAt(i);
                return null;
            }
            return null;
        }

        // Loading

        /// Loads what's to be played, as the game's scripts do. Game thread, before anyone's animated.
        pub fn load() void {
            if (!has_table or !isAny()) return;
            const view = scene.view();
            if (view.table == null) return;
            defer view.drop();
            for (withOurs() catch return) |entity| {
                const to = scene.components(W.AnimationOverride).read(view, entity) orelse continue;
                for (to.plays.slice()) |x| loadClip(entity, x.clip);
            }
        }

        /// Those whose clips are ours, until it's called again.
        fn withOurs() error{OutOfMemory}![]const W.EntityId {
            loading.clearRetainingCapacity();
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            for (entries.items) |x| try loading.append(sdk.allocator, x.entity);
            return loading.items;
        }

        /// It stays loaded until its model's gone, or the game unloads it.
        fn loadClip(entity: W.EntityId, id: W.PartId) void {
            const who = Models.characterOf(entity) orelse return;
            const object: *const Ed8.Object(tag) = @ptrCast(@alignCast(who));
            const model = object.model orelse return;
            if (clipOf(clipsOf(setOf(model.animator orelse return) orelse return), id) != null) return;
            const name = partName(id) orelse return;
            const key: Unloadable = .{ .entity = entity, .clip = id };
            if (unloadable.contains(key)) return;
            var all: Table = .of(who);
            const row = while (all.next()) |x| {
                if (std.mem.eql(u8, nameOf(x), name)) break x;
            } else return;
            var none: u8 = 0;
            if (Character.loadClips_find() != null) who.loadClips(&none, @ptrCast(@constCast(&row.name)), null, 0, 0);
            if (clipOf(clipsOf(setOf(model.animator orelse return) orelse return), id) != null) return;
            unloadable.put(sdk.allocator, key, {}) catch {};
            sdk.log.write(.warn, "Can't load the animation {s}", .{name});
        }

        /// Every animation a character has: its script's, then those added since.
        const Table = struct {
            const Row = if (has_table) Ed8.ClipRow else void;

            script: ?[*]align(1) const Row,
            added: []align(1) const Row,

            fn of(who: *const Character) Table {
                const n = names.count(who.clipCount);
                return .{
                    .script = if (who.script) |x| if (x.file) |file| rowsIn(file) else null else null,
                    .added = if (who.clips) |first| @as([*]align(1) const Row, @ptrCast(first))[0..n] else &.{},
                };
            }

            fn rowsIn(file: *const Ed8.ScriptFile) ?[*]align(1) const Row {
                const bytes: [*]const u8 = @ptrCast(file);
                for (0..file.count) |i| {
                    const name = std.mem.readInt(u16, bytes[file.names + i * 2 ..][0..2], .little);
                    if (!std.mem.eql(u8, std.mem.span(@as([*:0]const u8, @ptrCast(bytes + name))), "AnimeClipTable")) continue;
                    const at = std.mem.readInt(u32, bytes[file.functions + i * 4 ..][0..4], .little);
                    return if (at == 0) null else @ptrCast(bytes + at);
                }
                return null;
            }

            fn next(x: *Table) ?*align(1) const Row {
                if (x.script) |rows| {
                    if (rows[0].groups != 0) {
                        x.script = rows + 1;
                        return &rows[0];
                    }
                    x.script = null;
                }
                if (x.added.len == 0) return null;
                defer x.added = x.added[1..];
                return &x.added[0];
            }
        };

        fn nameOf(row: *align(1) const Table.Row) []const u8 {
            return std.mem.sliceTo(&row.name, 0);
        }

        // Blending

        /// Blends `plays` over what's playing, the last on top. False when none can be.
        fn blend(x: *Entry, animator: *Animator, plays: []const W.AnimationPlay) error{OutOfMemory}!bool {
            x.wants.clearRetainingCapacity();
            const clips = clipsOf(setOf(animator) orelse return false);
            var left: f64 = 1;
            var i = plays.len;
            while (i > 0 and left > least) {
                i -= 1;
                const clip = clipOf(clips, plays[i].clip) orelse continue;
                const weight = left * weightOf(x.entity, plays[i]);
                if (weight <= least) continue;
                const start_, const length = rangeOf(clip) orelse continue;
                try x.wants.append(sdk.allocator, .{ .clip = clip, .start = start_, .length = length, .at = @floatCast(scene.played(x.entity, plays[i])), .weight = weight });
                left -= weight;
            }
            if (x.wants.items.len == 0) return false;
            try find(sdk.allocator, x, animator);
            if (x.slots.items.len == 0) return false;
            sample(x, animator);
            return true;
        }

        /// Its voices, as they are.
        fn find(a: std.mem.Allocator, x: *Entry, animator: *Animator) error{OutOfMemory}!void {
            x.slots.clearRetainingCapacity();
            x.layers.clearRetainingCapacity();
            if (has_layers) {
                for (layersOf(animator)) |*layer| {
                    try x.layers.append(a, layer.*);
                    const n = names.count(layer.voiceCount);
                    const voices = many(?*Voice, layer.voices, n);
                    const weights = many(f32, layer.weights, n);
                    const froms = if (has_froms) many(f32, layer.froms, n) else {};
                    if (voices.len != weights.len or (has_froms and froms.len != n)) continue;
                    for (voices, weights, 0..) |each, *weight, i| {
                        const voice = each orelse continue;
                        const clock: Clock = .{ .time = voice.time orelse continue };
                        try add(a, x, voice, clock, weight, if (has_froms) &froms[i] else {}, weight.* * layer.weight);
                    }
                }
                return;
            }
            const blender = animator.blender orelse return;
            const n = names.count(blender.count);
            const weights = many(f32, blender.weights, n);
            const voices = many(?*Voice, animator.voices, n);
            const intervals = many(?*Ed8.Interval, animator.intervals, n);
            const scalers = many(?*Ed8.Scaler, animator.scalers, n);
            if (weights.len != n or voices.len != n or intervals.len != n or scalers.len != n) return;
            for (weights, voices, intervals, scalers) |*weight, voice, interval, scaler| {
                const clock: Clock = .{ .interval = interval orelse continue, .scaler = scaler orelse continue };
                try add(a, x, voice orelse continue, clock, weight, {}, weight.*);
            }
        }

        fn add(a: std.mem.Allocator, x: *Entry, voice: *Voice, clock: Clock, weight: *f32, from: if (has_froms) *f32 else void, theirs: f64) error{OutOfMemory}!void {
            try x.slots.append(a, .{
                .voice = voice,
                .clock = clock,
                .weight = weight,
                .from = from,
                .theirs = @max(theirs, 0),
                .clip_was = voice.clip,
                .clock_was = if (has_layers) clock.time.* else .{ .interval = clock.interval.*, .scaler = clock.scaler.* },
                .weight_was = weight.*,
                .from_was = if (has_froms) from.* else {},
            });
        }

        /// Blends `wants` with what's left of the game's, then leaves everything as it was.
        fn sample(x: *Entry, animator: *Animator) void {
            var all: f64 = 0;
            for (x.slots.items) |slot| all += slot.theirs;
            if (all <= least) all = 1;
            // Each takes the voice that's least heard
            var ours: f64 = 0;
            for (x.wants.items) |want| {
                var to: ?*Slot = null;
                for (x.slots.items) |*slot| {
                    if (slot.want == null and (to == null or slot.theirs < to.?.theirs)) to = slot;
                }
                (to orelse break).want = want;
                ours += want.weight;
            }
            var theirs: f64 = 0;
            for (x.slots.items) |slot| {
                if (slot.want == null) theirs += slot.theirs;
            }
            // With none of the game's to fill it up, ours are the whole
            const is_shared = theirs > least and ours < 1 - least;
            const was = animator.*;
            for (x.slots.items) |*slot| {
                if (slot.want) |want| play(slot, want);
                const weight = if (slot.want) |want| all * (if (is_shared) want.weight else want.weight / ours) else if (is_shared) all * (1 - ours) * slot.theirs / theirs else 0;
                slot.weight.* = @floatCast(weight);
                if (has_froms) slot.from.* = slot.weight.*;
            }
            animator.isStopped = false;
            if (!has_froms) animator.isHeld = false;
            animator.ended = null;
            if (!has_layers) animator.blendTime = forever;
            if (has_layers) for (layersOf(animator)) |*layer| {
                layer.weight = 1;
                layer.blendTime = forever;
                if (has_froms) layer.blended = 0;
            };

            advance.original(animator, 0);

            animator.* = was;
            if (has_layers) for (layersOf(animator), x.layers.items) |*layer, one| {
                layer.* = one;
            };
            for (x.slots.items) |*slot| {
                slot.voice.clip = slot.clip_was;
                slot.weight.* = slot.weight_was;
                if (has_froms) slot.from.* = slot.from_was;
                if (has_layers) {
                    slot.clock.time.* = slot.clock_was;
                } else {
                    slot.clock.interval.* = slot.clock_was.interval;
                    slot.clock.scaler.* = slot.clock_was.scaler;
                }
            }
        }

        /// Has its voice be at that time of the clip.
        fn play(slot: *const Slot, want: Want) void {
            slot.voice.clip = want.clip;
            if (!has_layers) {
                slot.clock.scaler.scale = 0;
                slot.clock.scaler.offset = want.at;
                const interval = slot.clock.interval;
                interval.from = 0;
                interval.start = want.start;
                // At its very end it isn't back at its start
                interval.length = want.length + 1;
                interval.isMirrored = false;
                return;
            }
            const at = slot.clock.time;
            at.start = want.start;
            at.position = want.at;
            at.length = want.length;
            at.isOnce = true;
            at.isReversed = false;
            at.isMirrored = false;
            if (has_froms) at.fps = 0;
        }

        fn weightOf(entity: W.EntityId, x: W.AnimationPlay) f64 {
            const weight = std.math.clamp(x.weight, 0, 1);
            if (x.blendIn <= 0) return weight;
            const since = if (x.since.get()) |from| time.now(entity, x.source) - from else 0;
            return weight * std.math.clamp((x.at + since * x.rate) / x.blendIn, 0, 1);
        }

        // Its clips

        fn many(comptime T: type, first: ?*T, n: usize) []T {
            return @as([*]T, @ptrCast(first orelse return &.{}))[0..n];
        }

        fn layersOf(animator: *const Animator) []Layer {
            return many(Layer, animator.layers, names.count(animator.layerCount));
        }

        fn setOf(animator: *const Animator) ?*const ClipSet {
            const voices = if (has_layers) of: {
                const layers = layersOf(animator);
                if (layers.len == 0 or names.count(layers[0].voiceCount) == 0) return null;
                break :of layers[0].voices;
            } else animator.voices;
            return ((voices orelse return null).* orelse return null).clips;
        }

        fn clipsOf(set: *const ClipSet) []const ?*Clip {
            const n = names.count(set.count);
            if (n == 1) return @as([*]const ?*Clip, @ptrCast(&set.clips))[0..1];
            return many(?*Clip, set.clips, n);
        }

        /// Which clips it has, to know when that changes. 0 for none. `who` is whose model it is, if a character's.
        pub fn hashOf(model: *const Model, who: ?*const Character) u64 {
            const set = setOf(model.animator orelse return 0) orelse return 0;
            var hash: std.hash.Wyhash = .init(0);
            hash.update(std.mem.sliceAsBytes(clipsOf(set)));
            if (has_table) if (who) |x| {
                const file = if (x.script) |script| script.file else null;
                hash.update(std.mem.asBytes(&[_]usize{ @intFromPtr(file), @intFromPtr(x.clips), x.clipCount }));
            };
            return hash.final();
        }

        fn partName(id: W.PartId) ?[]const u8 {
            const part = scene.part(id) orelse return null;
            return switch (part.handle.get() orelse return null) {
                .text => |x| x.slice(),
                else => null,
            };
        }

        fn clipOf(clips: []const ?*Clip, id: W.PartId) ?*Clip {
            const name = partName(id) orelse return null;
            return for (clips) |x| {
                if (x) |clip| if (std.mem.eql(u8, names.textAt(clip.name), name)) break clip;
            } else null;
        }

        /// Its start and length. Null when it has nothing in it.
        fn rangeOf(clip: *Clip) ?struct { f32, f32 } {
            if (Clip.range_find() == null) return null;
            var first: f32 = 0;
            var last: f32 = 0;
            if (clip.range(&first, &last) != 0 or last < first) return null;
            return .{ first, last - first };
        }

        /// In `a`, the first with each name, as the game finds them, then those that aren't loaded.
        pub fn list(a: std.mem.Allocator, model: *const Model, who: ?*const Character, entity: W.EntityId) error{OutOfMemory}![]const W.AnimationClip {
            const set = setOf(model.animator orelse return &.{}) orelse return &.{};
            var all: std.ArrayList(W.AnimationClip) = .empty;
            var seen: std.hash_map.String(void) = .empty;
            for (clipsOf(set)) |x| {
                const clip = x orelse continue;
                const text = names.textAt(clip.name);
                if (text.len == 0 or seen.contains(text)) continue;
                const name = try a.dupe(u8, text);
                try seen.put(a, name, {});
                _, const length = rangeOf(clip) orelse continue;
                try all.append(a, listed(entity, name, length));
            }
            if (has_table) if (who) |x| {
                var rows: Table = .of(x);
                while (rows.next()) |row| {
                    if (nameOf(row).len == 0 or seen.contains(nameOf(row))) continue;
                    const name = try a.dupe(u8, nameOf(row));
                    try seen.put(a, name, {});
                    try all.append(a, listed(entity, name, 0));
                }
            };
            return all.items;
        }

        fn listed(entity: W.EntityId, name: []const u8, length: f32) W.AnimationClip {
            return .{
                .id = scene.components(W.AnimationClips).addPart(entity, .of(.{ .text = .from(name) })),
                .name = .from(name),
                .length = length,
            };
        }
    };
}

const tests = struct {
    /// A model with two voices, the second playing alone.
    fn Fake(comptime tag: F.FalcomEd8) type {
        return struct {
            const X = Clips(tag);
            const Fakes = @This();

            clips: [3]X.Clip = @splat(std.mem.zeroes(X.Clip)),
            voices: [2]X.Voice = @splat(std.mem.zeroes(X.Voice)),
            clocks: [2]X.ClockWas = @splat(std.mem.zeroes(X.ClockWas)),
            weights: [2]f32 = .{ 0, 1 },
            froms: [2]f32 = .{ 0.5, 0.25 },
            layer: [1]X.Layer = @splat(if (X.has_layers) std.mem.zeroes(X.Layer) else {}),
            blender: if (X.has_layers) void else Ed8.Blender = if (X.has_layers) {} else std.mem.zeroes(Ed8.Blender),
            animator: X.Animator = std.mem.zeroes(X.Animator),
            voice_list: [2]?*X.Voice = undefined,
            intervals: if (X.has_layers) void else [2]?*Ed8.Interval = undefined,
            scalers: if (X.has_layers) void else [2]?*Ed8.Scaler = undefined,

            var seen: struct { weights: [2]f32, clip: ?*X.Clip, at: f32, was_stopped: bool } = undefined;

            fn link(x: *Fakes) void {
                x.voice_list = .{ &x.voices[0], &x.voices[1] };
                x.animator.isStopped = true;
                x.animator.ended = @ptrCast(x);
                for (&x.voices) |*voice| voice.clip = &x.clips[0];
                if (X.has_layers) {
                    for (&x.voices, &x.clocks) |*voice, *clock| voice.time = clock;
                    const layer = &x.layer[0];
                    layer.voiceCount = 2 | 0x8000_0000;
                    layer.voices = &x.voice_list[0];
                    layer.weights = &x.weights[0];
                    if (X.has_froms) layer.froms = &x.froms[0];
                    layer.weight = 1;
                    x.animator.layerCount = 1;
                    x.animator.layers = &x.layer[0];
                } else {
                    for (&x.clocks, &x.intervals, &x.scalers) |*clock, *interval, *scaler| {
                        interval.* = &clock.interval;
                        scaler.* = &clock.scaler;
                    }
                    x.blender.count = 2;
                    x.blender.weights = &x.weights[0];
                    x.animator.blender = &x.blender;
                    x.animator.voices = &x.voice_list[0];
                    x.animator.intervals = &x.intervals[0];
                    x.animator.scalers = &x.scalers[0];
                }
            }

            fn advance(animator: *X.Animator, dt: f32) callconv(skry.thiscall) void {
                std.testing.expectEqual(0, dt) catch unreachable;
                const voices = if (X.has_layers) X.layersOf(animator)[0].voices else animator.voices;
                const weights = if (X.has_froms) X.layersOf(animator)[0].froms else if (X.has_layers) X.layersOf(animator)[0].weights else animator.blender.?.weights;
                const voice = voices.?.*.?;
                seen = .{
                    .weights = X.many(f32, weights, 2)[0..2].*,
                    .clip = voice.clip,
                    .at = if (X.has_layers) voice.time.?.start + voice.time.?.position else animator.intervals.?.*.?.start + animator.scalers.?.*.?.offset,
                    .was_stopped = animator.isStopped,
                };
                // As it does at a clip's end
                if (X.has_layers) voice.time.?.hasEnded = true;
            }

            fn check() !void {
                const testing = std.testing;
                var x: Fakes = .{};
                x.link();
                const was = x;
                X.advance.original = Fakes.advance;
                var entry: X.Entry = .{ .entity = undefined };
                defer entry.wants.deinit(testing.allocator);
                defer entry.slots.deinit(testing.allocator);
                defer entry.layers.deinit(testing.allocator);
                try entry.wants.append(testing.allocator, .{ .clip = &x.clips[1], .start = 1, .length = 4, .at = 1.5, .weight = 0.75 });
                try X.find(testing.allocator, &entry, &x.animator);
                X.sample(&entry, &x.animator);
                try testing.expectEqual([2]f32{ 0.75, 0.25 }, seen.weights);
                try testing.expectEqual(&x.clips[1], seen.clip.?);
                try testing.expectEqual(2.5, seen.at);
                try testing.expect(!seen.was_stopped);
                inline for (.{ "clips", "voices", "clocks", "weights", "froms", "layer", "blender", "animator" }) |name| {
                    try testing.expectEqualSlices(u8, std.mem.asBytes(&@field(was, name)), std.mem.asBytes(&@field(x, name)));
                }

                // More than it has voices for, with none left for the game's
                for (0..2) |_| try entry.wants.append(testing.allocator, .{ .clip = &x.clips[2], .start = 0, .length = 1, .at = 0, .weight = 0.125 });
                try X.find(testing.allocator, &entry, &x.animator);
                X.sample(&entry, &x.animator);
                try testing.expectApproxEqAbs(1, seen.weights[0] + seen.weights[1], 1e-6);
                try testing.expectEqual([2]f32{ 0, 1 }, x.weights);
            }
        };
    }

    test "all of a character's animations are listed" {
        const testing = std.testing;
        inline for (F.FalcomEd8.here) |tag| {
            const X = Clips(tag);
            if (!X.has_table) continue;
            const Row = X.Table.Row;
            // Its rows aren't at a multiple of 4
            const File = extern struct {
                header: [0x18]u8 align(4) = @splat(0),
                functions: [2]u32 = .{ 0x18, @offsetOf(@This(), "rows") },
                names: [2]u16 = .{ @offsetOf(@This(), "first"), @offsetOf(@This(), "second") },
                first: [4:0]u8 = "Init".*,
                second: [14:0]u8 = "AnimeClipTable".*,
                rows: [3 * @sizeOf(Row)]u8 = @splat(0),
            };
            const rowOf = struct {
                fn rowOf(groups: u32, name: []const u8) Row {
                    var row: Row = std.mem.zeroes(Row);
                    row.groups = groups;
                    @memcpy(row.name[0..name.len], name);
                    return row;
                }
            }.rowOf;
            const first = [_]Row{ rowOf(1, "AniWait"), rowOf(4, "AniEvClap") };
            var added = [_]Row{rowOf(0, "AniBtlAttack")};
            var bytes: File = .{};
            const file: *Ed8.ScriptFile = @ptrCast(&bytes);
            file.functions = @offsetOf(File, "functions");
            file.names = @offsetOf(File, "names");
            file.count = 2;
            @memcpy(bytes.rows[0 .. 2 * @sizeOf(Row)], std.mem.sliceAsBytes(&first));
            const script = try testing.allocator.create(Ed8.Script(tag));
            defer testing.allocator.destroy(script);
            script.file = file;
            const who = try testing.allocator.create(X.Character);
            defer testing.allocator.destroy(who);
            who.* = std.mem.zeroes(X.Character);
            who.script = script;
            who.clips = &added[0];
            who.clipCount = 1 | 0x8000_0000;
            var all: X.Table = .of(who);
            for ([_][]const u8{ "AniWait", "AniEvClap", "AniBtlAttack" }) |name| try testing.expectEqualStrings(name, X.nameOf(all.next().?));
            try testing.expectEqual(null, all.next());
        }
    }

    test "the game's animation is as it was" {
        inline for (F.FalcomEd8.here) |tag| try Fake(tag).check();
    }
};

test {
    _ = tests;
}
