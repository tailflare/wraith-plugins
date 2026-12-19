//! Finds what plugins declare with `Unity.Unity`, called through code made at run time.

const std = @import("std");
const Engine = @import("Engine.zig");
const log = @import("log.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const Scheme = @import("unity").Unity.Unity;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Handle = Engine.Handle;
const gpa = memory.allocator;
const io = @import("io.zig").io;

const Finding = @This();

api: W.Api = .none,
held: Skry.Owned = .none,

/// The game's, which has Unity's engine.
runtime: W.ManagedRuntime = .none,

/// What was made for each plugin, under `lock`.
made: std.ArrayList(*Made) = .empty,

lock: std.Io.Mutex = .init,

/// Each class a `string` named, as Unity's calls take it. The main thread's.
classes: std.StringHashMapUnmanaged(Engine.TypeArg) = .empty,

/// Once the game's runtime has Unity's engine. Only `exact` ones are found till `Engine.init`'s done.
pub fn start(f: *Finding, given: W.Api, runtime: W.ManagedRuntime) void {
    f.api = given;
    f.runtime = runtime;
    f.held = given.plugins().locate(.from("Unity.Unity"), .from(f));
    if (f.held.table == null) log.write(.err, "Can't find what plugins declare with Unity.Unity", .{});
}

pub fn stop(f: *Finding) void {
    if (f.held.table != null) f.held.drop();
    f.held = .none;
    for (f.made.items) |m| m.destroy();
    f.made.clearAndFree(gpa);
    var keys = f.classes.keyIterator();
    while (keys.next()) |k| gpa.free(k.*);
    f.classes.clearAndFree(gpa);
}

/// A declared value, as it's handed over.
const Kind = enum {
    plain,

    /// A pointer to an opaque: a Unity object.
    object,

    /// A `string` naming a class.
    class,

    /// A struct, which Unity's own calls take and give by reference.
    structure,

    /// A `string` Unity gives.
    text,

    /// A list of objects Unity gives, without nulls.
    list,

    /// A list of objects Unity gives, with nulls where they are.
    slots,

    /// A list of plain values Unity gives, like matrices.
    values,

    none,
};

fn kindOf(p: W.TypeParam, result: bool) ?Kind {
    const t = p.type.slice();
    if (result and std.mem.eql(u8, t, "void")) return .none;
    if (std.mem.eql(u8, t, "string")) return if (result) .text else .class;
    if (std.mem.startsWith(u8, t, "[]")) {
        if (!result) return null;
        const item = std.mem.cutPrefix(u8, t[2..], "const ") orelse t[2..];
        if (std.mem.startsWith(u8, item, "?*")) return .slots;
        if (std.mem.startsWith(u8, item, "*")) return .list;
        // A list's `holds` is `other`, so its items are told by how they're written
        const stride = if (p.items.get()) |x| x.stride else 0;
        const plain = stride > 0 and item.len > 0 and item[0] != '?' and item[0] != '[' and !std.mem.eql(u8, item, "string");
        return if (plain) .values else null;
    }
    if ((std.mem.startsWith(u8, t, "*") or std.mem.startsWith(u8, t, "?*")) and p.holds == .other) return .object;
    return switch (p.holds) {
        .flag, .signed, .unsigned, .number => .plain,
        .structure => if (p.pointer) .plain else .structure,
        else => null,
    };
}

fn outOf(k: Kind) Engine.Out {
    return switch (k) {
        .object => .handle,
        .text => .text,
        .list, .slots, .values => .list,
        else => .plain,
    };
}

/// One of the arguments Unity's call takes, before its extras.
const Input = union(enum) {
    /// The declared argument, as it is.
    plain: usize,

    object: usize,
    class: usize,

    /// A pointer to the declared argument.
    by_ref: usize,

    /// A pointer to the declared result.
    out,
};

/// Where a declaration's Unity call is, and how it's called.
const Plan = struct {
    at: usize,
    shape: Engine.Shape,

    /// One of Unity's own, which take and give structs by reference, not a compiled C# method.
    native: bool = true,
};

/// One declaration's call, made for a plugin.
const Made = struct {
    finding: *Finding,

    /// Copies.
    user: []const u8,

    decl: []const u8,

    stub: W.CallStub = .none,
    caller: W.Caller = .none,
    plan: Plan,
    inputs: []Input,
    result: Kind,

    /// Bytes the declared result takes, and each of its items for `values`.
    result_size: usize,

    stride: usize = 0,

    /// What a call gives back, kept till the next.
    text: std.ArrayList(u8) = .empty,

    handles: std.ArrayList(Handle) = .empty,
    items: std.ArrayList(usize) = .empty,
    bytes: std.ArrayList(u8) = .empty,

    fn byRef(m: *const Made) bool {
        const out = outOf(m.result);
        return m.plan.shape.kind == .entity and out != .plain and !(out == .list and m.plan.shape.back != .ref);
    }

    /// How many arguments Unity's call takes, with its extras.
    fn rawLen(m: *const Made) usize {
        const s = m.plan.shape;
        return m.inputs.len + @intFromBool(s.pending != null) + @intFromBool(m.byRef()) + @intFromBool(s.info);
    }

    fn destroy(m: *Made) void {
        if (m.stub.table != null) m.stub.drop();
        if (m.caller.table != null) m.caller.drop();
        m.text.deinit(gpa);
        m.handles.deinit(gpa);
        m.items.deinit(gpa);
        m.bytes.deinit(gpa);
        gpa.free(m.inputs);
        gpa.free(m.user);
        gpa.free(m.decl);
        gpa.destroy(m);
    }
};

pub fn locate(f: *Finding, found: W.Located, where: *const anyopaque) skry.Opt(usize) {
    const scheme: *const Scheme = @ptrCast(@alignCast(where));
    // Called as it's declared, so it's Unity's own code
    if (scheme.exact.get() orelse false) {
        for (scheme.names.slice()) |n| if (exactAt(f.runtime, n.slice())) |at| return .from(at);
        log.write(.debug, "This Unity has none of {s}'s calls", .{found.decl.slice()});
        return .from(@as(usize, 0));
    }
    // Till it's known how this Unity takes objects
    const b = Engine.current() orelse return .none;
    return .from(f.find(b, found, scheme));
}

/// A native function, like `UnityEngine.Time::get_frameCount`, or a C# method's compiled code, like `UnityEngine.Camera:FireOnPreCull`.
fn exactAt(runtime: W.ManagedRuntime, name: []const u8) ?usize {
    if (std.mem.indexOf(u8, name, "::") != null) return Engine.addressOf(runtime, name);
    return runtime.entry(.from(name)).get() catch null;
}

fn find(f: *Finding, b: *const Engine.Bindings, found: W.Located, scheme: *const Scheme) usize {
    const decl = found.decl.slice();
    const params = found.params.slice();
    const result = kindOf(found.result, true) orelse {
        log.write(.err, "{s}: Unity's calls can't give a {s}", .{ decl, found.result.type.slice() });
        return 0;
    };
    var kinds: std.ArrayList(Kind) = .empty;
    defer kinds.deinit(gpa);
    for (params) |p| {
        const k = kindOf(p, false) orelse {
            log.write(.err, "{s}: Unity's calls can't take a {s}", .{ decl, p.type.slice() });
            return 0;
        };
        kinds.append(gpa, k) catch return 0;
    }
    for (scheme.names.slice()) |n| {
        const full = n.slice();
        const split = std.mem.indexOf(u8, full, "::") orelse {
            log.write(.err, "{s}: {s} isn't named like UnityEngine.Transform::get_position", .{ decl, full });
            continue;
        };
        const p = plan(b, full[0..split], full[split + 2 ..], kinds.items, result) orelse continue;
        return f.make(found, kinds.items, result, p) catch |err| {
            log.write(.err, "{s}: can't call Unity's {s}: {t}", .{ decl, full, err });
            return 0;
        };
    }
    log.write(.debug, "This Unity has none of {s}'s calls", .{decl});
    return 0;
}

pub fn forget(f: *Finding, plugin: skry.String) void {
    var going: std.ArrayList(*Made) = .empty;
    defer going.deinit(gpa);
    {
        f.lock.lockUncancelable(io);
        defer f.lock.unlock(io);
        var i: usize = 0;
        while (i < f.made.items.len) {
            const m = f.made.items[i];
            if (!std.mem.eql(u8, m.user, plugin.slice())) {
                i += 1;
                continue;
            }
            _ = f.made.swapRemove(i);
            going.append(gpa, m) catch m.destroy();
        }
    }
    for (going.items) |m| m.destroy();
}

/// How this Unity has `class::name`, called with `params` and giving `result`, or null if it hasn't.
fn plan(b: *const Engine.Bindings, class: []const u8, name: []const u8, params: []const Kind, result: Kind) ?Plan {
    const out = outOf(result);
    const injected = std.mem.endsWith(u8, name, "_Injected");
    // With a struct's pointer last, where Unity's own calls give it
    const n = params.len + @intFromBool(result == .structure);
    var buf: [2][]const u8 = undefined;
    var with: std.ArrayList(u8) = .empty;
    defer with.deinit(gpa);
    with.print(gpa, "{s}::{s}_Injected", .{ class, name }) catch return null;
    const plain = with.items[0 .. with.items.len - "_Injected".len];
    switch (b.gen) {
        // Its `_Injected` ones, which take structs by reference, still take C# objects
        .classic => return .{ .at = Engine.addressOf(b.runtime, plain) orelse Engine.addressOf(b.runtime, with.items) orelse return null, .shape = .{ .kind = .object } },
        .native => {
            // Its `_Injected` ones give native objects, which aren't Unity's objects, so those come from C#
            if (!injected and out == .plain) if (Engine.addressOf(b.runtime, with.items)) |at| return .{ .at = at, .shape = .{ .kind = .native } };
            if (Engine.addressOf(b.runtime, plain)) |at| {
                if (injected and out != .plain) return null;
                return .{ .at = at, .shape = .{ .kind = if (injected) .native else .object } };
            }
            if (injected) return null;
            const at = Engine.methodOf(b.runtime, class, name, params.len) orelse return null;
            return .{ .at = at, .shape = .{ .kind = .object, .info = b.method_info }, .native = false };
        },
        .entity => {
            // Unity 7's calls on objects are all `_Injected`, but some static ones keep their name
            buf = .{ with.items, plain };
            const tries: []const []const u8 = if (injected) buf[1..] else &buf;
            for (tries) |full| {
                const at = Engine.addressOf(b.runtime, full) orelse continue;
                const method = full[class.len + 2 ..];
                if (Engine.layoutAt(b.runtime, class, method, n, out)) |l| {
                    const lists = out == .list;
                    const fits = (lists or (!l.drop and l.back == .ref)) and !(l.drop and l.pending != null and l.pending.? >= n);
                    if (fits) return .{ .at = at, .shape = .{ .kind = .entity, .pending = l.pending, .drop = l.drop, .back = l.back } };
                }
                // IL2CPP strips what the game doesn't call, metadata and all, and how it gives lists back can't be told
                if (!b.coreclr and out != .list and Engine.takesPending(b.runtime, class, method) == null)
                    return .{ .at = at, .shape = .{ .kind = .entity, .pending = n, .unsure = true } };
                log.write(.debug, "{s} isn't laid out the way it's declared", .{full});
            }
            return null;
        },
    }
}

fn make(f: *Finding, found: W.Located, kinds: []const Kind, result: Kind, p: Plan) !usize {
    const params = found.params.slice();
    var inputs: std.ArrayList(Input) = .empty;
    defer inputs.deinit(gpa);
    for (kinds, 0..) |k, i| try inputs.append(gpa, switch (k) {
        .plain => .{ .plain = i },
        .object => .{ .object = i },
        .class => .{ .class = i },
        .structure => if (p.native) .{ .by_ref = i } else .{ .plain = i },
        else => unreachable,
    });
    if (result == .structure and p.native) try inputs.append(gpa, .out);
    // The last isn't taken
    if (p.shape.drop) _ = inputs.pop();

    const m = try gpa.create(Made);
    m.* = .{ .finding = f, .user = "", .decl = "", .plan = p, .inputs = &.{}, .result = result, .result_size = found.result.size, .stride = if (found.result.items.get()) |x| x.stride else 0 };
    errdefer m.destroy();
    m.user = try gpa.dupe(u8, found.plugin.slice());
    m.decl = try gpa.dupe(u8, found.decl.slice());
    m.inputs = try inputs.toOwnedSlice(gpa);

    // Unity's call, as the plugin's Skry spells its types
    const word = if (p.shape.kind == .entity) "u64" else "usize";
    var raw: std.ArrayList(skry.String) = .empty;
    defer raw.deinit(gpa);
    for (0..m.inputs.len + 1) |i| {
        if (pendingAt(p.shape, i)) try raw.append(gpa, .from("usize"));
        if (i == m.inputs.len) break;
        try raw.append(gpa, .from(switch (m.inputs[i]) {
            .plain => |at| params[at].type.slice(),
            .object => word,
            .class, .by_ref, .out => "usize",
        }));
    }
    if (m.byRef()) try raw.append(gpa, .from("usize"));
    if (p.shape.info) try raw.append(gpa, .from("usize"));
    const gives: []const u8 = switch (result) {
        .plain => found.result.type.slice(),
        .structure => if (p.native) "void" else found.result.type.slice(),
        .none => "void",
        .object, .text, .list, .slots, .values => if (m.byRef()) "void" else "usize",
        .class => unreachable,
    };
    const types = f.api.types();
    m.caller = try types.caller(found.plugin, .from(raw.items), .from(gives)).get();
    m.stub = try types.stub(found.plugin, found.decl, .init(m, call)).get();
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    try f.made.append(gpa, m);
    return m.stub.address();
}

/// `name` as Unity's calls take a class, or none.
fn classOf(f: *Finding, name: []const u8) Engine.TypeArg {
    if (f.classes.get(name)) |t| return t;
    const t = Engine.typeArgOf(name) catch {
        log.write(.debug, "This Unity has no class {s}", .{name});
        return .none;
    };
    const key = gpa.dupe(u8, name) catch return t;
    f.classes.put(gpa, key, t) catch gpa.free(key);
    return t;
}

/// A call of a declaration, on Unity's main thread.
fn call(m: *Made, given: skry.ConstSlice(*anyopaque), result: *anyopaque) void {
    const args = given.slice();
    const s = m.plan.shape;
    const by_ref = m.byRef();
    var buffer: [32 * @sizeOf(u64)]u8 align(@alignOf(u64)) = undefined;
    var stack: std.heap.BufferFirstAllocator = .init(&buffer, gpa);
    const a = stack.allocator();
    const len = m.rawLen();
    const cells = a.alloc(u64, len) catch return clear(m, result);
    defer a.free(cells);
    const ptrs = a.alloc(*const anyopaque, len) catch return clear(m, result);
    defer a.free(ptrs);

    var pending: u8 = 0;
    var id: u64 = 0;
    var array: Engine.MarshalledArray = .{};
    var r: usize = 0;
    for (0..m.inputs.len + 1) |i| {
        if (pendingAt(s, i)) {
            cells[r] = if (!s.unsure) @intFromPtr(&pending) else if (by_ref) (if (m.result == .object) @intFromPtr(&id) else @intFromPtr(&array)) else lastPointer(m, args, result) orelse @intFromPtr(&pending);
            ptrs[r] = &cells[r];
            r += 1;
        }
        if (i == m.inputs.len) break;
        ptrs[r] = &cells[r];
        switch (m.inputs[i]) {
            .plain => |at| ptrs[r] = args[at],
            .object => |at| cells[r] = Engine.lowerHandle(s.kind, @fromBackingInt(@as(u64, @as(*const usize, @ptrCast(@alignCast(args[at]))).*))),
            .class => |at| cells[r] = @backingInt(m.finding.classOf(@as(*const skry.String, @ptrCast(@alignCast(args[at]))).slice())),
            .by_ref => |at| cells[r] = @intFromPtr(args[at]),
            .out => cells[r] = @intFromPtr(result),
        }
        r += 1;
    }
    if (by_ref) {
        cells[r] = if (m.result == .object) @intFromPtr(&id) else @intFromPtr(&array);
        ptrs[r] = &cells[r];
        r += 1;
    }
    if (s.info) {
        cells[r] = 0;
        ptrs[r] = &cells[r];
    }

    var got: u64 = 0;
    const into: *anyopaque = switch (m.result) {
        .plain => result,
        .structure => if (m.plan.native) @ptrCast(&got) else result,
        else => @ptrCast(&got),
    };
    m.caller.call(m.plan.at, .from(ptrs), into);
    if (!s.unsure and pending != 0) {
        Engine.threwIn(m.decl);
        const lists = outOf(m.result) == .list;
        if (m.result == .text or lists) Engine.freeArray(array);
        if (lists and s.back == .handle and got != 0) if (Engine.current()) |b| b.runtime.freeGcHandle(@intCast(got)).check() catch {};
        return clear(m, result);
    }
    switch (m.result) {
        .object => {
            const h: Handle = switch (s.kind) {
                .entity => @fromBackingInt(id),
                .object => @fromBackingInt(got),
                .native => .none,
            };
            @as(*usize, @ptrCast(@alignCast(result))).* = @intCast(@backingInt(h));
        },
        .text => {
            const t: Engine.Text = switch (s.kind) {
                .entity => .{ .chars = @ptrFromInt(array.data), .len = array.size, .owner = array.owner },
                .object => .ofString(@intCast(got)),
                .native => .{},
            };
            defer t.deinit();
            t.readInto(gpa, &m.text) catch m.text.clearRetainingCapacity();
            @as(*skry.String, @ptrCast(@alignCast(result))).* = .from(m.text.items);
        },
        .list, .slots, .values => {
            const l: Engine.List = switch (s.kind) {
                .entity => switch (s.back) {
                    .handle => .{ .kind = .game_array, .at = @intCast(got) },
                    .array => .{ .kind = .objects, .at = @intCast(got) },
                    .ref => .{ .kind = .ids, .at = array.data, .len = array.size, .owner = array.owner },
                },
                .object => .{ .kind = .objects, .at = @intCast(got) },
                .native => .{},
            };
            defer l.deinit();
            if (m.result == .values) {
                l.readValues(gpa, m.stride, &m.bytes) catch m.bytes.clearRetainingCapacity();
                @as(*skry.Slice(u8), @ptrCast(@alignCast(result))).* = .from(m.bytes.items);
                @as(*skry.Slice(u8), @ptrCast(@alignCast(result))).len = m.bytes.items.len / m.stride;
                return;
            }
            m.handles.clearRetainingCapacity();
            l.read(gpa, &m.handles, m.result == .slots) catch {};
            m.items.resize(gpa, m.handles.items.len) catch m.items.clearRetainingCapacity();
            for (m.items.items, m.handles.items[0..m.items.items.len]) |*to, h| to.* = @intCast(@backingInt(h));
            @as(*skry.Slice(usize), @ptrCast(@alignCast(result))).* = .from(m.items.items);
        },
        else => {},
    }
}

fn pendingAt(s: Engine.Shape, i: usize) bool {
    return if (s.pending) |at| at == i else false;
}

/// Without metadata, where Unity puts whether it threw is the last pointer it's given, so nothing's overwritten.
fn lastPointer(m: *const Made, args: []const *anyopaque, result: *anyopaque) ?u64 {
    if (m.inputs.len == 0) return null;
    return switch (m.inputs[m.inputs.len - 1]) {
        .by_ref => |at| @intFromPtr(args[at]),
        .out => @intFromPtr(result),
        else => null,
    };
}

/// What a call that didn't happen gives: nothing.
fn clear(m: *const Made, result: *anyopaque) void {
    @memset(@as([*]u8, @ptrCast(result))[0..m.result_size], 0);
}
