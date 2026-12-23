//! Unreal's classes, structs and enums as `Wraith.TypeSource`, from the reflection.

const std = @import("std");
const log = @import("log.zig");
const Loop = @import("Loop.zig");
const rt = @import("skry_rt_zig");
const memory = @import("memory.zig");
const Reflection = @import("Reflection.zig");
const Strings = @import("Strings.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const W = wraith.Wraith;

const gpa = memory.allocator;
const io = @import("io.zig").io;
const P = @import("Mem.zig").ptr_size;
const TArray = Reflection.TArray;
const Allocator = std.mem.Allocator;

const Declarations = @This();

offer: W.TypeOffer = .none,
ue: ?*const Reflection = null,

/// Classes, structs and enums by name, from the last `list`, under `lock`.
named: std.StringHashMapUnmanaged(usize) = .empty,

/// What each thread's last answer was made in, under `lock`.
answers: std.AutoHashMapUnmanaged(std.Thread.Id, std.heap.ArenaAllocator) = .empty,

lock: std.Io.Mutex = .init,

/// Where UEnum keeps its names, worked out the first time. Under `lock`.
enum_names: ?usize = null,

enum_names_tried: bool = false,

/// Where a value is in `Names`' pairs, as 32-bit builds align it to 4.
enum_value_at: usize = 0,

/// The core classes objects are sorted by.
core: Core = .{},

/// Text to and from names and texts, made when first needed. Game thread only.
converts: [3]?Strings.Convert = @splat(null),

const Converting = enum { to_name, to_text, from_text };

const Core = struct { class: usize = 0, script_struct: usize = 0, enumeration: usize = 0, function: usize = 0 };

pub fn start(d: *Declarations, api: W.Api, ue: *const Reflection) void {
    d.ue = ue;
    var found: [4]usize = undefined;
    ue.findIn("/Script/CoreUObject", &.{ "Class", "ScriptStruct", "Enum", "Function" }, &found);
    d.core = .{ .class = found[0], .script_struct = found[1], .enumeration = found[2], .function = found[3] };
    d.offer = api.types().offer(.from(d));
    if (d.offer.table == null) log.write(.err, "Can't offer Unreal's types as `ue`, maybe as another source has that id", .{});
}

/// Its classes changed, so Wraith asks again.
pub fn changed(d: *Declarations) void {
    if (d.offer.table != null) d.offer.changed();
}

/// Waits for running calls.
pub fn stop(d: *Declarations) void {
    if (d.offer.table != null) d.offer.drop();
    d.offer = .none;
    var keys = d.named.keyIterator();
    while (keys.next()) |k| gpa.free(k.*);
    d.named.clearAndFree(gpa);
    var arenas = d.answers.valueIterator();
    while (arenas.next()) |a| a.deinit();
    d.answers.clearAndFree(gpa);
    for (&d.converts) |*c| if (c.*) |*x| {
        x.deinit();
        c.* = null;
    };
    d.ue = null;
}

/// This thread's arena, emptied, for an answer that lasts till its next call.
fn answer(d: *Declarations) error{OutOfMemory}!Allocator {
    d.lock.lockUncancelable(io);
    defer d.lock.unlock(io);
    const entry = try d.answers.getOrPut(gpa, std.Thread.getCurrentId());
    if (entry.found_existing) _ = entry.value_ptr.reset(.retain_capacity) else entry.value_ptr.* = .init(gpa);
    return entry.value_ptr.allocator();
}

fn Given(comptime T: type) type {
    return skry.Result(W.TypeError, T);
}

pub fn info(_: *Declarations) W.TypeSourceInfo {
    return .{ .id = .from("ue"), .title = .from("Unreal's reflection"), .origin = .runtime };
}

/// What an object is, by its class.
const Sort = enum { class, structure, enumeration, other };

fn sortOf(d: *const Declarations, obj: usize) Sort {
    const ue = d.ue.?;
    var at = ue.classOf(obj);
    var depth: usize = 0;
    while (at) |c| : (at = ue.superOf(c)) {
        depth += 1;
        if (depth > 64) break;
        if (c == d.core.class) return .class;
        if (c == d.core.script_struct) return .structure;
        if (c == d.core.enumeration) return .enumeration;
        if (c == d.core.function) return .other;
    }
    return .other;
}

/// Like `Engine.Actor`, or `BP_P001.BP_P001_C` for content: its package's last part, then its name.
pub fn declaredName(ue: *const Reflection, a: Allocator, obj: usize) error{OutOfMemory}!?[]const u8 {
    var top = obj;
    var depth: usize = 0;
    while (ue.outerOf(top)) |o| : (top = o) {
        depth += 1;
        if (depth > 64) return null;
    }
    var buf: [Reflection.Names.text_most]u8 = undefined;
    var pkg_buf: [Reflection.Names.text_most]u8 = undefined;
    const name = ue.nameOf(obj, &buf) orelse return null;
    if (top == obj) return try a.dupe(u8, name);
    const pkg = ue.nameOf(top, &pkg_buf) orelse return null;
    const last = pkg[if (std.mem.lastIndexOfScalar(u8, pkg, '/')) |i| i + 1 else 0..];
    return try std.fmt.allocPrint(a, "{s}.{s}", .{ last, name });
}

fn packageOf(ue: *const Reflection, a: Allocator, obj: usize) error{OutOfMemory}![]const u8 {
    var top = obj;
    var depth: usize = 0;
    while (ue.outerOf(top)) |o| : (top = o) {
        depth += 1;
        if (depth > 64) return "";
    }
    var buf: [Reflection.Names.text_most]u8 = undefined;
    return try a.dupe(u8, ue.nameOf(top, &buf) orelse "");
}

pub fn list(d: *Declarations) Given(skry.ConstSlice(W.Declared)) {
    return .from(d.listIn() catch |err| failed(err));
}

fn failed(err: anyerror) W.TypeError.Error {
    return switch (err) {
        error.NotFound => error.NotFound,
        error.Unsupported => error.Unsupported,
        else => error.Failed,
    };
}

fn listIn(d: *Declarations) error{OutOfMemory}!skry.ConstSlice(W.Declared) {
    const a = try d.answer();
    const ue = d.ue.?;
    var out: std.ArrayList(W.Declared) = .empty;
    var named: std.StringHashMapUnmanaged(usize) = .empty;
    errdefer {
        var keys = named.keyIterator();
        while (keys.next()) |k| gpa.free(k.*);
        named.deinit(gpa);
    }
    for (0..ue.objects.count()) |i| {
        const obj = ue.objects.get(i) orelse continue;
        if (ue.flagsOf(obj) & (Reflection.class_default | 0x20) != 0) continue;
        const sort = d.sortOf(obj);
        if (sort == .other) continue;
        const name = try declaredName(ue, a, obj) orelse continue;
        const entry = try named.getOrPut(gpa, name);
        if (entry.found_existing) continue;
        entry.key_ptr.* = try gpa.dupe(u8, name);
        entry.value_ptr.* = obj;
        const size: ?u32 = if (sort == .enumeration) null else if (ue.structSize(obj)) |s| @intCast(@max(s, 0)) else null;
        try out.append(a, .{
            .name = .from(name),
            .kind = kindOf(sort),
            .doc = .empty,
            .file = .from(try packageOf(ue, a, obj)),
            .size = .from(size),
        });
    }
    d.lock.lockUncancelable(io);
    defer d.lock.unlock(io);
    var keys = d.named.keyIterator();
    while (keys.next()) |k| gpa.free(k.*);
    d.named.deinit(gpa);
    d.named = named;
    return .from(out.items);
}

fn kindOf(sort: Sort) W.DeclaredKind {
    return switch (sort) {
        .class => .object,
        .structure => .structure,
        .enumeration => .enumeration,
        .other => unreachable,
    };
}

/// The object declared as `name`, listing again if it isn't known.
fn objectNamed(d: *Declarations, name: []const u8) ?usize {
    {
        d.lock.lockUncancelable(io);
        defer d.lock.unlock(io);
        if (d.named.get(name)) |obj| return obj;
    }
    _ = d.listIn() catch return null;
    d.lock.lockUncancelable(io);
    defer d.lock.unlock(io);
    return d.named.get(name);
}

/// Has `class` and its supers found by name without listing everything again. False if it's gone.
pub fn know(d: *Declarations, class: usize) error{OutOfMemory}!bool {
    const ue = d.ue orelse return false;
    if (!ue.objects.isObject(class)) return false;
    var at: ?usize = class;
    var depth: usize = 0;
    while (at) |c| : (at = ue.superOf(c)) {
        depth += 1;
        if (depth > 64) break;
        const name = try declaredName(ue, gpa, c) orelse return false;
        d.lock.lockUncancelable(io);
        defer d.lock.unlock(io);
        const entry = d.named.getOrPut(gpa, name) catch |err| {
            gpa.free(name);
            return err;
        };
        if (entry.found_existing) gpa.free(name);
        entry.value_ptr.* = c;
    }
    return true;
}

pub fn outline(d: *Declarations, name: []const u8) Given(W.TypeOutline) {
    return .from(d.outlineIn(name) catch |err| failed(err));
}

/// A type, or the one function of it `name` is, like `Engine.Actor:K2_GetActorLocation`.
fn outlineIn(d: *Declarations, name: []const u8) !W.TypeOutline {
    const colon = std.mem.indexOfScalar(u8, name, ':');
    const type_name = name[0 .. colon orelse name.len];
    const obj = d.objectNamed(type_name) orelse return error.NotFound;
    const a = try d.answer();
    const ue = d.ue.?;
    const sort = d.sortOf(obj);
    if (sort == .other) return error.NotFound;
    var rows: std.ArrayList(W.TypeRow) = .empty;
    var out: W.TypeOutline = .{
        .name = .from(type_name),
        .kind = kindOf(sort),
        .doc = .empty,
        .file = .from(try packageOf(ue, a, obj)),
        .size = .from(null),
        .base = .empty,
        .rows = .empty,
    };
    if (sort == .enumeration) {
        try d.memberRows(a, obj, &rows);
        out.base = .from("i64");
        out.rows = .from(rows.items);
        return out;
    }
    if (ue.structSize(obj)) |s| out.size = .from(@as(u32, @intCast(@max(s, 0))));
    if (ue.superOf(obj)) |s| if (try declaredName(ue, a, s)) |n| {
        out.base = .from(n);
    };
    try d.fieldRows(a, obj, &rows);
    if (sort == .class) try d.functionRows(a, obj, type_name, &rows);
    if (colon == null) {
        out.rows = .from(rows.items);
        return out;
    }
    for (rows.items) |x| if (std.mem.eql(u8, x.fullName.slice(), name)) {
        out.name = x.fullName;
        out.kind = .function;
        out.size = .from(null);
        out.base = .empty;
        out.rows = .from(try a.dupe(W.TypeRow, &.{x}));
        return out;
    };
    return error.NotFound;
}

fn rowOf(kind: W.TypeRowKind, name: []const u8) W.TypeRow {
    return .{ .kind = kind, .name = .from(name), .fullName = .empty, .doc = .empty, .type = .empty, .params = .empty, .offset = .from(null), .size = 0, .holds = .other, .opens = .empty, .pointer = false, .items = .from(null), .bit = 0, .bits = 0, .value = .from(null) };
}

/// Its own properties, without its supers'.
fn fieldRows(d: *Declarations, a: Allocator, strct: usize, rows: *std.ArrayList(W.TypeRow)) !void {
    const ue = d.ue.?;
    var buf: [Reflection.Names.text_most]u8 = undefined;
    var field = ue.firstField(strct);
    var n: usize = 0;
    while (field) |f| : (field = ue.nextField(f)) {
        n += 1;
        if (n > 1 << 16) break;
        var x = rowOf(.field, "");
        if (!try d.property(a, f, &x)) continue;
        x.name = .from(try a.dupe(u8, ue.fieldName(f, &buf) orelse "?"));
        try rows.append(a, x);
    }
}

/// Says what a property is. False for a non-property, like functions before 4.25.
fn property(d: *Declarations, a: Allocator, field: usize, x: *W.TypeRow) !bool {
    const ue = d.ue.?;
    var kind_buf: [Reflection.Names.text_most]u8 = undefined;
    const kind = ue.fieldKind(field, &kind_buf) orelse return false;
    if (!std.mem.endsWith(u8, kind, "Property")) return false;
    const p = ue.property(field) orelse return false;
    if (p.offset < 0 or p.size < 0) return false;
    x.offset = .from(@as(u32, @intCast(p.offset)));
    x.size = @intCast(p.size * @max(p.count, 1));
    const one = try d.holdOne(a, field, kind, p, x);
    if (p.count > 1) {
        x.type = .from(try std.fmt.allocPrint(a, "[{d}]{s}", .{ p.count, one }));
        x.items = .from(@as(W.TypeItems, .{ .count = .of(.{ .fixed = @intCast(p.count) }), .pointed = false, .first = 0, .stride = @intCast(p.size) }));
    } else x.type = .from(one);
    return true;
}

const plain = std.StaticStringMap(struct { []const u8, W.TypeHolds }).initComptime(.{
    .{ "Int8Property", .{ "i8", .signed } },      .{ "Int16Property", .{ "i16", .signed } },    .{ "IntProperty", .{ "i32", .signed } },
    .{ "Int64Property", .{ "i64", .signed } },    .{ "UInt16Property", .{ "u16", .unsigned } }, .{ "UInt32Property", .{ "u32", .unsigned } },
    .{ "UInt64Property", .{ "u64", .unsigned } }, .{ "FloatProperty", .{ "f32", .number } },    .{ "DoubleProperty", .{ "f64", .number } },
    .{ "StrProperty", .{ "FString", .other } },   .{ "NameProperty", .{ "FName", .other } },    .{ "TextProperty", .{ "FText", .other } },
});

/// One value's type as text, saying what it holds in `x`.
fn holdOne(d: *Declarations, a: Allocator, field: usize, kind: []const u8, p: Reflection.Property, x: *W.TypeRow) ![]const u8 {
    const ue = d.ue.?;
    if (plain.get(kind)) |k| {
        x.holds = k[1];
        return k[0];
    }
    const after = field + ue.layout.property_end;
    if (std.mem.eql(u8, kind, "BoolProperty")) {
        x.holds = .flag;
        // FieldSize, ByteOffset, ByteMask, FieldMask, a bit unless the mask's the whole byte
        const info_bytes = ue.mem.read([4]u8, after) orelse return "bool";
        if (info_bytes[3] != 0 and info_bytes[3] != 0xFF) {
            x.bit = @as(u32, info_bytes[1]) * 8 + @ctz(info_bytes[3]);
            x.bits = 1;
        }
        return "bool";
    }
    if (std.mem.eql(u8, kind, "ByteProperty") or std.mem.eql(u8, kind, "EnumProperty")) {
        x.holds = .unsigned;
        const e = if (kind[0] == 'E') ue.mem.ptr(after + P) else p.type;
        if (e) |obj| if (ue.objects.isObject(obj)) if (try declaredName(ue, a, obj)) |n| {
            x.opens = .from(n);
            return n;
        };
        return "u8";
    }
    if (std.mem.eql(u8, kind, "StructProperty")) {
        x.holds = .structure;
        if (p.type) |obj| if (try declaredName(ue, a, obj)) |n| {
            x.opens = .from(n);
            return n;
        };
        return "struct";
    }
    if (std.mem.endsWith(u8, kind, "ObjectProperty") or std.mem.eql(u8, kind, "ClassProperty")) {
        x.holds = .structure;
        x.pointer = true;
        if (p.type) |obj| if (try declaredName(ue, a, obj)) |n| {
            x.opens = .from(n);
            return try std.fmt.allocPrint(a, "*{s}", .{n});
        };
        return "*Object";
    }
    if (std.mem.eql(u8, kind, "ArrayProperty")) {
        const inner = ue.mem.ptr(after) orelse return "TArray";
        var inner_buf: [Reflection.Names.text_most]u8 = undefined;
        const inner_kind = ue.fieldKind(inner, &inner_buf) orelse return "TArray";
        const ip = ue.property(inner) orelse return "TArray";
        var item = rowOf(.field, "");
        const t = try d.holdOne(a, inner, inner_kind, ip, &item);
        return try std.fmt.allocPrint(a, "TArray<{s}>", .{t});
    }
    return try a.dupe(u8, kind);
}

const func_static = 0x2000;

fn functionRows(d: *Declarations, a: Allocator, class: usize, type_name: []const u8, rows: *std.ArrayList(W.TypeRow)) !void {
    const ue = d.ue.?;
    const flags_at = ue.functionFlagsOffset() orelse return;
    var buf: [Reflection.Names.text_most]u8 = undefined;
    var func = ue.firstFunction(class);
    var n: usize = 0;
    while (func) |f| : (func = ue.mem.ptr(f + ue.layout.field_next)) {
        n += 1;
        if (n > 1 << 16) break;
        // Before 4.25 properties are in the same list
        if (!isFunction(d, f)) continue;
        const name = try a.dupe(u8, ue.nameOf(f, &buf) orelse continue);
        const flags = ue.mem.read(u32, f + flags_at) orelse 0;
        const count = ue.mem.read(u8, f + flags_at + 4) orelse 0;
        var params: std.ArrayList(W.TypeParam) = .empty;
        var signed: std.ArrayList(u8) = .empty;
        if (flags & func_static == 0) try params.append(a, .{ .name = .from("this"), .type = .from(try std.fmt.allocPrint(a, "*{s}", .{type_name})), .holds = .structure, .opens = .from(type_name), .pointer = true });
        try signed.append(a, '(');
        var gives: ?W.TypeRow = null;
        var field = ue.firstField(f);
        var i: usize = 0;
        while (field) |pf| : (field = ue.nextField(pf)) {
            if (i == count) break;
            i += 1;
            var x = rowOf(.field, "");
            if (!try d.property(a, pf, &x)) continue;
            const param_name = try a.dupe(u8, ue.fieldName(pf, &buf) orelse "?");
            if (std.mem.eql(u8, param_name, "ReturnValue")) {
                gives = x;
                continue;
            }
            if (params.items.len > @intFromBool(flags & func_static == 0)) try signed.appendSlice(a, ", ");
            try signed.print(a, "{s}: {s}", .{ param_name, x.type.slice() });
            try params.append(a, .{ .name = .from(param_name), .type = x.type, .holds = x.holds, .opens = x.opens, .pointer = x.pointer, .size = x.size });
        }
        try signed.print(a, ") {s}", .{if (gives) |g| g.type.slice() else "void"});
        var x = rowOf(.function, name);
        x.fullName = .from(try std.fmt.allocPrint(a, "{s}:{s}", .{ type_name, name }));
        x.type = .from(signed.items);
        x.params = .from(params.items);
        if (gives) |g| {
            x.holds = g.holds;
            x.opens = g.opens;
            x.pointer = g.pointer;
        }
        try rows.append(a, x);
    }
}

/// A subclass of Function, like a delegate's signature.
fn isFunction(d: *const Declarations, f: usize) bool {
    const ue = d.ue.?;
    var at = ue.classOf(f);
    var depth: usize = 0;
    while (at) |c| : (at = ue.superOf(c)) {
        depth += 1;
        if (depth > 16) return false;
        if (c == d.core.function) return true;
    }
    return false;
}

/// An enum's names and values, `EFoo::Bar` as `Bar`.
fn memberRows(d: *Declarations, a: Allocator, enumeration: usize, rows: *std.ArrayList(W.TypeRow)) !void {
    const ue = d.ue.?;
    const off = d.enumNamesAt(enumeration) orelse return;
    const arr = ue.mem.read(TArray, enumeration + off) orelse return;
    const pair = d.enum_value_at + 8;
    var buf: [Reflection.Names.text_most]u8 = undefined;
    const count: usize = @intCast(@max(arr.num, 0));
    for (0..count) |i| {
        const at = @intFromPtr(arr.data) + i * pair;
        const name = ue.fname(at, &buf) orelse continue;
        // The engine adds `_MAX` last, which may not fit the enum's bytes
        if (i == count - 1 and std.mem.endsWith(u8, name, "_MAX")) continue;
        var x = rowOf(.member, try a.dupe(u8, shortEnum(name)));
        x.value = .from(ue.mem.read(i64, at + d.enum_value_at) orelse continue);
        try rows.append(a, x);
    }
}

/// Where UEnum's `Names` is, found by its first name and value.
fn enumNamesAt(d: *Declarations, enumeration: usize) ?usize {
    d.lock.lockUncancelable(io);
    defer d.lock.unlock(io);
    if (d.enum_names_tried) return d.enum_names;
    const ue = d.ue.?;
    const after_field = ue.layout.field_next + P;
    var buf: [Reflection.Names.text_most]u8 = undefined;
    var o: usize = after_field;
    while (o < after_field + 0x60) : (o += @alignOf(TArray)) {
        const arr = ue.mem.read(TArray, enumeration + o) orelse continue;
        if (arr.num <= 0 or arr.num > arr.max or arr.max > 100_000) continue;
        const data = @intFromPtr(arr.data);
        for ([_]usize{ std.mem.alignForward(usize, ue.name_size, 4), std.mem.alignForward(usize, ue.name_size, 8) }) |value_at| {
            // The first two pairs, if there are two
            const looks = for (0..@min(@as(usize, @intCast(arr.num)), 2)) |i| {
                const at = data + i * (value_at + 8);
                const text = ue.fname(at, &buf) orelse break false;
                const value = ue.mem.read(i64, at + value_at) orelse break false;
                if (text.len == 0 or value < -1_000_000 or value > 1_000_000) break false;
            } else true;
            if (!looks) continue;
            d.enum_names = o;
            d.enum_value_at = value_at;
            d.enum_names_tried = true;
            return o;
        }
    }
    // Tried again on another enum, as this one may be empty
    return null;
}

fn shortEnum(name: []const u8) []const u8 {
    const i = std.mem.lastIndexOf(u8, name, "::") orelse return name;
    return name[i + 2 ..];
}

pub fn address(_: *Declarations, _: []const u8) Given(usize) {
    return .from(@as(W.TypeError.Error!usize, error.Unsupported));
}

/// Calls a UFunction on the game thread. An instance one takes an address first.
pub fn call(d: *Declarations, name: []const u8, args: []const skry.String) Given(skry.String) {
    return .from(d.callIn(name, args));
}

fn explain(err: W.TypeError.Error, comptime format: []const u8, args: anytype) W.TypeError.Error {
    return rt.explain(log.api.runtime(), err, format, args);
}

fn callIn(d: *Declarations, name: []const u8, args: []const skry.String) W.TypeError.Error!skry.String {
    if (!Loop.running()) return explain(error.Unsupported, "ProcessEvent isn't hooked, so Unreal's functions can't be called", .{});
    if (!Loop.onGameThread()) return explain(error.Unsupported, "Unreal's functions are only called on the game thread, in its update", .{});
    const colon = std.mem.indexOfScalar(u8, name, ':') orelse return explain(error.NotFound, "{s} isn't named like Engine.Actor:K2_GetActorLocation", .{name});
    const ue = d.ue.?;
    const class = d.objectNamed(name[0..colon]) orelse return explain(error.NotFound, "there's no {s}", .{name[0..colon]});
    if (d.sortOf(class) != .class) return explain(error.NotFound, "{s} isn't a class", .{name[0..colon]});
    const func = ue.functionNamed(class, name[colon + 1 ..]) orelse return explain(error.NotFound, "{s} has no function {s}", .{ name[0..colon], name[colon + 1 ..] });
    const a = d.answer() catch return error.Failed;
    const flags_at = ue.functionFlagsOffset() orelse return error.Failed;
    const flags = ue.mem.read(u32, func + flags_at) orelse return error.Failed;
    const count = ue.mem.read(u8, func + flags_at + 4) orelse return error.Failed;
    const size: usize = @intCast(@max(ue.structSize(func) orelse return error.Failed, 0));
    const instance = flags & func_static == 0;

    var params: std.ArrayList(usize) = .empty;
    var gives: ?usize = null;
    var buf: [Reflection.Names.text_most]u8 = undefined;
    var field = ue.firstField(func);
    var i: usize = 0;
    while (field) |f| : (field = ue.nextField(f)) {
        if (i == count) break;
        i += 1;
        if (std.mem.eql(u8, ue.fieldName(f, &buf) orelse "", "ReturnValue")) gives = f else params.append(a, f) catch return error.Failed;
    }
    const takes = params.items.len + @intFromBool(instance);
    if (args.len != takes) return explain(error.Unsupported, "{s} takes {d}, not {d}", .{ name, takes, args.len });

    const target = if (instance) object: {
        const at = addressOf(args[0].slice()) orelse return explain(error.Unsupported, "{s} isn't an object's address", .{args[0].slice()});
        if (!ue.objects.isObjectPlain(at)) return explain(error.NotFound, "0x{x} isn't a live object", .{at});
        break :object at;
    } else ue.defaultOf(class) orelse return explain(error.NotFound, "{s} has no default object to call it on", .{name[0..colon]});

    const params_at = a.alignedAlloc(u8, .@"16", @max(size, 1)) catch return error.Failed;
    @memset(params_at, 0);
    const base = @intFromPtr(params_at.ptr);
    var why: []const u8 = "";
    for (params.items, args[@intFromBool(instance)..]) |f, arg| {
        const text = std.mem.trim(u8, arg.slice(), " \t");
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .parse_numbers = false }) catch std.json.Value{ .string = text };
        d.fill(a, f, base, value, &why) catch |err| return if (err == error.OutOfMemory) error.Failed else explain(error.Unsupported, "{s}: {s}", .{ ue.fieldName(f, &buf) orelse "?", why });
    }
    Loop.call(target, func, params_at.ptr);
    const r = gives orelse return .empty;
    var out: std.Io.Writer.Allocating = .init(a);
    d.show(a, &out.writer, r, base, true) catch return error.Failed;
    return .from(out.written());
}

/// An address as hex or decimal, 0 or null for none.
fn addressOf(text: []const u8) ?usize {
    const t = std.mem.trim(u8, text, " \t\"");
    if (std.mem.eql(u8, t, "null")) return 0;
    return std.fmt.parseInt(usize, t, 0) catch null;
}

fn textOf(a: Allocator, v: std.json.Value) ?[]const u8 {
    return switch (v) {
        .string, .number_string => |x| x,
        .bool => |b| if (b) "true" else "false",
        .null => "0",
        .integer => |n| std.fmt.allocPrint(a, "{d}", .{n}) catch null,
        .float => |f| std.fmt.allocPrint(a, "{d}", .{f}) catch null,
        else => null,
    };
}

const FillError = error{ OutOfMemory, Unsupported };

/// Puts `v` in the property `field` of what's at `base`.
fn fill(d: *Declarations, a: Allocator, field: usize, base: usize, v: std.json.Value, why: *[]const u8) FillError!void {
    const ue = d.ue.?;
    var kind_buf: [Reflection.Names.text_most]u8 = undefined;
    const kind = ue.fieldKind(field, &kind_buf) orelse return d.cant(a, why, "an unreadable property", .{});
    const p = ue.property(field) orelse return d.cant(a, why, "an unreadable property", .{});
    const at = base + @as(usize, @intCast(p.offset));
    const size: usize = @intCast(p.size);
    const after = field + ue.layout.property_end;
    if (plain.get(kind)) |k| switch (k[1]) {
        .signed, .unsigned => {
            const text = textOf(a, v) orelse return d.cant(a, why, "a number, not {s}", .{@tagName(v)});
            const n = std.fmt.parseInt(i128, text, 0) catch return d.cant(a, why, "a whole number, not {s}", .{text});
            return putInt(at, size, n, k[1] == .signed) orelse d.cant(a, why, "{s} doesn't fit in {s}", .{ text, k[0] });
        },
        .number => {
            const text = textOf(a, v) orelse return d.cant(a, why, "a number, not {s}", .{@tagName(v)});
            const n = std.fmt.parseFloat(f64, text) catch return d.cant(a, why, "a number, not {s}", .{text});
            if (size == 4) put(f32, at, @floatCast(n)) else put(f64, at, n);
            return;
        },
        else => {},
    };
    if (std.mem.eql(u8, kind, "BoolProperty")) {
        const text = textOf(a, v) orelse return d.cant(a, why, "true or false, not {s}", .{@tagName(v)});
        const on = std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "1");
        if (!on and !std.mem.eql(u8, text, "false") and !std.mem.eql(u8, text, "0")) return d.cant(a, why, "true or false, not {s}", .{text});
        // FieldSize, ByteOffset, ByteMask, FieldMask
        const info_bytes = ue.mem.read([4]u8, after) orelse [4]u8{ 1, 0, 1, 0xFF };
        const byte: *u8 = @ptrFromInt(at + info_bytes[1]);
        byte.* = (byte.* & ~info_bytes[3]) | (if (on) info_bytes[2] else 0);
        return;
    }
    if (std.mem.eql(u8, kind, "ByteProperty") or std.mem.eql(u8, kind, "EnumProperty")) {
        const text = textOf(a, v) orelse return d.cant(a, why, "a number or member, not {s}", .{@tagName(v)});
        const n = std.fmt.parseInt(i128, text, 0) catch member: {
            const e = d.enumOf(field, kind, p) orelse return d.cant(a, why, "a number, not {s}", .{text});
            break :member d.valueOf(a, e, text) orelse return d.cant(a, why, "no member {s}", .{text});
        };
        return putInt(at, size, n, false) orelse d.cant(a, why, "{s} doesn't fit", .{text});
    }
    if (std.mem.endsWith(u8, kind, "ObjectProperty") or std.mem.eql(u8, kind, "ClassProperty")) {
        const text = textOf(a, v) orelse return d.cant(a, why, "an object's address, not {s}", .{@tagName(v)});
        const obj = addressOf(text) orelse return d.cant(a, why, "an object's address, not {s}", .{text});
        if (obj != 0 and !ue.objects.isObjectPlain(obj)) return d.cant(a, why, "0x{x} isn't a live object", .{obj});
        put(usize, at, obj);
        return;
    }
    if (Strings.kindOf(kind)) |text_kind| {
        const text = textOf(a, v) orelse return d.cant(a, why, "text, not {s}", .{@tagName(v)});
        var units: std.ArrayList(u16) = .empty;
        const s = Strings.fstring(a, &units, text) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else d.cant(a, why, "UTF-8 text", .{});
        const into: [*]u8 = @ptrFromInt(at);
        const from = switch (text_kind) {
            .string => std.mem.asBytes(&s),
            .name => (d.converter(.to_name) orelse return d.cant(a, why, "names, which need KismetStringLibrary:Conv_StringToName", .{})).run(std.mem.asBytes(&s)),
            .text => (d.converter(.to_text) orelse return d.cant(a, why, "texts, which need KismetTextLibrary:Conv_StringToText", .{})).run(std.mem.asBytes(&s)),
        };
        if (from.len != size) return d.cant(a, why, "{d} bytes, not the {d} it was given", .{ size, from.len });
        @memcpy(into[0..size], from);
        return;
    }
    if (std.mem.eql(u8, kind, "ArrayProperty")) {
        const inner = ue.mem.ptr(after) orelse return d.cant(a, why, "an array it can't read", .{});
        const item = ue.property(inner) orelse return d.cant(a, why, "an array it can't read", .{});
        const items = switch (v) {
            .array => |x| x.items,
            else => return d.cant(a, why, "a JSON array, like [1, 2]", .{}),
        };
        const stride: usize = @intCast(@max(item.size, 0));
        const data = try a.alignedAlloc(u8, .@"16", @max(stride * items.len, 1));
        @memset(data, 0);
        for (items, 0..) |x, i| try d.fill(a, inner, @intFromPtr(data.ptr) + i * stride, x, why);
        put(TArray, at, .{ .data = if (items.len == 0) null else @ptrCast(data.ptr), .num = @intCast(items.len), .max = @intCast(items.len) });
        return;
    }
    if (std.mem.eql(u8, kind, "StructProperty")) {
        const strct = p.type orelse return d.cant(a, why, "a struct it can't read", .{});
        const fields = switch (v) {
            .object => |o| o,
            else => return d.cant(a, why, "a JSON object of its fields, like {{\"X\": 1}}", .{}),
        };
        var it = fields.iterator();
        while (it.next()) |e| {
            const inner = ue.fieldNamed(strct, e.key_ptr.*) orelse return d.cant(a, why, "no field {s}", .{e.key_ptr.*});
            try d.fill(a, inner, at, e.value_ptr.*, why);
        }
        return;
    }
    return d.cant(a, why, "{s} arguments aren't supported yet", .{kind});
}

/// The conversion, made the first time.
fn converter(d: *Declarations, which: Converting) ?*Strings.Convert {
    const c = &d.converts[@backingInt(which)];
    if (c.* == null) {
        const ue = d.ue.?;
        var classes: [2]usize = undefined;
        ue.findIn("/Script/Engine", &.{ "KismetStringLibrary", "KismetTextLibrary" }, &classes);
        const class = if (which == .to_name) classes[0] else classes[1];
        if (class == 0) return null;
        c.* = Strings.Convert.init(ue, class, switch (which) {
            .to_name => "Conv_StringToName",
            .to_text => "Conv_StringToText",
            .from_text => "Conv_TextToString",
        }) catch return null;
    }
    return &c.*.?;
}

fn cant(_: *Declarations, a: Allocator, why: *[]const u8, comptime format: []const u8, args: anytype) FillError {
    why.* = try std.fmt.allocPrint(a, format, args);
    return error.Unsupported;
}

fn put(comptime T: type, at: usize, value: T) void {
    @as(*align(1) T, @ptrFromInt(at)).* = value;
}

fn get(comptime T: type, at: usize) T {
    return @as(*align(1) const T, @ptrFromInt(at)).*;
}

/// `n` as a `size`-byte integer at `at`, or null if it doesn't fit.
fn putInt(at: usize, size: usize, n: i128, signed: bool) ?void {
    switch (size) {
        inline 1, 2, 4, 8 => |s| {
            const S = @Int(.signed, s * 8);
            const U = @Int(.unsigned, s * 8);
            if (signed) put(S, at, std.math.cast(S, n) orelse return null) else put(U, at, std.math.cast(U, n) orelse @bitCast(std.math.cast(S, n) orelse return null));
        },
        else => return null,
    }
}

/// The enum a byte or enum property holds, if it says.
fn enumOf(d: *const Declarations, field: usize, kind: []const u8, p: Reflection.Property) ?usize {
    const ue = d.ue.?;
    const e = if (kind[0] == 'E') ue.mem.ptr(field + ue.layout.property_end + P) else p.type;
    const obj = e orelse return null;
    return if (ue.objects.isObject(obj)) obj else null;
}

fn valueOf(d: *Declarations, a: Allocator, enumeration: usize, member: []const u8) ?i128 {
    var rows: std.ArrayList(W.TypeRow) = .empty;
    d.memberRows(a, enumeration, &rows) catch return null;
    for (rows.items) |x| if (std.mem.eql(u8, x.name.slice(), member)) return if (x.value.get()) |n| n else null;
    return null;
}

fn memberOf(d: *Declarations, a: Allocator, enumeration: usize, value: i64) ?[]const u8 {
    var rows: std.ArrayList(W.TypeRow) = .empty;
    d.memberRows(a, enumeration, &rows) catch return null;
    for (rows.items) |x| if (x.value.get() == value) return x.name.slice();
    return null;
}

/// The property `field` of what's at `base` as text, JSON inside structs.
fn show(d: *Declarations, a: Allocator, w: *std.Io.Writer, field: usize, base: usize, top: bool) !void {
    const ue = d.ue.?;
    var kind_buf: [Reflection.Names.text_most]u8 = undefined;
    const kind = ue.fieldKind(field, &kind_buf) orelse return w.writeAll("null");
    const p = ue.property(field) orelse return w.writeAll("null");
    const at = base + @as(usize, @intCast(p.offset));
    const after = field + ue.layout.property_end;
    if (plain.get(kind)) |k| switch (k[1]) {
        .signed => return w.print("{d}", .{switch (p.size) {
            1 => @as(i64, get(i8, at)),
            2 => get(i16, at),
            4 => get(i32, at),
            else => get(i64, at),
        }}),
        .unsigned => return w.print("{d}", .{switch (p.size) {
            1 => @as(u64, get(u8, at)),
            2 => get(u16, at),
            4 => get(u32, at),
            else => get(u64, at),
        }}),
        .number => return w.print("{d}", .{if (p.size == 4) @as(f64, get(f32, at)) else get(f64, at)}),
        else => {},
    };
    if (std.mem.eql(u8, kind, "BoolProperty")) {
        const info_bytes = ue.mem.read([4]u8, after) orelse [4]u8{ 1, 0, 1, 0xFF };
        return w.writeAll(if (get(u8, at + info_bytes[1]) & info_bytes[3] != 0) "true" else "false");
    }
    if (std.mem.eql(u8, kind, "ByteProperty") or std.mem.eql(u8, kind, "EnumProperty")) {
        const n: i64 = switch (p.size) {
            1 => get(u8, at),
            2 => get(u16, at),
            4 => get(u32, at),
            else => get(i64, at),
        };
        if (d.enumOf(field, kind, p)) |e| if (d.memberOf(a, e, n)) |m| return quoted(w, m, top);
        return w.print("{d}", .{n});
    }
    if (std.mem.endsWith(u8, kind, "ObjectProperty") or std.mem.eql(u8, kind, "ClassProperty")) {
        const obj = get(usize, at);
        return if (obj == 0) w.writeAll("null") else if (top) w.print("0x{x}", .{obj}) else w.print("\"0x{x}\"", .{obj});
    }
    if (std.mem.eql(u8, kind, "NameProperty")) {
        var buf: [Reflection.Names.text_most]u8 = undefined;
        return quoted(w, ue.fname(at, &buf) orelse "", top);
    }
    if (std.mem.eql(u8, kind, "StrProperty")) {
        const arr = get(TArray, at);
        const n: usize = @intCast(@max(arr.num - 1, 0));
        const data = arr.data orelse return quoted(w, "", top);
        if (n == 0) return quoted(w, "", top);
        const wide = a.alloc(u16, n) catch return error.WriteFailed;
        if (!ue.mem.bytes(@intFromPtr(data), std.mem.sliceAsBytes(wide))) return w.writeAll("null");
        const text = std.unicode.wtf16LeToWtf8Alloc(a, wide) catch return error.WriteFailed;
        return quoted(w, text, top);
    }
    if (std.mem.eql(u8, kind, "TextProperty")) {
        const c = d.converter(.from_text) orelse return w.writeAll("null");
        const bytes: [*]const u8 = @ptrFromInt(at);
        const text = Strings.ofFString(a, c.run(bytes[0..@intCast(p.size)])) catch return error.WriteFailed;
        return quoted(w, text, top);
    }
    if (std.mem.eql(u8, kind, "ArrayProperty")) {
        const inner = ue.mem.ptr(after) orelse return w.writeAll("null");
        const item = ue.property(inner) orelse return w.writeAll("null");
        const arr = get(TArray, at);
        const stride: usize = @intCast(@max(item.size, 0));
        const data = @intFromPtr(arr.data orelse return w.writeAll("[]"));
        try w.writeByte('[');
        for (0..@intCast(@max(arr.num, 0))) |i| {
            if (i > 0) try w.writeAll(", ");
            try d.show(a, w, inner, data + i * stride, false);
        }
        return w.writeByte(']');
    }
    if (std.mem.eql(u8, kind, "StructProperty")) {
        const strct = p.type orelse return w.writeAll("null");
        try w.writeByte('{');
        var buf: [Reflection.Names.text_most]u8 = undefined;
        var inner = ue.firstField(strct);
        var first = true;
        var n: usize = 0;
        while (inner) |f| : (inner = ue.nextField(f)) {
            n += 1;
            if (n > 1 << 12) break;
            if (!std.mem.endsWith(u8, ue.fieldKind(f, &kind_buf) orelse "", "Property")) continue;
            if (!first) try w.writeAll(", ");
            first = false;
            try std.json.Stringify.encodeJsonString(ue.fieldName(f, &buf) orelse "?", .{}, w);
            try w.writeAll(": ");
            try d.show(a, w, f, at, false);
        }
        return w.writeByte('}');
    }
    return quoted(w, kind, top);
}

fn quoted(w: *std.Io.Writer, text: []const u8, top: bool) !void {
    if (top) return w.writeAll(text);
    try std.json.Stringify.encodeJsonString(text, .{}, w);
}

test putInt {
    var bytes: [8]u8 = @splat(0);
    const at = @intFromPtr(&bytes);
    putInt(at, 2, -2, true).?;
    try std.testing.expectEqual(-2, get(i16, at));
    try std.testing.expectEqual(null, putInt(at, 1, 300, false));
    putInt(at, 4, 0xFFFF_FFFF, false).?;
    try std.testing.expectEqual(0xFFFF_FFFF, get(u32, at));
}

test addressOf {
    try std.testing.expectEqual(0x1234, addressOf("0x1234").?);
    try std.testing.expectEqual(0, addressOf("null").?);
    try std.testing.expectEqual(null, addressOf("Foo"));
}

test shortEnum {
    try std.testing.expectEqualStrings("Bar", shortEnum("EFoo::Bar"));
    try std.testing.expectEqualStrings("Bar", shortEnum("Bar"));
}
