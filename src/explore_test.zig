//! The journal's writer and its readers in every order, inside a shakedown
//! `Sim` with airlock's calls routed onto its disk: `explore` runs each
//! scenario once for every schedule within the preemptions its test names, so
//! what holds here holds for every interleaving of those steps, not for the
//! ones a thread scheduler happened to pick. A wait's timeout is
//! measured on the simulation's clock, which moves only as its tasks sleep.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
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

/// Records enough that a `subscribe` from the beginning reads the first of
/// them without the lock, in two segments, the first of which the compaction
/// below removes.
const walked = 1030;
const removed = 600;

/// A fold that checks each record against the one before it.
const Checked = struct {
    /// The last record it holds.
    last: Seq = chronicle.beginning,
    fails_next: bool = false,
    torn: bool = false,
    gone: bool = false,
    called_late: bool = false,
    sink: Journal.Sink = .{ .applyFn = apply },

    fn apply(sink: *Journal.Sink, _: Io, record: Journal.Record) Journal.SinkError!void {
        const checked: *Checked = @fieldParentPtr("sink", sink);
        if (checked.gone) checked.called_late = true;
        if (checked.fails_next) {
            checked.fails_next = false;
            return error.Failed;
        }
        const wanted = checked.last.successor() catch return error.Failed;
        if (!record.seq.eql(wanted) or !record.seq.eql(.fromRaw(record.event.created.id))) checked.torn = true;
        checked.last = record.seq;
    }
};

/// A fold is subscribed over a long history, recovered and unsubscribed while
/// another task appends, compacts and appends.
fn foldingBesideWriter(io: Io) !void {
    const h = try seam.Seam.create(testing.allocator, io, .{ .trace = .off });
    defer h.destroy();
    const hooked = h.io();
    const journal = try Journal.open(testing.allocator, hooked, "log", .{
        .sync = .never,
        .max_segment_records = .fromRaw(removed),
        .tail_records = .fromRaw(2),
    });
    defer journal.deinit(hooked);
    const entries = try testing.allocator.alloc(Journal.Entry, walked);
    defer testing.allocator.free(entries);
    for (entries, 1..) |*entry, i| entry.* = .{ .at = .fromRaw(@intCast(i)), .event = .{ .created = .{ .id = @intCast(i) } } };
    _ = try journal.appendAll(hooked, entries, .{});

    const Writer = struct {
        fn run(inner: Io, j: *Journal) !void {
            _ = try j.append(inner, .fromRaw(1), .{ .created = .{ .id = walked + 1 } }, .{});
            try j.compact(inner, .fromRaw(removed));
            _ = try j.append(inner, .fromRaw(2), .{ .created = .{ .id = walked + 2 } }, .{});
        }
    };
    var writer = try hooked.concurrent(Writer.run, .{ hooked, journal });
    defer writer.cancel(hooked) catch |err| {
        // Cancellation joins the task; its error was checked by await.
        std.log.debug("task cleanup: {t}", .{err});
    };
    var fold: Checked = .{};
    journal.subscribe(hooked, &.{&fold.sink}, chronicle.beginning) catch |err| switch (err) {
        // The compaction came before the walk was past what it removed.
        error.HistoryDropped => {
            fold.last = .fromRaw(removed);
            try journal.subscribe(hooked, &.{&fold.sink}, fold.last);
        },
        else => |e| return e,
    };
    if (fold.last.compare(.fromRaw(walked)) == .lt) return error.RecordsMissing;

    // The next call fails, whether an append or the recover makes it.
    fold.fails_next = true;
    const newest = try journal.lastSeq(hooked);
    journal.recover(hooked, &.{&fold.sink}) catch |err| switch (err) {
        error.Failed => try journal.recover(hooked, &.{&fold.sink}),
        else => |e| return e,
    };
    if (fold.last.compare(newest) == .lt) return error.RecordsMissing;
    journal.unsubscribe(hooked, &fold.sink);
    fold.gone = true;
    try writer.await(hooked);
    if (fold.torn) return error.RecordsOutOfOrder;
    if (fold.called_late) return error.CalledAfterUnsubscribe;
}

fn foldingBody(_: void, c: *shakedown.Case) anyerror!void {
    const sim = try c.sim(.{ .fs = .{ .names = names } });
    switch (sim.run(foldingBesideWriter, .{sim.io()})) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unfinished,
    }
}

test "a fold subscribed, recovered and dropped meets appends and a compaction in every order within one preemption" {
    const searched = try shakedown.explore(testing.allocator, {}, foldingBody, .{ .preemptions = 1 });
    try testing.expect(searched.complete);
    // The two tasks take turns: one schedule would prove nothing.
    try testing.expect(searched.runs > 1);
}
