//! Each model's animations, and playing any in place of the game's. The game's go on underneath, as its scripts wait for them, then ours are put over them for one call of the player.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("fdkplugin");
const Mat4f = @import("wraith_math").Wraith.Math.Mat4f;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const io = sdk.io;

/// Of the whole, too little to see.
const least = 1e-4;

/// What a stopped model's updated by, as Daybreak II divides by it. Its clips get 0.
const still = 1e-6;

pub fn Clips(comptime tag: F.FalcomFdk) type {
    return struct {
        const Models = @import("models.zig").Models(tag);
        const Model = F.FdkPlugin.Model(tag);
        const Player = F.FdkPlugin.ClipPlayer(tag);
        const Clip = F.FdkPlugin.Clip(tag);
        const Character = F.FdkPlugin.Character(tag);
        const Animated = F.FdkPlugin.Animated;

        const Update = if (tag == .Kai) fn (*Model, f32, ?*Mat4f, u64, ?*f32, bool) callconv(.c) void else fn (*Model, f32, ?*Mat4f, u64, ?*f32) callconv(.c) void;
        const Advance = sdk.hooks.FnOf(@TypeOf(Player.advance_find()));

        /// One whose clips are ours.
        const Entry = struct {
            entity: W.EntityId,

            /// Its model's, once that's updated.
            player: ?*Player = null,

            /// It goes once the game's are back on its bones.
            is_over: bool = false,
        };

        /// One in the blend.
        const Part = struct { clip: *Clip, weight: f32, elapsed: f32, is_ours: bool, was: Clip };

        /// A clip that couldn't be loaded, so it's only tried once.
        const Unloadable = struct { entity: W.EntityId, clip: W.PartId };

        // Hooks run with no context, so there's one of each

        var update: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var advance: W.Detour(Advance) = .{ .hook = .none, .original = undefined };

        var scene: W.Scene = .none;
        var time: W.Time = .none;
        var listed: W.ComponentMap(W.AnimationClips) = .none;
        var known: W.EntityData(Animated) = .none;
        var applied: Skry.Owned = .none;

        /// Under `lock`, which nothing of Wraith's is called with.
        var entries: std.ArrayList(Entry) = .empty;

        var lock: std.Io.Mutex = .init;

        /// How many of `entries` there are, to look at without the lock.
        var count: usize = 0;

        // Under `blending`

        var parts: std.ArrayList(Part) = .empty;
        var pointers: std.ArrayList(?*Clip) = .empty;
        var blending: std.Io.Mutex = .init;

        // Game thread only

        var stopped: std.ArrayList(W.EntityId) = .empty;
        var unloadable: std.hash_map.Auto(Unloadable, void) = .empty;

        /// Before any model's in the scene.
        pub fn start(given: W.Api) void {
            scene = given.scene();
            time = given.time();
            known = scene.entityData(Animated);
            if (known.table == null) return;
            if (!sdk.hooks.add(Update, updater(), if (tag == .Kai) updatedWith else updated, &update, "animations can't be listed or played", .{})) return;
            listed = scene.components(W.AnimationClips).map(.from(read));
            if (!sdk.hooks.add(Advance, Player.advance_find(), advanced, &advance, "animations can't be played", .{})) return;
            applied = scene.components(W.AnimationOverride).apply(.from(animate));
        }

        fn updater() ?*const Update {
            return if (tag == .Kai) Model.updateWith_find() else Model.update_find();
        }

        pub fn stop() void {
            sdk.drop(&applied);
            sdk.drop(&advance.hook);
            sdk.drop(&update.hook);
            sdk.drop(&listed);
            sdk.drop(&known);
            entries.clearAndFree(sdk.allocator);
            @atomicStore(usize, &count, 0, .release);
            parts.clearAndFree(sdk.allocator);
            pointers.clearAndFree(sdk.allocator);
            stopped.clearAndFree(sdk.allocator);
            unloadable.clearAndFree(sdk.allocator);
        }

        /// A model that's new in the scene.
        pub fn add(entity: W.EntityId) void {
            if (known.table == null) return;
            known.add(entity, .{}) catch return;
            if (listed.table != null) listed.add(entity, .{}) catch {};
        }

        /// Its model's going.
        pub fn forget(entity: W.EntityId) void {
            if (!isAny()) return;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const i = indexOf(entity) orelse return;
            entries.items[i].player = null;
            if (entries.items[i].is_over) removeAt(i);
        }

        fn animate(entity: W.EntityId, to: ?W.AnimationOverride) W.SceneError.Error!void {
            const has_model = Models.modelOf(entity) != null;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            if (indexOf(entity)) |i| {
                entries.items[i].is_over = to == null;
                if (to == null and !has_model) removeAt(i);
                return;
            }
            if (to == null) return;
            entries.append(sdk.allocator, .{ .entity = entity }) catch return error.Failed;
            @atomicStore(usize, &count, entries.items.len, .release);
        }

        fn isAny() bool {
            return @atomicLoad(usize, &count, .acquire) != 0;
        }

        pub fn isOn(entity: W.EntityId) bool {
            if (!isAny()) return false;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            return indexOf(entity) != null;
        }

        fn indexOf(entity: W.EntityId) ?usize {
            return for (entries.items, 0..) |x, i| {
                if (x.entity == entity) break i;
            } else null;
        }

        fn removeAt(i: usize) void {
            _ = entries.swapRemove(i);
            @atomicStore(usize, &count, entries.items.len, .release);
        }

        // The game's calls

        fn updated(model: *Model, dt: f32, parent: ?*Mat4f, context: u64, step: ?*f32) callconv(.c) void {
            note(model, parent);
            update.original(model, dt, parent, context, step);
        }

        fn updatedWith(model: *Model, dt: f32, parent: ?*Mat4f, context: u64, step: ?*f32, modifiers: bool) callconv(.c) void {
            note(model, parent);
            update.original(model, dt, parent, context, step, modifiers);
        }

        fn note(model: *Model, parent: ?*const Mat4f) void {
            const entity = Models.entityOf(model) orelse return;
            const x = known.get(entity) orelse return;
            x.place = if (parent) |to| .from(to.cast(f64)) else .none;
            x.isPlaced = true;
            const clips = hashOf(entity, model.player);
            if (clips != x.clips) {
                x.clips = clips;
                scene.components(W.AnimationClips).reread(entity);
            }
            if (!isAny()) return;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            if (indexOf(entity)) |i| entries.items[i].player = model.player;
        }

        fn advanced(player: *Player, dt: f32) callconv(.c) void {
            advance.original(player, if (dt == still) 0 else dt);
            const entity = playing(player) orelse return;
            const view = scene.view();
            if (view.table == null) return;
            defer view.drop();
            const to = scene.components(W.AnimationOverride).read(view, entity) orelse return;
            blending.lockUncancelable(io);
            defer blending.unlock(io);
            blend(player, entity, to.plays.slice()) catch |err| switch (err) {
                error.OutOfMemory => sdk.log.write(.warn, "Out of memory to play an animation", .{}),
            };
        }

        /// Whose it is, if its clips are ours.
        fn playing(player: *const Player) ?W.EntityId {
            if (!isAny()) return null;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            for (entries.items, 0..) |x, i| {
                if (x.player != player) continue;
                if (!x.is_over) return x.entity;
                removeAt(i);
                return null;
            }
            return null;
        }

        /// Loads what's to be played, as the game does when it plays one. Game thread, before anyone's animated.
        pub fn load() void {
            if (!isAny()) return;
            const view = scene.view();
            if (view.table == null) return;
            defer view.drop();
            for (withOurs() catch return) |entity| {
                const to = scene.components(W.AnimationOverride).read(view, entity) orelse continue;
                for (to.plays.slice()) |play| loadClip(entity, play.clip);
            }
        }

        /// It stays loaded until its character's gone, or the game unloads it.
        fn loadClip(entity: W.EntityId, id: W.PartId) void {
            const who = characterOf(entity) orelse return;
            const player = (who.model orelse return).player orelse return;
            const name = partName(id) orelse return;
            if (clipNamed(player, name) != null) return;
            var all: Table = .of(who);
            const row = while (all.next()) |x| {
                if (std.mem.eql(u8, nameOf(x), name)) break x;
            } else return;
            const key: Unloadable = .{ .entity = entity, .clip = id };
            if (unloadable.contains(key)) return;
            loadRow(who, row);
            if (clipNamed(player, name) != null) return;
            unloadable.put(sdk.allocator, key, {}) catch {};
            sdk.log.write(.warn, "Can't load the animation {s}", .{name});
        }

        fn loadRow(who: *Character, row: *Table.Row) void {
            switch (tag) {
                .YsX => who.loadClipFile(@ptrCast(@constCast(nameOf(row).ptr))),
                .Kuro, .Kuro2 => _ = who.loadClip(row),
                else => {
                    if (row.clip != -1) return;
                    if ((row.asset == null or row.uses <= 0) and !who.loadClip(row)) return;
                    const asset = row.asset orelse return;
                    if (asset.clip != null) _ = who.bindClip(row);
                },
            }
        }

        /// Those whose clips are ours, until it's called again.
        fn withOurs() error{OutOfMemory}![]const W.EntityId {
            stopped.clearRetainingCapacity();
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            for (entries.items) |x| try stopped.append(sdk.allocator, x.entity);
            return stopped.items;
        }

        /// Has those with ours animated again, in place of the game's update. Game thread.
        pub fn whilePaused() void {
            if (!isAny()) return;
            for (withOurs() catch return) |entity| {
                const model = Models.modelOf(entity) orelse continue;
                const x = known.get(entity) orelse continue;
                if (!x.isPlaced) continue;
                var place: Mat4f align(16) = if (x.place.get()) |to| to.cast(f32) else undefined;
                const parent = if (x.place.get() != null) &place else null;
                if (tag == .Kai) updatedWith(model, still, parent, 0, null, true) else updated(model, still, parent, 0, null);
            }
        }

        // Blending

        /// Puts `plays` over what's playing, the last on top.
        fn blend(player: *Player, entity: W.EntityId, plays: []const W.AnimationPlay) error{OutOfMemory}!void {
            parts.clearRetainingCapacity();
            var left: f64 = 1;
            var i = plays.len;
            while (i > 0 and left > least) {
                i -= 1;
                const clip = clipOf(player, plays[i].clip) orelse continue;
                const weight = left * weightOf(entity, plays[i]);
                if (weight <= least or isIn(clip)) continue;
                try parts.append(sdk.allocator, .{ .clip = clip, .weight = @floatCast(weight), .elapsed = @floatCast(scene.played(entity, plays[i])), .is_ours = true, .was = clip.* });
                left -= weight;
            }
            if (parts.items.len == 0) return;
            if (left > least) for (playingOf(player)) |x| {
                const clip = x orelse continue;
                const weight = @as(f32, @floatCast(left)) * clip.weight;
                if (weight <= least or isIn(clip)) continue;
                try parts.append(sdk.allocator, .{ .clip = clip, .weight = weight, .elapsed = clip.elapsed, .is_ours = false, .was = clip.* });
            };
            try pointers.resize(sdk.allocator, parts.items.len);
            sample(player);
        }

        /// Writes `parts` to its bones, and leaves it as it was.
        fn sample(player: *Player) void {
            for (parts.items, pointers.items) |*x, *to| {
                to.* = x.clip;
                put(x);
            }
            const was = .{ player.playing, player.playingCount };
            player.playing = &pointers.items[0];
            player.playingCount = pointers.items.len;
            advance.original(player, 0);
            player.playing, player.playingCount = was;
            for (parts.items) |*x| x.clip.* = x.was;
        }

        /// Has its clip be at that time and weight, whatever the game's doing with it.
        fn put(x: *const Part) void {
            const clip = x.clip;
            clip.elapsed = x.elapsed;
            clip.weightFrom = x.weight;
            clip.weightTo = x.weight;
            clip.weight = x.weight;
            clip.blendTime = 0;
            clip.blended = 0;
            clip.isEnding = false;
            clip.endsAtNothing = false;
            if (!x.is_ours) return;
            // At its very end it isn't back at its start
            clip.loops = false;
            clip.isRunning = false;
            clip.kind = 1;
            clip.base = null;
        }

        fn isIn(clip: *const Clip) bool {
            return for (parts.items) |*x| {
                if (x.clip == clip) break true;
            } else false;
        }

        fn weightOf(entity: W.EntityId, play: W.AnimationPlay) f64 {
            const weight = std.math.clamp(play.weight, 0, 1);
            if (play.blendIn <= 0) return weight;
            const since = if (play.since.get()) |x| time.now(entity, play.source) - x else 0;
            return weight * std.math.clamp((play.at + since * play.rate) / play.blendIn, 0, 1);
        }

        // Its clips

        fn clipsOf(player: *const Player) []const ?*Clip {
            return many(player.clips, player.clipCount);
        }

        fn playingOf(player: *const Player) []const ?*Clip {
            return many(player.playing, player.playingCount);
        }

        fn many(first: ?*?*Clip, n: u64) []const ?*Clip {
            return @as([*]const ?*Clip, @ptrCast(first orelse return &.{}))[0..@intCast(n)];
        }

        fn hashOf(entity: W.EntityId, player: ?*const Player) u64 {
            var hash: std.hash.Wyhash = .init(0);
            if (characterOf(entity)) |who| hash.update(std.mem.asBytes(&Table.of(who)));
            if (player) |x| hash.update(std.mem.sliceAsBytes(clipsOf(x)));
            return hash.final();
        }

        /// Whose model it is now.
        fn characterOf(entity: W.EntityId) ?*Character {
            const is = scene.components(F.FdkPlugin.Who).raw(entity) orelse return null;
            const who: *Character = @ptrFromInt(if (is.character == 0) return null else is.character);
            const model = Models.modelOf(entity) orelse return null;
            return if (who.model == model) who else null;
        }

        /// Every animation a character has, loaded or not.
        const Table = extern struct {
            const Row = if (tag == .YsX) F.FdkPlugin.ClipFile else F.FdkPlugin.ClipRow(tag);

            at: ?*Row,
            left: u64,

            fn of(who: *const Character) Table {
                if (tag != .YsX) return .{ .at = who.clips, .left = who.clipCount };
                const end = who.clipFiles orelse return .{ .at = null, .left = 0 };
                return .{ .at = end.next, .left = who.clipFileCount };
            }

            fn next(x: *Table) ?*Row {
                if (x.left == 0) return null;
                const row = x.at orelse return null;
                x.left -= 1;
                x.at = if (tag == .YsX) row.next else @ptrCast(@as([*]Row, @ptrCast(row)) + 1);
                return row;
            }
        };

        /// A clip's or its row's.
        fn nameOf(x: anytype) []const u8 {
            if (@TypeOf(x.*) != F.FdkPlugin.ClipFile) return std.mem.sliceTo(&x.name, 0);
            const text: [*]const u8 = if (x.nameLength < x.name.len) &x.name else @ptrFromInt(std.mem.readInt(usize, x.name[0..@sizeOf(usize)], .little));
            return text[0..@intCast(x.nameLength)];
        }

        fn clipOf(player: *const Player, id: W.PartId) ?*Clip {
            return clipNamed(player, partName(id) orelse return null);
        }

        fn clipNamed(player: *const Player, name: []const u8) ?*Clip {
            return for (clipsOf(player)) |x| {
                if (x) |clip| if (std.mem.eql(u8, nameOf(clip), name)) break clip;
            } else null;
        }

        fn partName(id: W.PartId) ?[]const u8 {
            const part = scene.part(id) orelse return null;
            return switch (part.handle.get() orelse return null) {
                .text => |x| x.slice(),
                else => null,
            };
        }

        /// The first with each name, as the game finds them, then those that aren't loaded.
        fn read(entity: W.EntityId, into: *W.AnimationClips) bool {
            const model = Models.modelOf(entity) orelse return false;
            const clips = clipsOf(model.player orelse return false);
            var lent: sdk.Heap = .{ .heap = scene.lent() };
            if (lent.heap.table == null) return false;
            const a = lent.allocator();
            var all: std.ArrayList(W.AnimationClip) = .empty;
            var names: std.hash_map.String(void) = .empty;
            for (clips) |x| {
                const clip = x orelse continue;
                if (names.contains(nameOf(clip))) continue;
                const name = a.dupe(u8, nameOf(clip)) catch return false;
                names.put(a, name, {}) catch return false;
                all.append(a, .{
                    .id = scene.components(W.AnimationClips).addPart(entity, .of(.{ .text = .from(name) })),
                    .name = .from(name),
                    .length = @abs(clip.end - clip.start),
                    .loops = clip.loops,
                }) catch return false;
            }
            var rows: Table = if (characterOf(entity)) |who| .of(who) else .{ .at = null, .left = 0 };
            while (rows.next()) |row| {
                if (nameOf(row).len == 0 or names.contains(nameOf(row))) continue;
                const name = a.dupe(u8, nameOf(row)) catch return false;
                names.put(a, name, {}) catch return false;
                all.append(a, .{
                    .id = scene.components(W.AnimationClips).addPart(entity, .of(.{ .text = .from(name) })),
                    .name = .from(name),
                    .length = 0,
                }) catch return false;
            }
            into.clips = .from(all.items);
            return all.items.len > 0;
        }
    };
}

const tests = struct {
    test "all of a character's animations are listed" {
        const testing = std.testing;
        inline for (F.FalcomFdk.here) |tag| {
            const X = Clips(tag);
            var rows: [2]X.Table.Row = @splat(std.mem.zeroes(X.Table.Row));
            const names = [_][]const u8{ "BTL_WAIT", "BTL_ATTACK_LONG_01" };
            for (&rows, names) |*row, name| {
                if (tag == .YsX) {
                    row.nameLength = name.len;
                    if (name.len < 16) @memcpy(row.name[0..name.len], name) else std.mem.writeInt(usize, row.name[0..8], @intFromPtr(name.ptr), .little);
                } else @memcpy(row.name[0..name.len], name);
            }
            const who = try testing.allocator.create(X.Character);
            defer testing.allocator.destroy(who);
            who.* = std.mem.zeroes(X.Character);
            var end: X.Table.Row = std.mem.zeroes(X.Table.Row);
            if (tag == .YsX) {
                end.next = &rows[0];
                rows[0].next = &rows[1];
                rows[1].next = &end;
                who.clipFiles = &end;
                who.clipFileCount = 2;
            } else {
                who.clips = &rows[0];
                who.clipCount = 2;
            }
            var all: X.Table = .of(who);
            for (names) |name| try testing.expectEqualStrings(name, X.nameOf(all.next().?));
            try testing.expectEqual(null, all.next());
        }
    }

    test "the game's clips are as they were" {
        const testing = std.testing;
        const tag = F.FalcomFdk.here[0];
        const X = Clips(tag);
        const Seen = struct {
            var weights: [2]f32 = undefined;
            var elapsed: f32 = 0;
            var count: u64 = 0;

            fn advance(player: *X.Player, dt: f32) callconv(.c) void {
                testing.expectEqual(0, dt) catch unreachable;
                count = player.playingCount;
                for (X.playingOf(player), &weights) |x, *to| to.* = x.?.weight;
                elapsed = X.playingOf(player)[0].?.elapsed;
                // As the player does with one that's over
                player.playingCount -= 1;
                X.playingOf(player)[0].?.isRunning = false;
            }
        };
        var clips = [_]X.Clip{ std.mem.zeroes(X.Clip), std.mem.zeroes(X.Clip) };
        clips[1].elapsed = 3;
        clips[1].weight = 1;
        clips[1].isRunning = true;
        var playing = [_]?*X.Clip{&clips[1]};
        var player = std.mem.zeroes(X.Player);
        player.playing = &playing[0];
        player.playingCount = 1;
        const was = clips;

        const a = testing.allocator;
        defer X.parts.clearAndFree(a);
        defer X.pointers.clearAndFree(a);
        try X.parts.append(a, .{ .clip = &clips[0], .weight = 0.75, .elapsed = 1.5, .is_ours = true, .was = clips[0] });
        try X.parts.append(a, .{ .clip = &clips[1], .weight = 0.25, .elapsed = 3, .is_ours = false, .was = clips[1] });
        try X.pointers.resize(a, 2);
        X.advance.original = Seen.advance;
        X.sample(&player);

        try testing.expectEqual(2, Seen.count);
        try testing.expectEqual([2]f32{ 0.75, 0.25 }, Seen.weights);
        try testing.expectEqual(1.5, Seen.elapsed);
        try testing.expectEqual(1, player.playingCount);
        try testing.expectEqual(&playing[0], player.playing.?);
        for (&was, &clips) |*x, *y| try testing.expectEqualSlices(u8, std.mem.asBytes(x), std.mem.asBytes(y));
    }
};

test {
    _ = tests;
}
