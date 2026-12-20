//! Finds what plugins declare with `Unreal.Unreal` and `Unreal.UnrealOffset`, from the reflection.

const std = @import("std");
const log = @import("log.zig");
const memory = @import("memory.zig");
const Loop = @import("Loop.zig");
const Reflection = @import("Reflection.zig");
const Strings = @import("Strings.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unreal").Unreal;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const gpa = memory.allocator;
const io = @import("io.zig").io;
const P = @import("Mem.zig").ptr_size;

const Finding = @This();

api: W.Api = .none,
calls: Calls = .{},
offsets: Offsets = .{},

/// Set once, when the reflection's found.
found: ?*const Reflection = null,

/// What was made for each plugin, under `lock`.
made: std.ArrayList(*Made) = .empty,

offsets_made: std.ArrayList(*Offset) = .empty,

/// Every class by name and path, under `lock`.
classes: Classes = .{},

/// What calls give back as strings and slices, till the next. Game thread only.
answers: std.heap.ArenaAllocator = .init(gpa),

lock: std.Io.Mutex = .init,

/// Before the reflection's found, so declarations wait for it.
pub fn start(f: *Finding, given: W.Api) void {
    f.api = given;
    const plugins = given.plugins();
    f.calls.held = plugins.locate(.from("Unreal.Unreal"), .from(&f.calls));
    f.offsets.held = plugins.locate(.from("Unreal.UnrealOffset"), .from(&f.offsets));
    if (f.calls.held.table == null or f.offsets.held.table == null) log.write(.err, "Can't find what plugins declare with Unreal's attributes", .{});
}

/// Declarations are looked for from now on.
pub fn ready(f: *Finding, ue: *const Reflection) void {
    @atomicStore(?*const Reflection, &f.found, ue, .release);
}

pub fn stop(f: *Finding) void {
    for ([_]*Skry.Owned{ &f.calls.held, &f.offsets.held }) |h| {
        if (h.table != null) h.drop();
        h.* = .none;
    }
    @atomicStore(?*const Reflection, &f.found, null, .release);
    for (f.made.items) |m| m.destroy();
    f.made.clearAndFree(gpa);
    for (f.offsets_made.items) |o| o.destroy();
    f.offsets_made.clearAndFree(gpa);
    f.classes.deinit();
    _ = f.answers.reset(.free_all);
}

/// `Unreal.Unreal`'s finder.
const Calls = struct {
    held: Skry.Owned = .none,

    pub fn locate(c: *Calls, found: W.Located, where: *const anyopaque) skry.Opt(usize) {
        const f: *Finding = @fieldParentPtr("calls", c);
        const ue = @atomicLoad(?*const Reflection, &f.found, .acquire) orelse return .none;
        const scheme: *const U.Unreal = @ptrCast(@alignCast(where));
        return f.function(ue, found, scheme.functions.slice());
    }

    pub fn forget(c: *Calls, plugin: skry.String) void {
        const f: *Finding = @fieldParentPtr("calls", c);
        f.forgetIn(Made, &f.made, plugin.slice());
    }
};

/// `Unreal.UnrealOffset`'s finder.
const Offsets = struct {
    held: Skry.Owned = .none,

    pub fn locate(o: *Offsets, found: W.Located, where: *const anyopaque) skry.Opt(usize) {
        const f: *Finding = @fieldParentPtr("offsets", o);
        const ue = @atomicLoad(?*const Reflection, &f.found, .acquire) orelse return .none;
        const scheme: *const U.UnrealOffset = @ptrCast(@alignCast(where));
        return f.offset(ue, found, scheme.properties.slice());
    }

    pub fn forget(o: *Offsets, plugin: skry.String) void {
        const f: *Finding = @fieldParentPtr("offsets", o);
        f.forgetIn(Offset, &f.offsets_made, plugin.slice());
    }
};

fn forgetIn(f: *Finding, comptime T: type, list: *std.ArrayList(*T), plugin: []const u8) void {
    var going: std.ArrayList(*T) = .empty;
    defer going.deinit(gpa);
    {
        f.lock.lockUncancelable(io);
        defer f.lock.unlock(io);
        var i: usize = 0;
        while (i < list.items.len) {
            const m = list.items[i];
            if (!std.mem.eql(u8, m.user, plugin)) {
                i += 1;
                continue;
            }
            _ = list.swapRemove(i);
            going.append(gpa, m) catch m.destroy();
        }
    }
    for (going.items) |m| m.destroy();
}

/// `Class:Name`, split.
const Named = struct { class: []const u8, member: []const u8 };

fn split(decl: []const u8, full: []const u8) ?Named {
    const at = std.mem.indexOfScalar(u8, full, ':') orelse {
        log.write(.err, "{s}: {s} isn't named like Actor:RootComponent", .{ decl, full });
        return null;
    };
    return .{ .class = full[0..at], .member = full[at + 1 ..] };
}

/// The class or struct named `name`, like `Actor` or `/Script/Engine.Actor`.
fn classOf(f: *Finding, ue: *const Reflection, name: []const u8) ?usize {
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    var buf: [Reflection.Names.text_most * 2 + 1]u8 = undefined;
    if (name.len > buf.len) return null;
    const lower = buf[0..name.len];
    std.ascii.lowerString(lower, name);
    // Listed again only when missing or freed, as listing names every object
    if (f.classes.all.get(lower)) |obj| if (ue.isClass(obj) or ue.isScriptStruct(obj)) return obj;
    const count = ue.objects.count();
    if (f.classes.at == count) return null;
    f.classes.index(ue, count) catch {
        log.write(.err, "Out of memory to list Unreal's classes", .{});
        return null;
    };
    return f.classes.all.get(lower);
}

/// Classes and structs by name and by package and name, lower case.
const Classes = struct {
    all: std.StringHashMapUnmanaged(usize) = .empty,
    names: std.heap.ArenaAllocator = .init(gpa),

    /// The object count it was made at.
    at: usize = std.math.maxInt(usize),

    fn index(c: *Classes, ue: *const Reflection, count: usize) error{OutOfMemory}!void {
        c.deinit();
        c.at = count;
        const a = c.names.allocator();
        var buf: [Reflection.Names.text_most]u8 = undefined;
        var package: [Reflection.Names.text_most]u8 = undefined;
        for (0..count) |i| {
            const obj = ue.objects.get(i) orelse continue;
            if (!ue.isClass(obj) and !ue.isScriptStruct(obj)) continue;
            const name = ue.nameOf(obj, &buf) orelse continue;
            const bare = try std.ascii.allocLowerString(a, name);
            const entry = try c.all.getOrPut(gpa, bare);
            if (!entry.found_existing) entry.value_ptr.* = obj;
            const outer = ue.outerOf(obj) orelse continue;
            const path = ue.nameOf(outer, &package) orelse continue;
            const full = try std.fmt.allocPrint(a, "{s}.{s}", .{ path, name });
            for (full) |*ch| ch.* = std.ascii.toLower(ch.*);
            try c.all.put(gpa, full, obj);
        }
    }

    fn deinit(c: *Classes) void {
        c.all.clearAndFree(gpa);
        _ = c.names.reset(.free_all);
        c.at = std.math.maxInt(usize);
    }
};

/// A property's offset, or a bool's byte and mask, for its static.
const Offset = struct {
    user: []const u8,

    /// A `u32` static reads only its offset.
    value: U.UnrealBit,

    fn destroy(o: *Offset) void {
        gpa.free(o.user);
        gpa.destroy(o);
    }
};

fn offset(f: *Finding, ue: *const Reflection, found: W.Located, names: []const skry.String) skry.Opt(usize) {
    const decl = found.decl.slice();
    const r = found.result;
    const bit = r.holds == .structure and r.size == @sizeOf(U.UnrealBit) and std.mem.endsWith(u8, r.type.slice(), "UnrealBit");
    if (!bit and (r.size != 4 or (r.holds != .unsigned and r.holds != .signed))) {
        log.write(.err, "{s}: an UnrealOffset is a u32 or an UnrealBit, not a {s}", .{ decl, r.type.slice() });
        return .from(@as(usize, 0));
    }
    const value = (firstOf(U.UnrealBit, f, ue, decl, names, bit, offsetIn) orelse return .none) orelse return .from(@as(usize, 0));
    const o = gpa.create(Offset) catch return .from(@as(usize, 0));
    o.* = .{ .user = gpa.dupe(u8, found.plugin.slice()) catch {
        gpa.destroy(o);
        return .from(@as(usize, 0));
    }, .value = value };
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    f.offsets_made.append(gpa, o) catch {
        o.destroy();
        return .from(@as(usize, 0));
    };
    return .from(@intFromPtr(&o.value));
}

/// What one name finds: the thing, nothing yet, or nothing.
fn Lookup(comptime T: type) type {
    return union(enum) { found: T, later, missing };
}

/// The first of `names` found, null to look again later.
fn firstOf(comptime T: type, f: *Finding, ue: *const Reflection, decl: []const u8, names: []const skry.String, context: anytype, comptime look: anytype) ??T {
    var later = false;
    for (names) |n| switch (look(f, ue, decl, n.slice(), context, false)) {
        .found => |x| return x,
        .later => later = true,
        .missing => {},
    };
    if (later) return null;
    if (names.len == 0) log.write(.err, "{s}: no names given", .{decl});
    for (names) |n| _ = look(f, ue, decl, n.slice(), context, true);
    return @as(?T, null);
}

fn offsetIn(f: *Finding, ue: *const Reflection, decl: []const u8, full: []const u8, bit: bool, say: bool) Lookup(U.UnrealBit) {
    const named = split(decl, full) orelse return .missing;
    const class = f.classOf(ue, named.class) orelse return .later;
    // A function's param is `Class:Function:Param`
    const param = std.mem.indexOfScalar(u8, named.member, ':');
    const holder = if (param) |i| ue.functionNamed(class, named.member[0..i]) orelse {
        if (say) log.write(.debug, "{s}: {s} has no function {s}", .{ decl, named.class, named.member[0..i] });
        return .missing;
    } else class;
    const member = if (param) |i| named.member[i + 1 ..] else named.member;
    if (bit) {
        const b = ue.bitOf(holder, member) orelse {
            if (say) log.write(.debug, "{s}: {s} has no bool property {s}", .{ decl, named.class, named.member });
            return .missing;
        };
        return .{ .found = .{ .offset = @intCast(b.offset), .mask = b.mask } };
    }
    const at = ue.offsetOf(holder, member) orelse {
        if (say) log.write(.debug, "{s}: {s} has no property {s}", .{ decl, named.class, named.member });
        return .missing;
    };
    return .{ .found = .{ .offset = @intCast(at), .mask = 0 } };
}

/// Where a declared argument goes in the params.
const Arg = struct {
    at: u32,
    size: u32,

    /// An object, checked to be live.
    object: bool,

    /// Declared in doubles, for the engine's floats.
    narrow: bool = false,

    /// An out or ref param, copied from and back to a pointer.
    through: bool = false,

    /// Declared a string, for an `FString`, `FName` or `FText`.
    text: ?Strings.Kind = null,

    /// Declared a slice, for a `TArray`.
    list: bool = false,

    /// The string's `FString`, reused.
    units: std.ArrayList(u16) = .empty,

    /// To an `FName` or `FText`.
    convert: ?Strings.Convert = null,

    fn deinit(a: *Arg) void {
        a.units.deinit(gpa);
        if (a.convert) |*c| c.deinit();
    }
};

/// Bytes of the params that are the engine's between calls, never cleared.
const EngineSpan = struct { at: u32, size: u32 };

/// What a call gives back.
const Result = struct {
    /// Where `ReturnValue` is in the params, if there is one.
    from: ?u32 = null,

    size: u32 = 0,

    /// Declared in doubles, for the engine's floats.
    narrow: bool = false,

    /// Where the error goes, for an `UnrealError` union.
    code_at: ?u32 = null,

    /// Bytes the declared result takes.
    whole: u32 = 0,

    /// What `ReturnValue` holds as text, if it's text.
    text: ?Strings.Kind = null,

    /// Its item size, if it's a `TArray`.
    stride: ?u32 = null,

    /// Its memory's the engine's.
    allocates: bool = false,

    /// Declared a string or slice, copied for the caller.
    converts: bool = false,

    /// From an `FText`.
    convert: ?Strings.Convert = null,
};

/// One declaration's call, made for a plugin.
const Made = struct {
    finding: *Finding,
    user: []const u8,
    decl: []const u8,
    stub: W.CallStub = .none,
    function: usize,

    /// The class default object for a static one, or 0.
    default: usize,

    ue: *const Reflection,

    /// The declared ones, `this` left out.
    args: []Arg,

    result: Result,

    /// Sorted by where they are.
    engine_spans: []EngineSpan,

    /// The params, reused for each call. Game thread only.
    params: []align(16) u8,

    /// Whether a failure's been logged, so it's said once.
    said: bool = false,

    fn destroy(m: *Made) void {
        if (m.stub.table != null) m.stub.drop();
        gpa.free(m.params);
        for (m.args) |*a| a.deinit();
        gpa.free(m.args);
        gpa.free(m.engine_spans);
        if (m.result.convert) |*c| c.deinit();
        gpa.free(m.decl);
        gpa.free(m.user);
        gpa.destroy(m);
    }
};

fn function(f: *Finding, ue: *const Reflection, found: W.Located, names: []const skry.String) skry.Opt(usize) {
    const decl = found.decl.slice();
    const got = (firstOf(Function, f, ue, decl, names, {}, functionIn) orelse return .none) orelse return .from(@as(usize, 0));
    const at = f.make(ue, found, got.func, got.class) catch |err| {
        log.write(.err, "{s}: can't call {s}: {t}", .{ decl, got.name, err });
        return .from(@as(usize, 0));
    };
    return .from(at);
}

const Function = struct { func: usize, class: usize, name: []const u8 };

fn functionIn(f: *Finding, ue: *const Reflection, decl: []const u8, full: []const u8, _: void, say: bool) Lookup(Function) {
    const named = split(decl, full) orelse return .missing;
    const class = f.classOf(ue, named.class) orelse return .later;
    const func = ue.functionNamed(class, named.member) orelse {
        if (say) log.write(.debug, "{s}: {s} has no function {s}", .{ decl, named.class, named.member });
        return .missing;
    };
    return .{ .found = .{ .func = func, .class = class, .name = full } };
}

const MakeError = error{ OutOfMemory, Mismatch, Unreadable, NoDefault } || W.TypeError.Error;

fn make(f: *Finding, ue: *const Reflection, found: W.Located, func: usize, class: usize) MakeError!usize {
    const decl = found.decl.slice();
    var declared = found.params.slice();
    const instance = declared.len > 0 and std.mem.eql(u8, declared[0].name.slice(), "this");
    if (instance) declared = declared[1..];

    const flags_at = ue.functionFlagsOffset() orelse return error.Unreadable;
    const count = ue.mem.read(u8, func + flags_at + 4) orelse return error.Unreadable;
    const size: usize = @intCast(@max(ue.structSize(func) orelse return error.Unreadable, 0));

    var args: std.ArrayList(Arg) = .empty;
    defer {
        for (args.items) |*a| a.deinit();
        args.deinit(gpa);
    }
    var engine_spans: std.ArrayList(EngineSpan) = .empty;
    defer engine_spans.deinit(gpa);
    var result: Result = .{ .whole = found.result.size };
    defer if (result.convert) |*c| c.deinit();
    var buf: [Reflection.Names.text_most]u8 = undefined;
    var kind_buf: [Reflection.Names.text_most]u8 = undefined;
    var field = ue.firstField(func);
    var n: usize = 0;
    // Params come first, then a Blueprint's locals
    while (field) |fld| : (field = ue.nextField(fld)) {
        if (n == count) break;
        n += 1;
        const p = ue.property(fld) orelse return error.Unreadable;
        if (p.offset < 0 or p.size < 0) return error.Unreadable;
        const total: u32 = @intCast(p.size * @max(p.count, 1));
        const kind = ue.fieldKind(fld, &kind_buf) orelse "";
        const engines = Strings.allocates(kind);
        if (std.mem.eql(u8, ue.fieldName(fld, &buf) orelse "", "ReturnValue")) {
            result.from = @intCast(p.offset);
            result.size = total;
            result.text = Strings.kindOf(kind);
            result.allocates = engines;
            if (std.mem.eql(u8, kind, "ArrayProperty")) result.stride = innerSize(ue, fld);
            continue;
        }
        const i = args.items.len;
        const by_ref = p.flags & Reflection.Property.parm != 0 and p.flags & Reflection.Property.out_parm != 0;
        const out_only = by_ref and p.flags & Reflection.Property.const_parm == 0;
        if (by_ref and i < declared.len and isPointer(declared[i])) {
            if (engines) {
                log.write(.err, "{s}: {s} can't go through a pointer, as its memory's the engine's", .{ decl, ue.fieldName(fld, &buf) orelse "?" });
                return error.Mismatch;
            }
            try args.append(gpa, .{ .at = @intCast(p.offset), .size = total, .object = false, .through = true, .narrow = !ue.layout.doubles and isDoubles(declared[i].type.slice()) });
            continue;
        }
        if (!out_only and i < declared.len and isString(declared[i])) {
            const text = Strings.kindOf(kind) orelse {
                log.write(.err, "{s}: {s} is a {s} in Unreal, not a string", .{ decl, ue.fieldName(fld, &buf) orelse "?", kind });
                return error.Mismatch;
            };
            var a: Arg = .{ .at = @intCast(p.offset), .size = total, .object = false, .text = text };
            if (text != .string) a.convert = try f.converter(ue, if (text == .name) "KismetStringLibrary" else "KismetTextLibrary", if (text == .name) "Conv_StringToName" else "Conv_StringToText");
            try args.append(gpa, a);
            continue;
        }
        if (!out_only and i < declared.len and isSlice(declared[i])) {
            const stride = if (std.mem.eql(u8, kind, "ArrayProperty")) innerSize(ue, fld) else null;
            const want = if (declared[i].items.get()) |x| x.stride else 0;
            if (stride == null or stride.? != want) {
                log.write(.err, "{s}: {s} is a {s} in Unreal, not an array of {d}-byte items", .{ decl, ue.fieldName(fld, &buf) orelse "?", kind, want });
                return error.Mismatch;
            }
            try args.append(gpa, .{ .at = @intCast(p.offset), .size = total, .object = false, .list = true });
            continue;
        }
        const fits = i < declared.len and (declared[i].size == total or narrows(ue, declared[i], total));
        // Params left out stay zero, or the engine's if it allocates them
        if (out_only and !fits) {
            if (engines) try engine_spans.append(gpa, .{ .at = @intCast(p.offset), .size = total });
            continue;
        }
        if (i == declared.len) continue;
        const d = declared[i];
        if (!fits) {
            log.write(.err, "{s}: {s} is {d} bytes in Unreal, not {d} as declared", .{ decl, ue.fieldName(fld, &buf) orelse "?", total, d.size });
            return error.Mismatch;
        }
        try args.append(gpa, .{ .at = @intCast(p.offset), .size = total, .object = isObject(d), .narrow = d.size != total });
    }
    if (args.items.len != declared.len) {
        log.write(.err, "{s} takes {d}, not {d} as declared", .{ decl, args.items.len, declared.len });
        return error.Mismatch;
    }
    try checkResult(ue, decl, found.result, &result);
    if (result.converts and result.text == .text) result.convert = try f.converter(ue, "KismetTextLibrary", "Conv_TextToString");
    // The engine frees its result on the next call, unless the caller holds it
    if (result.from) |at| if (result.allocates and (result.converts or found.result.size == 0 or std.mem.eql(u8, found.result.type.slice(), "void")))
        try engine_spans.append(gpa, .{ .at = at, .size = result.size });
    std.mem.sort(EngineSpan, engine_spans.items, {}, struct {
        fn less(_: void, a: EngineSpan, b: EngineSpan) bool {
            return a.at < b.at;
        }
    }.less);

    const default = if (instance) 0 else ue.defaultOf(class) orelse return error.NoDefault;
    const m = try gpa.create(Made);
    m.* = .{ .finding = f, .user = "", .decl = "", .function = func, .default = default, .ue = ue, .args = &.{}, .result = result, .engine_spans = &.{}, .params = &.{} };
    result.convert = null;
    errdefer m.destroy();
    m.user = try gpa.dupe(u8, found.plugin.slice());
    m.decl = try gpa.dupe(u8, decl);
    m.args = try args.toOwnedSlice(gpa);
    m.engine_spans = try engine_spans.toOwnedSlice(gpa);
    m.params = try gpa.alignedAlloc(u8, .@"16", @max(size, 1));
    @memset(m.params, 0);
    m.stub = try f.api.types().stub(found.plugin, found.decl, .init(m, call)).get();
    f.lock.lockUncancelable(io);
    defer f.lock.unlock(io);
    try f.made.append(gpa, m);
    return m.stub.address();
}

/// `class`'s function `name` from one value to another, like `Conv_StringToName`.
fn converter(f: *Finding, ue: *const Reflection, class: []const u8, name: []const u8) MakeError!Strings.Convert {
    const c = f.classOf(ue, class) orelse return error.Unreadable;
    return Strings.Convert.init(ue, c, name);
}

/// An `ArrayProperty`'s item size, from its inner property.
fn innerSize(ue: *const Reflection, field: usize) ?u32 {
    const inner = ue.mem.ptr(field + ue.layout.property_end) orelse return null;
    const p = ue.property(inner) orelse return null;
    return if (p.size > 0) @intCast(p.size) else null;
}

fn isString(p: W.TypeParam) bool {
    return std.mem.eql(u8, p.type.slice(), "string");
}

fn isSlice(p: W.TypeParam) bool {
    return std.mem.startsWith(u8, p.type.slice(), "[]");
}

fn isObject(p: W.TypeParam) bool {
    return isPointer(p) and p.holds == .other;
}

fn isPointer(p: W.TypeParam) bool {
    const t = p.type.slice();
    return std.mem.startsWith(u8, t, "*") or std.mem.startsWith(u8, t, "?*");
}

/// The declared result against `ReturnValue`, and where an error goes.
fn checkResult(ue: *const Reflection, decl: []const u8, declared: W.TypeParam, r: *Result) MakeError!void {
    const t = declared.type.slice();
    const payload = unionPayload(t);
    const gives = r.from != null;
    const shape = payload orelse t;
    r.narrow = gives and !ue.layout.doubles and isDoubles(shape);
    if (gives and std.mem.eql(u8, shape, "string")) {
        if (r.text == null) return mismatch(decl, declared, r);
        r.converts = true;
    } else if (gives and std.mem.startsWith(u8, shape, "[]")) {
        const want = if (declared.items.get()) |x| x.stride else r.stride orelse 0;
        if (r.stride == null or r.stride.? != want) return mismatch(decl, declared, r);
        r.converts = true;
    }
    const value = if (r.converts) 2 * P else if (r.narrow) 2 * r.size else r.size;
    if (payload) |rest| {
        const void_payload = std.mem.eql(u8, rest, "void");
        if (void_payload == gives) return mismatch(decl, declared, r);
        // The value, then the error code at its alignment, then padding to the value's
        const code_at = std.mem.alignForward(u32, if (gives) value else 0, 4);
        if (declared.size < code_at + 4 or declared.size > std.mem.alignForward(u32, code_at + 4, 16)) return mismatch(decl, declared, r);
        r.code_at = code_at;
        return;
    }
    if (std.mem.eql(u8, t, "void")) {
        if (gives) return mismatch(decl, declared, r);
        return;
    }
    if (!gives or declared.size != value) return mismatch(decl, declared, r);
}

/// Declared in doubles where the engine has floats, like UE4's vectors.
fn narrows(ue: *const Reflection, d: W.TypeParam, total: u32) bool {
    return !ue.layout.doubles and d.size == 2 * total and isDoubles(d.type.slice());
}

/// Unreal's maths, which UE5 has in doubles and UE4 in floats.
fn isDoubles(t: []const u8) bool {
    for ([_][]const u8{ "Math.Vec2d", "Math.Vec3d", "Math.Vec4d", "Math.Quatd", "Unreal.Rotator", "Unreal.Transform" }) |name| {
        if (std.mem.endsWith(u8, t, name)) return true;
    }
    return false;
}

test isDoubles {
    try std.testing.expect(isDoubles("Wraith.Math.Vec3d") and isDoubles("Unreal.Transform"));
    try std.testing.expect(!isDoubles("Wraith.Math.Vec3f") and !isDoubles("u64"));
}

/// What `Unreal.UnrealError!T` holds, or null if it's no such union.
fn unionPayload(t: []const u8) ?[]const u8 {
    const bang = std.mem.indexOfScalar(u8, t, '!') orelse return null;
    if (!std.mem.eql(u8, t[0..bang], "Unreal.UnrealError")) return null;
    return t[bang + 1 ..];
}

test "an UnrealError union's payload" {
    try std.testing.expectEqualStrings("i64", unionPayload("Unreal.UnrealError!i64").?);
    try std.testing.expectEqual(null, unionPayload("i64"));
}

fn mismatch(decl: []const u8, declared: W.TypeParam, r: *const Result) MakeError {
    const t = declared.type.slice();
    if (r.from == null) log.write(.err, "{s} gives nothing in Unreal, not {s}", .{ decl, t }) else log.write(.err, "{s} gives {d} bytes in Unreal, not {s} ({d} bytes)", .{ decl, r.size, t, declared.size });
    return error.Mismatch;
}

/// A call of a declaration, on the game thread.
fn call(m: *Made, given: skry.ConstSlice(*anyopaque), result: *anyopaque) void {
    const args = given.slice();
    const out: [*]u8 = @ptrCast(result);
    @memset(out[0..m.result.whole], 0);
    if (!Loop.running()) return fail(m, out, error.NotRunning);
    if (!Loop.onGameThread()) return fail(m, out, error.NotGameThread);
    const objects = &m.ue.objects;
    const object = if (m.default != 0) m.default else @as(*align(1) const usize, @ptrCast(args[0])).*;
    if (!objects.isObjectPlain(object)) return fail(m, out, error.NotFound);
    const declared = if (m.default != 0) args else args[1..];
    clear(m);
    for (m.args, declared) |*a, from| {
        if (a.text) |text| {
            const s = @as(*align(1) const skry.String, @ptrCast(from)).*;
            const fs = Strings.fstring(gpa, &a.units, s.slice()) catch return fail(m, out, error.NotFound);
            const bytes = std.mem.asBytes(&fs);
            if (text == .string) @memcpy(m.params[a.at..][0..bytes.len], bytes) else {
                const to = a.convert.?.run(bytes);
                @memcpy(m.params[a.at..][0..a.size], to[0..a.size]);
            }
            continue;
        }
        if (a.list) {
            const s = @as(*align(1) const skry.ConstSlice(u8), @ptrCast(from)).*;
            const list: U.TArray(u8) = .{ .data = if (s.len > 0) @ptrCast(@constCast(s.ptr.?)) else null, .num = @intCast(s.len), .max = @intCast(s.len) };
            @memcpy(m.params[a.at..][0..@sizeOf(U.TArray(u8))], std.mem.asBytes(&list));
            continue;
        }
        if (a.through) {
            const to = @as(*align(1) const usize, @ptrCast(from)).*;
            if (to == 0) continue;
            const from_to = @as([*]const u8, @ptrFromInt(to));
            if (a.narrow) narrow(m.params[a.at..][0..a.size], from_to[0 .. 2 * a.size]) else @memcpy(m.params[a.at..][0..a.size], from_to[0..a.size]);
            continue;
        }
        const bytes = @as([*]const u8, @ptrCast(from))[0..a.size];
        if (a.object) {
            const p = std.mem.readInt(usize, bytes[0..P], .little);
            if (p != 0 and !objects.isObjectPlain(p)) return fail(m, out, error.NotFound);
        }
        if (a.narrow) narrow(m.params[a.at..][0..a.size], @as([*]const u8, @ptrCast(from))[0 .. 2 * a.size]) else @memcpy(m.params[a.at..][0..a.size], bytes);
    }
    Loop.call(object, m.function, m.params.ptr);
    for (m.args, declared) |a, from| if (a.through) {
        const to = @as(*align(1) const usize, @ptrCast(from)).*;
        if (to == 0) continue;
        const back_to = @as([*]u8, @ptrFromInt(to));
        if (a.narrow) widen(back_to[0 .. 2 * a.size], m.params[a.at..][0..a.size]) else @memcpy(back_to[0..a.size], m.params[a.at..][0..a.size]);
    };
    const at = m.result.from orelse return;
    const back = m.params[at..][0..m.result.size];
    if (m.result.converts) return copied(m, back, out);
    if (m.result.narrow) widen(out[0 .. 2 * m.result.size], back) else @memcpy(out[0..m.result.size], back);
}

/// Zeroes the params but the engine's.
fn clear(m: *Made) void {
    var from: usize = 0;
    for (m.engine_spans) |k| {
        if (k.at > from) @memset(m.params[from..k.at], 0);
        from = @max(from, k.at + k.size);
    }
    @memset(m.params[from..], 0);
}

/// The result, a string or slice, copied for the caller till its next call.
fn copied(m: *Made, back: []const u8, out: [*]u8) void {
    _ = m.finding.answers.reset(.retain_capacity);
    const a = m.finding.answers.allocator();
    const copy: skry.ConstSlice(u8) = copy: {
        if (m.result.text) |text| {
            const s = switch (text) {
                .string => Strings.ofFString(a, back),
                .name => Strings.ofFName(m.ue, a, back),
                .text => Strings.ofFString(a, m.result.convert.?.run(back)),
            } catch return fail(m, out, error.NotFound);
            break :copy .{ .ptr = s.ptr, .len = s.len };
        }
        const list = std.mem.bytesToValue(U.TArray(u8), back[0..@sizeOf(U.TArray(u8))]);
        const stride = m.result.stride.?;
        const items: usize = @intCast(@max(list.num, 0));
        const data: [*]const u8 = @ptrCast(list.data orelse break :copy .empty);
        const bytes = a.dupe(u8, data[0 .. items * stride]) catch return fail(m, out, error.NotFound);
        break :copy .{ .ptr = bytes.ptr, .len = items };
    };
    @memcpy(out[0..@sizeOf(skry.ConstSlice(u8))], std.mem.asBytes(&copy));
}

/// Doubles in `from` as floats in `to`.
fn narrow(to: []u8, from: []const u8) void {
    for (0..to.len / 4) |i| {
        const d: f64 = @bitCast(std.mem.readInt(u64, from[i * 8 ..][0..8], .little));
        std.mem.writeInt(u32, to[i * 4 ..][0..4], @bitCast(@as(f32, @floatCast(d))), .little);
    }
}

/// Floats in `from` as doubles in `to`.
fn widen(to: []u8, from: []const u8) void {
    for (0..from.len / 4) |i| {
        const f: f32 = @bitCast(std.mem.readInt(u32, from[i * 4 ..][0..4], .little));
        std.mem.writeInt(u64, to[i * 8 ..][0..8], @bitCast(@as(f64, f)), .little);
    }
}

test "doubles narrowed for the engine and widened back" {
    const doubles = [_]f64{ 1.5, -2.25, 100000.125 };
    var floats: [12]u8 = undefined;
    narrow(&floats, std.mem.sliceAsBytes(&doubles));
    var back: [3]f64 = undefined;
    widen(std.mem.sliceAsBytes(&back), &floats);
    try std.testing.expectEqual(doubles, back);
}

/// Gives the error to a union, or else logs it once.
fn fail(m: *Made, out: [*]u8, err: U.UnrealError.Error) void {
    if (m.result.code_at) |at| {
        std.mem.writeInt(i32, out[at..][0..4], @backingInt(U.UnrealError.from(err)), .little);
        return;
    }
    if (m.said) return;
    m.said = true;
    log.write(.err, "{s} wasn't called: {t}", .{ m.decl, err });
}
