//! The sinks registered with a journal, and how far into the sequence they
//! have got. It holds sinks and a position and does no I/O: the journal reads
//! the records and says which ones to hand on.
//!
//! This file is internal. `chronicle.zig` names the sink.

const std = @import("std");
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const values = @import("values.zig");
const Seq = values.Seq;

/// The sinks of a journal whose records are `Record`.
pub fn Subscriptions(comptime Record: type) type {
    return struct {
        /// In the order they were registered, which is the order each record
        /// is handed to them in.
        sinks: std.ArrayList(Sink),
        /// The newest record every registered sink has been handed. At the
        /// journal's newest, except after a read of the files that failed
        /// before it had handed on what it found: the next one goes on from
        /// here.
        delivered: Seq,

        const Self = @This();

        pub const Sink = struct {
            ctx: *anyopaque,
            f: *const fn (*anyopaque, Record) void,
        };

        pub const empty: Self = .{ .sinks = .empty, .delivered = values.beginning };

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.sinks.deinit(gpa);
        }

        pub fn count(self: *const Self) usize {
            return self.sinks.items.len;
        }

        /// Register `sinks` after those already here. Returned are the
        /// registered copies, good until the next change: the caller's slice
        /// is its own to reuse.
        pub fn register(self: *Self, gpa: Allocator, sinks: []const Sink) Allocator.Error![]const Sink {
            const before = self.sinks.items.len;
            try self.sinks.appendSlice(gpa, sinks);
            return self.sinks.items[before..];
        }

        /// Take back the newest `registered` sinks, whose registration did
        /// not go through.
        pub fn withdraw(self: *Self, registered: usize) void {
            aegis.assert.invariant(registered <= self.sinks.items.len, "the sinks taken back were registered");
            self.sinks.shrinkRetainingCapacity(self.sinks.items.len - registered);
        }

        /// Drop the first sink made of `sink`'s two pointers, and say whether
        /// there was one. The others keep their order.
        pub fn remove(self: *Self, sink: Sink) bool {
            for (self.sinks.items, 0..) |registered, i| {
                if (registered.ctx != sink.ctx or registered.f != sink.f) continue;
                _ = self.sinks.orderedRemove(i);
                return true;
            }
            return false;
        }

        /// Every registered sink has been handed the records up to `seq`.
        pub fn reached(self: *Self, seq: Seq) void {
            self.delivered = seq;
        }

        /// The sequence now ends at `newest`: a record that takes a number
        /// past it is new to every sink.
        pub fn cutTo(self: *Self, newest: Seq) void {
            self.delivered = values.lesser(self.delivered, newest);
        }

        /// Hand `record` to each of `sinks`, in order.
        pub fn hand(sinks: []const Sink, record: Record) void {
            for (sinks) |sink| sink.f(sink.ctx, record);
        }
    };
}

const expect = @import("shakedown").expect;

/// A sink that writes its name down for each record it is handed.
const Named = struct {
    name: u8,
    heard: *std.ArrayList(u8),

    fn sink(self: *Named) Subscriptions(u64).Sink {
        return .{ .ctx = self, .f = hear };
    }

    fn hear(ctx: *anyopaque, _: u64) void {
        const self: *Named = @ptrCast(@alignCast(ctx));
        self.heard.appendAssumeCapacity(self.name);
    }
};

test "a record is handed to the sinks in the order they were registered, one removed or withdrawn left out" {
    const gpa = std.testing.allocator;
    var heard: std.ArrayList(u8) = try .initCapacity(gpa, 16);
    defer heard.deinit(gpa);
    var a: Named = .{ .name = 'a', .heard = &heard };
    var b: Named = .{ .name = 'b', .heard = &heard };
    var c: Named = .{ .name = 'c', .heard = &heard };
    var d: Named = .{ .name = 'd', .heard = &heard };

    var held: Subscriptions(u64) = .empty;
    defer held.deinit(gpa);
    _ = try held.register(gpa, &.{ a.sink(), b.sink() });
    const registered = try held.register(gpa, &.{ c.sink(), d.sink() });
    Subscriptions(u64).hand(registered, 1);
    try std.testing.expectEqualStrings("cd", heard.items);

    held.withdraw(1);
    try std.testing.expect(held.remove(b.sink()));
    try std.testing.expect(!held.remove(b.sink()));
    heard.clearRetainingCapacity();
    Subscriptions(u64).hand(held.sinks.items, 2);
    try std.testing.expectEqualStrings("ac", heard.items);
}

test "a sequence cut below what the sinks were handed takes their place back with it, and one cut above does not" {
    var held: Subscriptions(u64) = .empty;
    held.reached(.fromRaw(5));
    held.cutTo(.fromRaw(7));
    try expect.equal(Seq.fromRaw(5), held.delivered);
    held.cutTo(.fromRaw(3));
    try expect.equal(Seq.fromRaw(3), held.delivered);
}
