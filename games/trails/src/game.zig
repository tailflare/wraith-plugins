//! Doing things on the game's thread, and waiting for its tables.

const std = @import("std");
const sdk = @import("wraith_sdk");
const skry = @import("skry").skry;
const wraith = @import("wraith");
const W = wraith.Wraith;

/// Runs `work` between the game's updates, and gives what it did.
pub fn run(tasks: W.Tasks, context: anytype, comptime work: *const fn (@TypeOf(context)) W.TweakError.Error!void) W.TweakError.Error!void {
    const Job = struct {
        context: @TypeOf(context),
        done: W.TweakError.Error!void = error.Failed,

        fn run(job: *@This()) void {
            job.done = work(job.context);
        }
    };
    var job: Job = .{ .context = context };
    tasks.within(W.Update, .after, .init(&job, Job.run)) catch return error.Failed;
    return job.done;
}

/// Options for a field with `Choices`, like `12: Tear Balm`.
pub const Choices = struct {
    arena: std.heap.ArenaAllocator,
    all: std.ArrayList(skry.String) = .empty,

    pub fn init() Choices {
        return .{ .arena = .init(sdk.allocator) };
    }

    pub fn deinit(c: *Choices) void {
        c.arena.deinit();
    }

    pub fn add(c: *Choices, id: u32, name: []const u8) !void {
        const a = c.arena.allocator();
        try c.all.append(a, .from(try std.fmt.allocPrint(a, "{d}: {s}", .{ id, name })));
    }
};

/// Waits, an update at a time, till `fill` has the game's list, then sets it. False from `fill` is not yet.
pub fn setChoices(given: W.Api, comptime Values: type, field: []const u8, comptime fill: *const fn (*Choices) error{OutOfMemory}!bool) void {
    var choices: Choices = .init();
    defer choices.deinit();
    const Filling = struct {
        choices: *Choices,
        is_done: error{OutOfMemory}!bool = false,

        fn run(f: *@This()) void {
            f.is_done = fill(f.choices);
        }
    };
    var filling: Filling = .{ .choices = &choices };
    while (!(filling.is_done catch return given.log().write(.err, "out of memory for the list of " ++ @typeName(Values)))) {
        given.tasks().within(W.Update, .after, .init(&filling, Filling.run)) catch return;
    }
    given.tweaks().of(Values).setChoices(field, choices.all.items);
}
