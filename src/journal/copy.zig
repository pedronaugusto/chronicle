//! A value copied with everything it points at, onto an arena the copy then
//! lives in: how a record handed out of the tail comes to own its event.
//!
//! This file is internal. `chronicle.zig` is the package.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// `value`, and all it points at, copied onto `arena` as it is in memory. No
/// codec, hook or text check is asked about it and nothing bounds it, so a
/// value that could be made can be copied, whatever made it: only memory can
/// run out, and what a failed copy allocated stays on the arena.
///
/// The value is a finite tree of plain data: a type that holds a resource
/// (an allocator, an `Io`, a file, anything with a `deinit`), or a pointer
/// that does not say what it points at, does not compile.
pub fn deep(arena: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    comptime checkPlain(T, &.{});
    return copied(T, arena, value);
}

fn copied(comptime T: type, arena: Allocator, value: T) Allocator.Error!T {
    // A value that points at nothing is whole as it is.
    if (comptime !pointsAnywhere(T)) return value;
    switch (@typeInfo(T)) {
        .pointer => |p| {
            const alignment = comptime Alignment.fromByteUnitsOptional(p.attrs.@"align");
            switch (p.size) {
                .one => {
                    const to = try arena.allocWithOptions(p.child, 1, alignment, null);
                    to[0] = try copied(p.child, arena, value.*);
                    return &to[0];
                },
                .slice => {
                    const to = try arena.allocWithOptions(p.child, value.len, alignment, comptime p.sentinel());
                    if (comptime pointsAnywhere(p.child)) {
                        for (to, value) |*item, from| item.* = try copied(p.child, arena, from);
                    } else @memcpy(to, value);
                    return to;
                },
                .many, .c => comptime unreachable, // unreachable: `checkPlain` refuses them
            }
        },
        .optional => |o| return if (value) |held| try copied(o.child, arena, held) else null,
        .@"struct" => |s| {
            var result = value;
            inline for (s.field_names, s.field_types, s.field_attrs) |name, F, attrs| {
                if (!attrs.@"comptime") @field(result, name) = try copied(F, arena, @field(value, name));
            }
            return result;
        },
        .@"union" => return switch (value) {
            inline else => |held, tag| @unionInit(T, @tagName(tag), try copied(@TypeOf(held), arena, held)),
        },
        .array => |a| {
            var result = value;
            for (&result) |*item| item.* = try copied(a.child, arena, item.*);
            return result;
        },
        .vector => |v| {
            var result: [v.len]v.child = value;
            for (&result) |*item| item.* = try copied(v.child, arena, item.*);
            return result;
        },
        else => comptime unreachable, // unreachable: `checkPlain` lets nothing else point anywhere
    }
}

/// Whether a `T` holds a pointer.
fn pointsAnywhere(comptime T: type) bool {
    @setEvalBranchQuota(1_000_000);
    switch (@typeInfo(T)) {
        .pointer => return true,
        inline .optional, .array, .vector => |i| return pointsAnywhere(i.child),
        .error_union => |e| return pointsAnywhere(e.payload),
        inline .@"struct", .@"union" => |i| {
            for (i.field_types) |F| if (pointsAnywhere(F)) return true;
            return false;
        },
        else => return false,
    }
}

/// Refuses, when compiled, a type that is not plain data. `seen` holds the
/// types the walk is inside, where a type that points at itself ends.
fn checkPlain(comptime T: type, comptime seen: []const type) void {
    // A whole protocol is more than the default thousand steps.
    @setEvalBranchQuota(1_000_000);
    for (seen) |outer| if (T == outer) return;
    const inside = seen ++ .{T};
    if (T == Allocator or T == std.Io or T == std.Io.File or T == std.Io.Mutex or hasDeinit(T))
        @compileError("an event is plain data, and " ++ @typeName(T) ++ " is a resource");
    switch (@typeInfo(T)) {
        .pointer => |p| {
            const child = @typeInfo(p.child);
            if (p.size == .many or p.size == .c or child == .@"fn" or child == .@"opaque")
                @compileError("an event is plain data, and " ++ @typeName(T) ++ " does not say what it points at");
            checkPlain(p.child, inside);
        },
        inline .optional, .array, .vector => |i| checkPlain(i.child, inside),
        .@"struct" => |s| for (s.field_types) |F| checkPlain(F, inside),
        .@"union" => |u| {
            if (u.tag_type == null and pointsAnywhere(T))
                @compileError("an event is plain data, and " ++ @typeName(T) ++ " does not say which of its members it holds");
            for (u.field_types) |F| checkPlain(F, inside);
        },
        .error_union => if (pointsAnywhere(T)) @compileError("an event is plain data, and " ++ @typeName(T) ++ " is an outcome"),
        else => {},
    }
}

fn hasDeinit(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "deinit"),
        else => false,
    };
}

//=========================================================================
// Tests.
//=========================================================================

const testing = std.testing;
const expect = @import("shakedown").expect;

const Tree = union(enum) {
    none,
    leaf: []const u8,
    pair: struct { left: *const Tree, right: ?*const Tree = null },
    many: []const Tree,
};

const Whole = struct {
    tree: Tree,
    ended: [:0]const u8,
    aligned: []align(64) const u8,
    names: [2][]const u8,
    number: u32,
};

test "a copy holds every part of its value, aligned and ended as it was, and shares none of it" {
    const aligned: [3]u8 align(64) = .{ 1, 2, 3 };
    var text = [_]u8{ 0xff, 0x00, 'a' };
    const leaf: Tree = .{ .leaf = &text };
    const many = [_]Tree{ .none, .{ .pair = .{ .left = &leaf } } };
    const value: Whole = .{
        .tree = .{ .many = &many },
        .ended = "ended",
        .aligned = &aligned,
        .names = .{ &text, "" },
        .number = 7,
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const copy = try deep(arena.allocator(), value);
    text = @splat(0);
    const pair = copy.tree.many[1].pair;
    try expect.equalSlices(u8, &.{ 0xff, 0x00, 'a' }, pair.left.leaf);
    try testing.expect(pair.right == null);
    try testing.expect(copy.tree.many[0] == .none);
    try testing.expectEqualStrings("ended", copy.ended);
    try testing.expect(copy.ended.ptr[copy.ended.len] == 0);
    try expect.equalSlices(u8, &aligned, copy.aligned);
    try expect.equalSlices(u8, &.{ 0xff, 0x00, 'a' }, copy.names[0]);
    try expect.equal(@as(u32, 7), copy.number);
}
