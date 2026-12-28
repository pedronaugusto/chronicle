//! Appends that wait for one another: one of them writes for all, under one
//! sync, and each is told how its own went. Inside a shakedown `Sim`, where
//! the test holds the journal's lock while the appends queue, so which of
//! them are together is the test's to say; and in every order.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const shakedown = @import("shakedown");
const expect = shakedown.expect;
const seam = @import("airlock.testing");
const Seq = chronicle.Seq;
const Records = chronicle.Records;

const Event = union(enum) {
    noted: struct { id: u32, text: []const u8 = "" },
};
const Journal = chronicle.Journal(Event);
const Outcome = Journal.AppendError!Journal.Appended;

const os = builtin.target.os.tag;
/// The simulated disk's names, as this platform's file systems compare them.
const names: @FieldType(shakedown.Sim.Fs.Options, "names") = if (os.isDarwin()) .darwin else if (os == .windows) .windows else .posix;

fn noted(id: u32) Journal.Entry {
    return .{ .at = .fromRaw(id), .event = .{ .noted = .{ .id = id } } };
}

/// One task's append.
const Ask = struct {
    entries: []const Journal.Entry,
    options: Journal.AppendAllOptions = .{},
    outcome: Outcome = undefined,

    fn run(io: Io, journal: *Journal, ask: *Ask) void {
        ask.outcome = journal.appendAll(io, ask.entries, ask.options);
    }
};

/// Every one of `asks` in a task of its own, queued in that order while the
/// journal's lock is held, so that the first writes for them all.
fn together(io: Io, journal: *Journal, comptime n: usize, asks: *[n]Ask) !void {
    var tasks: [n]Io.Future(void) = undefined;
    {
        var guard = journal.state.state.acquireUncancelable(io);
        defer guard.deinit(io);
        for (&tasks, asks) |*task, *ask| {
            task.* = try io.concurrent(Ask.run, .{ io, journal, ask });
            // Long enough for it to be waiting.
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }
    for (&tasks) |*task| task.await(io);
}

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

/// The ids of the journal's records are `ids`, in order, and the whole log
/// holds together.
fn expectIds(io: Io, journal: *Journal, ids: []const u32) !void {
    const walk = try journal.replay(io, chronicle.beginning);
    defer walk.deinit(io);
    for (ids, 1..) |id, seq| {
        const record = try walk.next(io) orelse return error.RecordsMissing;
        try expect.equal(Seq.fromRaw(seq), record.seq);
        try expect.equal(id, record.event.noted.id);
    }
    if (try walk.next(io) != null) return error.RecordFromNowhere;
    try expect.equal(Records.fromRaw(ids.len), try journal.verify(io));
}

fn oneSync(h: *seam.Seam) !void {
    const io = h.io();
    const journal = try Journal.open(testing.allocator, io, "log", .{});
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), noted(1).event, .{});

    var before = h.syncs();
    _ = try journal.append(io, .fromRaw(2), noted(2).event, .{});
    const alone = h.syncs() - before;
    try testing.expect(alone > 0);

    var asks = [_]Ask{
        .{ .entries = &.{noted(3)} },
        .{ .entries = &.{ noted(4), noted(5) }, .options = .{ .commit = .atomic } },
        .{ .entries = &.{noted(6)}, .options = .{ .durability = .deferred } },
        .{ .entries = &.{noted(7)}, .options = .{ .expect = .fromRaw(6) } },
        .{ .entries = &.{} },
    };
    before = h.syncs();
    try together(io, journal, asks.len, &asks);
    try expect.equal(alone, h.syncs() - before);
    for (&asks, [_]u64{ 3, 5, 6, 7, 7 }) |*ask, seq| try expect.equal(Seq.fromRaw(seq), (try ask.outcome).seq);
    try expectIds(io, journal, &.{ 1, 2, 3, 4, 5, 6, 7 });

    // Nothing asked to be durable: nothing is synced.
    var deferred = [_]Ask{
        .{ .entries = &.{noted(8)}, .options = .{ .durability = .deferred } },
        .{ .entries = &.{noted(9)}, .options = .{ .durability = .deferred } },
    };
    before = h.syncs();
    try together(io, journal, deferred.len, &deferred);
    try expect.equal(before, h.syncs());
    try expect.equal(Seq.fromRaw(9), try journal.lastSeq(io));

    // On disk each says whether what was before it was durable: the first of
    // the group's records was written after a sync, the others were not.
    const walk = try journal.replay(io, chronicle.beginning);
    defer walk.deinit(io);
    for ([_]bool{ false, false, false, true, true, true, true, false, true }) |unsynced| {
        const record = (try walk.next(io)).?;
        try expect.equal(unsynced, std.mem.containsAtLeast(u8, record.bytes, 1, ",\"u\":1,\"c\":"));
    }
}

test "appends that wait for one another share one sync, and are numbered in the order they came" {
    try simulate(oneSync);
}

const wide: [600]u8 = @splat('w');

/// Appends of which some are refused, through `options`: each is judged as if
/// those before it were written, and what is refused leaves nothing.
fn refusedAlone(h: *seam.Seam, options: Journal.Options) !void {
    const io = h.io();
    const a = try chronicle.Stream.of("a");
    const too_long: Journal.Entry = .{ .at = .fromRaw(0), .event = .{ .noted = .{ .id = 0, .text = &wide } } };
    var opened = options;
    opened.max_record_bytes = .fromRaw(400);
    {
        const journal = try Journal.open(testing.allocator, io, "log", opened);
        defer journal.deinit(io);
        var met: Journal.AppendDiagnostics = .{};
        var asks = [_]Ask{
            .{ .entries = &.{noted(1)}, .options = .{ .stream = .{ .id = a, .expect = .no_stream } } },
            // Its second record is refused with its first staged.
            .{ .entries = &.{ noted(90), too_long }, .options = .{ .stream = .{ .id = a } } },
            .{ .entries = &.{ noted(91), noted(92), too_long }, .options = .{ .commit = .atomic } },
            // The versions and the numbers are those the refused never took.
            .{ .entries = &.{noted(2)}, .options = .{ .stream = .{ .id = a, .expect = .{ .exact = .fromRaw(1) } } } },
            .{ .entries = &.{noted(93)}, .options = .{ .expect = .fromRaw(1), .stream = .{ .id = a }, .diagnostics = &met } },
            .{ .entries = &.{noted(94)}, .options = .{ .stream = .{ .id = a, .expect = .no_stream } } },
            .{ .entries = &.{ noted(3), noted(4) }, .options = .{ .commit = .atomic, .expect = .fromRaw(2) } },
        };
        try together(io, journal, asks.len, &asks);
        try expect.equal(Seq.fromRaw(1), (try asks[0].outcome).seq);
        try testing.expectError(error.RecordTooLarge, asks[1].outcome);
        try testing.expectError(error.RecordTooLarge, asks[2].outcome);
        const second = try asks[3].outcome;
        try expect.equal(Seq.fromRaw(2), second.seq);
        try expect.equal(chronicle.StreamVersion.fromRaw(2), second.version.?);
        try testing.expectError(error.WrongExpectedSeq, asks[4].outcome);
        try expect.equal(Seq.fromRaw(2), met.newest);
        try expect.equal(chronicle.StreamVersion.fromRaw(2), met.version);
        try testing.expectError(error.WrongExpectedVersion, asks[5].outcome);
        try expect.equal(Seq.fromRaw(4), (try asks[6].outcome).seq);
        try expectIds(io, journal, &.{ 1, 2, 3, 4 });
        try expect.equal(chronicle.StreamVersion.fromRaw(2), try journal.streamVersion(io, a));
    }
    const journal = try Journal.open(testing.allocator, io, "log", .{ .verify = .full });
    defer journal.deinit(io);
    try expectIds(io, journal, &.{ 1, 2, 3, 4 });
    try expect.equal(chronicle.StreamVersion.fromRaw(2), try journal.streamVersion(io, a));
}

test "an append refused among others is taken back alone" {
    // Everything in the write buffer; every line in the file before it is
    // taken back, with space reserved ahead and without; and a segment begun
    // by a record that is taken back.
    const Shapes = struct {
        fn buffered(h: *seam.Seam) !void {
            return refusedAlone(h, .{});
        }
        fn written(h: *seam.Seam) !void {
            return refusedAlone(h, .{ .write_buffer_size = .fromRaw(1) });
        }
        fn reserved(h: *seam.Seam) !void {
            return refusedAlone(h, .{ .write_buffer_size = .fromRaw(1), .preallocate_bytes = .fromRaw(4096) });
        }
        fn rotated(h: *seam.Seam) !void {
            return refusedAlone(h, .{ .max_segment_records = .fromRaw(1) });
        }
        fn untailed(h: *seam.Seam) !void {
            return refusedAlone(h, .{ .tail_records = .fromRaw(0) });
        }
    };
    try simulate(Shapes.buffered);
    try simulate(Shapes.written);
    try simulate(Shapes.reserved);
    try simulate(Shapes.rotated);
    try simulate(Shapes.untailed);
}

fn failedSync(h: *seam.Seam) !void {
    const io = h.io();
    const a = try chronicle.Stream.of("a");
    const journal = try Journal.open(testing.allocator, io, "log", .{ .max_record_bytes = .fromRaw(400) });
    defer journal.deinit(io);
    _ = try journal.append(io, .fromRaw(1), noted(1).event, .{ .stream = .{ .id = a } });

    var asks = [_]Ask{
        // Judged by records that are written: its answer stands.
        .{ .entries = &.{noted(90)}, .options = .{ .expect = .fromRaw(7) } },
        .{ .entries = &.{noted(2)}, .options = .{ .stream = .{ .id = a } } },
        .{ .entries = &.{noted(3)}, .options = .{ .durability = .deferred } },
        // Judged by one that was never published: its answer does not.
        .{ .entries = &.{noted(91)}, .options = .{ .expect = .fromRaw(1) } },
        .{ .entries = &.{.{ .at = .fromRaw(0), .event = .{ .noted = .{ .id = 0, .text = &wide } } }} },
    };
    h.setPlan(&.{
        seam.always(.sync_full, seam.io_error),
        seam.always(.sync_data, seam.io_error),
        seam.always(.sync_plain, seam.io_error),
        seam.always(.sync_barrier, seam.io_error),
    });
    try together(io, journal, asks.len, &asks);
    h.setPlan(&.{});

    try testing.expectError(error.WrongExpectedSeq, asks[0].outcome);
    const failed = if (asks[1].outcome) |_| return error.ToldDurable else |err| err;
    try testing.expectError(failed, asks[2].outcome);
    try testing.expectError(failed, asks[3].outcome);
    try testing.expectError(error.RecordTooLarge, asks[4].outcome);
    // None is published, and none is written after them.
    try expect.equal(Seq.fromRaw(1), try journal.lastSeq(io));
    try expect.equal(chronicle.StreamVersion.fromRaw(1), try journal.streamVersion(io, a));
    try testing.expect((try journal.status(io)).persistence_failed);
    var refused = [_]Ask{ .{ .entries = &.{noted(92)} }, .{ .entries = &.{noted(93)} } };
    try together(io, journal, refused.len, &refused);
    for (&refused) |*ask| try testing.expectError(error.PersistenceFailed, ask.outcome);

    // What the disk has after all is what `reconcile` says.
    try expect.equal(Seq.fromRaw(3), try journal.reconcile(io));
    try expect.equal(Seq.fromRaw(4), (try journal.append(io, .fromRaw(4), noted(4).event, .{})).seq);
    try expectIds(io, journal, &.{ 1, 2, 3, 4 });
}

test "a sync that fails has failed for every append that waited for it" {
    try simulate(failedSync);
}

fn shortOfMemory(h: *seam.Seam) !void {
    const io = h.io();
    var n: usize = 0;
    var next: u32 = 1;
    var refusals: usize = 0;
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    const journal = try Journal.open(failing.allocator(), io, "log", .{});
    defer journal.deinit(io);
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(testing.allocator);
    while (true) : (n += 1) {
        const entries = [3]Journal.Entry{ noted(next), noted(next + 1), noted(next + 2) };
        var asks = [_]Ask{
            .{ .entries = entries[0..1] },
            .{ .entries = entries[1..2] },
            .{ .entries = entries[2..3] },
        };
        next += asks.len;
        failing.fail_index = failing.alloc_index + n;
        try together(io, journal, asks.len, &asks);
        const refused = failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        failing.has_induced_failure = false;
        for (&asks) |*ask| {
            if (ask.outcome) |appended| {
                try ids.append(testing.allocator, ask.entries[0].event.noted.id);
                try expect.equal(Seq.fromRaw(ids.items.len), appended.seq);
            } else |err| {
                if (err != error.OutOfMemory) return err;
                refusals += 1;
            }
        }
        if (!refused) break;
    }
    try testing.expect(refusals > 0);
    try testing.expect(!(try journal.status(io)).persistence_failed);
    try expectIds(io, journal, ids.items);
}

test "an append that memory runs out for is refused alone" {
    try simulate(shortOfMemory);
}

/// An append whose task is canceled while the journal's lock is held: `which`
/// of three, the first of which leads.
fn canceledInQueue(h: *seam.Seam, which: usize) !void {
    const io = h.io();
    const journal = try Journal.open(testing.allocator, io, "log", .{});
    defer journal.deinit(io);
    var asks = [_]Ask{
        .{ .entries = &.{noted(0)} },
        .{ .entries = &.{noted(1)} },
        .{ .entries = &.{noted(2)} },
    };
    var tasks: [asks.len]Io.Future(void) = undefined;
    {
        var guard = journal.state.state.acquireUncancelable(io);
        defer guard.deinit(io);
        for (&tasks, &asks) |*task, *ask| {
            task.* = try io.concurrent(Ask.run, .{ io, journal, ask });
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        // It returns with the lock still held: it waits for nobody.
        tasks[which].cancel(io);
        try testing.expectError(error.Canceled, asks[which].outcome);
    }
    var ids: [2]u32 = undefined;
    var n: usize = 0;
    for (&tasks, &asks, 0..) |*task, *ask, i| {
        if (i == which) continue;
        task.await(io);
        try expect.equal(Seq.fromRaw(n + 1), (try ask.outcome).seq);
        ids[n] = @intCast(i);
        n += 1;
    }
    try expectIds(io, journal, &ids);
}

test "an append canceled before it is taken writes nothing, and the others go on" {
    const Which = struct {
        fn leader(h: *seam.Seam) !void {
            return canceledInQueue(h, 0);
        }
        fn next(h: *seam.Seam) !void {
            return canceledInQueue(h, 1);
        }
        fn last(h: *seam.Seam) !void {
            return canceledInQueue(h, 2);
        }
    };
    try simulate(Which.leader);
    try simulate(Which.next);
    try simulate(Which.last);
}

fn canceledOnceTaken(h: *seam.Seam) !void {
    const io = h.io();
    const journal = try Journal.open(testing.allocator, io, "log", .{});
    defer journal.deinit(io);
    // Stands in the task that writes for both, before either is answered.
    const Standing = struct {
        sink: Journal.Sink = .{ .applyFn = apply },
        reached: Io.Event = .unset,
        release: Io.Event = .unset,

        fn apply(sink: *Journal.Sink, inner: Io, _: Journal.Record) Journal.SinkError!void {
            const standing: *@This() = @fieldParentPtr("sink", sink);
            standing.reached.set(inner);
            standing.release.waitUncancelable(inner);
        }
    };
    const Taken = struct {
        outcome: Outcome = undefined,
        canceled_after: bool = false,

        fn run(inner: Io, to: *Journal, taken: *@This()) void {
            taken.outcome = to.append(inner, .fromRaw(2), noted(2).event, .{});
            taken.canceled_after = if (inner.checkCancel()) |_| false else |_| true;
        }
        fn cancel(inner: Io, task: *Io.Future(void)) void {
            task.cancel(inner);
        }
    };
    var standing: Standing = .{};
    try journal.subscribe(io, &.{&standing.sink}, chronicle.beginning);
    var leader: Ask = .{ .entries = &.{noted(1)} };
    var taken: Taken = .{};
    var leads: Io.Future(void) = undefined;
    var follows: Io.Future(void) = undefined;
    {
        var guard = journal.state.state.acquireUncancelable(io);
        defer guard.deinit(io);
        leads = try io.concurrent(Ask.run, .{ io, journal, &leader });
        try io.sleep(.fromMilliseconds(1), .awake);
        follows = try io.concurrent(Taken.run, .{ io, journal, &taken });
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    standing.reached.waitUncancelable(io);
    var canceling = try io.concurrent(Taken.cancel, .{ io, &follows });
    try io.sleep(.fromMilliseconds(1), .awake);
    standing.release.set(io);
    canceling.await(io);
    leads.await(io);
    try expect.equal(Seq.fromRaw(1), (try leader.outcome).seq);
    // Written, so told; and the cancel is not lost.
    try expect.equal(Seq.fromRaw(2), (try taken.outcome).seq);
    try testing.expect(taken.canceled_after);
    try expectIds(io, journal, &.{ 1, 2 });
}

test "an append canceled once it is taken is answered, and the cancel kept for the next call" {
    try simulate(canceledOnceTaken);
}

/// Three appends in three tasks, one of them canceled at any moment: each
/// that was told a number has its record there, and the canceled one either
/// was told or wrote nothing.
fn canceledAnywhere(io: Io) !void {
    const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
    defer h.destroy();
    const hooked = h.io();
    // Under a policy that syncs, each run would be longer and meet no more.
    const journal = try Journal.open(testing.allocator, hooked, "log", .{ .sync = .never });
    defer journal.deinit(hooked);
    var asks = [_]Ask{
        .{ .entries = &.{noted(1)} },
        .{ .entries = &.{noted(2)} },
        .{ .entries = &.{noted(3)} },
    };
    var tasks: [2]Io.Future(void) = undefined;
    for (&tasks, asks[0..tasks.len]) |*task, *ask| task.* = try hooked.concurrent(Ask.run, .{ hooked, journal, ask });
    Ask.run(hooked, journal, &asks[2]);
    tasks[1].cancel(hooked);
    tasks[0].await(hooked);

    var seen: [asks.len]?Seq = @splat(null);
    const walk = try journal.replay(hooked, chronicle.beginning);
    defer walk.deinit(hooked);
    while (try walk.next(hooked)) |record| {
        const at = record.event.noted.id - 1;
        if (seen[at] != null) return error.RecordTwice;
        seen[at] = record.seq;
    }
    for (&asks, seen, 0..) |*ask, found, i| {
        if (ask.outcome) |appended| {
            if (found == null or !found.?.eql(appended.seq)) return error.ToldAnother;
        } else |err| {
            if (i != 1 or err != error.Canceled) return err;
            if (found != null) return error.CanceledButWritten;
        }
    }
}

fn canceledBody(_: void, c: *shakedown.Case) anyerror!void {
    const sim = try c.sim(.{ .fs = .{ .names = names } });
    switch (sim.run(canceledAnywhere, .{sim.io()})) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

test "three appends, one of them canceled, meet in every order within one preemption" {
    const searched = try shakedown.explore(testing.allocator, {}, canceledBody, .{ .preemptions = 1 });
    try testing.expect(searched.complete);
    try testing.expect(searched.runs > 1);
}
