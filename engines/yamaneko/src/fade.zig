//! Party members fade while they're between the camera and the player. `NoFade` keeps them solid.

const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("yamanekoplugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Yama = F.YamanekoPlugin;

pub fn Fade(comptime tag: F.FalcomYamaneko) type {
    if (tag == .Nayuta) return struct {
        pub fn start(_: W.Api) void {}
        pub fn stop() void {}
    };
    return struct {
        const Object = Yama.Object(tag);
        const Update = fn (*Object) callconv(.c) u64;

        var update: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var attached: Skry.Owned = .none;
        var is_solid: bool = false;
        var tweak: Tweak = .{};

        pub fn start(given: W.Api) void {
            const at: ?*const Update = if (Yama.PlayerCalls_table(tag)) |table| @ptrCast(table.fadeForCamera) else null;
            if (sdk.hooks.add(Update, at, updated, &update, "characters always fade in the camera's way", .{}))
                attached = given.tweaks().of(Yama.NoFade).attach(.from(&tweak));
        }

        pub fn stop() void {
            sdk.drop(&attached);
            sdk.drop(&update.hook);
        }

        const Tweak = struct {
            // Not empty, as a handler needs an address
            is_on: bool = false,

            pub fn start(t: *Tweak, _: Yama.NoFade) W.TweakError.Error!void {
                t.is_on = true;
                @atomicStore(bool, &is_solid, true, .release);
            }

            pub fn stop(t: *Tweak) void {
                t.is_on = false;
                @atomicStore(bool, &is_solid, false, .release);
            }
        };

        fn updated(who: *Object) callconv(.c) u64 {
            const result = update.original(who);
            if (@atomicLoad(bool, &is_solid, .acquire)) who.opacity = 1;
            return result;
        }
    };
}
