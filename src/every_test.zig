//! `Sync.every`: what waits for a sync and what brings one, inside a shakedown
//! `Sim`, whose clock moves only as its tasks sleep. That no power cut takes
//! more than it says is `crash_test.zig`'s.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const seam = @import("airlock.testing");
const Seq = chronicle.Seq;

const Event = union(enum) {
    counted: u32,
};
const Journal = chronicle.Journal(Event);

const os = builtin.target.os.tag;
/// The simulated disk's names, as this platform's file systems compare them.
const names: @FieldType(shakedown.Sim.Fs.Options, "names") = if (os.isDarwin()) .darwin else if (os == .windows) .windows else .posix;

/// `f` as the one program of a simulation with a disk.
fn simulate(comptime f: anytype) !void {
    const Program = struct {
        fn run(io: Io) !void {
            const h = try seam.Seam.create(testing.allocator, io, .{});
            defer h.destroy();
            return f(h);
        }
    };
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names } });
    defer sim.deinit();
    switch (sim.run(Program.run, .{sim.io()})) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

fn open(io: Io, every: chronicle.Every) !*Journal {
    return Journal.open(testing.allocator, io, "log", .{ .sync = .{ .every = every } });
}

fn add(io: Io, journal: *Journal, n: u32) !Journal.Appended {
    return journal.append(io, .fromRaw(n), .{ .counted = n }, .{});
}

fn expectDurable(io: Io, journal: *Journal, seq: u64) !void {
    try expect.equal(@as(?Seq, .fromRaw(seq)), (try journal.status(io)).durable);
}

fn byRecords(h: *seam.Seam) !void {
    const io = h.io();
    const journal = try open(io, .{ .records = .fromRaw(3) });
    defer journal.deinit(io);
    for ([_]bool{ false, false, true, false, false, true, false }, 1..) |durable, n| {
        const told = try add(io, journal, @intCast(n));
        try expect.equal(durable, told.durable);
        try expectDurable(io, journal, n / 3 * 3);
    }
    // One that asks to wait counts like another.
    const two = [2]Journal.Entry{ .{ .at = .fromRaw(8), .event = .{ .counted = 8 } }, .{ .at = .fromRaw(9), .event = .{ .counted = 9 } } };
    try testing.expect((try journal.appendAll(io, &two, .{ .durability = .deferred })).durable);
    try testing.expect(!(try add(io, journal, 10)).durable);
    try expect.equal(Seq.fromRaw(10), try journal.sync(io));
    try expectDurable(io, journal, 10);
    // All of them are: there is nothing to sync.
    const before = h.syncs();
    try expect.equal(Seq.fromRaw(10), try journal.sync(io));
    try expect.equal(before, h.syncs());
}

test "a sync comes with the record that makes so many wait" {
    try simulate(byRecords);
}

fn byBytes(h: *seam.Seam) !void {
    const io = h.io();
    const journal = try open(io, .{ .bytes = .fromRaw(1000) });
    defer journal.deinit(io);
    var waiting: u64 = 0;
    var syncs: usize = 0;
    for (1..60) |n| {
        const before = (try journal.stats(io)).bytes;
        const told = try add(io, journal, @intCast(n));
        waiting += (try (try journal.stats(io)).bytes.sub(before)).raw();
        try expect.equal(waiting >= 1000, told.durable);
        if (told.durable) {
            waiting = 0;
            syncs += 1;
        }
    }
    try testing.expect(syncs > 1);
}

test "a sync comes with the record that makes so many bytes wait" {
    try simulate(byBytes);
}

fn byTime(h: *seam.Seam) !void {
    const io = h.io();
    const journal = try open(io, .{ .after = .fromRaw(100) });
    defer journal.deinit(io);
    try testing.expect(!(try add(io, journal, 1)).durable);
    try io.sleep(.fromMilliseconds(60), .awake);
    try testing.expect(!(try add(io, journal, 2)).durable);
    try io.sleep(.fromMilliseconds(60), .awake);
    // The first has waited 120.
    try testing.expect((try add(io, journal, 3)).durable);
    // The wait starts again with the next, however long after it comes.
    try io.sleep(.fromMilliseconds(500), .awake);
    try testing.expect(!(try add(io, journal, 4)).durable);
}

test "a sync comes with an append once the oldest that waits has waited so long" {
    try simulate(byTime);
}

fn kept(h: *seam.Seam) !void {
    const io = h.io();
    const journal = try open(io, .{ .after = .fromRaw(100) });
    defer journal.deinit(io);
    var keeping = try io.concurrent(Journal.keepSynced, .{ journal, io });
    errdefer keeping.cancel(io) catch |err| std.log.debug("task cleanup: {t}", .{err});
    try io.sleep(.fromMilliseconds(300), .awake);
    for (0..3) |round| {
        const n: u32 = @intCast(round * 2);
        try testing.expect(!(try add(io, journal, n + 1)).durable);
        try io.sleep(.fromMilliseconds(60), .awake);
        try testing.expect(!(try add(io, journal, n + 2)).durable);
        try expectDurable(io, journal, n);
        try io.sleep(.fromMilliseconds(60), .awake);
        try expectDurable(io, journal, n + 2);
    }
    // With nothing waiting it syncs nothing.
    const before = h.syncs();
    try io.sleep(.fromMilliseconds(1000), .awake);
    try expect.equal(before, h.syncs());

    // A sync that fails is its caller's to hear of.
    _ = try add(io, journal, 7);
    h.setPlan(&.{
        seam.always(.sync_full, seam.io_error),
        seam.always(.sync_data, seam.io_error),
        seam.always(.sync_plain, seam.io_error),
        seam.always(.sync_barrier, seam.io_error),
    });
    const ended = keeping.await(io);
    h.setPlan(&.{});
    try testing.expect(if (ended) |_| false else |err| err != error.Canceled);
    try testing.expect((try journal.status(io)).persistence_failed);
    try expectDurable(io, journal, 6);
    try testing.expectError(error.Poisoned, journal.sync(io));
    try expect.equal(Seq.fromRaw(7), try journal.reconcile(io));

    var again = try io.concurrent(Journal.keepSynced, .{ journal, io });
    try io.sleep(.fromMilliseconds(1), .awake);
    try testing.expectError(error.Canceled, again.cancel(io));
}

test "keepSynced syncs what has waited so long with no append to look, until canceled" {
    try simulate(kept);
}

fn nothingToKeep(h: *seam.Seam) !void {
    const io = h.io();
    for ([_]chronicle.Sync{ .always, .on_segment, .never, .{ .every = .{} }, .{ .every = .{ .records = .fromRaw(2) } } }) |sync| {
        const journal = try Journal.open(testing.allocator, io, "log", .{ .sync = sync });
        defer journal.deinit(io);
        try journal.keepSynced(io);
        // Whatever the policy, one asked for is made.
        const told = try add(io, journal, 1);
        try expect.equal(sync == .always, told.durable);
        try expect.equal(told.seq, try journal.sync(io));
        try expect.equal(@as(?Seq, told.seq), (try journal.status(io)).durable);
    }
    const reader = try Journal.open(testing.allocator, io, "log", .{ .access = .read });
    defer reader.deinit(io);
    try testing.expectError(error.ReadOnly, reader.keepSynced(io));
    try testing.expectError(error.ReadOnly, reader.sync(io));
    try expect.equal(@as(?Seq, null), (try reader.status(io)).durable);
}

test "sync works under every policy, and keepSynced ends at once where nothing is to be kept" {
    try simulate(nothingToKeep);
}
