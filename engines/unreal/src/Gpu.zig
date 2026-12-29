//! A texture's D3D texture, found by following vtable pointers.

const std = @import("std");
const Mem = @import("Mem.zig");
const wraith = @import("wraith");
const W = wraith.Wraith;

const P = Mem.ptr_size;
const Range = Mem.Range;

const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const iid_d3d11_texture2d: Guid = .{ .a = 0x6f15aaf2, .b = 0xd208, .c = 0x4e89, .d = .{ 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c } };
const iid_d3d12_resource: Guid = .{ .a = 0x696442be, .b = 0xa72e, .c = 0x4059, .d = .{ 0xbc, 0x79, 0x5b, 0x5c, 0x98, 0x04, 0x0f, 0xad } };

const D3d11Desc = extern struct {
    width: u32,
    height: u32,
    mips: u32,
    array_size: u32,
    format: u32,
    sample_count: u32,
    sample_quality: u32,
    usage: u32,
    bind_flags: u32,
    cpu_access: u32,
    misc: u32,
};

const D3d12Desc = extern struct {
    dimension: u32 = 0,
    alignment: u64 = 0,
    width: u64 = 0,
    height: u32 = 0,
    depth_or_array_size: u16 = 0,
    mips: u16 = 0,
    format: u32 = 0,
    sample_count: u32 = 0,
    sample_quality: u32 = 0,
    layout: u32 = 0,
    flags: u32 = 0,
};

const dimension_texture2d = 3;

/// How far into each object it looks for pointers.
const object_reach = 0x800;

const resource_reach = 0x100;
const rhi_reach = 0x200;
const wrapper_reach = 0x100;

const Api = enum { d3d11, d3d12 };

/// Where vtables can be: the game's own, and D3D's.
pub const Modules = struct {
    exe: Range,
    d3d11: ?Range,
    d3d12: [2]?Range,

    pub fn find(memory: W.Memory) Modules {
        const main = memory.main();
        return .{
            .exe = .{ .start = main.base, .end = main.base + main.size },
            .d3d11 = named(memory, "d3d11.dll"),
            .d3d12 = .{ named(memory, "d3d12.dll"), named(memory, "d3d12core.dll") },
        };
    }

    fn apiOf(m: *const Modules, vtable: usize) ?struct { Api, Range } {
        if (m.d3d11) |r| if (r.contains(vtable)) return .{ .d3d11, r };
        for (m.d3d12) |o| if (o) |r| if (r.contains(vtable)) return .{ .d3d12, r };
        return null;
    }
};

fn named(memory: W.Memory, name: []const u8) ?Range {
    const m = memory.module(name) catch return null;
    return .{ .start = m.base, .end = m.base + m.size };
}

/// With a reference taken, which `release` gives back.
pub const Found = struct { handle: usize, width: u32, height: u32, mips: u32 };

/// The D3D texture behind `texture`, at that size or a mip, with `layers`. Game thread.
pub fn find(a: std.mem.Allocator, mem: *const Mem, modules: *const Modules, texture: usize, from: usize, size: usize, width: u32, height: u32, layers: u32) error{OutOfMemory}!?Found {
    var s: Search = .{ .a = a, .mem = mem, .modules = modules, .width = width, .height = height, .layers = layers };
    defer s.seen.deinit(a);
    // The resource, then the RHI texture, then D3D's, maybe D3D12's wrapper first
    const resources = try s.engineObjects(texture, from, @min(@max(size, from + P), object_reach));
    defer a.free(resources);
    for (resources) |resource| {
        const rhis = try s.engineObjects(resource, P, resource_reach);
        defer a.free(rhis);
        for (rhis) |rhi| {
            if (try s.d3dIn(rhi, rhi_reach)) |f| return f;
            const wrappers = try s.engineObjects(rhi, P, rhi_reach);
            defer a.free(wrappers);
            for (wrappers) |wrapper| if (try s.d3dIn(wrapper, wrapper_reach)) |f| return f;
        }
    }
    return null;
}

const Search = struct {
    a: std.mem.Allocator,
    mem: *const Mem,
    modules: *const Modules,
    width: u32,
    height: u32,
    layers: u32,
    seen: std.AutoHashMapUnmanaged(usize, void) = .empty,

    /// Pointers in `at` to objects with vtables in the exe, each once.
    fn engineObjects(s: *Search, at: usize, from: usize, reach: usize) error{OutOfMemory}![]usize {
        var out: std.ArrayList(usize) = .empty;
        errdefer out.deinit(s.a);
        var off: usize = std.mem.alignForward(usize, from, P);
        while (off < reach) : (off += P) {
            const p = s.mem.ptr(at + off) orelse continue;
            if (p == at or s.seen.contains(p)) continue;
            const vtable = s.mem.read(usize, p) orelse continue;
            if (!s.modules.exe.contains(vtable)) continue;
            try s.seen.put(s.a, p, {});
            try out.append(s.a, p);
        }
        return out.toOwnedSlice(s.a);
    }

    /// A D3D texture the right size, pointed to from `at`.
    fn d3dIn(s: *Search, at: usize, reach: usize) error{OutOfMemory}!?Found {
        var off: usize = P;
        while (off < reach) : (off += P) {
            const p = s.mem.ptr(at + off) orelse continue;
            if (s.seen.contains(p)) continue;
            const vtable = s.mem.ptr(p) orelse continue;
            const api, const module = s.modules.apiOf(vtable) orelse continue;
            try s.seen.put(s.a, p, {});
            // Its QueryInterface is D3D's too, or it's not a COM object to call
            const query = s.mem.read(usize, vtable) orelse continue;
            if (!module.contains(query)) continue;
            if (s.check(api, p)) |f| return f;
        }
        return null;
    }

    fn check(s: *const Search, api: Api, p: usize) ?Found {
        const object: *anyopaque = @ptrFromInt(p);
        switch (api) {
            .d3d11 => {
                const t = queryInterface(object, &iid_d3d11_texture2d) orelse return null;
                var d: D3d11Desc = undefined;
                method(t, 10, fn (*anyopaque, *D3d11Desc) callconv(.winapi) void)(t, &d);
                if (d.array_size == s.layers and s.fits(d.width, d.height)) return .{ .handle = @intFromPtr(t), .width = d.width, .height = d.height, .mips = d.mips };
                release(@intFromPtr(t));
            },
            .d3d12 => {
                const r = queryInterface(object, &iid_d3d12_resource) orelse return null;
                var d: D3d12Desc = .{};
                _ = method(r, 10, fn (*anyopaque, *D3d12Desc) callconv(.winapi) *D3d12Desc)(r, &d);
                const w = std.math.cast(u32, d.width) orelse 0;
                if (d.dimension == dimension_texture2d and d.depth_or_array_size == s.layers and s.fits(w, d.height)) return .{ .handle = @intFromPtr(r), .width = w, .height = d.height, .mips = d.mips };
                release(@intFromPtr(r));
            },
        }
        return null;
    }

    /// Its size, or a mip of it, as streaming leaves it.
    fn fits(s: *const Search, w: u32, h: u32) bool {
        if (s.width == 0 or s.height == 0) return w > 0 and h > 0;
        return mipFits(s.width, s.height, w, h);
    }
};

fn mipFits(width: u32, height: u32, w: u32, h: u32) bool {
    var k: u5 = 0;
    while (k < 16) : (k += 1) {
        if (@max(width >> k, 1) == w and @max(height >> k, 1) == h) return true;
        if (width >> k <= 1 and height >> k <= 1) break;
    }
    return false;
}

fn method(object: *anyopaque, comptime index: usize, comptime F: type) *const F {
    const vtable: [*]const usize = @ptrFromInt(@as(*const usize, @ptrCast(@alignCast(object))).*);
    return @ptrFromInt(vtable[index]);
}

fn queryInterface(object: *anyopaque, iid: *const Guid) ?*anyopaque {
    var out: ?*anyopaque = null;
    const hr = method(object, 0, fn (*anyopaque, *const Guid, *?*anyopaque) callconv(.winapi) i32)(object, iid, &out);
    return if (hr >= 0) out else null;
}

pub fn release(object: usize) void {
    const o: *anyopaque = @ptrFromInt(object);
    _ = method(o, 2, fn (*anyopaque) callconv(.winapi) u32)(o);
}

const tests = struct {
    test "mips fit" {
        try std.testing.expect(mipFits(2048, 1024, 2048, 1024));
        try std.testing.expect(mipFits(2048, 1024, 256, 128));
        try std.testing.expect(mipFits(2048, 1024, 2, 1));
        try std.testing.expect(mipFits(2048, 1024, 1, 1));
        try std.testing.expect(!mipFits(2048, 1024, 1024, 1024));
        try std.testing.expect(!mipFits(2048, 1024, 4096, 2048));
    }
};

test {
    _ = tests;
}
