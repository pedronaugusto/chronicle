//! The journal's writer and its readers in every order, inside a shakedown
//! `Sim` with airlock's calls routed onto its disk: `explore` runs each
//! scenario once for every schedule within the preemptions its test names, so
//! what holds here holds for every interleaving of those steps, not for the
//! ones a thread scheduler happened to pick. A wait's timeout is
//! measured on the simulation's clock, which moves only as its tasks sleep.
//!
//! The tasks an open proves its sealed segments with are held besides to start
//! only once it waits for them, the latest a task of a group may.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const seam = @import("airlock.testing");
const Seq = chronicle.Seq;

const Event = union(enum) {
    created: struct { id: u32 },
};

const Journal = chronicle.Journal(Event);

const os = builtin.target.os.tag;
/// The simulated disk's names, as this platform's file systems compare them.
const names: @FieldType(shakedown.Sim.Fs.Options, "names") = if (os.isDarwin()) .darwin else if (os == .windows) .windows else .posix;

/// The records the writer appends.
const appended = 2;

/// A writer appends `appended` records while a reader waits past what it has
/// seen and replays each time it is woken: the reader sees every record, in
/// order and whole, and is never left waiting on one that arrived.
fn tail(io: Io) !void {
    const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
    defer h.destroy();
    const hooked = h.io();
    const journal = try Journal.open(testing.allocator, hooked, "log", .{ .sync = .never });
    defer journal.deinit(hooked);
    const Reader = struct {
        fn run(inner: Io, j: *Journal) !void {
            var seen: Seq = .fromRaw(0);
            while (seen.compare(.fromRaw(appended)) == .lt) {
                const newest = try j.waitPast(inner, seen, .none);
                if (newest.compare(seen) != .gt) return error.WokenWithNothing;
                const walk = try j.replay(inner, seen);
                defer walk.deinit(inner);
                while (try walk.next(inner)) |record| {
                    if (!record.seq.eql(try seen.successor())) return error.RecordsOutOfOrder;
                    if (!record.seq.eql(.fromRaw(record.event.created.id))) return error.RecordTorn;
                    seen = record.seq;
                }
                if (seen.compare(newest) == .lt) return error.RecordsMissing;
            }
        }
    };
    var reader = try hooked.concurrent(Reader.run, .{ hooked, journal });
    defer reader.cancel(hooked) catch |err| {
        // Cancellation joins the task; its error was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    for (1..appended + 1) |seq| _ = try journal.append(hooked, .fromRaw(@intCast(seq)), .{ .created = .{ .id = @intCast(seq) } }, .{});
    try reader.await(hooked);
}

fn body(_: void, c: *shakedown.Case) anyerror!void {
    const sim = try c.sim(.{ .fs = .{ .names = names } });
    switch (sim.run(tail, .{sim.io()})) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

test "a reader waiting past what it has seen meets the writer in every order within two preemptions" {
    const searched = try shakedown.explore(testing.allocator, {}, body, .{ .spurious_wakes = 1 });
    try testing.expect(searched.complete);
    // The writer and the reader take turns: one schedule would prove nothing.
    try testing.expect(searched.runs > 1);
}

/// How long the wait below may last, and how far apart the appends that wake
/// it are.
const patience: Io.Duration = .fromSeconds(10);
const between: Io.Duration = .fromSeconds(4);

/// A reader waits past a record that never comes, while records before it
/// are appended until long after its timeout: each wakes it for nothing.
fn wokenForNothing(io: Io) !void {
    const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
    defer h.destroy();
    const hooked = h.io();
    const journal = try Journal.open(testing.allocator, hooked, "log", .{ .sync = .never });
    defer journal.deinit(hooked);
    const Writer = struct {
        fn run(inner: Io, j: *Journal) !void {
            for (1..7) |i| {
                try inner.sleep(between, .awake);
                _ = try j.append(inner, .fromRaw(@intCast(i)), .{ .created = .{ .id = @intCast(i) } }, .{});
            }
            // The one after them ends a wait with no record.
            try inner.sleep(between, .awake);
            j.nudge(inner);
        }
    };
    var writer = try hooked.concurrent(Writer.run, .{ hooked, journal });
    defer writer.cancel(hooked) catch |err| {
        // Cancellation joins the task; its error was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    const started = Io.Clock.awake.now(hooked);
    const timeout: Io.Timeout = .{ .duration = .{ .raw = patience, .clock = .awake } };
    if (journal.waitPast(hooked, .fromRaw(100), timeout)) |_| return error.WokenWithNothing else |err| if (err != error.Timeout) return err;
    const waited = started.durationTo(Io.Clock.awake.now(hooked)).toNanoseconds();
    if (waited < patience.toNanoseconds()) return error.TimedOutEarly;
    // Not even one of the wakes in it was added.
    if (waited >= patience.toNanoseconds() + between.toNanoseconds()) return error.TimeoutStartedAgain;
    // A nudge does end a wait, at the newest record there is.
    if (!(try journal.waitPast(hooked, .fromRaw(100), .none)).eql(.fromRaw(6))) return error.NudgedElsewhere;
    try writer.await(hooked);
}

test "waitPast times out though woken in between" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names } });
    defer sim.deinit();
    switch (sim.run(wokenForNothing, .{sim.io()})) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

/// How many records the journals below hand on under their lock, in place of
/// the 1024 every other has: each order writes and reads the history again,
/// and what the two tasks meet is where a walk is chosen, not how long it is.
const few_enough = 8;
/// The records the journals below keep in memory.
const tail_records = 2;
/// The history: a fold that has none of it is walked through it without the
/// lock, over two segments, the first of which a compaction removes. What
/// that leaves, and the two records appended beside it, are few enough for
/// the lock.
const walked = 12;
const removed = 6;
/// A fold that has these already is handed the rest under the lock, from the
/// disk and then from the tail, and misses nothing by the compaction.
const nearly = 8;
comptime {
    aegis.assert.invariant(walked > few_enough, "a fold that has nothing is walked through the history without the lock first");
    aegis.assert.invariant(walked - removed + 2 <= few_enough, "what a compaction leaves, and two appended, are handed on under the lock");
    aegis.assert.invariant(nearly >= removed and walked - nearly > tail_records, "a fold that has nearly all is read the rest from the disk, whatever the compaction removes");
}

/// What one task's step meets the other at. A search names the ones it must
/// reach, and fails when no order reaches one: the search has a place to turn
/// to the other task only at a call to the `Io`, and a free lock makes none.
const Meeting = enum {
    @"an append between two records handed on without the lock",
    @"a compaction between two records handed on without the lock",
    @"an append between two records handed on under the lock",
    @"a compaction between two records handed on under the lock",
    @"what was appended during a walk without the lock is handed on under it",
    @"records are removed before the fold has them",
    @"a record appended to a fold that refuses it",
    @"an append to a journal whose fold was dropped",
    @"a drop between two records handed on without the lock",
    @"a drop between two records handed on under the lock",
    @"a drop during a compaction",
    @"a drop between two records of an append's batch",
};
const Met = std.EnumSet(Meeting);

/// A fold that checks each record against the one before it, and knows what
/// its task is at.
const Checked = struct {
    journal: *Journal,
    met: *Met,
    /// The last record it holds.
    last: Seq = chronicle.beginning,
    /// What its task is at.
    at: enum { nothing, being_brought_on, compacting, appending } = .nothing,
    /// The last record it held when that began.
    began: Seq = chronicle.beginning,
    /// Set once it has a record.
    handed: Io.Event = .unset,
    refuses: bool = false,
    refuses_next: bool = false,
    torn: bool = false,
    gone: bool = false,
    called_late: bool = false,
    sink: Journal.Sink = .{ .applyFn = apply },

    fn apply(sink: *Journal.Sink, io: Io, record: Journal.Record) Journal.SinkError!void {
        const fold: *Checked = @fieldParentPtr("sink", sink);
        if (fold.gone) fold.called_late = true;
        if (fold.refuses) return error.Failed;
        if (fold.refuses_next) {
            fold.refuses_next = false;
            fold.met.insert(.@"a record appended to a fold that refuses it");
            return error.Failed;
        }
        const wanted = fold.last.successor() catch return error.Failed;
        if (!record.seq.eql(wanted) or !record.seq.eql(.fromRaw(record.event.created.id))) fold.torn = true;
        fold.last = record.seq;
        const walks = fold.met.contains(.@"an append between two records handed on without the lock");
        if (walks and fold.at == .being_brought_on and record.seq.compare(.fromRaw(walked)) == .gt and fold.isLocked()) {
            fold.met.insert(.@"what was appended during a walk without the lock is handed on under it");
        }
        fold.handed.set(io);
    }

    fn begin(fold: *Checked, what: @FieldType(Checked, "at")) void {
        fold.at = what;
        fold.began = fold.last;
    }

    fn isLocked(fold: *const Checked) bool {
        return fold.journal.state.state.isHeld();
    }

    /// Whether it has some of the records up to `end` its task was to hand it,
    /// and not all.
    fn isBetween(fold: *const Checked, end: u32) bool {
        return fold.last.compare(fold.began) == .gt and fold.last.compare(.fromRaw(end)) == .lt;
    }

    /// Whether it holds the newest record there is: a journal that has its
    /// sink hands it each record in the hold that appends it.
    fn expectNewest(fold: *const Checked, io: Io) !void {
        const newest = try fold.journal.lastSeq(io);
        if (fold.last.compare(newest) == .lt) return error.RecordsMissing;
    }

    fn expectUnbroken(fold: *const Checked) !void {
        if (fold.torn) return error.RecordsOutOfOrder;
        if (fold.called_late) return error.CalledAfterUnsubscribe;
    }
};

/// Entries `first` to `last`, each with its own number.
fn numbered(comptime count: usize, first: u32) [count]Journal.Entry {
    var entries: [count]Journal.Entry = undefined;
    for (&entries, first..) |*entry, i| entry.* = .{ .at = .fromRaw(@intCast(i)), .event = .{ .created = .{ .id = @intCast(i) } } };
    return entries;
}

fn openLong(io: Io) !*Journal {
    const journal = try Journal.open(testing.allocator, io, "log", .{
        .sync = .never,
        .max_segment_records = .fromRaw(removed),
        .tail_records = .fromRaw(tail_records),
    });
    journal.state.few_enough = .fromRaw(few_enough);
    return journal;
}

/// Writes the history. A `fold` given is subscribed over it, has the records
/// up to `from` and refused those after it.
fn writeHistory(io: Io, journal: *Journal, from: u32, fold: ?*Checked) !void {
    const entries = numbered(walked, 1);
    if (fold) |f| try journal.subscribe(io, &.{&f.sink}, chronicle.beginning);
    _ = try journal.appendAll(io, entries[0..from], .{});
    if (fold) |f| f.refuses = true;
    _ = try journal.appendAll(io, entries[from..], .{});
    if (fold) |f| {
        f.refuses = false;
        f.handed = .unset;
        if (!f.last.eql(.fromRaw(from))) return error.StagedElsewhere;
    }
}

/// A call to the `Io` that changes nothing, so that the search may turn to the
/// other task between two calls of the journal that find its lock free.
fn mayTurn(io: Io) void {
    _ = Io.Clock.awake.now(io);
}

/// How a fold is brought to the newest record, from where, and what the task
/// beside it does first.
const Brought = struct {
    by: enum { subscribe, recover },
    from: u32,
    beside: enum { append_first, compact_first },
};

/// A fold is brought to the newest record, refuses one, is recovered and is
/// dropped, while another task appends twice and compacts.
fn broughtBesideWriter(io: Io, brought: Brought, met: *Met) !void {
    const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
    defer h.destroy();
    const hooked = h.io();
    const journal = try openLong(hooked);
    defer journal.deinit(hooked);
    var fold: Checked = .{ .journal = journal, .met = met };
    try writeHistory(hooked, journal, brought.from, if (brought.by == .recover) &fold else null);
    fold.last = .fromRaw(brought.from);

    const Writer = struct {
        fn run(inner: Io, f: *Checked, first: @FieldType(Brought, "beside")) !void {
            if (first == .compact_first) try compact(inner, f);
            try append(inner, f, 1);
            if (first == .append_first) try compact(inner, f);
            try append(inner, f, 2);
        }

        fn append(inner: Io, f: *Checked, nth: u32) !void {
            if (f.gone) f.met.insert(.@"an append to a journal whose fold was dropped");
            if (f.at == .being_brought_on and f.isBetween(walked)) f.met.insert(if (f.isLocked())
                .@"an append between two records handed on under the lock"
            else
                .@"an append between two records handed on without the lock");
            _ = try f.journal.append(inner, .fromRaw(nth), .{ .created = .{ .id = walked + nth } }, .{});
        }

        fn compact(inner: Io, f: *Checked) !void {
            if (f.at == .being_brought_on and f.isBetween(walked)) f.met.insert(if (f.isLocked())
                .@"a compaction between two records handed on under the lock"
            else
                .@"a compaction between two records handed on without the lock");
            try f.journal.compact(inner, .fromRaw(removed));
        }
    };
    fold.begin(.being_brought_on);
    var writer = try hooked.concurrent(Writer.run, .{ hooked, &fold, brought.beside });
    defer writer.cancel(hooked) catch |err| {
        // Cancellation joins the task; its error was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    bring(hooked, &fold, brought.by) catch |err| {
        if (err != error.HistoryDropped) return err;
        // The compaction came before the fold was past what it removed.
        if (fold.last.compare(.fromRaw(removed)) != .lt) return error.DroppedThoughHeld;
        met.insert(.@"records are removed before the fold has them");
        fold.begin(.nothing);
        if (brought.by == .recover) journal.unsubscribe(hooked, &fold.sink);
        fold.last = .fromRaw(removed);
        try journal.subscribe(hooked, &.{&fold.sink}, fold.last);
    };
    fold.begin(.nothing);
    try fold.expectNewest(hooked);
    mayTurn(hooked);

    // It holds the newest record, so what it refuses is an append's, which the
    // next append hands it again, or else the recover.
    fold.refuses_next = true;
    mayTurn(hooked);
    fold.refuses_next = false;
    try journal.recover(hooked, &.{&fold.sink});
    try fold.expectNewest(hooked);
    mayTurn(hooked);
    journal.unsubscribe(hooked, &fold.sink);
    fold.gone = true;
    try writer.await(hooked);
    try fold.expectUnbroken();
}

fn bring(io: Io, fold: *Checked, by: @FieldType(Brought, "by")) !void {
    switch (by) {
        .subscribe => try fold.journal.subscribe(io, &.{&fold.sink}, fold.last),
        .recover => try fold.journal.recover(io, &.{&fold.sink}),
    }
}

/// The records the batch below appends.
const batched = 3;

/// From where a fold is recovered before it is dropped, and whether its task
/// then rests. A drop that had to wait has its turn only when that task waits
/// in its turn, or at the end: with a rest the batch comes after the drop.
const Dropped = struct {
    from: u32,
    rests: bool = false,
};

/// A fold is recovered, then the journal compacts and appends a batch, while
/// another task drops the fold once the recover has handed it a record.
fn droppedBesideOwner(io: Io, dropped: Dropped, met: *Met) !void {
    const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
    defer h.destroy();
    const hooked = h.io();
    const journal = try openLong(hooked);
    defer journal.deinit(hooked);
    var fold: Checked = .{ .journal = journal, .met = met };
    try writeHistory(hooked, journal, dropped.from, &fold);

    const Dropper = struct {
        fn run(inner: Io, f: *Checked) !void {
            try f.handed.wait(inner);
            switch (f.at) {
                .being_brought_on => if (f.isBetween(walked)) f.met.insert(if (f.isLocked())
                    .@"a drop between two records handed on under the lock"
                else
                    .@"a drop between two records handed on without the lock"),
                .compacting => if (f.isLocked()) f.met.insert(.@"a drop during a compaction"),
                .appending => if (f.isLocked() and f.isBetween(walked + batched)) f.met.insert(.@"a drop between two records of an append's batch"),
                .nothing => {},
            }
            f.journal.unsubscribe(inner, &f.sink);
            // Nothing calls it from here on.
            f.gone = true;
        }
    };
    var dropper = try hooked.concurrent(Dropper.run, .{ hooked, &fold });
    defer dropper.cancel(hooked) catch |err| {
        // Cancellation joins the task; its error was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    fold.begin(.being_brought_on);
    try journal.recover(hooked, &.{&fold.sink});
    if (fold.last.compare(.fromRaw(walked)) == .lt) return error.RecordsMissing;
    fold.begin(.nothing);
    if (dropped.rests) try hooked.sleep(.fromNanoseconds(1), .awake);
    fold.begin(.compacting);
    try journal.compact(hooked, .fromRaw(removed));
    fold.begin(.appending);
    if (fold.gone) met.insert(.@"an append to a journal whose fold was dropped");
    _ = try journal.appendAll(hooked, &numbered(batched, walked + 1), .{});
    fold.begin(.nothing);
    try dropper.await(hooked);
    try fold.expectUnbroken();
}

fn broughtBody(brought: Brought, c: *shakedown.Case) anyerror!void {
    const sim = try c.sim(.{ .fs = .{ .names = names } });
    var met: Met = .empty;
    try ended(c, sim.run(broughtBesideWriter, .{ sim.io(), brought, &met }), met);
}

fn droppedBody(dropped: Dropped, c: *shakedown.Case) anyerror!void {
    const sim = try c.sim(.{ .fs = .{ .names = names } });
    var met: Met = .empty;
    try ended(c, sim.run(droppedBesideOwner, .{ sim.io(), dropped, &met }), met);
}

fn ended(c: *shakedown.Case, outcome: shakedown.Sim.Outcome, met: Met) !void {
    switch (outcome) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
    var each = met.iterator();
    while (each.next()) |meeting| c.reached(@tagName(meeting));
}

/// Every order within one preemption passes, and together they reach
/// `meetings`.
fn expectEvery(ctx: anytype, comptime scene: fn (@TypeOf(ctx), *shakedown.Case) anyerror!void, comptime meetings: []const Meeting) !void {
    const labels = comptime labels: {
        var made: [meetings.len][]const u8 = undefined;
        for (meetings, &made) |meeting, *label| label.* = @tagName(meeting);
        const all = made;
        break :labels all;
    };
    const searched = try shakedown.explore(testing.allocator, ctx, scene, .{ .preemptions = 1, .reach = &labels });
    try testing.expect(searched.complete);
}

/// What a fold that has nothing of the history meets.
const from_nothing: []const Meeting = &.{
    .@"an append between two records handed on without the lock",
    .@"a compaction between two records handed on without the lock",
    .@"what was appended during a walk without the lock is handed on under it",
    .@"records are removed before the fold has them",
    .@"a record appended to a fold that refuses it",
    .@"an append to a journal whose fold was dropped",
};

test "a fold subscribed over a history meets appends and a compaction in every order within one preemption" {
    try expectEvery(@as(Brought, .{ .by = .subscribe, .from = 0, .beside = .append_first }), broughtBody, from_nothing);
    try expectEvery(@as(Brought, .{ .by = .subscribe, .from = nearly, .beside = .append_first }), broughtBody, &.{.@"an append between two records handed on under the lock"});
    try expectEvery(@as(Brought, .{ .by = .subscribe, .from = nearly, .beside = .compact_first }), broughtBody, &.{.@"a compaction between two records handed on under the lock"});
}

test "a fold recovered over a history meets appends and a compaction in every order within one preemption" {
    try expectEvery(@as(Brought, .{ .by = .recover, .from = 0, .beside = .append_first }), broughtBody, from_nothing);
    try expectEvery(@as(Brought, .{ .by = .recover, .from = nearly, .beside = .append_first }), broughtBody, &.{.@"an append between two records handed on under the lock"});
    try expectEvery(@as(Brought, .{ .by = .recover, .from = nearly, .beside = .compact_first }), broughtBody, &.{.@"a compaction between two records handed on under the lock"});
}

test "a fold dropped while it is recovered, or while its journal compacts or appends, is not called again, in every order within one preemption" {
    try expectEvery(@as(Dropped, .{ .from = 0 }), droppedBody, &.{ .@"a drop between two records handed on without the lock", .@"a drop during a compaction", .@"a drop between two records of an append's batch" });
    try expectEvery(@as(Dropped, .{ .from = nearly }), droppedBody, &.{.@"a drop between two records handed on under the lock"});
    try expectEvery(@as(Dropped, .{ .from = 0, .rests = true }), droppedBody, &.{ .@"a drop between two records handed on without the lock", .@"an append to a journal whose fold was dropped" });
}

/// The segments sealed in the log an open is given: enough that it proves them
/// in tasks of a group.
const sealed_segments = 5;
const segment_records = 2;
/// The records of those segments, and one in the segment being written to.
const sealed_and_one = sealed_segments * segment_records + 1;

const sealing: Journal.Options = .{ .sync = .never, .max_segment_records = .fromRaw(segment_records) };

/// Each of the opens below has a disk of its own, which holds what this wrote.
fn sealedLog() !shakedown.Sim.Fs.Snapshot {
    const Writer = struct {
        fn run(io: Io) !void {
            const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
            defer h.destroy();
            const hooked = h.io();
            const journal = try Journal.open(testing.allocator, hooked, "log", sealing);
            defer journal.deinit(hooked);
            for (1..sealed_and_one + 1) |seq| _ = try journal.append(hooked, .fromRaw(@intCast(seq)), .{ .created = .{ .id = @intCast(seq) } }, .{});
        }
    };
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .watchdog = null });
    defer sim.deinit();
    try finished(sim.run(Writer.run, .{sim.io()}));
    return sim.fs().snapshot();
}

fn finished(outcome: shakedown.Sim.Outcome) !void {
    switch (outcome) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

/// Opens the log and reads it whole. `opened` is how many files the open
/// itself opened, `waits` how often it waited for tasks not done yet.
fn openSealed(io: Io, sim: *shakedown.Sim, opened: *u64, waits: *u64) !void {
    const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
    defer h.destroy();
    const hooked = h.io();
    const journal = try Journal.open(testing.allocator, hooked, "log", sealing);
    defer journal.deinit(hooked);
    const calls = sim.faults().?;
    opened.* = calls.count(.dirOpenFile);
    waits.* = calls.count(.groupAwait);
    try testing.expectEqual(@as(usize, sealed_segments + 1), try journal.segmentCount(hooked));
    try testing.expect((try journal.verify(hooked)).eql(.fromRaw(sealed_and_one)));
}

test "an open whose tasks start only once it waits for them opens no file more than one whose tasks run at once" {
    const disk = try sealedLog();
    defer disk.deinit();
    const Start = shakedown.Sim.AsyncStart;
    var opened: [2]u64 = undefined;
    var waits: [2]u64 = undefined;
    for ([_]Start{ .eager, .deferred }, &opened, &waits) |start, *files, *waited| {
        const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .async_start = start, .fault_part = .{}, .watchdog = null });
        defer sim.deinit();
        sim.fs().restore(disk);
        try finished(sim.run(openSealed, .{ sim.io(), sim, files, waited }));
    }
    // The tasks of the second were all still to run when it waited; a proof
    // looked at before then is not there, and its segment is read again.
    try testing.expectEqual([2]u64{ 0, 1 }, waits);
    try testing.expectEqual(opened[0], opened[1]);
}

test "an open canceled as it waits for tasks that have not started is canceled, and the next one reads the log" {
    const disk = try sealedLog();
    defer disk.deinit();
    const Canceled = struct {
        fn run(io: Io, sim: *shakedown.Sim) !void {
            const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
            defer h.destroy();
            try testing.expectError(error.Canceled, Journal.open(testing.allocator, h.io(), "log", sealing));
            var opened: u64 = undefined;
            var waits: u64 = undefined;
            try openSealed(io, sim, &opened, &waits);
        }
    };
    const sim = try shakedown.Sim.init(testing.allocator, .{
        .fs = .{ .names = names },
        .async_start = .deferred,
        .faults = &.{.{ .at = .{ .nth = .{ .call = .groupAwait, .n = 1 } }, .fault = .cancel }},
        .watchdog = null,
    });
    defer sim.deinit();
    sim.fs().restore(disk);
    try finished(sim.run(Canceled.run, .{ sim.io(), sim }));
}
