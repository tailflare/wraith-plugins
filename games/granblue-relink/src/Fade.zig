//! Keeps characters from fading near the camera, by telling each frame's fade job it's off. The game's setting isn't changed.

const wraith = @import("wraith");
const Relink = @import("granbluerelink").GranblueRelink;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Fade = @This();

api: W.Api = .none,
states: W.Components(Relink.NoFade) = .none,
applied: Skry.Owned = .none,
toggle: Skry.Owned = .none,
attached: Skry.Owned = .none,
driving: W.Drive(Relink.NoFade) = .none,
patch: W.Patch = .none,

pub fn attach(f: *Fade, given: W.Api) void {
    f.api = given;
    f.states = given.scene().components(Relink.NoFade);
    f.applied = f.states.apply(.init(f, apply));
    f.toggle = given.details("studio").addToggle(Relink.NoFade, 0);
    f.attached = given.tweaks().of(Relink.NoFade).attach(.from(f));
}

/// Turns it off too.
pub fn detach(f: *Fade) void {
    f.attached.drop();
    f.stop();
    f.toggle.drop();
    f.applied.drop();
    f.patch.drop();
    f.* = .{};
}

pub fn start(f: *Fade, on: Relink.NoFade) W.TweakError.Error!void {
    f.driving = f.states.drive(W.game_entity, "Don't fade characters");
    if (f.driving.table == null) return error.Failed;
    f.driving.set(on);
}

pub fn stop(f: *Fade) void {
    f.driving.drop();
    f.driving = .none;
}

fn apply(f: *Fade, entity: W.EntityId, to: ?Relink.NoFade) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    f.patch.drop();
    f.patch = .none;
    if (to == null) return;
    // `and al, 1` to `xor al, al`
    f.patch = f.api.code().patchAll(&[_]W.PatchPlace{
        .{ .at = Relink.fadeIsOn_find(), .code = .of(.{ .hex = .from("30 C0") }), .options = .{ .expect = .from("24 01") } },
    }) catch {
        f.api.log().failed("can't patch the game's fade");
        return error.Failed;
    };
}
