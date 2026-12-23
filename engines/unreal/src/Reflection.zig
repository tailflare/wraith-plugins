//! The game's reflection, laid out from what every game has.

const std = @import("std");

const Mem = @import("Mem.zig");
const names_ = @import("names.zig");
const objects_ = @import("objects.zig");

pub const Names = names_.Names;
pub const FName = names_.FName;
pub const Objects = objects_.Objects;
pub const object = objects_.object;
pub const TArray = Mem.TArray;

const P = Mem.ptr_size;

const Reflection = @This();

mem: *const Mem,
names: Names,
objects: Objects,
layout: Layout,
core: Core = .{},

/// An FName's size, larger in case preserving games.
name_size: usize = @sizeOf(FName),

/// Offsets that vary between versions.
pub const Layout = struct {
    /// UStruct
    super: usize,

    /// UField list: functions, and properties before 4.25.
    children: usize,

    /// FField list, 4.25 and later.
    child_properties: ?usize,

    /// UStruct's size in bytes.
    struct_size: usize,

    /// UField::Next, and FField's when there's FField.
    field_next: usize,

    ffield_next: usize = 0,
    ffield_name: usize = 0,
    ffield_class: usize = P,

    /// FProperty or UProperty.
    array_dim: usize,

    element_size: usize,
    offset: usize,

    /// Where a struct or object property's struct or class sits, right after the property.
    property_end: usize,

    /// Vectors are doubles, UE5's large worlds.
    doubles: bool,
};

pub const Problem = error{ NoNames, NoObjects, UnusualObjects, MissingCore, UnusualLayout, OutOfMemory };

/// `missing` says what wasn't found, for the log.
pub fn find(mem: *const Mem, data: []const []const usize, missing: *[]const u8) Problem!Reflection {
    const names = for (data) |words| {
        if (Names.find(mem, words)) |n| break n;
    } else {
        missing.* = "the names (FNamePool or GNames)";
        return error.NoNames;
    };
    const objects = for (data) |words| {
        if (Objects.find(mem, words)) |o| break o;
    } else {
        missing.* = "the objects (GUObjectArray)";
        return error.NoObjects;
    };
    var self: Reflection = .{ .mem = mem, .names = names, .objects = objects, .layout = undefined };
    // The first object is always CoreUObject's package
    var buf: [256]u8 = undefined;
    const first = objects.get(0) orelse return error.UnusualObjects;
    // Its number's 0, so a second index equal to the first is shown
    const words = mem.read([2]u32, first + object.name) orelse return error.UnusualObjects;
    if (words[0] != 0 and words[1] == words[0]) self.name_size = @sizeOf(FName) + 4;
    if (!std.mem.eql(u8, self.nameOf(first, &buf) orelse "", "/Script/CoreUObject")) {
        missing.* = "/Script/CoreUObject as the first object, so objects aren't laid out the usual way";
        return error.UnusualObjects;
    }
    self.layout = try self.findLayout(missing);
    return self;
}

/// Where UObject keeps its outer, after its name.
pub fn outerAt(self: *const Reflection) usize {
    return std.mem.alignForward(usize, object.name + self.name_size, P);
}

/// Where UObject ends, and UField's Next starts.
pub fn objectSize(self: *const Reflection) usize {
    return self.outerAt() + P;
}

pub fn nameOf(self: *const Reflection, obj: usize, buf: []u8) ?[]const u8 {
    return self.fname(obj + object.name, buf);
}

/// Like `nameOf`, plainly, for an object the game's using now. Game thread only.
pub fn nameOfLive(self: *const Reflection, obj: usize, buf: []u8) ?[]const u8 {
    return self.textOf(self.nameFrom(@as([*]const u8, @ptrFromInt(obj + object.name))[0..self.name_size]), buf, true);
}

/// An FName the engine just handed over, with its number. Game thread only.
pub fn nameText(self: *const Reflection, name: FName, buf: []u8) ?[]const u8 {
    return self.textOf(name, buf, true);
}

fn textOf(self: *const Reflection, name: FName, buf: []u8, comptime plain: bool) ?[]const u8 {
    const text = (if (plain) self.names.textPlain(name.index, buf) else self.names.text(name.index, buf)) orelse return null;
    if (name.number == 0) return text;
    const suffix = std.fmt.bufPrint(buf[text.len..], "_{d}", .{name.number - 1}) catch return null;
    return buf[0 .. text.len + suffix.len];
}

/// The FName at `at`.
pub fn readName(self: *const Reflection, at: usize) ?FName {
    var bytes: [@sizeOf(FName) + 4]u8 = undefined;
    if (!self.mem.bytes(at, bytes[0..self.name_size])) return null;
    return self.nameFrom(&bytes);
}

/// A vector the engine holds, in floats before UE5.
pub fn vector(self: *const Reflection, comptime n: usize, at: *const anyopaque) [n]f64 {
    if (self.layout.doubles) return @as(*align(1) const [n]f64, @ptrCast(at)).*;
    var out: [n]f64 = undefined;
    for (&out, @as(*align(1) const [n]f32, @ptrCast(at)).*) |*x, y| x.* = y;
    return out;
}

pub fn setVector(self: *const Reflection, comptime n: usize, at: *anyopaque, value: [n]f64) void {
    if (self.layout.doubles) {
        @as(*align(1) [n]f64, @ptrCast(at)).* = value;
        return;
    }
    var singles: [n]f32 = undefined;
    for (&singles, value) |*x, y| x.* = @floatCast(y);
    @as(*align(1) [n]f32, @ptrCast(at)).* = singles;
}

/// What a `UnrealPlugin.TArray` holds, till the engine changes it.
pub fn itemsOf(list: anytype) []const @typeInfo(@typeInfo(@TypeOf(list.data)).optional.child).pointer.child {
    const data = list.data orelse return &.{};
    return @as([*]const @TypeOf(data.*), @ptrCast(data))[0..@intCast(@max(list.num, 0))];
}

/// The FName in `bytes`, like a UFunction's params.
pub fn nameFrom(self: *const Reflection, bytes: []const u8) FName {
    return .{
        .index = std.mem.readInt(u32, bytes[0..4], .little),
        .number = std.mem.readInt(u32, bytes[self.name_size - 4 ..][0..4], .little),
    };
}

/// `name` into `out`, `name_size` of it.
pub fn putName(self: *const Reflection, out: []u8, name: FName) void {
    std.mem.writeInt(u32, out[0..4], name.index, .little);
    if (self.name_size > @sizeOf(FName)) std.mem.writeInt(u32, out[4..8], name.index, .little);
    std.mem.writeInt(u32, out[self.name_size - 4 ..][0..4], name.number, .little);
}

/// The text of the FName at `at`, with its number.
pub fn fname(self: *const Reflection, at: usize, buf: []u8) ?[]const u8 {
    return self.textOf(self.readName(at) orelse return null, buf, false);
}

pub fn classOf(self: *const Reflection, obj: usize) ?usize {
    return self.mem.ptr(obj + object.class);
}

pub fn outerOf(self: *const Reflection, obj: usize) ?usize {
    return self.mem.ptr(obj + self.outerAt());
}

pub fn classNameOf(self: *const Reflection, obj: usize, buf: []u8) ?[]const u8 {
    return self.nameOf(self.classOf(obj) orelse return null, buf);
}

fn nameIs(self: *const Reflection, obj: usize, text: []const u8) bool {
    var buf: [256]u8 = undefined;
    return std.ascii.eqlIgnoreCase(self.nameOf(obj, &buf) orelse return false, text);
}

/// Core things the layout's worked out from.
pub const Core = struct {
    object: usize = 0,
    field: usize = 0,
    @"struct": usize = 0,
    class: usize = 0,
    vector: usize = 0,
    vector2d: usize = 0,
    transform: usize = 0,
    quat: usize = 0,
    script_struct: usize = 0,

    const wanted = .{
        .{ "object", "Object" },       .{ "field", "Field" },   .{ "struct", "Struct" },
        .{ "class", "Class" },         .{ "vector", "Vector" }, .{ "vector2d", "Vector2D" },
        .{ "transform", "Transform" }, .{ "quat", "Quat" },     .{ "script_struct", "ScriptStruct" },
    };
};

/// Everything in /Script/CoreUObject we need, in one pass over the objects.
fn findCore(self: *const Reflection) Core {
    var core: Core = .{};
    const package = self.objects.get(0).?;
    var buf: [256]u8 = undefined;
    for (0..self.objects.count()) |i| {
        const obj = self.objects.get(i) orelse continue;
        if (self.outerOf(obj) != package) continue;
        const name = self.nameOf(obj, &buf) orelse continue;
        inline for (Core.wanted) |w| {
            if (@field(core, w[0]) == 0 and std.mem.eql(u8, name, w[1])) @field(core, w[0]) = obj;
        }
    }
    return core;
}

fn findLayout(self: *Reflection, missing: *[]const u8) Problem!Layout {
    const core = self.findCore();
    self.core = core;
    inline for (Core.wanted) |w| if (@field(core, w[0]) == 0) {
        missing.* = "CoreUObject's " ++ w[1];
        return error.MissingCore;
    };
    const mem = self.mem;
    var layout: Layout = .{ .super = 0, .children = 0, .child_properties = null, .struct_size = 0, .field_next = self.objectSize(), .array_dim = 0, .element_size = 0, .offset = 0, .property_end = 0, .doubles = false };

    // Class's super is Struct, whose super is Field
    layout.super = for (0..16) |k| {
        const o = self.objectSize() + k * P;
        if (mem.ptr(core.class + o) == core.@"struct" and mem.ptr(core.@"struct" + o) == core.field) break o;
    } else return self.unusual(missing, "UStruct's SuperStruct");

    // Vector's fields: UProperties before 4.25, where native ones come last first, FFields after
    var x: usize = 0;
    layout.child_properties = null;
    layout.children = 0;
    for (1..8) |k| {
        const o = layout.super + k * P;
        const p = mem.ptr(core.vector + o) orelse continue;
        if (self.objects.isObject(p)) {
            if (self.nameIs(p, "X") or self.nameIs(p, "Z")) {
                layout.children = o;
                x = p;
                break;
            }
            continue;
        }
        // Half as far in 32-bit games, since everything before it is pointers
        for ([_]usize{ 0x28, 0x20, 0x30, 0x18 }) |n64| {
            const n = n64 * P / 8;
            if (self.fnameIs(p + n, "X")) {
                layout.child_properties = o;
                layout.ffield_name = n;
                x = p;
                break;
            }
        }
        if (x != 0) break;
    }
    if (x == 0) return self.unusual(missing, "Vector's X");
    if (layout.child_properties) |cp| {
        // Children comes just before ChildProperties
        layout.children = cp - P;
        layout.field_next = self.objectSize();
        layout.ffield_next = for (0..6) |k| {
            const o = 3 * P + k * P;
            if (o == layout.ffield_name) continue;
            const y = mem.ptr(x + o) orelse continue;
            if (self.fnameIs(y + layout.ffield_name, "Y")) break o;
        } else return self.unusual(missing, "FField's Next");
        layout.ffield_class = P;
        const class = mem.ptr(x + layout.ffield_class) orelse return self.unusual(missing, "FField's class");
        var buf: [256]u8 = undefined;
        if (!std.mem.endsWith(u8, self.fname(class, &buf) orelse "", "Property")) return self.unusual(missing, "FField's class");
    } else {
        // Right after UObject in stock engines, further in games that added to it
        layout.field_next = for (0..6) |k| {
            const o = self.objectSize() + k * P;
            const next = mem.ptr(x + o) orelse continue;
            if (self.nameIs(next, "Y")) break o;
        } else return self.unusual(missing, "UField's Next");
    }
    // X, Y and Z sit at 0, s and 2s, each s big
    self.layout = layout;
    x = self.fieldNamed(core.vector, "X") orelse return self.unusual(missing, "Vector's X");
    const y = self.fieldNamed(core.vector, "Y") orelse return self.unusual(missing, "Vector's Y");
    const z = self.fieldNamed(core.vector, "Z") orelse return self.unusual(missing, "Vector's Z");
    const start = if (layout.child_properties != null) layout.ffield_name + self.name_size else layout.field_next + P;
    var size: i32 = 0;
    layout.offset = for (0..24) |k| {
        const o = start + k * 4;
        const a = mem.read(i32, x + o) orelse continue;
        const b = mem.read(i32, y + o) orelse continue;
        const c = mem.read(i32, z + o) orelse continue;
        if (a == 0 and (b == 4 or b == 8) and c == 2 * b) {
            size = b;
            break o;
        }
    } else return self.unusual(missing, "a property's offset");
    layout.doubles = size == 8;
    layout.element_size = for (0..24) |k| {
        const o = start + k * 4;
        if (o == layout.offset) continue;
        if (mem.read(i32, x + o) == size and mem.read(i32, y + o) == size and mem.read(i32, z + o) == size and mem.read(i32, x + o - 4) == 1) break o;
    } else return self.unusual(missing, "a property's size");
    layout.array_dim = layout.element_size - 4;

    // Vector is 3 numbers, Vector2D 2
    layout.struct_size = for (0..12) |k| {
        const o = layout.children + P + k * 4;
        if (mem.read(i32, core.vector + o) == 3 * size and mem.read(i32, core.vector2d + o) == 2 * size) break o;
    } else return self.unusual(missing, "UStruct's size");

    // Transform's Rotation is a struct property holding Quat
    self.layout = layout;
    const r = self.fieldNamed(core.transform, "Rotation") orelse return self.unusual(missing, "Transform's Rotation");
    layout.property_end = for (0..20) |k| {
        const o = layout.offset + 4 + k * 4;
        if (o % P != 0) continue;
        if (mem.ptr(r + o) == core.quat) break o;
    } else return self.unusual(missing, "where a struct property's struct is");
    return layout;
}

fn unusual(_: *const Reflection, missing: *[]const u8, what: []const u8) Problem {
    missing.* = what;
    return error.UnusualLayout;
}

fn fnameIs(self: *const Reflection, at: usize, text: []const u8) bool {
    var buf: [256]u8 = undefined;
    return std.mem.eql(u8, self.fname(at, &buf) orelse return false, text);
}

fn fieldNameIs(self: *const Reflection, field: usize, text: []const u8) bool {
    var buf: [256]u8 = undefined;
    // FNames ignore case, and a game can keep either
    return std.ascii.eqlIgnoreCase(self.fieldName(field, &buf) orelse return false, text);
}

pub fn fieldNamed(self: *const Reflection, strct: usize, name: []const u8) ?usize {
    var field = self.firstField(strct);
    var n: usize = 0;
    while (field) |f| : (field = self.nextField(f)) {
        n += 1;
        if (n > 4096) return null;
        if (self.fieldNameIs(f, name)) return f;
    }
    return null;
}

/// A struct's first property. Before 4.25 properties sit among its functions.
pub fn firstField(self: *const Reflection, strct: usize) ?usize {
    if (self.layout.child_properties) |cp| return self.mem.ptr(strct + cp);
    return self.mem.ptr(strct + self.layout.children);
}

pub fn nextField(self: *const Reflection, field: usize) ?usize {
    const next = if (self.layout.child_properties != null) self.layout.ffield_next else self.layout.field_next;
    return self.mem.ptr(field + next);
}

pub fn fieldName(self: *const Reflection, field: usize, buf: []u8) ?[]const u8 {
    if (self.layout.child_properties != null) return self.fname(field + self.layout.ffield_name, buf);
    return self.nameOf(field, buf);
}

/// Like `IntProperty` or `Function`.
pub fn fieldKind(self: *const Reflection, field: usize, buf: []u8) ?[]const u8 {
    if (self.layout.child_properties != null) return self.fname(self.mem.ptr(field + self.layout.ffield_class) orelse return null, buf);
    return self.classNameOf(field, buf);
}

/// UFunctions, which stay UFields in every version.
pub fn firstFunction(self: *const Reflection, strct: usize) ?usize {
    return self.mem.ptr(strct + self.layout.children);
}

pub fn superOf(self: *const Reflection, strct: usize) ?usize {
    return self.mem.ptr(strct + self.layout.super);
}

pub fn structSize(self: *const Reflection, strct: usize) ?i32 {
    return self.mem.read(i32, strct + self.layout.struct_size);
}

pub const Property = struct {
    offset: i32,
    size: i32,
    count: i32,

    /// `EPropertyFlags`, then `RepIndex`, then the offset, in every version. 0 if unreadable.
    flags: u64,

    /// The struct, class or enum it holds, if any.
    type: ?usize,

    pub const parm = 0x80;
    pub const out_parm = 0x100;
    pub const return_parm = 0x400;
    pub const const_parm = 0x2;
};

pub fn property(self: *const Reflection, field: usize) ?Property {
    const l = self.layout;
    const t = self.mem.ptr(field + l.property_end);
    return .{
        .offset = self.mem.read(i32, field + l.offset) orelse return null,
        .size = self.mem.read(i32, field + l.element_size) orelse return null,
        .count = self.mem.read(i32, field + l.array_dim) orelse return null,
        .flags = self.mem.read(u64, field + l.offset - 12) orelse 0,
        .type = if (t) |p| if (self.objects.isObject(p)) p else null else null,
    };
}

/// The object's full path, like `/Script/Engine.Actor`, allocated with `a`.
pub fn pathOf(self: *const Reflection, a: std.mem.Allocator, obj: usize) error{OutOfMemory}!?[]u8 {
    var chain: std.ArrayList(usize) = .empty;
    defer chain.deinit(a);
    var at: ?usize = obj;
    while (at) |o| : (at = self.outerOf(o)) {
        // Outers that loop aren't an object's
        if (std.mem.indexOfScalar(usize, chain.items, o) != null) return null;
        try chain.append(a, o);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [Names.text_most]u8 = undefined;
    var i = chain.items.len;
    while (i > 0) {
        i -= 1;
        if (i != chain.items.len - 1) try out.append(a, '.');
        try out.appendSlice(a, self.nameOf(chain.items[i], &buf) orelse {
            out.deinit(a);
            return null;
        });
    }
    return try out.toOwnedSlice(a);
}

/// `RF_ClassDefaultObject`, the object a class keeps its defaults in.
pub const class_default = 0x10;

pub fn flagsOf(self: *const Reflection, obj: usize) u32 {
    return self.mem.read(u32, obj + object.flags) orelse 0;
}

/// A class's default object, for static functions.
pub fn defaultOf(self: *const Reflection, class: usize) ?usize {
    for (0..self.objects.count()) |i| {
        const obj = self.objects.get(i) orelse continue;
        if (self.flagsOf(obj) & class_default != 0 and self.classOf(obj) == class) return obj;
    }
    return null;
}

/// Whether `obj` is a class, as its class is `Class` or comes from it.
pub fn isClass(self: *const Reflection, obj: usize) bool {
    var at = self.classOf(obj);
    var depth: usize = 0;
    while (at) |c| : (at = self.superOf(c)) {
        depth += 1;
        if (depth > 64) return false;
        if (c == self.core.class) return true;
    }
    return false;
}

/// Whether `obj` is a struct's type, like `Vector`.
pub fn isScriptStruct(self: *const Reflection, obj: usize) bool {
    var at = self.classOf(obj);
    var depth: usize = 0;
    while (at) |c| : (at = self.superOf(c)) {
        depth += 1;
        if (depth > 64) return false;
        if (c == self.core.script_struct) return true;
    }
    return false;
}

/// If the object's class is `class_name` or comes from it.
pub fn isA(self: *const Reflection, obj: usize, class_name: []const u8) bool {
    var at = self.classOf(obj);
    var depth: usize = 0;
    while (at) |c| : (at = self.superOf(c)) {
        depth += 1;
        if (depth > 64) return false;
        if (self.nameIs(c, class_name)) return true;
    }
    return false;
}

/// The objects in `package` named `names`, in one pass.
pub fn findIn(self: *const Reflection, package: []const u8, names: []const []const u8, out: []usize) void {
    @memset(out, 0);
    var pkg: usize = 0;
    for (0..self.objects.count()) |i| {
        const obj = self.objects.get(i) orelse continue;
        if (self.outerOf(obj) == null and self.nameIs(obj, package)) {
            pkg = obj;
            break;
        }
    }
    if (pkg == 0) return;
    var buf: [256]u8 = undefined;
    for (0..self.objects.count()) |i| {
        const obj = self.objects.get(i) orelse continue;
        if (self.outerOf(obj) != pkg) continue;
        const name = self.nameOf(obj, &buf) orelse continue;
        for (names, out) |want, *o| {
            if (o.* == 0 and std.ascii.eqlIgnoreCase(name, want)) o.* = obj;
        }
    }
}

/// The first live object, not a class default, that's a `class_name`.
pub fn findInstance(self: *const Reflection, class_name: []const u8) ?usize {
    for (0..self.objects.count()) |i| {
        const obj = self.objects.get(i) orelse continue;
        if (self.flagsOf(obj) & class_default != 0) continue;
        if (self.isA(obj, class_name)) return obj;
    }
    return null;
}

/// `liveInstance`'s object. Game thread only.
pub fn liveInstanceOf(self: *const Reflection, class: usize) ?usize {
    return if (self.liveInstance(class)) |l| l.object else null;
}

/// An object and its slot, to tell it's still there.
pub const Live = struct { object: usize, slot: u32 };

/// Like `liveInstanceOf`, with its slot. Game thread only.
pub fn liveInstance(self: *const Reflection, class: usize) ?Live {
    for (0..self.objects.countPlain()) |i| {
        const obj = self.objects.getPlain(i);
        if (self.isLive(obj, class)) return .{ .object = obj, .slot = @intCast(i) };
    }
    return null;
}

/// Whether `obj` is in its index's slot, so not freed. Game thread only.
pub fn isListed(self: *const Reflection, obj: usize) bool {
    const slot = objects_.slotAt(self.mem, obj) orelse return false;
    return self.objects.isAt(obj, slot);
}

/// A live instance of `class` or a subclass, not a template. Game thread only.
pub fn isLive(self: *const Reflection, obj: usize, class: usize) bool {
    const templates = class_default | 0x20;
    if (obj == 0 or @as(*align(1) const u32, @ptrFromInt(obj + object.flags)).* & templates != 0) return false;
    // Its class and their supers are alive too, so they're read plainly as well
    var at = @as(*align(1) const usize, @ptrFromInt(obj + object.class)).*;
    var depth: usize = 0;
    while (at != 0) : (at = @as(*align(1) const usize, @ptrFromInt(at + self.layout.super)).*) {
        depth += 1;
        if (depth > 64) return false;
        if (at == class) return true;
    }
    return false;
}

/// Where a property sits in a `class`'s objects, looking through its supers too.
pub fn offsetOf(self: *const Reflection, class: usize, name: []const u8) ?usize {
    var at: ?usize = class;
    var depth: usize = 0;
    while (at) |c| : (at = self.superOf(c)) {
        depth += 1;
        if (depth > 64) return null;
        if (self.fieldNamed(c, name)) |f| {
            const p = self.property(f) orelse return null;
            return if (p.offset >= 0) @intCast(p.offset) else null;
        }
    }
    return null;
}

/// A bool stored as a bit in a byte.
pub const Bit = struct { offset: usize, mask: u8 };

/// A bool property's bit in `class`'s objects, through its supers.
pub fn bitOf(self: *const Reflection, class: usize, name: []const u8) ?Bit {
    var at: ?usize = class;
    var depth: usize = 0;
    while (at) |c| : (at = self.superOf(c)) {
        depth += 1;
        if (depth > 64) return null;
        const field = self.fieldNamed(c, name) orelse continue;
        var kind: [Names.text_most]u8 = undefined;
        if (!std.mem.eql(u8, self.fieldKind(field, &kind) orelse return null, "BoolProperty")) return null;
        const p = self.property(field) orelse return null;
        const info = self.mem.read([4]u8, field + self.layout.property_end) orelse return null;
        if (p.offset < 0 or info[3] == 0) return null;
        return .{ .offset = @as(usize, @intCast(p.offset)) + info[1], .mask = info[3] };
    }
    return null;
}

/// A class's UFunction, looking through its supers too.
pub fn functionNamed(self: *const Reflection, class: usize, name: []const u8) ?usize {
    var at: ?usize = class;
    var depth: usize = 0;
    while (at) |c| : (at = self.superOf(c)) {
        depth += 1;
        if (depth > 64) return null;
        var func = self.firstFunction(c);
        var n: usize = 0;
        while (func) |f| : (func = self.mem.ptr(f + self.layout.field_next)) {
            n += 1;
            if (n > 8192) break;
            if (self.nameIs(f, name)) return f;
        }
    }
    return null;
}

/// `UFunction::FunctionFlags`, right after UStruct.
pub fn functionFlagsOffset(self: *const Reflection) ?usize {
    const size = self.structSize(self.core.@"struct") orelse return null;
    return if (size > 0) @intCast(size) else null;
}
