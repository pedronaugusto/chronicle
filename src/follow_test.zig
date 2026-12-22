//! Readers that go on as records are appended: what a follower returns when
//! the log is compacted, cut or left with a failed write under it, and what
//! it says of the records it could not return.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const seam = @import("airlock.testing");
const Seq = chronicle.Seq;

const Event = union(enum) {
    counted: u32,
};

const Journal = chronicle.Journal(Event);

/// A journal's directory under a fresh temporary one.
const Place = struct {
    tmp: testing.TmpDir,
    path: []u8,

    fn init() !Place {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        return .{ .tmp = tmp, .path = try Io.Dir.path.join(testing.allocator, &.{ root, "log" }) };
    }

    fn deinit(p: *Place) void {
        testing.allocator.free(p.path);
        p.tmp.cleanup();
    }
};

const by_four: Journal.Options = .{ .sync = .never, .max_segment_records = .fromRaw(4) };

/// Appends the records `first` through `last`, each counting its own number
/// and `more`.
fn fill(journal: *Journal, first: u32, last: u32, more: u32) !void {
    var i = first;
    while (i <= last) : (i += 1) _ = try journal.append(testing.io, .fromRaw(i), .{ .counted = i + more }, .{});
}

/// The follower's next records are `first` through `last`, with none lost
/// before any of them.
fn expectRun(follower: *Journal.Follower, first: u32, last: u32) !void {
    var i = first;
    while (i <= last) : (i += 1) {
        const record = (try follower.next(testing.io)).?;
        try expect.equal(Seq.fromRaw(i), record.seq);
        try expect.equal(i, record.event.counted);
        try expect.equal(@as(?Seq, null), follower.lost());
        try expect.equal(Seq.fromRaw(i), follower.cursor());
    }
}

/// The follower has nothing more to return, and lost nothing.
fn expectCaughtUp(follower: *Journal.Follower) !void {
    try testing.expect((try follower.next(testing.io)) == null);
    try expect.equal(@as(?Seq, null), follower.lost());
}

test "a follower reads on across a compaction" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    const follower = try journal.follow(io, chronicle.beginning);
    defer follower.deinit(io);
    try expectCaughtUp(follower);

    // Part-way through a pass, its segment rewritten under another name.
    try fill(journal, 1, 10, 0);
    try expectRun(follower, 1, 6);
    try journal.compact(io, .fromRaw(5));
    try expectRun(follower, 7, 10);
    try expectCaughtUp(follower);

    // The segment it stopped in removed whole, then, between two passes, the
    // one it stopped in rewritten.
    try fill(journal, 11, 14, 0);
    try expectRun(follower, 11, 12);
    try journal.compact(io, .fromRaw(12));
    try expectRun(follower, 13, 14);
    try expectCaughtUp(follower);
    try fill(journal, 15, 16, 0);
    try journal.compact(io, .fromRaw(13));
    try expectRun(follower, 15, 16);
    try expectCaughtUp(follower);

    // And everything it has read: the next record is still the next.
    try journal.compact(io, .fromRaw(16));
    try expectCaughtUp(follower);
    try fill(journal, 17, 17, 0);
    try expectRun(follower, 17, 17);
}

test "a follower reports the first number it lost" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    try fill(journal, 1, 10, 0);
    const follower = try journal.follow(io, chronicle.beginning);
    defer follower.deinit(io);
    try expectRun(follower, 1, 4);

    // The pass has the segment of 5 to 8 before it, and no file of it open.
    try journal.compact(io, .fromRaw(6));
    try expect.equal(Seq.fromRaw(7), (try follower.next(io)).?.seq);
    try expect.equal(Seq.fromRaw(5), follower.lost().?);
    try expectRun(follower, 8, 10);
    try expectCaughtUp(follower);

    // Everything after the cursor gone, and nothing newer: said at once, and
    // again with the record that comes.
    try fill(journal, 11, 13, 0);
    try journal.compact(io, .fromRaw(13));
    try testing.expect((try follower.next(io)) == null);
    try expect.equal(Seq.fromRaw(11), follower.lost().?);
    try expect.equal(Seq.fromRaw(13), follower.cursor());
    try fill(journal, 14, 15, 0);
    try expect.equal(Seq.fromRaw(14), (try follower.next(io)).?.seq);
    try expect.equal(Seq.fromRaw(11), follower.lost().?);
    try expectRun(follower, 15, 15);
    try expectCaughtUp(follower);

    // One that starts before what the log holds has lost it at the start.
    const late = try journal.follow(io, .fromRaw(2));
    defer late.deinit(io);
    try expect.equal(Seq.fromRaw(3), late.lost().?);
    try expect.equal(Seq.fromRaw(13), late.cursor());
    try expect.equal(Seq.fromRaw(14), (try late.next(io)).?.seq);
    try expect.equal(Seq.fromRaw(3), late.lost().?);
    try expectRun(late, 15, 15);

    // One that starts past the newest is not handed the records up to there.
    const early = try journal.follow(io, .fromRaw(16));
    defer early.deinit(io);
    try expectCaughtUp(early);
    try fill(journal, 16, 17, 0);
    try expectRun(early, 17, 17);
}

test "a follower reports a record its stream's truncation removed" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    const stream = try chronicle.Stream.of("s");
    try fill(journal, 1, 1, 0);
    for (2..5) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), .{ .counted = @intCast(i) }, .{ .stream = .{ .id = stream } });
    try fill(journal, 5, 5, 0);
    const follower = try journal.follow(io, .fromRaw(1));
    defer follower.deinit(io);
    // The stream's first two, the second and the third record of the log.
    try journal.truncateStreamBefore(io, stream, .fromRaw(3));
    try journal.compact(io, chronicle.beginning);
    try expect.equal(Seq.fromRaw(4), (try follower.next(io)).?.seq);
    try expect.equal(Seq.fromRaw(2), follower.lost().?);
    try expectRun(follower, 5, 5);
}

/// What became of the log after a follower had read its six records and the
/// ones after the fourth were cut.
const Cut = enum {
    /// Nothing was appended.
    shorter,
    /// Two others are where the fifth and the sixth were.
    as_long,
    /// And two more after those.
    longer,
    /// And the log compacted up to the sixth, which only the seventh's link
    /// still names.
    compacted,
};

fn rewrite(journal: *Journal, cut: Cut) !void {
    try journal.truncateAfter(testing.io, .fromRaw(4));
    switch (cut) {
        .shorter => {},
        .as_long => try fill(journal, 5, 6, 100),
        .longer => try fill(journal, 5, 8, 100),
        .compacted => {
            try fill(journal, 5, 8, 100);
            try journal.compact(testing.io, .fromRaw(6));
        },
    }
}

test "a follower of a truncated log is HistoryRewritten" {
    const io = testing.io;
    for (std.enums.values(Cut)) |cut| {
        var place = try Place.init();
        defer place.deinit();
        const journal = try Journal.open(testing.allocator, io, place.path, by_four);
        defer journal.deinit(io);
        try fill(journal, 1, 6, 0);
        const follower = try journal.follow(io, chronicle.beginning);
        defer follower.deinit(io);
        try expectRun(follower, 1, 6);
        try expectCaughtUp(follower);
        // Started at the newest record, and never handed one.
        const waiting = try journal.follow(io, .fromRaw(6));
        defer waiting.deinit(io);
        // Part-way through a pass.
        const reading = try journal.follow(io, chronicle.beginning);
        defer reading.deinit(io);
        try expectRun(reading, 1, 5);

        try rewrite(journal, cut);
        // Said again each time it is asked.
        for (0..2) |_| {
            try expect.failure(error.HistoryRewritten, follower.next(io));
            try expect.equal(Seq.fromRaw(6), follower.cursor());
        }
        try expect.failure(error.HistoryRewritten, waiting.next(io));
        while (reading.next(io)) |record| {
            // What it had read ahead of the cut, never what replaced it.
            try testing.expect(record.?.event.counted < 100);
        } else |err| try expect.equal(error.HistoryRewritten, err);
    }
}

test "a follower goes on after a cut of records it had not read" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    try fill(journal, 1, 6, 0);
    const follower = try journal.follow(io, chronicle.beginning);
    defer follower.deinit(io);
    try expectRun(follower, 1, 6);
    try expectCaughtUp(follower);
    try fill(journal, 7, 9, 0);
    try journal.truncateAfter(io, .fromRaw(6));
    try expectCaughtUp(follower);
    try fill(journal, 7, 7, 100);
    try expect.equal(@as(u32, 107), (try follower.next(io)).?.event.counted);
    try expect.equal(@as(?Seq, null), follower.lost());
}

test "a follower stops before the bytes of a failed write" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, .{});
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), .{ .counted = 1 }, .{});

    // The record reaches the file and the answer saying so is lost.
    try fio.setPlan(&.{.{
        .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } },
        .fault = .{ .fail_after = error.InputOutput },
    }});
    try expect.failure(error.WriteFailed, journal.append(io, .fromRaw(2), .{ .counted = 2 }, .{}));
    try fio.setPlan(&.{});
    const name = try Io.Dir.path.join(testing.allocator, &.{ "log", &chronicle.segmentName(.fromRaw(1)) });
    defer testing.allocator.free(name);
    const bytes = try place.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.find(u8, bytes, "{\"seq\":2,") != null);

    const follower = try journal.follow(io, chronicle.beginning);
    defer follower.deinit(io);
    try expect.equal(Seq.fromRaw(1), (try follower.next(io)).?.seq);
    for (0..2) |_| try testing.expect((try follower.next(io)) == null);
    // Published once it has been read back.
    try expect.equal(Seq.fromRaw(2), try journal.reconcile(io));
    try expect.equal(Seq.fromRaw(2), (try follower.next(io)).?.seq);
    try expect.equal(@as(?Seq, null), follower.lost());
}

test "a follower of a read journal returns what its refresh found, across the writer's compactions" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const writer = try Journal.open(testing.allocator, io, place.path, by_four);
    defer writer.deinit(io);
    try fill(writer, 1, 3, 0);
    var options = by_four;
    options.access = .read;
    const reader = try Journal.open(testing.allocator, io, place.path, options);
    defer reader.deinit(io);
    const follower = try reader.follow(io, chronicle.beginning);
    defer follower.deinit(io);

    // In the segment the reader knows, and past the newest it knows.
    try fill(writer, 4, 6, 0);
    try expectRun(follower, 1, 3);
    try expectCaughtUp(follower);
    try reader.refresh(io);
    try expectRun(follower, 4, 6);
    try expectCaughtUp(follower);

    try fill(writer, 7, 7, 0);
    try writer.compact(io, .fromRaw(5));
    try reader.refresh(io);
    try expectRun(follower, 7, 7);

    // Files that went since the reader last looked are an error, and the
    // same follower goes on once it has looked again.
    try fill(writer, 8, 10, 0);
    try reader.refresh(io);
    try writer.compact(io, .fromRaw(9));
    try expect.failure(error.FileNotFound, follower.next(io));
    try reader.refresh(io);
    try expect.equal(Seq.fromRaw(10), (try follower.next(io)).?.seq);
    try expect.equal(Seq.fromRaw(8), follower.lost().?);
}

test "a follower waits for a record after its cursor, and no longer than its timeout" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    const follower = try journal.follow(io, chronicle.beginning);
    defer follower.deinit(io);
    const shortly: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } };
    try expect.failure(error.Timeout, follower.wait(io, shortly));
    try fill(journal, 1, 1, 0);
    // There is one, however long ago the wait was to end.
    try follower.wait(io, .{ .duration = .{ .raw = .zero, .clock = .awake } });
    try follower.wait(io, .none);
    try expectRun(follower, 1, 1);
    try expect.failure(error.Timeout, follower.wait(io, shortly));
}

test "a follower and what it starts from are released at every allocation that fails" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    {
        const journal = try Journal.open(testing.allocator, io, place.path, by_four);
        defer journal.deinit(io);
        try fill(journal, 1, 6, 0);
    }
    const Follow = struct {
        fn run(gpa: std.mem.Allocator, inner: Io, path: []const u8) !void {
            const journal = try Journal.open(gpa, inner, path, .{ .access = .read, .tail_records = .fromRaw(0) });
            defer journal.deinit(inner);
            const follower = try journal.follow(inner, .fromRaw(2));
            defer follower.deinit(inner);
            for (3..7) |i| try expect.equal(Seq.fromRaw(i), (try follower.next(inner)).?.seq);
            try testing.expect((try follower.next(inner)) == null);
        }
    };
    var no_resize: shakedown.alloc.NoResize = .init(testing.allocator);
    try testing.checkAllAllocationFailures(no_resize.allocator(), Follow.run, .{ io, place.path });
}

//========================================================================
// Beside the writer, in every order.
//========================================================================

const os = builtin.target.os.tag;
/// The simulated disk's names, as this platform's file systems compare them.
const names: @FieldType(shakedown.Sim.Fs.Options, "names") = if (os.isDarwin()) .darwin else if (os == .windows) .windows else .posix;

/// The last record the writer appends.
const newest = 4;

/// Follows the journal to `newest`: each record is the one after the last
/// returned, or `lost` names that one.
fn followAll(io: Io, journal: *Journal) !void {
    const follower = try journal.follow(io, chronicle.beginning);
    defer follower.deinit(io);
    var seen: Seq = chronicle.beginning;
    while (seen.compare(.fromRaw(newest)) == .lt) {
        while (try follower.next(io)) |record| {
            if (!record.seq.eql(.fromRaw(record.event.counted))) return error.RecordTorn;
            const wanted = try seen.successor();
            if (record.seq.eql(wanted)) {
                if (follower.lost() != null) return error.LostNothing;
            } else {
                const lost = follower.lost() orelse return error.LossUnsaid;
                if (!lost.eql(wanted)) return error.WrongLoss;
            }
            seen = record.seq;
        }
        if (seen.compare(.fromRaw(newest)) == .lt) try follower.wait(io, .none);
    }
}

/// Three records in segments of two; while a follower reads, a compaction
/// that rewrites the first segment, and one more record.
fn compacting(io: Io) !void {
    const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
    defer h.destroy();
    const hooked = h.io();
    const journal = try Journal.open(testing.allocator, hooked, "log", .{ .sync = .never, .max_segment_records = .fromRaw(2) });
    defer journal.deinit(hooked);
    for (1..newest) |i| _ = try journal.append(hooked, .fromRaw(@intCast(i)), .{ .counted = @intCast(i) }, .{});
    var following = try hooked.concurrent(followAll, .{ hooked, journal });
    defer following.cancel(hooked) catch |err| {
        // Cancellation joins the task; its error was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    try journal.compact(hooked, .fromRaw(1));
    _ = try journal.append(hooked, .fromRaw(newest), .{ .counted = newest }, .{});
    try following.await(hooked);
}

fn body(_: void, c: *shakedown.Case) anyerror!void {
    const sim = try c.sim(.{ .fs = .{ .names = names } });
    switch (sim.run(compacting, .{sim.io()})) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

test "a follower meets a compaction and an append in every order within one preemption" {
    const searched = try shakedown.explore(testing.allocator, {}, body, .{ .preemptions = 1 });
    try testing.expect(searched.complete);
    // The writer and the follower take turns: one schedule would prove nothing.
    try testing.expect(searched.runs > 1);
}
