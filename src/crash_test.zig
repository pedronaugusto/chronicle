//! Every crash of the journal's writes, inside a shakedown `Sim`: airlock's
//! syncs and renames routed onto its simulated disk, a power loss at every
//! step of a run, and every state the disk could come back in. After each,
//! a writer opens the journal as a program restarting would, and the
//! journal is checked for what it promises: its records are a prefix of
//! those appended, each whole and in its place; every append that returned
//! under `Sync.always` is among them; a compaction or a truncation that
//! returned holds, and one cut short leaves the journal whole either way; no
//! named reader's cursor is past them.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const expect = @import("shakedown").expect;
const Io = std.Io;
const chronicle = @import("chronicle.zig");
const shakedown = @import("shakedown");
const seam = @import("airlock.testing");
const Seam = seam.Seam;
const Seq = chronicle.Seq;
const Records = chronicle.Records;
const Bytes = chronicle.Bytes;

const os = builtin.target.os.tag;

const Event = union(enum) {
    created: struct { id: u32, name: []const u8 },
};

const Journal = chronicle.Journal(Event);

/// The records a run appends.
const appended = 7;

const Kind = enum {
    /// One record at a time, the segments rotating every three.
    appends,
    /// Three records in one group commit, then the rest one at a time.
    group,
    /// One record, three in one atomic batch, then the rest one at a time.
    atomic,
    /// Three records published before they are durable, then the rest one at
    /// a time.
    deferred,
    /// One record at a time, made durable by the rotations alone.
    on_segment,
    /// Every record, then a compaction keeping those after the fourth.
    compact,
    /// Every record, then a compaction keeping none.
    empty,
    /// Every record, then a truncation after the third.
    truncate,
    /// Two records published before they are durable, then a named reader's
    /// cursor past both.
    cursor,
    /// Three records, one more under `.never`, which starts a segment, and
    /// one more once the policy is `.always` again.
    renamed,
};

/// The simulated disk's names, as this platform's file systems compare them.
const names: @FieldType(shakedown.Sim.Fs.Options, "names") = if (os.isDarwin()) .darwin else if (os == .windows) .windows else .posix;

fn options() Journal.Options {
    return .{
        .sync = .always,
        .max_segment_records = Records.fromRaw(3),
        .max_segment_bytes = Bytes.fromRaw(1 << 20),
        .write_buffer_size = Bytes.fromRaw(4096),
        .read_buffer_size = Bytes.fromRaw(4096),
    };
}

fn event(seq: u64) Event {
    return .{ .created = .{ .id = @intCast(seq), .name = "n" } };
}

/// An event whose record is most of a sector, so that a commit of three has
/// sectors to lose in its middle.
fn long(seq: u64) Event {
    const name = comptime &@as([300]u8, @splat('n'));
    return .{ .created = .{ .id = @intCast(seq), .name = name } };
}

pub const Operation = struct {
    kind: Kind,
    h: ?*Seam = null,
    /// What a run allocates, over the simulation's allocator, made in
    /// `setUp`: a crash abandons its tasks with their defers unrun, so what
    /// the journal held is given back here.
    arena: std.heap.ArenaAllocator = undefined,
    /// The appends that returned before the crash.
    acknowledged: u64 = 0,
    /// Whether the compaction or the truncation returned.
    finished: bool = false,

    pub fn setUp(s: *Operation, sim: *shakedown.Sim) !void {
        s.h = try Seam.create(sim.allocator(), sim.io(), .{ .trace = .off });
        s.arena = .init(sim.allocator());
        s.acknowledged = 0;
        s.finished = false;
    }

    pub fn tearDown(s: *Operation) void {
        if (s.h) |h| h.destroy();
        s.h = null;
        s.arena.deinit();
    }

    pub fn run(s: *Operation, base: Io) !void {
        _ = base;
        const io = s.h.?.io();
        if (s.kind == .renamed) {
            // Under `.always` the segment's name is made durable with the
            // first record put in it, whoever made the file.
            var seq: u64 = 1;
            for ([_]chronicle.Sync{ .always, .never, .always }, [_]u64{ 3, 4, 5 }) |sync, through| {
                var policy = options();
                policy.sync = sync;
                const journal = try Journal.open(s.arena.allocator(), io, "log", policy);
                defer journal.deinit(io);
                while (seq <= through) : (seq += 1) {
                    _ = try journal.append(io, .fromRaw(@intCast(seq)), event(seq));
                    if (sync == .always) s.acknowledged = seq;
                }
            }
            s.finished = true;
            return;
        }
        var opened = options();
        if (s.kind == .on_segment) opened.sync = .on_segment;
        const journal = try Journal.open(s.arena.allocator(), io, "log", opened);
        defer journal.deinit(io);
        if (s.kind == .cursor) {
            for (1..3) |seq| _ = try journal.appendDeferred(io, .fromRaw(@intCast(seq)), event(seq));
            const reader = try journal.tailer(io, "reader");
            defer reader.deinit();
            try reader.commit(io, .fromRaw(2));
            // The cursor speaks for them: they are durable with it.
            s.acknowledged = 2;
            s.finished = true;
            return;
        }
        var next: u64 = 1;
        switch (s.kind) {
            .group, .atomic => {
                if (s.kind == .atomic) {
                    _ = try journal.append(io, .fromRaw(1), event(1));
                    s.acknowledged = 1;
                    next = 2;
                }
                var entries: [3]Journal.Entry = undefined;
                for (&entries, next..) |*entry, seq| entry.* = .{ .at = .fromRaw(@intCast(seq)), .event = long(seq) };
                _ = try journal.appendAll(io, &entries, if (s.kind == .atomic) .atomic else .group);
                next += 3;
                s.acknowledged = next - 1;
            },
            .deferred => while (next < 4) : (next += 1) {
                _ = try journal.appendDeferred(io, .fromRaw(@intCast(next)), long(next));
            },
            else => {},
        }
        while (next <= appended) : (next += 1) {
            if (s.kind == .on_segment) {
                _ = try journal.append(io, .fromRaw(@intCast(next)), long(next));
                // The rotation every three records makes those before it durable.
                if (next % 3 == 1) s.acknowledged = next - 1;
                continue;
            }
            _ = try journal.append(io, .fromRaw(@intCast(next)), event(next));
            s.acknowledged = next;
        }
        switch (s.kind) {
            .appends, .group, .atomic, .deferred, .on_segment => {},
            .cursor, .renamed => unreachable, // unreachable: returned above
            .compact => try journal.compact(io, Seq.fromRaw(4)),
            .empty => try journal.compact(io, Seq.fromRaw(appended)),
            .truncate => try journal.truncateAfter(io, Seq.fromRaw(3)),
        }
        s.finished = true;
    }

    /// A program restarting: a writer opens the journal, which repairs what
    /// the crash left and finishes what it had begun.
    pub fn recover(s: *Operation, io: Io, gpa: std.mem.Allocator) !void {
        _ = s;
        const h = try Seam.create(gpa, io, .{ .trace = .off });
        defer h.destroy();
        const journal = try Journal.open(gpa, h.io(), "log", options());
        journal.deinit(h.io());
    }

    pub fn check(s: *Operation, io: Io, gpa: std.mem.Allocator) !void {
        const h = try Seam.create(gpa, io, .{ .trace = .off });
        defer h.destroy();
        const hooked = h.io();
        const journal = try Journal.open(gpa, hooked, "log", .{ .access = .read, .verify = .full });
        defer journal.deinit(hooked);
        const last = try journal.lastSeq(hooked);
        // Nothing the run did not append, and nothing it was told is
        // durable lost.
        if (last.compare(.fromRaw(appended)) == .gt) return error.RecordFromNowhere;
        switch (s.kind) {
            // Cut short, a truncation leaves a prefix of what it was cutting,
            // never less than it keeps; `truncateAfter` again finishes it.
            .truncate => if (s.finished) {
                if (!last.eql(.fromRaw(3))) return error.TruncationLost;
            } else if (last.compare(.fromRaw(@min(3, s.acknowledged))) == .lt) return error.AcknowledgedLost,
            else => if (last.compare(.fromRaw(s.acknowledged)) == .lt) return error.AcknowledgedLost,
        }
        // An atomic batch is there whole or not at all.
        if (s.kind == .atomic and (last.eql(.fromRaw(2)) or last.eql(.fromRaw(3)))) return error.BatchInPart;
        if (s.kind == .cursor) {
            // A cursor past the records left would step over the next ones.
            const reader = try journal.tailer(hooked, "reader");
            defer reader.deinit();
            if ((try reader.cursor(hooked)).compare(last) == .gt) return error.CursorPastRecords;
        }
        // The records there are are those appended, in order, each whole.
        const walk = try journal.replay(hooked, Seq.fromRaw(0));
        defer walk.deinit(hooked);
        var expected: ?Seq = null;
        while (try walk.next(hooked)) |record| {
            const seq = record.seq;
            if (expected) |e| {
                if (!seq.eql(e)) return error.RecordsOutOfOrder;
            } else {
                // A compaction drops what it was told to, once it returned
                // and perhaps before; nothing else goes.
                const first_ok = switch (s.kind) {
                    .compact => if (s.finished) seq.eql(.fromRaw(5)) else seq.eql(.fromRaw(1)) or seq.eql(.fromRaw(5)),
                    // The oldest segments go first, each whole.
                    .empty => !s.finished and (seq.eql(.fromRaw(1)) or seq.eql(.fromRaw(4)) or seq.eql(.fromRaw(7))),
                    else => seq.eql(.fromRaw(1)),
                };
                if (!first_ok) return error.HistoryLost;
            }
            // Each record's event and time carry its number (`event`, `.fromRaw(seq)` above).
            try expect.equal(seq.raw(), record.event.created.id);
            try expect.equal(@as(?u64, seq.raw()), std.math.cast(u64, record.at.raw()));
            expected = try seq.successor();
        }
        if (!last.eql(.fromRaw(0))) {
            const e = expected orelse {
                // The sequence goes on past records a compaction dropped.
                if (s.kind == .empty and last.eql(.fromRaw(appended))) return;
                return error.RecordsMissing;
            };
            if (!e.eql(try last.successor())) return error.RecordsMissing;
        }
    }
};

fn everyCrash(kind: Kind) !void {
    try everyCrashIn(kind, .{});
}

/// The crash points of `shard` alone: a long operation's sweep runs as
/// several tests, each well inside the runner's watchdog.
fn everyCrashIn(kind: Kind, shard: shakedown.EveryCrashOptions.Shard) !void {
    var ctx: Operation = .{ .kind = kind };
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    const result = shakedown.everyCrash(testing.allocator, &ctx, .{
        .sim = .{ .fs = .{ .names = names }, .watchdog = null },
        .max_states = 512,
        .max_steps = 1_000_000,
        .diagnostics = &report,
        .shard = shard,
    });
    const done = result catch |err| {
        if (report.failure) |f| {
            std.debug.print("every crash {t}: {t} at {any}\n{s}\n", .{ kind, f.err, f.injected, f.trace });
        }
        return err;
    };
    // Every state of every point was tried.
    try expect.equal(@as(u64, 0), done.bounded);
}

test "every crash: appends one at a time across segments" {
    try everyCrash(.appends);
}

test "every crash: a cursor committed over records not yet durable" {
    try everyCrash(.cursor);
}

test "every crash: a segment begun under .never and carried on under .always" {
    try everyCrash(.renamed);
}

test "every crash: a group commit, then appends" {
    try everyCrash(.group);
}

test "every crash: an atomic batch over several sectors, then appends" {
    try everyCrash(.atomic);
}

test "every crash: records published before they are durable, then appends" {
    try everyCrash(.deferred);
}

test "every crash: records a rotation alone makes durable" {
    try everyCrash(.on_segment);
}

test "every crash: a compaction that keeps nothing" {
    try everyCrash(.empty);
}

// A compaction's sweep is the longest: about 3,500 crash states, half of
// them left by the points of its fifth eighth, which in eight ranges ran
// past the runner's 120 s watchdog on a loaded machine. In sixteen, the
// densest range leaves about as many as the whole truncation sweep, which
// runs as one test.
test "every crash: a compaction, points 1 of 16" {
    try everyCrashIn(.compact, .{ .index = 0, .count = 16 });
}

test "every crash: a compaction, points 2 of 16" {
    try everyCrashIn(.compact, .{ .index = 1, .count = 16 });
}

test "every crash: a compaction, points 3 of 16" {
    try everyCrashIn(.compact, .{ .index = 2, .count = 16 });
}

test "every crash: a compaction, points 4 of 16" {
    try everyCrashIn(.compact, .{ .index = 3, .count = 16 });
}

test "every crash: a compaction, points 5 of 16" {
    try everyCrashIn(.compact, .{ .index = 4, .count = 16 });
}

test "every crash: a compaction, points 6 of 16" {
    try everyCrashIn(.compact, .{ .index = 5, .count = 16 });
}

test "every crash: a compaction, points 7 of 16" {
    try everyCrashIn(.compact, .{ .index = 6, .count = 16 });
}

test "every crash: a compaction, points 8 of 16" {
    try everyCrashIn(.compact, .{ .index = 7, .count = 16 });
}

test "every crash: a compaction, points 9 of 16" {
    try everyCrashIn(.compact, .{ .index = 8, .count = 16 });
}

test "every crash: a compaction, points 10 of 16" {
    try everyCrashIn(.compact, .{ .index = 9, .count = 16 });
}

test "every crash: a compaction, points 11 of 16" {
    try everyCrashIn(.compact, .{ .index = 10, .count = 16 });
}

test "every crash: a compaction, points 12 of 16" {
    try everyCrashIn(.compact, .{ .index = 11, .count = 16 });
}

test "every crash: a compaction, points 13 of 16" {
    try everyCrashIn(.compact, .{ .index = 12, .count = 16 });
}

test "every crash: a compaction, points 14 of 16" {
    try everyCrashIn(.compact, .{ .index = 13, .count = 16 });
}

test "every crash: a compaction, points 15 of 16" {
    try everyCrashIn(.compact, .{ .index = 14, .count = 16 });
}

test "every crash: a compaction, points 16 of 16" {
    try everyCrashIn(.compact, .{ .index = 15, .count = 16 });
}

test "every crash: a truncation" {
    try everyCrash(.truncate);
}
