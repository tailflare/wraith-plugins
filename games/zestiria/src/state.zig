//! What the game's doing. Any thread.

const Nts = @import("ntsplugin").NtsPlugin;

pub fn isLoading() bool {
    const state = Nts.GameState.instance() orelse return false;
    return volatileOf(&state.loading).* or volatileOf(&state.loading_too).*;
}

pub fn isInCutscene() bool {
    const state = Nts.GameState.instance() orelse return false;
    return volatileOf(&state.cutscene).*;
}

pub fn isInMenu() bool {
    const state = Nts.GameState.instance() orelse return false;
    return volatileOf(&state.menu).*;
}

pub fn isMovieOn() bool {
    const movie = Nts.movie_find() orelse return false;
    return volatileOf(movie).* != 0;
}

/// Something the game's other threads use.
pub fn volatileOf(at: anytype) *volatile @typeInfo(@TypeOf(at)).pointer.child {
    return @constCast(at);
}
