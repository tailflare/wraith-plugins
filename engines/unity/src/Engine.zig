//! Unity's engine calls, found by name, taking objects the way this Unity does. Main thread only.

const std = @import("std");
const sdk = @import("wraith_sdk");
const rt = @import("skry_rt_zig");
const W = @import("wraith").Wraith;
const Declared = @import("unityplugin").UnityPlugin.Engine;

const word = @sizeOf(usize);

/// An array's length, after its header and bounds, then its items. CoreCLR's has a 4-byte length after its header.
const array_length = 3 * word;

const array_items = 4 * word;

/// A Unity object: its C# object before Unity 7, which doesn't move, else its `EntityId`.
pub const Handle = enum(u64) {
    none = 0,
    _,

    /// What a declared call gave.
    pub fn of(p: ?*anyopaque) Handle {
        return @fromBackingInt(@as(u64, @intFromPtr(p)));
    }

    /// For a C# object of Unity's, as the game's runtime has it right now.
    pub fn ofObject(at: usize) Handle {
        if (at == 0) return .none;
        const b = bindings orelse return .none;
        if (b.gen != .entity) return @fromBackingInt(@as(u64, at));
        return @fromBackingInt(@as(*const u64, @ptrFromInt(at + b.offset)).*);
    }

    /// The object `invoke` or `call` gave.
    pub fn from(got: W.ManagedValue.Value) Handle {
        return switch (got) {
            .object => |at| .ofObject(at),
            else => .none,
        };
    }

    /// As a declared call takes it, a `T` in `UnityPlugin`.
    pub fn as(h: Handle, comptime T: type) *T {
        return @ptrFromInt(@as(usize, @intCast(@backingInt(h))));
    }

    /// What Unity knows it by, never reused: its `EntityId` from Unity 7, else its instance id.
    pub fn id(h: Handle) u64 {
        const b = bindings orelse return 0;
        if (b.gen == .entity) return @backingInt(h);
        if (h == .none) return 0;
        const at: usize = @intCast(@backingInt(h));
        if (b.instance_id) |o| return readId(b, at + o);
        return idOfNative(b.memory.readPointer(at + b.offset) catch return 0);
    }

    /// Still the object known by `known`, not destroyed and not another where it was.
    pub fn stillIs(h: Handle, known: u64) bool {
        return h.isAlive() and h.id() == known;
    }

    /// Not destroyed, for one that may not be held, so before Unity 7 it checks the memory's there.
    pub fn isAlive(h: Handle) bool {
        if (h == .none) return false;
        const b = bindings orelse return false;
        if (b.gen != .entity) return (b.memory.readPointer(@as(usize, @intCast(@backingInt(h))) + b.offset) catch return false) != 0;
        if (b.exists) |exists| {
            const raw: u64 = @backingInt(h);
            return exists(&raw);
        }
        return h.object() != 0;
    }

    /// Its C# object, or 0 if it's gone. CoreCLR moves them, so `pin` it to use it for long.
    pub fn object(h: Handle) usize {
        if (h == .none) return 0;
        const b = bindings orelse return 0;
        if (b.gen != .entity) return @intCast(@backingInt(h));
        const raw: u64 = @backingInt(h);
        const got = b.find_object.?(&raw);
        // IL2CPP's is the object
        if (got == 0 or !b.coreclr) return got;
        defer b.runtime.freeGcHandle(got) catch {};
        return b.runtime.gcHandleTarget(got) catch 0;
    }

    /// Its C# class, like `UnityEngine.Camera`, or null if it's gone. Copy it to keep it.
    pub fn class(h: Handle) ?[]const u8 {
        const b = bindings orelse return null;
        const at = h.object();
        if (at == 0) return null;
        const name = b.runtime.classOf(at) catch return null;
        return name;
    }

    /// Its C# object, pinned for reading it. `at` is 0 if it's gone.
    pub fn pin(h: Handle) Pinned {
        if (h == .none) return .{};
        const b = bindings orelse return .{};
        if (b.gen != .entity) return .{ .at = @intCast(@backingInt(h)) };
        const raw: u64 = @backingInt(h);
        const got = b.find_object.?(&raw);
        // IL2CPP's is the object, which doesn't move
        if (got == 0 or !b.coreclr) return .{ .at = got };
        defer b.runtime.freeGcHandle(got) catch {};
        return pinGame(b, got);
    }

    /// Keeps its C# object alive and in place till the hold's dropped.
    pub fn hold(h: Handle) W.ManagedHold {
        const p = h.pin();
        if (p.hold.table != null or p.at == 0) return p.hold;
        const b = bindings orelse return .none;
        return b.runtime.hold(p.at) catch .none;
    }

    /// C# `method` on it, through the game's runtime, like `UnityEngine.TextAsset:get_bytes`. Unity's main thread.
    pub fn invoke(h: Handle, comptime method: []const u8, args: anytype) !W.ManagedValue.Value {
        const b = bindings orelse return error.NotFound;
        const p = h.pin();
        defer p.release();
        if (p.at == 0) return error.NotFound;
        var all: [args.len + 1]W.ManagedValue = undefined;
        all[0] = .of(.{ .object = p.at });
        inline for (args, 1..) |arg, i| all[i] = .of(arg);
        return gave(method, b.runtime.invoke(method, &all));
    }

    /// As a call of `kind` takes it.
    pub fn lower(h: Handle, kind: @FieldType(Shape, "kind")) u64 {
        return switch (kind) {
            .entity, .object => @backingInt(h),
            .native => if (h == .none) 0 else nativeOf(@intCast(@backingInt(h))),
        };
    }
};

/// An object and its id, so another where it was isn't taken for it.
pub const Object = struct {
    id: u64 = 0,
    handle: Handle = .none,

    pub fn of(h: Handle) Object {
        return .{ .id = h.id(), .handle = h };
    }

    pub fn isThere(x: Object) bool {
        return x.handle.stillIs(x.id);
    }
};

/// A class as engine calls take it: its `System.Type` before Unity 7, its type handle from it.
pub const TypeArg = enum(usize) { none = 0, _ };

pub const Generation = enum {
    /// Before Unity 6: C# objects.
    classic,

    /// Unity 6: native objects to `_Injected` calls, C# objects to C# methods.
    native,

    /// Unity 7: `EntityId`s.
    entity,
};

/// How this Unity hands objects to engine calls.
pub const Bindings = struct {
    gen: Generation,
    runtime: W.ManagedRuntime,
    memory: W.Memory,

    /// IL2CPP's compiled methods take their `MethodInfo` last.
    method_info: bool,

    /// Its arrays are laid out CoreCLR's way.
    coreclr: bool = false,

    /// In `UnityEngine.Object`: its native object's before Unity 7, its `EntityId`'s from 7.
    offset: usize,

    /// Before Unity 7: where its instance id is in `UnityEngine.Object`, or else in its native object.
    instance_id: ?usize = null,

    native_instance_id: ?usize = null,

    /// From Unity 7, by `EntityId`.
    exists: ?Declared.exists_fn = null,

    /// CoreCLR gives one of its handles on the C# object, for us to free, and IL2CPP the object.
    find_object: ?Declared.findObject_fn = null,

    /// Unity 6 and up's frees for what its calls allocate.
    free: ?Declared.free_fn = null,

    free_native: ?Declared.freeNative_fn = null,
};

/// Set once by `init`, before anything calls Unity.
var bindings: ?Bindings = null;

/// Finds how this Unity's calls take objects, through what `engine.skry` declares. `missing` says what it lacks if it fails.
pub fn init(runtime: W.ManagedRuntime, mem: W.Memory, missing: *[]const u8) !void {
    const coreclr = runtime.info().kind == .coreclr;
    var b: Bindings = if (Declared.ManagedObject.m_EntityId_place_find()) |place| .{
        .gen = .entity,
        .runtime = runtime,
        .memory = mem,
        .method_info = false,
        .coreclr = coreclr,
        .offset = place.offset,
    } else .{
        .gen = if (Declared.mainInjected_find() != null) .native else .classic,
        .runtime = runtime,
        .memory = mem,
        .method_info = runtime.info().kind == .il2cpp,
        .coreclr = coreclr,
        .offset = (Declared.ManagedObject.m_CachedPtr_place_find() orelse {
            missing.* = "UnityEngine.Object::m_CachedPtr";
            return error.MissingEngineCall;
        }).offset,
    };
    if (b.gen != .entity) {
        if (Declared.ManagedObject.m_InstanceID_place_find()) |place| b.instance_id = place.offset;
        if (Declared.nativeInstanceId_find()) |f| b.native_instance_id = @intCast(@max(f(), 0));
        if (b.instance_id == null and b.native_instance_id == null) {
            missing.* = "UnityEngine.Object::m_InstanceID";
            return error.MissingEngineCall;
        }
    }
    if (b.gen == .entity) {
        b.exists = Declared.exists_find();
        b.find_object = Declared.findObject_find() orelse {
            missing.* = "UnityEngine.Object::FindObjectFromEntityIdThreadSafe_Injected";
            return error.MissingEngineCall;
        };
    }
    if (b.gen != .classic) {
        b.free = Declared.free_find();
        b.free_native = Declared.freeNative_find();
        if (b.free == null) sdk.log.write(.debug, "No BindingsAllocator.Free, so text Unity hands over isn't freed", .{});
    }
    sdk.log.write(.debug, "Unity's engine calls take {s}", .{switch (b.gen) {
        .classic => "C# objects",
        .native => "native objects, Unity 6's, and the rest go through C#",
        .entity => "EntityIds, Unity 7's",
    }});
    bindings = b;
}

pub fn generation() ?Generation {
    return if (bindings) |b| b.gen else null;
}

/// How this Unity's calls take objects, once `init` found it.
pub fn current() ?*const Bindings {
    return if (bindings) |*b| b else null;
}

/// The native function named like `UnityEngine.Transform::get_position`, or null.
pub fn addressOf(runtime: W.ManagedRuntime, full: []const u8) ?usize {
    return runtime.address(full) catch null;
}

pub fn typeArgOf(class: []const u8) !TypeArg {
    const b = bindings orelse return error.NotFound;
    const got = if (b.gen == .entity) b.runtime.typeHandle(class) else b.runtime.typeObject(class);
    return @fromBackingInt(try got);
}

pub const MarshalledArray = Declared.MarshalledArray;

pub fn arrayData(a: MarshalledArray) ?*anyopaque {
    return itemsOf(@ptrFromInt(a.data), a.owner);
}

pub fn freeArray(a: MarshalledArray) void {
    freeOwned(@ptrFromInt(a.data), a.owner);
}

/// Unity's own memory is a `NativeOwnedMemory`, whose first field is the data.
fn itemsOf(data: ?*anyopaque, owner: i32) ?*anyopaque {
    const at = data orelse return null;
    if (owner != native_owned) return at;
    return @as(*const ?*anyopaque, @ptrCast(@alignCast(at))).*;
}

/// `MarshalledArray`'s owners, and ours for what needs no freeing.
const temp_allocated = 1;

const temp_allocated_cleanup = 2;
const native_owned = 4;
const not_owned = -1;

pub fn freeOwned(data: ?*const anyopaque, owner: i32) void {
    const at = data orelse return;
    const b = bindings orelse return;
    switch (owner) {
        temp_allocated, temp_allocated_cleanup => if (b.free) |f| f(at),
        native_owned => if (b.free_native) |f| f(at),
        else => {},
    }
}

/// Text an engine call gave back. `deinit` it once it's read.
pub const Text = extern struct {
    chars: ?[*]const u16 = null,
    len: i32 = 0,
    owner: i32 = not_owned,

    /// A C# string: its header, its length, then UTF-16.
    pub fn ofString(at: usize) Text {
        if (at == 0) return .{};
        const len: *align(1) const i32 = @ptrFromInt(at + 2 * word);
        return .{ .chars = @ptrFromInt(at + 2 * word + 4), .len = len.* };
    }

    /// As UTF-8, in `a`.
    pub fn read(t: Text, a: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        const chars: [*]const u16 = @ptrCast(@alignCast(itemsOf(@constCast(t.chars), t.owner) orelse return ""));
        return std.unicode.wtf16LeToWtf8Alloc(a, chars[0..@intCast(@max(t.len, 0))]);
    }

    /// As UTF-8, in place of what `out` had, which only grows.
    pub fn readInto(t: Text, a: std.mem.Allocator, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        out.clearRetainingCapacity();
        const chars: [*]const u16 = @ptrCast(@alignCast(itemsOf(@constCast(t.chars), t.owner) orelse return));
        const wide = chars[0..@intCast(@max(t.len, 0))];
        try out.ensureTotalCapacity(a, 3 * wide.len);
        out.items.len = std.unicode.wtf16LeToWtf8(out.allocatedSlice(), wide);
    }

    pub fn deinit(t: Text) void {
        freeOwned(t.chars, t.owner);
    }
};

/// Objects or plain values an engine call gave back. `deinit` it once it's read.
pub const List = extern struct {
    kind: Kind = .none,
    owner: i32 = not_owned,
    at: usize = 0,
    len: i32 = 0,

    pub const Kind = enum(u32) {
        none,

        /// A C# array of objects, which the stack keeps till they're held.
        objects,

        /// `EntityId`s Unity allocated.
        ids,

        /// One of the game's GC handles on a C# array of objects.
        game_array,
    };

    /// Each added to `out`, with nulls as `none` if `nulls`, or else left out.
    pub fn read(l: List, a: std.mem.Allocator, out: *std.ArrayList(Handle), nulls: bool) error{OutOfMemory}!void {
        switch (l.kind) {
            .none => {},
            .objects => {
                const b = bindings orelse return;
                // From Unity 7, IL2CPP's, whose objects have their ids
                try readArray(l.at, if (b.gen == .entity) b.offset else null, a, out, nulls);
            },
            .ids => {
                const ids: [*]const u64 = @ptrCast(@alignCast(itemsOf(@ptrFromInt(l.at), l.owner) orelse return));
                const n: usize = @intCast(@max(l.len, 0));
                try out.ensureUnusedCapacity(a, n);
                for (ids[0..n]) |id| if (id != 0 or nulls) out.appendAssumeCapacity(@fromBackingInt(id));
            },
            .game_array => {
                const b = bindings orelse return;
                const array = pinGame(b, l.at);
                defer array.release();
                try readArray(array.at, b.offset, a, out, nulls);
            },
        }
    }

    /// Plain values of `size` bytes each, in place of what `out` had.
    pub fn readValues(l: List, a: std.mem.Allocator, size: usize, out: *std.ArrayList(u8)) error{OutOfMemory}!void {
        out.clearRetainingCapacity();
        switch (l.kind) {
            .none => {},
            .objects => try out.appendSlice(a, arrayBytes(l.at, size)),
            .ids => {
                const data: [*]const u8 = @ptrCast(itemsOf(@ptrFromInt(l.at), l.owner) orelse return);
                try out.appendSlice(a, data[0 .. @as(usize, @intCast(@max(l.len, 0))) * size]);
            },
            .game_array => {
                const b = bindings orelse return;
                const array = pinGame(b, l.at);
                defer array.release();
                try out.appendSlice(a, arrayBytes(array.at, size));
            },
        }
    }

    /// A C# array Unity's just made, read plainly. `id` is where each item keeps its `EntityId`.
    fn readArray(array: usize, id: ?usize, a: std.mem.Allocator, out: *std.ArrayList(Handle), nulls: bool) error{OutOfMemory}!void {
        const items = arrayItems(array);
        try out.ensureUnusedCapacity(a, items.len);
        for (items) |item| {
            const h: Handle = if (item == 0) .none else if (id) |o| @fromBackingInt(@as(*const u64, @ptrFromInt(item + o)).*) else @fromBackingInt(@as(u64, item));
            if (h != .none or nulls) out.appendAssumeCapacity(h);
        }
    }

    pub fn deinit(l: List) void {
        switch (l.kind) {
            .ids => freeOwned(@ptrFromInt(l.at), l.owner),
            .game_array => if (bindings) |b| if (l.at != 0) b.runtime.freeGcHandle(l.at) catch {},
            else => {},
        }
    }
};

/// A C# array's items, laid out the runtime's way, before anything can collect or move it.
pub fn arrayItems(array: usize) []align(1) const usize {
    return arrayOf(usize, array);
}

/// A C# array's items as bytes, each `size` long, before anything can collect or move it.
fn arrayBytes(array: usize, size: usize) []const u8 {
    const len = arrayLen(array);
    return if (len == 0) &.{} else @as([*]const u8, @ptrFromInt(itemsAt(array)))[0 .. len * size];
}

/// A C# array of plain values, like a `byte[]`, before anything can collect or move it.
pub fn arrayOf(comptime T: type, array: usize) []align(1) const T {
    const len = arrayLen(array);
    return if (len == 0) &.{} else @as([*]align(1) const T, @ptrFromInt(itemsAt(array)))[0..len];
}

/// How many items a C# array has.
pub fn arrayLen(array: usize) usize {
    if (array == 0) return 0;
    const b = bindings orelse return 0;
    return if (b.coreclr) @as(*const u32, @ptrFromInt(array + word)).* else @as(*const usize, @ptrFromInt(array + array_length)).*;
}

fn itemsAt(array: usize) usize {
    return array + @as(usize, if (bindings.?.coreclr) 2 * word else array_items);
}

/// A C# object that can't move till `release`d.
pub const Pinned = struct {
    at: usize = 0,

    /// Only CoreCLR's move, so only they're held.
    hold: W.ManagedHold = .none,

    pub fn release(p: Pinned) void {
        p.hold.drop();
    }
};

/// What one of the game's GC handles holds, pinned.
fn pinGame(b: Bindings, gc: usize) Pinned {
    if (gc == 0) return .{};
    if (!b.coreclr) return .{ .at = b.runtime.gcHandleTarget(gc) catch 0 };
    const held = b.runtime.holdGcHandle(gc) catch return .{};
    const at = held.address();
    if (at == 0) {
        held.drop();
        return .{};
    }
    return .{ .at = at, .hold = held };
}

/// The id of a native object, as Unity 6's `_Injected` calls take them. 0 if it can't be read.
pub fn idOfNative(native: usize) u64 {
    const b = bindings orelse return 0;
    const o = b.native_instance_id orelse return 0;
    if (native == 0) return 0;
    return readId(b, native + o);
}

fn readId(b: Bindings, at: usize) u64 {
    const id = b.memory.readI32(at) catch return 0;
    return @as(u32, @bitCast(id));
}

fn nativeOf(object: usize) usize {
    const b = bindings orelse return 0;
    return @as(*const usize, @ptrFromInt(object + b.offset)).*;
}

/// The compiled C# method `class:name` that takes `n` arguments, `this` first for an instance method.
pub fn methodOf(runtime: W.ManagedRuntime, class: []const u8, name: []const u8, n: usize) ?usize {
    const signature = signature: {
        const methods = runtime.methods(class) catch return null;
        for (methods) |m| {
            if (!std.mem.eql(u8, m.name.slice(), name)) continue;
            const params = m.params.slice();
            if (!(m.isStatic and params.len == n) and !(!m.isStatic and n > 0 and params.len == n - 1)) continue;
            var text: std.ArrayList(u8) = .empty;
            errdefer text.deinit(sdk.allocator);
            text.print(sdk.allocator, "{s}:{s}(", .{ class, name }) catch return null;
            for (params, 0..) |p, i| {
                if (i > 0) text.appendSlice(sdk.allocator, ", ") catch return null;
                text.appendSlice(sdk.allocator, p.type.slice()) catch return null;
            }
            text.append(sdk.allocator, ')') catch return null;
            break :signature text.toOwnedSlice(sdk.allocator) catch return null;
        }
        return null;
    };
    defer sdk.allocator.free(signature);
    return runtime.entry(signature) catch null;
}

/// Whether `class::name` takes a byte Unity sets on an exception. Null without metadata.
pub fn takesPending(runtime: W.ManagedRuntime, class: []const u8, name: []const u8) ?bool {
    const methods = runtime.methods(class) catch return null;
    for (methods) |m| {
        if (!std.mem.eql(u8, m.name.slice(), name)) continue;
        for (m.params.slice()) |p| if (std.mem.eql(u8, p.type.slice(), "System.Byte*")) return true;
        return false;
    }
    return null;
}

/// Where a Unity 7 call's extras go, from its metadata.
pub const Layout = struct {
    pending: ?usize,
    drop: bool,
    back: Back,
};

/// How a Unity 7 call hands back a list.
pub const Back = enum {
    /// In a last `ref` parameter.
    ref,

    /// A GC handle on a C# array, CoreCLR's.
    handle,

    /// The C# array itself, IL2CPP's.
    array,
};

/// How the Unity 7 call `class::name` lays out a call with `n` arguments that gives back `out`, from its metadata.
pub fn layoutAt(runtime: W.ManagedRuntime, class: []const u8, name: []const u8, n: usize, out: Out) ?Layout {
    const methods = runtime.methods(class) catch return null;
    for (methods) |m| {
        if (!std.mem.eql(u8, m.name.slice(), name) or !m.isStatic) continue;
        const params = m.params.slice();
        var l: Layout = .{ .pending = null, .drop = false, .back = .ref };
        for (params, 0..) |p, i| if (std.mem.eql(u8, p.type.slice(), "System.Byte*")) {
            l.pending = i;
        };
        const void_return = std.mem.eql(u8, m.type.slice(), "System.Void");
        // CoreCLR's give a GC handle, and IL2CPP's give the array itself
        if (out == .list and !void_return) l.back = if (std.mem.eql(u8, m.type.slice(), "System.IntPtr")) .handle else .array;
        // What it gives back goes in a last `ref` parameter, unless it's a GC handle
        const ret: usize = @intFromBool(out != .plain and void_return);
        const inputs = params.len -| (@intFromBool(l.pending != null) + ret);
        if (inputs + 1 == n and out == .list) l.drop = true else if (inputs != n) continue;
        if (l.pending) |at| if (at > inputs) continue;
        return l;
    }
    return null;
}

/// How an adapter hands over its arguments and gets back what it gives.
pub const Shape = struct {
    kind: enum { object, native, entity },

    /// IL2CPP's compiled C# methods take their `MethodInfo` last.
    info: bool = false,

    /// Unity 7's: where `has_pending_exception` goes among the arguments.
    pending: ?usize = null,

    /// Unity 7's: the call doesn't take `F`'s last argument.
    drop: bool = false,

    /// Unity 7's: how a list comes back.
    back: Back = .ref,

    /// Unity 7's without metadata, so whether it threw can't be told.
    unsure: bool = false,
};

/// What a call gives back: a plain value, or one the adapter makes.
pub const Out = enum { plain, handle, text, list };

/// A static C# `method`, through the game's runtime. Unity's main thread.
pub fn call(comptime method: []const u8, args: anytype) !W.ManagedValue.Value {
    const b = bindings orelse return error.NotFound;
    var all: [args.len]W.ManagedValue = undefined;
    inline for (args, 0..) |arg, i| all[i] = .of(arg);
    return gave(method, b.runtime.invoke(method, &all));
}

/// What a call gave, or why it failed, said with its name.
fn gave(method: []const u8, got: anytype) !W.ManagedValue.Value {
    const r = sdk.api.runtime();
    const value = got catch |err| return rt.explain(r, err, "{s} failed: {s}", .{ method, sdk.log.explain(err) });
    return value.get() orelse rt.explain(r, error.Unreadable, "{s} gave nothing", .{method});
}

/// `UnityEngine.Texture2D` as `Texture2D`.
pub fn shortName(full: []const u8) []const u8 {
    return full[if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| dot + 1 else 0..];
}

var threw_said: bool = false;

pub fn threwIn(what: []const u8) void {
    if (!@atomicRmw(bool, &threw_said, .Xchg, true, .monotonic)) sdk.log.write(.debug, "Unity's {s} threw, so it gave nothing back. Only the first's said", .{what});
}
