//! Hides the HUD and menus, by leaving out every sprite, and the minimap, which is drawn as a scene.

const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const F = @import("ed8plugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Ed8 = F.Ed8Plugin;

pub fn Hud(comptime tag: F.FalcomEd8) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const is_old = base == .Cs1 or base == .Cs2 or base == .TokyoXanadu;

        const Draw = sdk.hooks.FnOf(@TypeOf(spriteDraw()));
        const Scene = sdk.hooks.FnOf(@TypeOf(mapDraw()));

        var draw: W.Detour(Draw) = .{ .hook = .none, .original = undefined };
        var map: W.Detour(Scene) = .{ .hook = .none, .original = undefined };
        var applied: Skry.Owned = .none;
        var is_hidden: bool = false;

        fn spriteDraw() if (is_old) @TypeOf(Ed8.SpriteRenderer.drawOld_find(tag)) else @TypeOf(Ed8.SpriteRenderer.draw_find(tag)) {
            return if (is_old) Ed8.SpriteRenderer.drawOld_find(tag) else Ed8.SpriteRenderer.draw_find(tag);
        }

        /// Reverie's scene draws its minimap in several ways, each looking at its state.
        fn mapDraw() if (base == .Reverie) @TypeOf(Ed8.Field(tag).draw_find()) else @TypeOf(Ed8.Minimap(tag).draw_find()) {
            return if (base == .Reverie) Ed8.Field(tag).draw_find() else Ed8.Minimap(tag).draw_find();
        }

        pub fn start(given: W.Api) void {
            if (!sdk.hooks.add(Draw, spriteDraw(), if (is_old) drawnOld else drawn, &draw, "the HUD can't be hidden", .{})) return;
            _ = sdk.hooks.add(Scene, mapDraw(), if (base == .Reverie) drawnField else drawnMap, &map, "the minimap can't be hidden", .{});
            applied = given.scene().components(W.HideHud).apply(.from(apply));
        }

        pub fn stop() void {
            sdk.drop(&applied);
            sdk.drop(&map.hook);
            sdk.drop(&draw.hook);
        }

        /// The game has one HUD, so only its own counts.
        fn apply(entity: W.EntityId, to: ?W.HideHud) W.SceneError.Error!void {
            if (entity == W.game_entity) @atomicStore(bool, &is_hidden, to != null, .release);
        }

        fn isHidden() bool {
            return @atomicLoad(bool, &is_hidden, .acquire);
        }

        fn drawnOld(r: *Ed8.SpriteRenderer, texture: usize, width: f32, height: f32, x: f32, y: f32, color: usize, uv: ?*f32, transform: usize, flags: u32) callconv(.c) i32 {
            return if (isHidden()) 0 else draw.original(r, texture, width, height, x, y, color, uv, transform, flags);
        }

        fn drawn(r: *Ed8.SpriteRenderer, texture: usize, width: f32, height: f32, x: f32, y: f32, color: usize, uv: ?*f32, transform: usize, flags: u32) callconv(skry.thiscall) i32 {
            return if (isHidden()) 0 else draw.original(r, texture, width, height, x, y, color, uv, transform, flags);
        }

        fn drawnMap(m: *Ed8.Minimap(tag)) callconv(skry.thiscall) usize {
            return if (isHidden()) 0 else map.original(m);
        }

        fn drawnField(field: *Ed8.Field(tag)) callconv(skry.thiscall) u64 {
            const m = field.minimap orelse return map.original(field);
            if (!isHidden()) return map.original(field);
            const state = m.state;
            m.state = 0;
            defer m.state = state;
            return map.original(field);
        }
    };
}
