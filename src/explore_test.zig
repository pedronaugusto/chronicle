//! The journal's writer and its readers in every order, inside a shakedown
//! `Sim` with airlock's calls routed onto its disk: `explore` runs each
//! scenario once for every schedule within two preemptions, a spurious wake
//! included, so what holds here holds for every interleaving of those steps,
//! not for the ones a thread scheduler happened to pick. A wait's timeout is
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
