//! Sinks: which records each is handed, once and in order, whatever another
//! one does, and how one that was left behind is made whole again.

const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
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

/// A fold that is the records it was handed. It has no `resetFn`, and a call
/// that fails changes nothing.
const Kept = struct {
    records: std.ArrayList(Held) = .empty,
    /// The record it fails at, for as long as this names one.
    fails_at: Seq = chronicle.beginning,
    calls: usize = 0,
    sink: Journal.Sink = .{ .applyFn = apply },

    const Held = struct { seq: Seq, counted: u32 };

    fn deinit(kept: *Kept) void {
        kept.records.deinit(testing.allocator);
    }

    fn apply(sink: *Journal.Sink, _: Io, record: Journal.Record) Journal.SinkError!void {
        const kept: *Kept = @fieldParentPtr("sink", sink);
        kept.calls += 1;
        if (record.seq.eql(kept.fails_at)) return error.Failed;
        try kept.records.append(testing.allocator, .{ .seq = record.seq, .counted = record.event.counted });
    }

    /// It holds what a replay after `from` reads.
    fn expectReplay(kept: *const Kept, journal: *Journal, from: Seq) !void {
        const walk = try journal.replay(testing.io, from);
        defer walk.deinit(testing.io);
        for (kept.records.items) |held| {
            const record = (try walk.next(testing.io)) orelse return error.TestUnexpectedRecord;
            try expect.equal(record.seq, held.seq);
            try expect.equal(record.event.counted, held.counted);
        }
        try testing.expect((try walk.next(testing.io)) == null);
    }
};

/// A fold that starts again from the journal's snapshot, which is its sum as
/// eight bytes, and that a failed call leaves in pieces.
const Summed = struct {
    journal: *Journal,
    sum: u64 = 0,
    fails: bool = false,
    resets: usize = 0,
    /// The records after this one are cut while it first starts again.
    cuts_to: ?Seq = null,
    sink: Journal.Sink = .{ .applyFn = apply, .resetFn = reset },

    fn apply(sink: *Journal.Sink, _: Io, record: Journal.Record) Journal.SinkError!void {
        const summed: *Summed = @fieldParentPtr("sink", sink);
        summed.sum += record.event.counted;
        if (summed.fails) {
            summed.sum = 1 << 40;
            return error.Failed;
        }
    }

    fn reset(sink: *Journal.Sink, io: Io) Journal.SinkError!Seq {
        const summed: *Summed = @fieldParentPtr("sink", sink);
        summed.resets += 1;
        const found = summed.journal.loadSnapshot(testing.allocator, io) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Failed,
        };
        defer if (found) |snapshot| snapshot.deinit();
        if (summed.cuts_to) |seq| {
            summed.cuts_to = null;
            summed.journal.truncateAfter(io, seq) catch return error.Failed;
        }
        const snapshot = found orelse {
            summed.sum = 0;
            return chronicle.beginning;
        };
        summed.sum = std.mem.bytesToValue(u64, snapshot.state[0..8]);
        return snapshot.seq;
    }
};

fn expectStale(journal: *Journal, stale: usize) !void {
    try expect.equal(stale, (try journal.status(testing.io)).stale_sinks);
}

//========================================================================
// A sink that fails.
//========================================================================

test "a failed sink is handed the same record again, once" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    var options = by_four;
    options.tail_records = .fromRaw(3);
    const journal = try Journal.open(testing.allocator, io, place.path, options);
    defer journal.deinit(io);
    var kept: Kept = .{ .fails_at = .fromRaw(2) };
    defer kept.deinit();
    try journal.subscribe(io, &.{&kept.sink}, chronicle.beginning);
    try expectStale(journal, 0);

    try fill(journal, 1, 2, 0);
    try expect.equal(@as(usize, 2), kept.calls);
    try expectStale(journal, 1);
    // The same record with the next append, and none past it.
    try fill(journal, 3, 3, 0);
    try expect.equal(@as(usize, 3), kept.calls);
    try expect.equal(@as(usize, 1), kept.records.items.len);
    // Then that record and the rest, each once.
    kept.fails_at = chronicle.beginning;
    try fill(journal, 4, 4, 0);
    try expect.equal(@as(usize, 6), kept.calls);
    try kept.expectReplay(journal, chronicle.beginning);
    try expectStale(journal, 0);

    // One failed call for a batch, however many records come after it.
    kept.fails_at = .fromRaw(6);
    _ = try journal.appendAll(io, &.{
        .{ .at = .fromRaw(5), .event = .{ .counted = 5 } },
        .{ .at = .fromRaw(6), .event = .{ .counted = 6 } },
        .{ .at = .fromRaw(7), .event = .{ .counted = 7 } },
        .{ .at = .fromRaw(8), .event = .{ .counted = 8 } },
    }, .{});
    try expect.equal(@as(usize, 8), kept.calls);

    // Once memory no longer holds the record, no append offers it: only
    // `recover` reads it back.
    try fill(journal, 9, 16, 0);
    kept.fails_at = chronicle.beginning;
    const calls = kept.calls;
    try fill(journal, 17, 17, 0);
    try expect.equal(calls, kept.calls);
    try expectStale(journal, 1);
    try journal.recover(io, &.{&kept.sink});
    try expect.equal(calls + 12, kept.calls);
    try kept.expectReplay(journal, chronicle.beginning);
    try expectStale(journal, 0);

    // A sink that has everything is not called for it.
    try journal.recover(io, &.{&kept.sink});
    try expect.equal(calls + 12, kept.calls);
    try fill(journal, 18, 18, 0);
    try kept.expectReplay(journal, chronicle.beginning);
}

test "a failing sink leaves the others current" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    var folds: [3]Kept = @splat(.{});
    defer for (&folds) |*fold| fold.deinit();
    try journal.subscribe(io, &.{ &folds[0].sink, &folds[1].sink, &folds[2].sink }, chronicle.beginning);
    folds[1].fails_at = .fromRaw(3);
    try fill(journal, 1, 6, 0);
    for ([_]usize{ 0, 2 }) |i| {
        try expect.equal(@as(usize, 6), folds[i].calls);
        try folds[i].expectReplay(journal, chronicle.beginning);
    }
    try expect.equal(@as(usize, 2), folds[1].records.items.len);
    try expectStale(journal, 1);
    // Nor does it when they are brought on together, and its error is told.
    try expect.failure(error.Failed, journal.recover(io, &.{ &folds[0].sink, &folds[1].sink }));
    try expect.equal(@as(usize, 6), folds[0].calls);

    // One subscribed beside it starts from where it asks to.
    var late: Kept = .{};
    defer late.deinit();
    try journal.subscribe(io, &.{&late.sink}, .fromRaw(4));
    try late.expectReplay(journal, .fromRaw(4));
}

test "an append succeeds while a sink fails" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    var summed: Summed = .{ .journal = journal, .fails = true };
    var kept: Kept = .{ .fails_at = .fromRaw(1) };
    defer kept.deinit();
    try journal.subscribe(io, &.{ &summed.sink, &kept.sink }, chronicle.beginning);
    try expect.equal(Seq.fromRaw(1), (try journal.append(io, .fromRaw(1), .{ .counted = 1 }, .{})).seq);
    try expect.equal(Seq.fromRaw(3), (try journal.appendAll(io, &.{
        .{ .at = .fromRaw(2), .event = .{ .counted = 2 } },
        .{ .at = .fromRaw(3), .event = .{ .counted = 3 } },
    }, .{})).seq);
    const status = try journal.status(io);
    try testing.expect(!status.persistence_failed);
    try expect.equal(@as(usize, 2), status.stale_sinks);
    // The one that can start again is not called until it is asked to.
    try expect.equal(@as(u64, 1 << 40), summed.sum);
    try journal.refresh(io);
    try expect.equal(@as(usize, 0), summed.resets);
    summed.fails = false;
    try fill(journal, 4, 4, 0);
    try expect.equal(@as(u64, 1 << 40), summed.sum);
    try journal.recover(io, &.{&summed.sink});
    try expect.equal(@as(u64, 1 + 2 + 3 + 4), summed.sum);
    try fill(journal, 5, 5, 0);
    try expect.equal(@as(u64, 15), summed.sum);
}

test "an append reads no file for a stale sink" {
    const fio = try shakedown.FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, .{ .sync = .never, .tail_records = .fromRaw(2) });
    defer journal.deinit(io);
    var kept: Kept = .{ .fails_at = .fromRaw(1) };
    defer kept.deinit();
    var summed: Summed = .{ .journal = journal, .fails = true };
    try journal.subscribe(io, &.{ &kept.sink, &summed.sink }, chronicle.beginning);
    const Reads = struct {
        fn of(f: *const shakedown.FaultIo) u64 {
            return f.count(.fileReadPositional) + f.count(.file_read_streaming) + f.count(.dirOpenFile);
        }
    };
    const before = Reads.of(fio);
    for (1..11) |i| _ = try journal.append(io, .fromRaw(@intCast(i)), .{ .counted = @intCast(i) }, .{});
    try expect.equal(before, Reads.of(fio));
    try expect.equal(@as(usize, 2), (try journal.status(io)).stale_sinks);
    // The records it is behind by are on the disk alone.
    kept.fails_at = chronicle.beginning;
    try journal.recover(io, &.{&kept.sink});
    try testing.expect(Reads.of(fio) > before);
    try expect.equal(@as(usize, 10), kept.records.items.len);
}

test "a refresh hands a stale sink what it missed from the disk, and does not fail with it" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const writer = try Journal.open(testing.allocator, io, place.path, by_four);
    defer writer.deinit(io);
    const reader = try Journal.open(testing.allocator, io, place.path, .{ .access = .read, .tail_records = .fromRaw(1) });
    defer reader.deinit(io);
    var kept: Kept = .{ .fails_at = .fromRaw(3) };
    defer kept.deinit();
    try reader.subscribe(io, &.{&kept.sink}, chronicle.beginning);
    try fill(writer, 1, 6, 0);
    try reader.refresh(io);
    try expect.equal(@as(usize, 2), kept.records.items.len);
    try expectStale(reader, 1);
    kept.fails_at = chronicle.beginning;
    try reader.refresh(io);
    try kept.expectReplay(reader, chronicle.beginning);
    try expectStale(reader, 0);
}

//========================================================================
// Subscribing.
//========================================================================

test "a subscribe a sink fails registers none of them" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    try fill(journal, 1, 6, 0);
    var folds: [2]Kept = @splat(.{});
    defer for (&folds) |*fold| fold.deinit();
    folds[1].fails_at = .fromRaw(3);
    try expect.failure(error.Failed, journal.subscribe(io, &.{ &folds[0].sink, &folds[1].sink }, chronicle.beginning));
    // Nothing past that record was read for the other.
    try expect.equal(@as(usize, 3), folds[0].calls);
    try expectStale(journal, 0);
    try fill(journal, 7, 7, 0);
    try expect.equal(@as(usize, 3), folds[0].calls);

    // And either may be registered now, as one that never was.
    try journal.subscribe(io, &.{&folds[0].sink}, .fromRaw(3));
    try folds[0].expectReplay(journal, chronicle.beginning);
}

test "a sink subscribed past the newest record is not handed the ones up to there" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    try fill(journal, 1, 2, 0);
    var kept: Kept = .{};
    defer kept.deinit();
    try journal.subscribe(io, &.{&kept.sink}, .fromRaw(4));
    try expectStale(journal, 0);
    try fill(journal, 3, 6, 0);
    try expect.equal(@as(usize, 2), kept.calls);
    try kept.expectReplay(journal, .fromRaw(4));
}

test "a subscribe from the beginning of a compacted log is refused" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    try fill(journal, 1, 6, 0);
    try journal.compact(io, .fromRaw(3));
    var kept: Kept = .{};
    defer kept.deinit();
    try expect.failure(error.HistoryDropped, journal.subscribe(io, &.{&kept.sink}, chronicle.beginning));
    try expect.failure(error.HistoryDropped, journal.subscribe(io, &.{&kept.sink}, .fromRaw(2)));
    try expect.equal(@as(usize, 0), kept.calls);
    // What is left is had by asking for it.
    const before = try (try journal.oldestSeq(io)).predecessor();
    try journal.subscribe(io, &.{&kept.sink}, before);
    try expect.equal(@as(usize, 3), kept.calls);
    try kept.expectReplay(journal, before);
}

//========================================================================
// History a sink needed, and is gone.
//========================================================================

test "a stale sink whose record was compacted is HistoryDropped, and the rest go on" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    var stuck: Kept = .{};
    defer stuck.deinit();
    var fine: Kept = .{};
    defer fine.deinit();
    var summed: Summed = .{ .journal = journal };
    try journal.subscribe(io, &.{ &stuck.sink, &fine.sink, &summed.sink }, chronicle.beginning);
    try fill(journal, 1, 2, 0);
    stuck.fails_at = .fromRaw(3);
    summed.fails = true;
    try fill(journal, 3, 6, 0);
    try journal.snapshot(io, std.mem.asBytes(&@as(u64, 1 + 2 + 3 + 4 + 5 + 6)));
    // Neither holds the compaction back.
    try journal.compact(io, .fromRaw(4));
    stuck.fails_at = chronicle.beginning;
    summed.fails = false;
    try fill(journal, 7, 7, 0);
    // Never past the gap.
    try expect.equal(@as(usize, 2), stuck.records.items.len);
    try expect.equal(@as(usize, 7), fine.records.items.len);
    try expectStale(journal, 2);

    try expect.failure(error.HistoryDropped, journal.recover(io, &.{ &stuck.sink, &fine.sink, &summed.sink }));
    try expect.equal(@as(usize, 1), summed.resets);
    try expect.equal(@as(u64, 28), summed.sum);
    try expect.equal(@as(usize, 2), stuck.records.items.len);
    try expectStale(journal, 1);
    try expect.failure(error.HistoryDropped, journal.recover(io, &.{&stuck.sink}));
    try fill(journal, 8, 8, 0);
    try expect.equal(@as(u64, 36), summed.sum);
    try expect.equal(@as(usize, 8), fine.records.items.len);

    // Its way on: dropped, restored, and registered where it was restored to.
    journal.unsubscribe(io, &stuck.sink);
    try expectStale(journal, 0);
    stuck.records.clearRetainingCapacity();
    try journal.subscribe(io, &.{&stuck.sink}, .fromRaw(4));
    try stuck.expectReplay(journal, .fromRaw(4));
}

test "a fold that starts again before what is left is HistoryDropped until its snapshot reaches it" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    var summed: Summed = .{ .journal = journal };
    try journal.subscribe(io, &.{&summed.sink}, chronicle.beginning);
    summed.fails = true;
    try fill(journal, 1, 6, 0);
    summed.fails = false;
    try journal.compact(io, .fromRaw(4));
    // With no snapshot it starts empty, and the first four are gone.
    try expect.failure(error.HistoryDropped, journal.recover(io, &.{&summed.sink}));
    try fill(journal, 7, 7, 0);
    try expect.equal(@as(u64, 0), summed.sum);
    try expectStale(journal, 1);
    try journal.snapshot(io, std.mem.asBytes(&@as(u64, 28)));
    try journal.recover(io, &.{&summed.sink});
    try expect.equal(@as(usize, 2), summed.resets);
    try expect.equal(@as(u64, 28), summed.sum);
    try expectStale(journal, 0);
}

test "a reader's sink is never moved over records the writer removed" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const writer = try Journal.open(testing.allocator, io, place.path, by_four);
    defer writer.deinit(io);
    try fill(writer, 1, 3, 0);
    const reader = try Journal.open(testing.allocator, io, place.path, .{ .access = .read });
    defer reader.deinit(io);
    var kept: Kept = .{};
    defer kept.deinit();
    try reader.subscribe(io, &.{&kept.sink}, chronicle.beginning);
    try fill(writer, 4, 10, 0);
    try writer.compact(io, .fromRaw(6));
    try reader.refresh(io);
    try expect.equal(Seq.fromRaw(10), try reader.lastSeq(io));
    try expect.equal(@as(usize, 3), kept.records.items.len);
    try expectStale(reader, 1);
    try expect.failure(error.HistoryDropped, reader.recover(io, &.{&kept.sink}));
}

test "a truncation leaves a sink with resetFn to be rebuilt" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    var summed: Summed = .{ .journal = journal };
    try journal.subscribe(io, &.{&summed.sink}, chronicle.beginning);
    try fill(journal, 1, 6, 0);
    // A cut of nothing it has is none.
    try journal.truncateAfter(io, .fromRaw(6));
    try expectStale(journal, 0);
    try journal.truncateAfter(io, .fromRaw(4));
    try expectStale(journal, 1);
    // The record that takes the number is not added to the one it replaced.
    try fill(journal, 5, 6, 100);
    try expect.equal(@as(u64, 21), summed.sum);
    try journal.recover(io, &.{&summed.sink});
    try expect.equal(@as(usize, 1), summed.resets);
    try expect.equal(@as(u64, 1 + 2 + 3 + 4 + 105 + 106), summed.sum);
    try expectStale(journal, 0);
    try fill(journal, 7, 7, 0);
    try expect.equal(@as(u64, 228), summed.sum);
}

test "a truncation leaves a sink without resetFn HistoryRewritten" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    var kept: Kept = .{};
    defer kept.deinit();
    var behind: Kept = .{ .fails_at = .fromRaw(4) };
    defer behind.deinit();
    try journal.subscribe(io, &.{ &kept.sink, &behind.sink }, chronicle.beginning);
    try fill(journal, 1, 6, 0);
    try journal.truncateAfter(io, .fromRaw(4));
    try fill(journal, 5, 6, 100);
    try expect.equal(@as(usize, 6), kept.calls);
    try expectStale(journal, 2);
    for (0..2) |_| try expect.failure(error.HistoryRewritten, journal.recover(io, &.{&kept.sink}));
    try expect.equal(@as(usize, 6), kept.calls);
    // One that never had what was cut goes on into what replaced it.
    behind.fails_at = chronicle.beginning;
    try journal.recover(io, &.{&behind.sink});
    try behind.expectReplay(journal, chronicle.beginning);

    journal.unsubscribe(io, &kept.sink);
    kept.records.shrinkRetainingCapacity(4);
    try journal.subscribe(io, &.{&kept.sink}, .fromRaw(4));
    try kept.expectReplay(journal, chronicle.beginning);
    try expectStale(journal, 0);
}

test "a fold that started from records cut meanwhile starts once more" {
    const io = testing.io;
    var place = try Place.init();
    defer place.deinit();
    const journal = try Journal.open(testing.allocator, io, place.path, by_four);
    defer journal.deinit(io);
    var summed: Summed = .{ .journal = journal };
    try journal.subscribe(io, &.{&summed.sink}, chronicle.beginning);
    try fill(journal, 1, 4, 0);
    try journal.snapshot(io, std.mem.asBytes(&@as(u64, 10)));
    summed.fails = true;
    try fill(journal, 5, 6, 0);
    summed.fails = false;
    // The snapshot of four records is in hand when two of them go.
    summed.cuts_to = .fromRaw(2);
    try journal.recover(io, &.{&summed.sink});
    try expect.equal(@as(usize, 2), summed.resets);
    try expect.equal(@as(u64, 3), summed.sum);
    try expectStale(journal, 0);
}

//========================================================================
// Beside another task.
//========================================================================

const os = builtin.target.os.tag;
/// The simulated disk's names, as this platform's file systems compare them.
const names: @FieldType(shakedown.Sim.Fs.Options, "names") = if (os.isDarwin()) .darwin else if (os == .windows) .windows else .posix;

/// A fold that is freed as soon as it is unsubscribed: a call after that, or
/// one still running, is what must not be.
const Leaving = struct {
    journal: *Journal,
    fails: bool = true,
    /// Bumped once it has begun to start again.
    began: aegis.Pulse = .init(),
    calling: bool = false,
    gone: bool = false,
    called_late: bool = false,
    sink: Journal.Sink = .{ .applyFn = apply, .resetFn = reset },

    fn apply(sink: *Journal.Sink, _: Io, _: Journal.Record) Journal.SinkError!void {
        const leaving: *Leaving = @fieldParentPtr("sink", sink);
        if (leaving.gone) leaving.called_late = true;
        if (leaving.fails) return error.Failed;
    }

    fn reset(sink: *Journal.Sink, io: Io) Journal.SinkError!Seq {
        const leaving: *Leaving = @fieldParentPtr("sink", sink);
        leaving.calling = true;
        defer leaving.calling = false;
        leaving.began.bump(io);
        // Waits for the disk and the lock, with the other task let run.
        const found = leaving.journal.loadSnapshot(testing.allocator, io) catch return error.Failed;
        if (found) |snapshot| snapshot.deinit();
        if (leaving.gone) leaving.called_late = true;
        return chronicle.beginning;
    }
};

/// A sink unsubscribed, and an append after it, while another task recovers
/// it.
fn unsubscribing(io: Io) !void {
    const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
    defer h.destroy();
    const hooked = h.io();
    const journal = try Journal.open(testing.allocator, hooked, "log", .{ .sync = .never });
    defer journal.deinit(hooked);
    var leaving: Leaving = .{ .journal = journal };
    try journal.subscribe(hooked, &.{&leaving.sink}, chronicle.beginning);
    _ = try journal.append(hooked, .fromRaw(1), .{ .counted = 1 }, .{});
    leaving.fails = false;
    const Recoverer = struct {
        fn run(inner: Io, j: *Journal, sink: *Journal.Sink) !void {
            try j.recover(inner, &.{sink});
        }
    };
    var recovering = try hooked.concurrent(Recoverer.run, .{ hooked, journal, &leaving.sink });
    defer recovering.cancel(hooked) catch |err| {
        // Cancellation joins the task; its error was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    _ = try leaving.began.waitPast(hooked, .fromRaw(0));
    journal.unsubscribe(hooked, &leaving.sink);
    leaving.gone = true;
    if (leaving.calling) return error.UnsubscribedDuringACall;
    _ = try journal.append(hooked, .fromRaw(2), .{ .counted = 2 }, .{});
    try recovering.await(hooked);
    if (leaving.called_late) return error.CalledAfterUnsubscribe;
}

fn body(_: void, c: *shakedown.Case) anyerror!void {
    const sim = try c.sim(.{ .fs = .{ .names = names } });
    switch (sim.run(unsubscribing, .{sim.io()})) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

test "unsubscribe waits for the recover of its sink" {
    const searched = try shakedown.explore(testing.allocator, {}, body, .{ .preemptions = 1 });
    try testing.expect(searched.complete);
    // The two tasks take turns: one schedule would prove nothing.
    try testing.expect(searched.runs > 1);
}

/// More records than are handed on under the lock, so that a fold over all of
/// them is brought on by a walk that does not hold it.
const long = 1200;
const by_many: Journal.Options = .{ .sync = .never, .max_segment_records = .fromRaw(500), .tail_records = .fromRaw(4) };

/// Appends `count` records in one batch, each counting its own number and
/// `more`.
fn fillAll(io: Io, journal: *Journal, count: usize, more: u32) !void {
    const entries = try testing.allocator.alloc(Journal.Entry, count);
    defer testing.allocator.free(entries);
    const before: usize = @intCast((try journal.lastSeq(io)).raw());
    for (entries, before + 1..) |*entry, i| {
        entry.* = .{ .at = .fromRaw(@intCast(i)), .event = .{ .counted = @intCast(i + more) } };
    }
    _ = try journal.appendAll(io, entries, .{});
}

/// A fold that is the records it was handed, and that at one of them waits
/// until another task has done something to the journal: were the lock held
/// there, neither would ever go on.
const Meeting = struct {
    records: std.ArrayList(Kept.Held) = .empty,
    /// The record it meets the other task at, for as long as this names one.
    meets_at: Seq = chronicle.beginning,
    fails: bool = false,
    resets: usize = 0,
    /// Bumped once it is there.
    reached: aegis.Pulse = .init(),
    /// Bumped once the other task has done its part.
    acted: aegis.Pulse = .init(),
    sink: Journal.Sink = .{ .applyFn = apply },

    fn deinit(meeting: *Meeting) void {
        meeting.records.deinit(testing.allocator);
    }

    fn apply(sink: *Journal.Sink, io: Io, record: Journal.Record) Journal.SinkError!void {
        const meeting: *Meeting = @fieldParentPtr("sink", sink);
        if (meeting.fails) return error.Failed;
        if (record.seq.eql(meeting.meets_at)) {
            meeting.meets_at = chronicle.beginning;
            const seen = meeting.acted.current();
            meeting.reached.bump(io);
            _ = meeting.acted.waitPast(io, seen) catch return error.Failed;
        }
        try meeting.records.append(testing.allocator, .{ .seq = record.seq, .counted = record.event.counted });
    }

    fn reset(sink: *Journal.Sink, _: Io) Journal.SinkError!Seq {
        const meeting: *Meeting = @fieldParentPtr("sink", sink);
        meeting.resets += 1;
        meeting.records.clearRetainingCapacity();
        return chronicle.beginning;
    }

    /// It holds the journal, record for record.
    fn expectWhole(meeting: *const Meeting, io: Io, journal: *Journal) !void {
        const walk = try journal.replay(io, chronicle.beginning);
        defer walk.deinit(io);
        for (meeting.records.items) |held| {
            const record = (try walk.next(io)) orelse return error.TestUnexpectedRecord;
            try expect.equal(record.seq, held.seq);
            try expect.equal(record.event.counted, held.counted);
        }
        try testing.expect((try walk.next(io)) == null);
        try expect.equal(@as(usize, 0), (try journal.status(io)).stale_sinks);
    }
};

/// What the other task does.
const Act = enum {
    append,
    /// The records up to 700 are removed.
    compact,
    /// The records after 550 are cut, and five others take their numbers.
    truncate,
};

fn act(io: Io, journal: *Journal, meeting: *Meeting, seen: aegis.Pulse.Generation, what: Act) !void {
    _ = try meeting.reached.waitPast(io, seen);
    defer meeting.acted.bump(io);
    switch (what) {
        .append => try fillAll(io, journal, 3, 0),
        .compact => try journal.compact(io, .fromRaw(700)),
        .truncate => {
            try journal.truncateAfter(io, .fromRaw(550));
            try fillAll(io, journal, 5, 10_000);
        },
    }
}

/// Subscribes the fold from the beginning, or recovers it, while another task
/// does `what` at the record they meet at.
fn beside(io: Io, journal: *Journal, meeting: *Meeting, what: Act, call: enum { subscribe, recover }) !void {
    var acting = try io.concurrent(act, .{ io, journal, meeting, meeting.reached.current(), what });
    defer acting.cancel(io) catch |err| {
        // Cancellation joins the task; its error was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    switch (call) {
        .subscribe => try journal.subscribe(io, &.{&meeting.sink}, chronicle.beginning),
        .recover => try journal.recover(io, &.{&meeting.sink}),
    }
    try acting.await(io);
}

/// Runs `scenario` in a simulation of its own, on a journal of `long` records.
fn onLongJournal(comptime scenario: fn (Io, *Journal) anyerror!void) !void {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names } });
    defer sim.deinit();
    const Run = struct {
        fn run(io: Io) !void {
            const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
            defer h.destroy();
            const hooked = h.io();
            const journal = try Journal.open(testing.allocator, hooked, "log", by_many);
            defer journal.deinit(hooked);
            try fillAll(hooked, journal, long, 0);
            try scenario(hooked, journal);
        }
    };
    switch (sim.run(Run.run, .{sim.io()})) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

fn appendsBeside(io: Io, journal: *Journal) anyerror!void {
    var meeting: Meeting = .{ .meets_at = .fromRaw(5) };
    defer meeting.deinit();
    try beside(io, journal, &meeting, .append, .subscribe);
    try expect.equal(@as(usize, long + 3), meeting.records.items.len);
    try meeting.expectWhole(io, journal);
    try fillAll(io, journal, 1, 0);
    try meeting.expectWhole(io, journal);

    // And while a recover walks as far.
    meeting.fails = true;
    try fillAll(io, journal, long, 0);
    meeting.fails = false;
    meeting.meets_at = .fromRaw(long + 10);
    try beside(io, journal, &meeting, .append, .recover);
    try expect.equal(@as(usize, 2 * long + 7), meeting.records.items.len);
    try meeting.expectWhole(io, journal);
}

test "appends go through while a subscribe walks the disk" {
    try onLongJournal(appendsBeside);
}

fn compactsBeside(io: Io, journal: *Journal) anyerror!void {
    var meeting: Meeting = .{ .meets_at = .fromRaw(5) };
    defer meeting.deinit();
    try expect.failure(error.HistoryDropped, beside(io, journal, &meeting, .compact, .subscribe));
    // It is not registered: nothing is stale, and no append reaches it.
    try expect.equal(@as(usize, 0), (try journal.status(io)).stale_sinks);
    const handed = meeting.records.items.len;
    try testing.expect(handed <= 700);
    try fillAll(io, journal, 1, 0);
    try expect.equal(handed, meeting.records.items.len);
    meeting.records.clearRetainingCapacity();
    try journal.subscribe(io, &.{&meeting.sink}, .fromRaw(700));
    try expect.equal(@as(usize, long + 1 - 700), meeting.records.items.len);
    try meeting.expectWhole(io, journal);
}

test "a subscribe whose next record is removed while it walks is HistoryDropped, and registers nothing" {
    try onLongJournal(compactsBeside);
}

fn truncatesBeside(io: Io, journal: *Journal) anyerror!void {
    for ([_]bool{ false, true }) |restarts| {
        var meeting: Meeting = .{ .meets_at = .fromRaw(600) };
        defer meeting.deinit();
        if (restarts) meeting.sink.resetFn = Meeting.reset;
        try beside(io, journal, &meeting, .truncate, .subscribe);
        // It has records that were cut, and is not taken for a current one.
        try expect.equal(@as(usize, 1), (try journal.status(io)).stale_sinks);
        const handed = meeting.records.items.len;
        try testing.expect(handed >= 600);
        try fillAll(io, journal, 1, 0);
        try expect.equal(handed, meeting.records.items.len);
        try expect.equal(@as(usize, 0), meeting.resets);
        if (restarts) {
            try journal.recover(io, &.{&meeting.sink});
            try meeting.expectWhole(io, journal);
        } else {
            try expect.failure(error.HistoryRewritten, journal.recover(io, &.{&meeting.sink}));
        }
        journal.unsubscribe(io, &meeting.sink);
        try fillAll(io, journal, long, 0);
    }
}

test "a truncation below where a subscribe has got to leaves the sink stale" {
    try onLongJournal(truncatesBeside);
}

fn truncatesBesideRecover(io: Io, journal: *Journal) anyerror!void {
    var meeting: Meeting = .{ .meets_at = .fromRaw(600) };
    defer meeting.deinit();
    meeting.sink.resetFn = Meeting.reset;
    try journal.subscribe(io, &.{&meeting.sink}, .fromRaw(long));
    meeting.fails = true;
    try fillAll(io, journal, 1, 0);
    meeting.fails = false;
    try beside(io, journal, &meeting, .truncate, .recover);
    try expect.equal(@as(usize, 2), meeting.resets);
    try expect.equal(@as(usize, 555), meeting.records.items.len);
    try meeting.expectWhole(io, journal);
}

test "a truncation below where a recover has got to starts the fold once more" {
    try onLongJournal(truncatesBesideRecover);
}
