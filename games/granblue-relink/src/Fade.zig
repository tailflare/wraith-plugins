//! Keeps characters from fading near the camera. Each frame's fade job hears it's off, and the game's setting stays as it is.

const wraith = @import("wraith");
const Relink = @import("granbluerelink").GranblueRelink;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Fade = @This();

api: W.Api = .none,
attached: Skry.Owned = .none,
patch: W.Patch = .none,

pub fn attach(f: *Fade, given: W.Api) void {
    f.api = given;
    f.attached = given.tweaks().of(Relink.NoFade).attach(.from(f));
}

/// Turns it off too.
pub fn detach(f: *Fade) void {
    if (f.attached.table != null) f.attached.drop();
    f.attached = .none;
}

pub fn start(f: *Fade, _: Relink.NoFade) W.TweakError.Error!void {
    // `and al, 1` to `xor al, al`
    f.patch = f.api.code().patchAll(&[_]W.PatchPlace{
        .{ .at = Relink.fadeIsOn_find(), .code = .of(.{ .hex = .from("30 C0") }), .options = .{ .expect = .from("24 01") } },
    }) catch {
        f.api.log().failed("can't patch the game's fade");
        return error.Failed;
    };
}

pub fn stop(f: *Fade) void {
    f.patch.drop();
    f.patch = .none;
}
