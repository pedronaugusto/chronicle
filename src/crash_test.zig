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
const Log = @import("journal/Log.zig");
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
    /// One record, three by tasks that wait for one another and share a sync,
    /// then the rest one at a time.
    together,
    /// Three records published before they are durable, then the rest one at
    /// a time.
    deferred,
    /// Three records in one group batch published before it is durable, then
    /// the rest one at a time.
    deferred_group,
    /// One record, three in one atomic batch published before it is durable,
    /// then the rest one at a time.
    deferred_atomic,
    /// One record at a time, made durable by the rotations alone.
    on_segment,
    /// One record at a time, a sync as soon as three wait for one, and one
    /// asked for at the end.
    every,
    /// Every record, then a compaction keeping those after the fourth.
    compact,
    /// Every record, then a compaction keeping none.
    empty,
    /// Every record, then the segments through the sixth dropped.
    drop,
    /// The same, dropped by an open under `.never`.
    drop_never,
    /// Every record, then a compaction keeping none in an open under `.never`.
    empty_never,
    /// Every record, then a truncation after the third.
    truncate,
    /// Two records published before they are durable, then a named reader's
    /// cursor past both.
    cursor,
    /// Three records, one more under `.never`, which starts a segment, and
    /// one more once the policy is `.always` again.
    renamed,
    /// `.always`, then `.never` across a rotation, then `.always`, and again.
    policies,
    /// The same with the indexes gone before every open.
    policies_unindexed,
    /// Each record in an open of its own, as a command-line program appends.
    one_each,
    /// Two segments under `.never`, then a truncation inside the second under
    /// `.always`, and one record more.
    cut_back,
    /// Three records under `.always`, a close, then a truncation after the
    /// first, and one record as long as the two it cut: the index the close
    /// sealed names the segment's length after it. A reader opens it before
    /// any writer has. Under `.never` no open would take that index, and the
    /// sync of the segment's name would make its removal durable.
    same_length,

    /// Up to which record is appended under each policy, one open each, first
    /// cutting after `cut`.
    const Phase = struct { sync: chronicle.Sync, cut: ?u64 = null, through: u64 };

    fn phases(kind: Kind) ?[]const Phase {
        return switch (kind) {
            .renamed => &.{ .{ .sync = .always, .through = 3 }, .{ .sync = .never, .through = 4 }, .{ .sync = .always, .through = 5 } },
            .policies, .policies_unindexed => &.{ .{ .sync = .always, .through = 1 }, .{ .sync = .never, .through = 3 }, .{ .sync = .always, .through = 4 }, .{ .sync = .never, .through = 5 }, .{ .sync = .always, .through = 6 } },
            .one_each => &.{ .{ .sync = .always, .through = 1 }, .{ .sync = .always, .through = 2 }, .{ .sync = .always, .through = 3 }, .{ .sync = .always, .through = 4 }, .{ .sync = .always, .through = 5 } },
            .cut_back => &.{ .{ .sync = .never, .through = 4 }, .{ .sync = .always, .cut = 3, .through = 4 } },
            .same_length => &.{ .{ .sync = .always, .through = 3 }, .{ .sync = .always, .cut = 1, .through = 2 } },
            else => null,
        };
    }

    /// Whether it ends in a compaction that keeps nothing.
    fn empties(kind: Kind) bool {
        return kind == .empty or kind == .empty_never;
    }

    /// Whether its records are durable before it drops them under `.never`.
    fn endsUnderNever(kind: Kind) bool {
        return kind == .drop_never or kind == .empty_never;
    }

    /// The states a crash point of the sweep may have. The truncation finds
    /// two segments no sync covered, and has 3240 at its worst point.
    fn maxStates(kind: Kind) u32 {
        return if (kind == .cut_back) 4096 else 512;
    }

    /// Records in a segment.
    fn segment(kind: Kind) u64 {
        return switch (kind) {
            .policies, .policies_unindexed, .cut_back => 2,
            // The append after the batch goes into the same segment, so its
            // sync is what makes the batch durable, and not a rotation's.
            .together, .every, .deferred_group, .deferred_atomic => 5,
            else => 3,
        };
    }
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

/// The longest names `.same_length` tries, one of each letter
/// (`Operation.of`).
const longest_names: [26][128]u8 = letters: {
    var all: [26][128]u8 = undefined;
    for (&all, 0..) |*name, i| name.* = @splat('a' + i);
    break :letters all;
};

pub const Operation = struct {
    kind: Kind,
    /// The name in `.same_length`'s last record, from `of`.
    name: []const u8 = "",
    h: ?*Seam = null,
    /// What a run allocates, over the simulation's allocator, made in
    /// `setUp`: a crash abandons its tasks with their defers unrun, so what
    /// the journal held is given back here.
    arena: std.heap.ArenaAllocator = undefined,
    /// The appends that returned before the crash.
    acknowledged: u64 = 0,
    /// Whether the compaction or the truncation returned.
    finished: bool = false,
    /// Records written under `.never` and not made durable since: after a
    /// power cut the journal may be refused, and no more is asked of it.
    unsynced: bool = false,

    /// What `check` compares a journal with.
    pub fn promised(s: *const Operation) u64 {
        return s.acknowledged * 4 + @as(u64, @intFromBool(s.finished)) * 2 + @intFromBool(s.unsynced);
    }

    /// An index that is refused is made again from its segment, in a file cut
    /// to nothing first, so what it held is all one. One that is believed is
    /// like no other: an older one, of records since cut, may come back beside
    /// any of the segments. A temporary file is not read here at all, and nor
    /// is a stream index (`readsNoStreamIndex`), except by the compaction
    /// `Kind.empties` makes after the crash.
    pub fn class(s: *const Operation, path: []const u8, bytes: []const u8) !?u64 {
        const name = Io.Dir.path.basenamePosix(path);
        if (std.mem.startsWith(u8, name, Log.temp_prefix)) return 0;
        if (std.mem.endsWith(u8, name, Log.stream_index_extension)) return if (s.kind.empties()) null else 0;
        if (!std.mem.endsWith(u8, name, Log.index_extension)) return null;
        return if (try believed(bytes)) null else 0;
    }

    /// The operation of `kind`. The record `.same_length` appends has a name
    /// that leaves the segment as long as before the cut. It is found by
    /// trying: a record's checksums are decimal, so a name one byte longer may
    /// make the record as long as it was, or two bytes longer, and no name of
    /// one letter need fit.
    fn of(kind: Kind) !Operation {
        if (kind != .same_length) return .{ .kind = kind };
        for (&longest_names) |*longest| for (1..longest.len + 1) |bytes| {
            const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .watchdog = null });
            defer sim.deinit();
            var tried: Operation = .{ .kind = kind, .name = longest[0..bytes] };
            try tried.setUp(sim);
            defer tried.tearDown();
            switch (sim.run(Operation.run, .{ &tried, sim.io() })) {
                .finished => return .{ .kind = kind, .name = tried.name },
                .failed => |err| if (err != error.LengthsDiffer) return err,
                else => return error.LengthNotTried,
            }
        };
        return error.NoNameFits;
    }

    /// The length of the one segment `.same_length` has.
    fn segmentLength(io: Io) !u64 {
        return (try Io.Dir.cwd().statFile(io, "log/00000000000000000001.log", .{})).size;
    }

    pub fn setUp(s: *Operation, sim: *shakedown.Sim) !void {
        s.h = try Seam.create(sim.allocator(), sim.io(), .{ .trace = .off });
        s.arena = .init(sim.allocator());
        s.acknowledged = 0;
        s.finished = false;
        s.unsynced = false;
    }

    /// The records under `.always`, then what drops them in an open under
    /// `.never`: what it leaves is held to all that the other policies are.
    fn runUnderNever(s: *Operation, io: Io) !void {
        var opened = options();
        opened.max_segment_records = Records.fromRaw(s.kind.segment());
        {
            const journal = try Journal.open(s.arena.allocator(), io, "log", opened);
            defer journal.deinit(io);
            for (1..appended + 1) |seq| {
                _ = try journal.append(io, .fromRaw(@intCast(seq)), event(seq), .{});
                s.acknowledged = seq;
            }
        }
        opened.sync = .never;
        const journal = try Journal.open(s.arena.allocator(), io, "log", opened);
        defer journal.deinit(io);
        if (s.kind == .drop_never) {
            _ = try journal.dropSegmentsBefore(io, Seq.fromRaw(6));
        } else try journal.compact(io, Seq.fromRaw(appended));
        s.finished = true;
    }

    /// Each policy's open, and its records: whatever the ones before it left
    /// unsynced is durable once an append under `.always` has returned.
    fn runPhases(s: *Operation, io: Io, phases: []const Kind.Phase) !void {
        var next: u64 = 1;
        var length: u64 = 0;
        for (phases) |phase| {
            if (s.kind == .same_length and phase.cut != null) length = try segmentLength(io);
            if (s.kind == .policies_unindexed) for ([_][]const u8{ "log/00000000000000000001.idx", "log/00000000000000000003.idx", "log/00000000000000000005.idx" }) |name| {
                Io.Dir.cwd().deleteFile(io, name) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => |e| return e,
                };
            };
            var opened = options();
            opened.sync = phase.sync;
            opened.max_segment_records = Records.fromRaw(s.kind.segment());
            if (phase.sync == .never) s.unsynced = true;
            const journal = try Journal.open(s.arena.allocator(), io, "log", opened);
            defer journal.deinit(io);
            if (phase.cut) |last| {
                // Cut short, it may have dropped what it was asked to.
                s.acknowledged = @min(s.acknowledged, last);
                try journal.truncateAfter(io, Seq.fromRaw(last));
                s.unsynced = false;
                s.acknowledged = last;
                next = last + 1;
            }
            while (next <= phase.through) : (next += 1) {
                const written = if (s.kind == .same_length and phase.cut != null) Event{ .created = .{ .id = @intCast(next), .name = s.name } } else event(next);
                _ = try journal.append(io, .fromRaw(@intCast(next)), written, .{});
                if (phase.sync != .always) continue;
                s.unsynced = false;
                s.acknowledged = next;
            }
        }
        // What the sweep is for: with another length it would try nothing.
        if (s.kind == .same_length and try segmentLength(io) != length) return error.LengthsDiffer;
        s.finished = true;
    }

    /// Three records from `first` on, each by a task of its own, queued while
    /// the journal's lock is held: the first writes for all.
    fn appendTogether(s: *Operation, io: Io, journal: *Journal, first: u64) !void {
        const Appender = struct {
            fn run(inner: Io, operation: *Operation, to: *Journal, seq: u64) Journal.AppendError!void {
                const told = try to.append(inner, .fromRaw(@intCast(seq)), long(seq), .{});
                operation.acknowledged = @max(operation.acknowledged, told.seq.raw());
            }
        };
        var tasks: [3]Io.Future(Journal.AppendError!void) = undefined;
        {
            var guard = journal.state.state.acquireUncancelable(io);
            defer guard.deinit(io);
            for (&tasks, first..) |*task, seq| {
                task.* = try io.concurrent(Appender.run, .{ io, s, journal, seq });
                try io.sleep(.fromMilliseconds(1), .awake);
            }
        }
        for (&tasks) |*task| try task.await(io);
    }

    pub fn tearDown(s: *Operation) void {
        if (s.h) |h| h.destroy();
        s.h = null;
        s.arena.deinit();
    }

    pub fn run(s: *Operation, base: Io) !void {
        _ = base;
        const io = s.h.?.io();
        if (s.kind.phases()) |phases| return s.runPhases(io, phases);
        if (s.kind.endsUnderNever()) return s.runUnderNever(io);
        var opened = options();
        if (s.kind == .on_segment) opened.sync = .on_segment;
        if (s.kind == .every) opened.sync = .{ .every = .{ .records = .fromRaw(3) } };
        opened.max_segment_records = Records.fromRaw(s.kind.segment());
        const journal = try Journal.open(s.arena.allocator(), io, "log", opened);
        defer journal.deinit(io);
        if (s.kind == .cursor) {
            for (1..3) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), event(seq), .{ .durability = .deferred });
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
            .group, .atomic, .deferred_group, .deferred_atomic => {
                const atomic = s.kind == .atomic or s.kind == .deferred_atomic;
                const deferred = s.kind == .deferred_group or s.kind == .deferred_atomic;
                if (atomic) {
                    _ = try journal.append(io, .fromRaw(1), event(1), .{});
                    s.acknowledged = 1;
                    next = 2;
                }
                var entries: [3]Journal.Entry = undefined;
                for (&entries, next..) |*entry, seq| entry.* = .{ .at = .fromRaw(@intCast(seq)), .event = long(seq) };
                _ = try journal.appendAll(io, &entries, .{
                    .commit = if (atomic) .atomic else .group,
                    .durability = if (deferred) .deferred else .now,
                });
                next += 3;
                // A deferred one is durable once the next append has returned.
                if (!deferred) s.acknowledged = next - 1;
            },
            .together => {
                _ = try journal.append(io, .fromRaw(1), event(1), .{});
                s.acknowledged = 1;
                try s.appendTogether(io, journal, 2);
                next = 5;
            },
            .deferred => while (next < 4) : (next += 1) {
                _ = try journal.append(io, .fromRaw(@intCast(next)), long(next), .{ .durability = .deferred });
            },
            else => {},
        }
        while (next <= appended) : (next += 1) {
            if (s.kind == .on_segment) {
                _ = try journal.append(io, .fromRaw(@intCast(next)), long(next), .{});
                // The rotation every three records makes those before it durable.
                if (next % 3 == 1) s.acknowledged = next - 1;
                continue;
            }
            if (s.kind == .every) {
                const told = try journal.append(io, .fromRaw(@intCast(next)), long(next), .{});
                // Told so, or no more than two waiting beside it.
                s.acknowledged = @max(s.acknowledged, if (told.durable) next else next -| 2);
                continue;
            }
            _ = try journal.append(io, .fromRaw(@intCast(next)), event(next), .{});
            s.acknowledged = next;
        }
        switch (s.kind) {
            .appends, .group, .atomic, .together, .deferred, .deferred_group, .deferred_atomic, .on_segment => {},
            .cursor, .renamed, .policies, .policies_unindexed, .one_each, .cut_back, .same_length, .drop_never, .empty_never => unreachable, // unreachable: returned above
            .every => s.acknowledged = (try journal.sync(io)).raw(),
            .drop => _ = try journal.dropSegmentsBefore(io, Seq.fromRaw(6)),
            .compact => try journal.compact(io, Seq.fromRaw(4)),
            .empty => try journal.compact(io, Seq.fromRaw(appended)),
            .truncate => try journal.truncateAfter(io, Seq.fromRaw(3)),
        }
        s.finished = true;
    }

    /// A program restarting: a writer opens the journal, which repairs what
    /// the crash left and finishes what it had begun.
    pub fn recover(s: *Operation, io: Io, gpa: std.mem.Allocator) !void {
        const h = try Seam.create(gpa, io, .{});
        defer h.destroy();
        try s.recoverOn(h, gpa);
        try s.readsNoStreamIndex(h);
    }

    fn recoverOn(s: *Operation, h: *Seam, gpa: std.mem.Allocator) !void {
        // What was acknowledged is there for a reader, before any repair.
        if (s.kind == .same_length and s.acknowledged != 0) try s.checkOn(h, gpa);
        const journal = Journal.open(gpa, h.io(), "log", options()) catch |err| return if (s.unsynced) {} else err;
        journal.deinit(h.io());
    }

    pub fn check(s: *Operation, io: Io, gpa: std.mem.Allocator) !void {
        const h = try Seam.create(gpa, io, .{});
        defer h.destroy();
        try s.checkOn(h, gpa);
        try s.readsNoStreamIndex(h);
    }

    /// What `class` says of a stream index: whatever the crash left of one,
    /// nothing opened it.
    fn readsNoStreamIndex(s: *const Operation, h: *Seam) !void {
        if (s.kind.empties()) return;
        for (h.fio.trace().records()) |record| {
            const path = record.event.subject.path orelse continue;
            if (record.event.call == .dirOpenFile and std.mem.endsWith(u8, path, Log.stream_index_extension)) return error.StreamIndexRead;
        }
    }

    fn checkOn(s: *Operation, h: *Seam, gpa: std.mem.Allocator) !void {
        const hooked = h.io();
        const journal = Journal.open(gpa, hooked, "log", .{ .access = .read, .verify = .full }) catch |err| return if (s.unsynced) {} else err;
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
        if ((s.kind == .atomic or s.kind == .deferred_atomic) and (last.eql(.fromRaw(2)) or last.eql(.fromRaw(3)))) return error.BatchInPart;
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
                    .empty, .empty_never => !s.finished and (seq.eql(.fromRaw(1)) or seq.eql(.fromRaw(4)) or seq.eql(.fromRaw(7))),
                    .drop, .drop_never => seq.eql(.fromRaw(7)) or (!s.finished and (seq.eql(.fromRaw(1)) or seq.eql(.fromRaw(4)))),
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
                if (s.kind.empties() and last.eql(.fromRaw(appended))) return compactAgain(hooked, gpa, last);
                return error.RecordsMissing;
            };
            if (!e.eql(try last.successor())) return error.RecordsMissing;
        }
        if (s.kind.empties()) try compactAgain(hooked, gpa, last);
    }

    /// Whatever a compaction that keeps nothing left when it was cut short,
    /// the next one leaves none of it, and the numbers go on.
    fn compactAgain(io: Io, gpa: std.mem.Allocator, last: Seq) !void {
        const next = try last.successor();
        {
            const journal = try Journal.open(gpa, io, "log", options());
            defer journal.deinit(io);
            try journal.compact(io, last);
            try expect.equal(next, (try journal.append(io, .fromRaw(@intCast(next.raw())), event(next.raw()), .{})).seq);
        }
        const journal = try Journal.open(gpa, io, "log", .{ .access = .read, .verify = .full });
        defer journal.deinit(io);
        try expect.equal(next, try journal.oldestSeq(io));
        try expect.equal(Records.fromRaw(1), try journal.verify(io));
    }
};

/// Three streams, and their truncation points moved one after another: the
/// first writes the `truncations` file whole, the others add a line each. The
/// long names make lines that would cross from one sector into the next.
const Points = struct {
    h: ?*Seam = null,
    arena: std.heap.ArenaAllocator = undefined,
    /// The streams whose records are durable.
    written: usize = 0,
    /// The truncations that returned before the crash.
    returned: usize = 0,

    const Move = struct { stream: usize, before: u64 };

    const long_a: [250]u8 = @splat('a');
    const long_b: [250]u8 = @splat('b');
    const ids = [_][]const u8{ &long_a, "s", &long_b };
    const records = 4;
    const moves = [_]Move{
        .{ .stream = 0, .before = 2 },
        .{ .stream = 1, .before = 2 },
        .{ .stream = 2, .before = 2 },
        .{ .stream = 0, .before = 3 },
        .{ .stream = 1, .before = 3 },
    };

    fn stream(i: usize) chronicle.Stream {
        return chronicle.Stream.of(ids[i]) catch unreachable; // unreachable: every id is letters, and short enough
    }

    pub fn promised(s: *const Points) u64 {
        return s.written * 16 + s.returned;
    }

    /// A temporary file is never read: an open removes it.
    pub fn class(_: *const Points, path: []const u8, _: []const u8) !?u64 {
        return if (std.mem.startsWith(u8, Io.Dir.path.basenamePosix(path), Log.temp_prefix)) 0 else null;
    }

    pub fn setUp(s: *Points, sim: *shakedown.Sim) !void {
        s.h = try Seam.create(sim.allocator(), sim.io(), .{ .trace = .off });
        s.arena = .init(sim.allocator());
        s.written = 0;
        s.returned = 0;
    }

    pub fn tearDown(s: *Points) void {
        if (s.h) |h| h.destroy();
        s.h = null;
        s.arena.deinit();
    }

    fn opened() Journal.Options {
        var o = options();
        o.max_segment_records = Records.fromRaw(ids.len * records);
        return o;
    }

    pub fn run(s: *Points, base: Io) !void {
        _ = base;
        const io = s.h.?.io();
        const journal = try Journal.open(s.arena.allocator(), io, "log", opened());
        defer journal.deinit(io);
        for (0..ids.len) |i| {
            var entries: [records]Journal.Entry = undefined;
            for (&entries, 1..) |*entry, n| entry.* = .{ .at = .fromRaw(@intCast(n)), .event = event(n) };
            _ = try journal.appendAll(io, &entries, .{ .stream = .{ .id = stream(i) } });
            s.written = i + 1;
        }
        for (moves, 1..) |move, n| {
            try journal.truncateStreamBefore(io, stream(move.stream), .fromRaw(move.before));
            s.returned = n;
        }
    }

    pub fn recover(_: *Points, io: Io, gpa: std.mem.Allocator) !void {
        const h = try Seam.create(gpa, io, .{});
        defer h.destroy();
        const journal = try Journal.open(gpa, h.io(), "log", opened());
        journal.deinit(h.io());
    }

    /// Each stream's point after the first `n` moves.
    fn after(n: usize) [ids.len]u64 {
        var points: [ids.len]u64 = @splat(1);
        for (moves[0..n]) |move| points[move.stream] = move.before;
        return points;
    }

    /// Each stream's point as a read finds it: the first version it may start at.
    fn found(io: Io, journal: *Journal) ![ids.len]u64 {
        var points: [ids.len]u64 = undefined;
        for (&points, 0..) |*point, i| point.* = for (1..records + 1) |version| {
            const read = journal.readStream(io, stream(i), .fromRaw(version)) catch |err| switch (err) {
                error.StreamCompacted => continue,
                else => return err,
            };
            read.deinit();
            break version;
        } else return error.StreamGone;
        return points;
    }

    pub fn check(s: *Points, io: Io, gpa: std.mem.Allocator) !void {
        const h = try Seam.create(gpa, io, .{});
        defer h.destroy();
        const hooked = h.io();
        if (s.written < ids.len) {
            const journal = try Journal.open(gpa, hooked, "log", .{ .access = .read, .verify = .full });
            return journal.deinit(hooked);
        }
        var points: [ids.len]u64 = undefined;
        {
            const journal = try Journal.open(gpa, hooked, "log", .{ .access = .read, .verify = .full });
            defer journal.deinit(hooked);
            points = try found(hooked, journal);
        }
        // Every point whose call returned, and of the one cut short the old or
        // the new.
        const old = after(s.returned);
        const new = after(@min(s.returned + 1, moves.len));
        if (!std.mem.eql(u64, &points, &old) and !std.mem.eql(u64, &points, &new)) return error.PointLost;
        // Whatever end the file was left with, the points moved next are read
        // back with the others: one by the first write after an open, one by a
        // line added.
        {
            const journal = try Journal.open(gpa, hooked, "log", opened());
            defer journal.deinit(hooked);
            for ([_]usize{ 1, 2 }) |i| {
                try journal.truncateStreamBefore(hooked, stream(i), .fromRaw(records));
                points[i] = records;
            }
        }
        const journal = try Journal.open(gpa, hooked, "log", .{ .access = .read, .verify = .full });
        defer journal.deinit(hooked);
        try expect.equalSlices(u64, &points, &try found(hooked, journal));
    }
};

test "every crash: the truncation points of streams, each the old one or the new" {
    var ctx: Points = .{};
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    const done = shakedown.everyCrash(testing.allocator, &ctx, .{
        .sim = .{ .fs = .{ .names = names }, .watchdog = null },
        .max_states = 512,
        .max_steps = 1_000_000,
        .diagnostics = &report,
    }) catch |err| {
        if (report.failure) |f| std.debug.print("every crash of a stream's point: {t} at {any}\n{s}\n", .{ f.err, f.injected, f.trace });
        return err;
    };
    // Every state of every point was tried.
    try expect.equal(@as(u64, 0), done.bounded);
    // What the sweep is for: a line that would have crossed into the next sector.
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .watchdog = null });
    defer sim.deinit();
    try ctx.setUp(sim);
    defer ctx.tearDown();
    try expect.equal(.finished, std.meta.activeTag(sim.run(Points.run, .{ &ctx, sim.io() })));
    const file = try sim.fs().read(testing.allocator, "log/truncations");
    defer testing.allocator.free(file);
    try testing.expect(std.mem.find(u8, file, "\n\n") != null);
}

/// Whether an open takes an index file of these bytes for one that was sealed.
fn believed(bytes: []const u8) !bool {
    const Read = struct {
        fn run(io: Io, answer: *bool) !void {
            const file = try Io.Dir.cwd().openFile(io, "index", .{});
            defer file.close(io);
            answer.* = try Log.proveIndexFrom(io, file) != null;
        }
    };
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try sim.fs().write("index", bytes);
    var answer = false;
    switch (sim.run(Read.run, .{ sim.io(), &answer })) {
        .finished => return answer,
        else => return error.IndexNotRead,
    }
}

fn everyCrash(kind: Kind) !void {
    try everyCrashIn(kind, .{});
}

/// The crash points of `shard` alone: a long operation's sweep runs as
/// several tests, each well inside the runner's watchdog.
fn everyCrashIn(kind: Kind, shard: shakedown.EveryCrashOptions.Shard) !void {
    var ctx: Operation = try .of(kind);
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    const result = shakedown.everyCrash(testing.allocator, &ctx, .{
        .sim = .{ .fs = .{ .names = names }, .watchdog = null },
        .max_states = kind.maxStates(),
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
    std.debug.print("every crash {t}: {d} states, {d} once refused indexes are one, {d} recovered\n", .{ kind, done.unmerged, done.classed, done.runs - 1 });
    // Every state of every point was tried.
    try expect.equal(@as(u64, 0), done.bounded);
}

test "an index a crash left torn is refused, and one that is believed is one that was written" {
    // One segment under `.never`, whose index and records no sync covers.
    const Small = struct {
        fn run(io: Io, s: *Operation) !void {
            var opened = options();
            opened.sync = .never;
            const journal = try Journal.open(s.arena.allocator(), s.h.?.io(), "log", opened);
            defer journal.deinit(s.h.?.io());
            for (1..3) |seq| _ = try journal.append(s.h.?.io(), .fromRaw(@intCast(seq)), event(seq), .{});
            _ = io;
        }
    };
    const gpa = testing.allocator;
    const path = "log/00000000000000000001.idx";
    // As many bytes more as one entry has are not refused for their number.
    const entry_len = 24;
    var written: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = written.keyIterator();
        while (it.next()) |bytes| gpa.free(bytes.*);
        written.deinit(gpa);
    }
    var torn: usize = 0;
    var whole: usize = 0;
    var at: usize = 0;
    while (true) : (at += 1) {
        var ctx: Operation = .{ .kind = .appends };
        const stopped = try shakedown.Sim.init(gpa, .{ .fs = .{ .names = names, .sector = 16 }, .watchdog = null, .max_steps = at });
        defer stopped.deinit();
        try ctx.setUp(stopped);
        defer ctx.tearDown();
        const outcome = stopped.run(Small.run, .{ stopped.io(), &ctx });
        if (stopped.fs().read(gpa, path)) |bytes| {
            errdefer gpa.free(bytes);
            const slot = try written.getOrPut(gpa, bytes);
            if (slot.found_existing) gpa.free(bytes);
        } else |err| if (err != error.FileNotFound) return err;
        if (outcome == .step_limit) continue;
        try expect.equal(.finished, std.meta.activeTag(outcome));
        break;
    }
    // Any of the last run's writes to the index, each sector of them there or not.
    var ctx: Operation = .{ .kind = .appends };
    const sim = try shakedown.Sim.init(gpa, .{ .fs = .{ .names = names, .sector = 16 }, .watchdog = null });
    defer sim.deinit();
    try ctx.setUp(sim);
    defer ctx.tearDown();
    try expect.equal(.finished, std.meta.activeTag(sim.run(Small.run, .{ sim.io(), &ctx })));
    const sealed = try sim.fs().read(gpa, path);
    defer gpa.free(sealed);
    try testing.expect(try believed(sealed));
    var versions = written.keyIterator();
    while (versions.next()) |from| for (0..sealed.len / 16 + 1) |cut| for ([_]bool{ true, false }) |head| {
        // The older version with the newer's first sectors, or its last.
        const mixed = try gpa.dupe(u8, sealed);
        defer gpa.free(mixed);
        const n = @min(cut * 16, sealed.len);
        for (mixed, 0..) |*byte, i| if ((i < n) == head) {
            byte.* = if (i < from.*.len) from.*[i] else 0;
        };
        if (try believed(mixed)) {
            whole += 1;
            try testing.expect(written.contains(mixed));
        } else torn += 1;
        // The newer one written over the older, whose end is still behind it:
        // the length the newer was cut to first is what the crash lost.
        const behind = try std.mem.concat(gpa, u8, &.{ sealed, if (n < from.*.len) from.*[n..] else "", sealed[sealed.len - entry_len ..] });
        defer gpa.free(behind);
        try testing.expect(!try believed(behind));
        try testing.expect(!try believed(behind[0 .. sealed.len + entry_len]));
        // And cut short.
        if (try believed(sealed[0..n])) try testing.expect(written.contains(sealed[0..n]));
    };
    try testing.expect(torn > 0 and whole > 0);
}

test "a journal with no streams reads no stream index" {
    const gpa = testing.allocator;
    // Every kind of run, then its `recover` and `check`, which say so if one
    // was opened (`readsNoStreamIndex`). The compactions of the runs
    // themselves read them, before any crash.
    for (std.enums.values(Kind)) |kind| {
        const All = struct {
            fn run(io: Io, s: *Operation, a: std.mem.Allocator) !void {
                try s.run(io);
                try s.recover(io, a);
                try s.check(io, a);
            }
        };
        // The simulation's own trace: a layer over it would hide it from the
        // seam, whose raw calls would then be the system's.
        const sim = try shakedown.Sim.init(gpa, .{ .fs = .{ .names = names }, .fault_part = .{ .trace = .all }, .watchdog = null });
        defer sim.deinit();
        var ctx: Operation = try .of(kind);
        try ctx.setUp(sim);
        defer ctx.tearDown();
        const outcome = sim.run(All.run, .{ sim.io(), &ctx, gpa });
        if (outcome == .failed) return outcome.failed;
        try expect.equal(.finished, std.meta.activeTag(outcome));
        var made: u32 = 0;
        for (sim.faults().?.trace().records()) |record| {
            const path = record.event.subject.path orelse continue;
            if (!std.mem.endsWith(u8, path, Log.stream_index_extension)) continue;
            switch (record.event.call) {
                .dirRename, .dirRenamePreserve => made += 1,
                else => {},
            }
        }
        // A segment's stream index is written when it fills, and the newest
        // one's at a close, so there is one in every run that could be read.
        testing.expect(made > 0) catch |err| {
            std.debug.print("{t}: no stream index written\n", .{kind});
            return err;
        };
    }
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

test "every crash: records under .always, .never and .always in turn" {
    try everyCrash(.policies);
}

test "every crash: records under .always, .never and .always in turn, with no index" {
    try everyCrash(.policies_unindexed);
}

test "every crash: a truncation under .always of records written under .never" {
    try everyCrash(.cut_back);
}

test "every crash: a truncation, then a record as long as those it cut, read before a writer opens" {
    try everyCrash(.same_length);
}

test "every crash: one record in each open" {
    try everyCrash(.one_each);
}

test "every crash: a group commit, then appends" {
    try everyCrash(.group);
}

test "every crash: an atomic batch over several sectors, then appends" {
    try everyCrash(.atomic);
}

test "every crash: appends that share one sync, none told its record is durable before it is" {
    try everyCrash(.together);
}

test "every crash: records published before they are durable, then appends" {
    try everyCrash(.deferred);
}

test "every crash: a group batch published before it is durable, then appends" {
    try everyCrash(.deferred_group);
}

test "every crash: an atomic batch published before it is durable, then appends" {
    try everyCrash(.deferred_atomic);
}

test "every crash: records a rotation alone makes durable" {
    try everyCrash(.on_segment);
}

test "every crash: a sync for every three records, and never more than two lost" {
    try everyCrash(.every);
}

test "every crash: a compaction that keeps nothing" {
    try everyCrash(.empty);
}

test "every crash: a compaction that keeps nothing, under .never" {
    try everyCrash(.empty_never);
}

test "every crash: segments dropped, which no open takes for lost" {
    try everyCrash(.drop);
}

test "every crash: segments dropped under .never" {
    try everyCrash(.drop_never);
}

/// A drop's mark that is in its file and no sync has covered, as a process
/// killed before its sync leaves it: read by the next open as any other, and
/// lost by a power cut.
const UnsyncedMark = struct {
    fn run(base: Io, sim: *shakedown.Sim) !void {
        const gpa = sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        defer h.destroy();
        const io = h.io();
        {
            const journal = try Journal.open(gpa, io, "log", options());
            defer journal.deinit(io);
            for (1..8) |n| _ = try journal.append(io, .fromRaw(@intCast(n)), event(n), .{});
        }
        {
            const file = try Io.Dir.cwd().openFile(io, "log/00000000000000000004.log", .{ .mode = .write_only });
            defer file.close(io);
            try file.writePositionalAll(io, "3", "{\"chronicle\":".len);
        }
        const journal = try Journal.open(gpa, io, "log", options());
        defer journal.deinit(io);
        try expect.equal(@as(u64, 1), try journal.dropSegmentsBefore(io, .fromRaw(3)));
    }

    fn check(base: Io, sim: *shakedown.Sim) !void {
        const gpa = sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        defer h.destroy();
        const io = h.io();
        const journal = try Journal.open(gpa, io, "log", .{ .access = .read, .verify = .full });
        defer journal.deinit(io);
        try expect.equal(Seq.fromRaw(4), try journal.oldestSeq(io));
        try expect.equal(Seq.fromRaw(7), try journal.lastSeq(io));
    }
};

test "a mark an earlier process never synced is synced before the drop that goes by it" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .watchdog = null });
    defer sim.deinit();
    try finished(sim, UnsyncedMark.run, .{ sim.io(), sim });
    try sim.fs().crash(.lose_all);
    const disk = try sim.fs().snapshot();
    defer disk.deinit();

    const after = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .watchdog = null });
    defer after.deinit();
    after.fs().restore(disk);
    try finished(after, UnsyncedMark.check, .{ after.io(), after });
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

/// A sync that fails and takes with it what it was to make durable: the
/// writes before it stay in the cache, where every read finds them, and
/// reach the disk by no later sync, only by being written again.
const Lost = struct {
    sim: *shakedown.Sim,
    by: By,

    const By = enum { append, finish, finish_on_segment, cursor };

    fn run(base: Io, lost: *Lost) !void {
        const gpa = lost.sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        defer h.destroy();
        const io = h.io();
        var opened = options();
        if (lost.by == .finish_on_segment) opened.sync = .on_segment;
        const journal = try Journal.open(gpa, io, "log", opened);
        defer journal.deinit(io);
        const reader = try journal.tailer(io, "reader");
        defer reader.deinit();

        lost.sim.fs().setFaults(.{ .lost_write_per_million = 1_000_000 });
        // Longer than a sector, so that what is lost is a hole.
        const name = comptime &@as([1500]u8, @splat('n'));
        _ = try journal.append(io, .fromRaw(1), .{ .created = .{ .id = 1, .name = name } }, .{ .durability = .deferred });
        h.setPlan(&.{ seam.fail(.sync_full, 1, seam.io_error), seam.fail(.sync_data, 1, seam.io_error), seam.fail(.sync_plain, 1, seam.io_error) });
        try expect.failure(error.InputOutput, switch (lost.by) {
            .append => if (journal.append(io, .fromRaw(2), event(2), .{})) |_| {} else |err| @as(anyerror!void, err),
            .finish, .finish_on_segment => @as(anyerror!void, journal.finish(io)),
            .cursor => @as(anyerror!void, reader.commit(io, .fromRaw(1))),
        });
        h.setPlan(&.{});
        lost.sim.fs().setFaults(.{});

        // As a program does that is told to reconcile, and asks again.
        const last = try journal.reconcile(io);
        try journal.finish(io);
        try reader.commit(io, .fromRaw(1));
        _ = try journal.append(io, .fromRaw(@intCast(last.raw() + 1)), event(last.raw() + 1), .{});
        try journal.finish(io);
    }

    fn check(base: Io, lost: *Lost) !void {
        const gpa = lost.sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        defer h.destroy();
        const io = h.io();
        const journal = try Journal.open(gpa, io, "log", options());
        defer journal.deinit(io);
        const last: u64 = if (lost.by == .append) 3 else 2;
        try expect.equal(Seq.fromRaw(last), try journal.lastSeq(io));
        try expect.equal(Records.fromRaw(last), try journal.verify(io));
        try expect.equal(Bytes.fromRaw(0), (try journal.status(io)).dropped_bytes);
    }
};

/// Run `f` in `sim` to its end.
fn finished(sim: *shakedown.Sim, comptime f: anytype, args: anytype) !void {
    switch (sim.run(f, args)) {
        .finished => {},
        .failed => |err| return err,
        else => return error.CheckFailed,
    }
}

test "records whose pages a failed sync lost are on the disk once reconcile has returned" {
    for (std.enums.values(Lost.By)) |by| {
        const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .watchdog = null });
        defer sim.deinit();
        var lost: Lost = .{ .sim = sim, .by = by };
        try finished(sim, Lost.run, .{ sim.io(), &lost });
        try sim.fs().crash(.lose_all);
        const disk = try sim.fs().snapshot();
        defer disk.deinit();

        const after = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .watchdog = null });
        defer after.deinit();
        after.fs().restore(disk);
        lost.sim = after;
        try finished(after, Lost.check, .{ after.io(), &lost });
    }
}

/// More states than a power cut leaves at any point of a `Reopened`.
const most_states = 2048;

/// A compaction of one segment, stopped at some point, and the next open:
/// stopped at some point too, this time by a power cut.
const Reopened = struct {
    sim: *shakedown.Sim = undefined,
    acknowledged: u64 = 0,
    /// Whether the second open's own append had returned.
    appended: bool = false,
    /// Whether the second open's append is a deferred one. It waits for no
    /// sync and promises nothing, and nothing is synced before it.
    deferred: bool = false,
    /// How long `left` made the older segment before the zeros after it, and
    /// what the second open cut from the newest one.
    older: u64 = 0,
    dropped: u64 = 0,

    const kept = 4;

    fn first(base: Io, s: *Reopened) !void {
        const gpa = s.sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        try h.fio.setPlan(&before_writes);
        const io = h.io();
        const journal = try Journal.open(gpa, io, "log", .{ .write_buffer_size = Bytes.fromRaw(4096), .read_buffer_size = Bytes.fromRaw(4096) });
        for (1..kept + 1) |seq| {
            _ = try journal.append(io, .fromRaw(@intCast(seq)), event(seq), .{});
            s.acknowledged = seq;
        }
        try journal.compact(io, Seq.fromRaw(2));
        journal.deinit(io);
        h.destroy();
    }

    /// The same records in two segments, closed.
    fn rotated(base: Io, s: *Reopened) !void {
        const gpa = s.sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        defer h.destroy();
        const io = h.io();
        const journal = try Journal.open(gpa, io, "log", options());
        for (1..kept + 1) |seq| {
            _ = try journal.append(io, .fromRaw(@intCast(seq)), event(seq), .{});
            s.acknowledged = seq;
        }
        journal.deinit(io);
    }

    /// A compaction inside the older of them. The newest is as it was, whole
    /// and synced, so nothing about it makes the next open sync the directory.
    fn compacts(base: Io, s: *Reopened) !void {
        const gpa = s.sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        try h.fio.setPlan(&before_writes);
        const io = h.io();
        const journal = try Journal.open(gpa, io, "log", options());
        try journal.compact(io, Seq.fromRaw(2));
        journal.deinit(io);
        h.destroy();
    }

    /// What a power cut can leave for an open to cut and to trim: zeros after
    /// the older of two segments, space reserved whose trim did not last, and
    /// an atomic batch in the newest whose last record is not there. Whole
    /// records of it are, one after the other: cut and not synced, the second
    /// would be back behind what is left of the first, under the next append.
    fn left(base: Io, s: *Reopened) !void {
        const gpa = s.sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        defer h.destroy();
        const io = h.io();
        var opened = options();
        opened.max_segment_records = Records.fromRaw(2);
        opened.preallocate_bytes = Bytes.fromRaw(1024);
        const journal = try Journal.open(gpa, io, "log", opened);
        for (1..4) |seq| _ = try journal.append(io, .fromRaw(@intCast(seq)), event(seq), .{});
        s.acknowledged = 3;
        try journal.finish(io);
        const whole = try segmentLength(io, 3);
        _ = try journal.appendAll(io, &.{ .{ .at = .fromRaw(4), .event = long(4) }, .{ .at = .fromRaw(5), .event = long(5) }, .{ .at = .fromRaw(6), .event = long(6) } }, .{ .commit = .atomic });
        journal.deinit(io);

        s.older = try segmentLength(io, 1);
        const older = try openSegment(io, 1);
        defer older.close(io);
        const zeros: [1024]u8 = @splat(0);
        try older.writePositionalAll(io, &zeros, s.older);
        try older.sync(io);
        // They are as long as each other: the first two, and some of the third.
        const newest = try openSegment(io, 3);
        defer newest.close(io);
        try newest.setLength(io, whole + (try segmentLength(io, 3) - whole) * 3 / 4);
        try newest.sync(io);
    }

    fn openSegment(io: Io, base_seq: u64) !Io.File {
        const dir = try Io.Dir.cwd().openDir(io, "log", .{});
        defer dir.close(io);
        return dir.openFile(io, &chronicle.segmentName(Seq.fromRaw(base_seq)), .{ .mode = .read_write });
    }

    fn segmentLength(io: Io, base_seq: u64) !u64 {
        const file = try openSegment(io, base_seq);
        defer file.close(io);
        return file.length(io);
    }

    fn second(base: Io, s: *Reopened) !void {
        const gpa = s.sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        try h.fio.setPlan(&before_writes);
        const io = h.io();
        const journal = try Journal.open(gpa, io, "log", options());
        s.dropped = (try journal.status(io)).dropped_bytes.raw();
        if (s.older != 0) try expect.equal(s.older, try segmentLength(io, 1));
        const seq = (try journal.lastSeq(io)).raw() + 1;
        if (s.deferred) {
            _ = try journal.append(io, .fromRaw(@intCast(seq)), event(seq), .{ .durability = .deferred });
        } else {
            _ = try journal.append(io, .fromRaw(@intCast(seq)), event(seq), .{});
            s.appended = true;
        }
        journal.deinit(io);
        h.destroy();
    }

    fn check(base: Io, s: *Reopened) !void {
        const gpa = s.sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        defer h.destroy();
        const io = h.io();
        const journal = try Journal.open(gpa, io, "log", options());
        defer journal.deinit(io);
        const last = (try journal.lastSeq(io)).raw();
        if (last < s.acknowledged + @intFromBool(s.appended)) return error.AcknowledgedLost;
        if (last > kept + 1) return error.RecordFromNowhere;
        if (last == 0) return;
        const oldest = (try journal.oldestSeq(io)).raw();
        if (oldest != 1 and oldest != 3) return error.HistoryLost;
        try expect.equal(last - oldest + 1, (try journal.verify(io)).raw());
    }

    fn simulation(yield_per_million: u32) !*shakedown.Sim {
        return shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .watchdog = null, .yield_per_million = yield_per_million });
    }

    /// Run `f` from `disk` to its end.
    fn runWhole(s: *Reopened, disk: ?shakedown.Sim.Fs.Snapshot, comptime f: anytype) !*shakedown.Sim {
        const sim = try simulation(0);
        errdefer sim.deinit();
        if (disk) |d| sim.fs().restore(d);
        s.sim = sim;
        try finished(sim, f, .{ sim.io(), s });
        return sim;
    }

    /// Every state a power cut before every call of `second` could leave,
    /// from `disk`, which holds what the first process had not synced too.
    fn everyPowerCut(from: Reopened, disk: shakedown.Sim.Fs.Snapshot, seen: *std.AutoHashMapUnmanaged(u128, void)) !void {
        var stepped: Stepped = undefined;
        try stepped.init(from, disk, second);
        defer stepped.deinit();
        while (try stepped.next()) |point| {
            const cut = try stepped.stopped();
            defer cut.deinit();
            var states = try cut.fs().crashStates(most_states);
            defer states.deinit();
            var count: usize = 0;
            while (try states.next()) |state| : (count += 1) {
                defer state.deinit();
                var key: [24]u8 = undefined;
                std.mem.writeInt(u128, key[0..16], try state.digest(), .little);
                std.mem.writeInt(u64, key[16..24], point.acknowledged + @intFromBool(point.appended), .little);
                const digest = std.hash.XxHash3.hash(0, &key);
                if ((try seen.getOrPut(testing.allocator, digest)).found_existing) continue;
                const after = try simulation(0);
                defer after.deinit();
                after.fs().restore(state);
                var s: Reopened = .{ .sim = after, .acknowledged = point.acknowledged, .appended = point.appended };
                finished(after, check, .{ after.io(), &s }) catch |err| {
                    std.debug.print("reopened: {t} after {d} calls, {d} acknowledged, state {d}\n", .{ err, stepped.sim.steps(), point.acknowledged, count });
                    return err;
                };
            }
            // Every state was tried.
            try testing.expect(count < most_states);
            try testing.expect(!states.bounded);
        }
    }
};

/// Reads the clock before every streaming write, which gives the test its turn.
const before_writes = [_]shakedown.IoPlan.Entry{.{
    .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } },
    .fault = .{ .call = .{ .hook = &read_clock } },
    .times = 0,
}};
var read_clock: shakedown.Hook = .{ .run = struct {
    fn run(_: *shakedown.Hook, io: Io) void {
        _ = Io.Timestamp.now(io, .awake);
    }
}.run };

/// One run, stopped before each of its calls: every point a crash can come
/// at, without running to each from the start. The simulation lets the test go
/// on before any call that does not wait, one kind excepted: an `operate`. The
/// writes that are one have a call before them that is not (`before_writes`),
/// and `next` checks that each does.
const Stepped = struct {
    run: Reopened,
    sim: *shakedown.Sim,
    last: ?Point,
    ended: bool,

    /// What a crash here can leave, and what the run had promised by then.
    const Point = struct { storage: u128, acknowledged: u64, appended: bool };

    fn init(p: *Stepped, from: Reopened, disk: ?shakedown.Sim.Fs.Snapshot, comptime f: anytype) !void {
        const sim = try Reopened.simulation(1_000_000);
        errdefer sim.deinit();
        if (disk) |d| sim.fs().restore(d);
        p.* = .{ .run = from, .sim = sim, .last = null, .ended = false };
        p.run.sim = sim;
        p.run.appended = false;
        try sim.start(f, .{ sim.io(), &p.run });
    }

    fn deinit(p: *Stepped) void {
        p.sim.deinit();
    }

    /// The next point that is not the last one again: a call that changed
    /// nothing on the disk, synced or not, leaves every state a crash could
    /// leave before it. Null past the end.
    fn next(p: *Stepped) !?Point {
        while (true) {
            if (p.last != null) {
                if (p.ended) return null;
                const trace = p.sim.trace();
                const before = trace.count;
                if (p.sim.step()) |outcome| switch (outcome) {
                    .finished => p.ended = true,
                    .failed => |err| return err,
                    else => return error.CheckFailed,
                };
                const calls = trace.records();
                const made: usize = @intCast(trace.count - before);
                try testing.expect(made <= calls.len);
                // A write with anything but the clock's read ahead of it was
                // not stopped before: its point was passed over.
                for (calls[calls.len - made ..], 0..) |call, i| {
                    if (call.event.call == .file_write_streaming) try testing.expect(i == 1 and calls[calls.len - made].event.call == .now);
                }
            }
            const point: Point = .{
                .storage = p.sim.fs().model.stateDigest(),
                .acknowledged = p.run.acknowledged,
                .appended = p.run.appended,
            };
            if (p.last) |last| if (std.meta.eql(last, point)) continue;
            p.last = point;
            return point;
        }
    }

    /// A simulation whose disk is the run's as it stands.
    fn stopped(p: *Stepped) !*shakedown.Sim {
        const disk = try p.sim.fs().snapshot();
        defer disk.deinit();
        const sim = try Reopened.simulation(0);
        sim.fs().restore(disk);
        return sim;
    }
};

/// The points of `shard` alone, as in `everyCrashIn`: the first process, `f`
/// from the disk `before`, is killed at each, its writes still in memory, and
/// then cut off by a power cut there; the open after either is stopped by a
/// power cut before every call.
fn everyCrashOfTheNextOpen(start: Reopened, before: ?shakedown.Sim.Fs.Snapshot, comptime f: anytype, shard: shakedown.EveryCrashOptions.Shard) !void {
    var first: Stepped = undefined;
    try first.init(start, before, f);
    defer first.deinit();
    var seen: std.AutoHashMapUnmanaged(u128, void) = .empty;
    defer seen.deinit(testing.allocator);
    var disks: std.AutoHashMapUnmanaged(u128, void) = .empty;
    defer disks.deinit(testing.allocator);
    var at: usize = 0;
    while (try first.next()) |point| : (at += 1) {
        if (at % shard.count != shard.index) continue;
        const killed = try first.stopped();
        defer killed.deinit();
        const from: Reopened = .{ .acknowledged = point.acknowledged };
        const memory = try killed.fs().snapshot();
        defer memory.deinit();
        try from.everyPowerCut(memory, &seen);

        var states = try killed.fs().crashStates(most_states);
        defer states.deinit();
        var count: usize = 0;
        while (try states.next()) |disk| : (count += 1) {
            defer disk.deinit();
            const digest = (try disk.digest()) +% point.acknowledged;
            if ((try disks.getOrPut(testing.allocator, digest)).found_existing) continue;
            try from.everyPowerCut(disk, &seen);
        }
        try testing.expect(count < most_states);
        try testing.expect(!states.bounded);
    }
    // The shards are of points there are.
    try testing.expect(at > shard.count);
}

test "every crash of an open that cuts a batch and trims a segment" {
    var s: Reopened = .{};
    const written = try s.runWhole(null, Reopened.left);
    defer written.deinit();
    const disk = try written.fs().snapshot();
    defer disk.deinit();
    {
        const opened = try s.runWhole(disk, Reopened.second);
        defer opened.deinit();
        // It was longer, or there was nothing to trim.
        try testing.expect(s.older != 0);
        try testing.expect(s.dropped != 0);
    }
    var seen: std.AutoHashMapUnmanaged(u128, void) = .empty;
    defer seen.deinit(testing.allocator);
    // An append that is to be durable syncs what the open cut before it.
    for ([_]bool{ false, true }) |deferred| {
        s.deferred = deferred;
        try s.everyPowerCut(disk, &seen);
    }
}

test "every crash of the open after a crash, points 1 of 8" {
    try everyCrashOfTheNextOpen(.{}, null, Reopened.first, .{ .index = 0, .count = 8 });
}

test "every crash of the open after a crash, points 2 of 8" {
    try everyCrashOfTheNextOpen(.{}, null, Reopened.first, .{ .index = 1, .count = 8 });
}

test "every crash of the open after a crash, points 3 of 8" {
    try everyCrashOfTheNextOpen(.{}, null, Reopened.first, .{ .index = 2, .count = 8 });
}

test "every crash of the open after a crash, points 4 of 8" {
    try everyCrashOfTheNextOpen(.{}, null, Reopened.first, .{ .index = 3, .count = 8 });
}

test "every crash of the open after a crash, points 5 of 8" {
    try everyCrashOfTheNextOpen(.{}, null, Reopened.first, .{ .index = 4, .count = 8 });
}

test "every crash of the open after a crash, points 6 of 8" {
    try everyCrashOfTheNextOpen(.{}, null, Reopened.first, .{ .index = 5, .count = 8 });
}

test "every crash of the open after a crash, points 7 of 8" {
    try everyCrashOfTheNextOpen(.{}, null, Reopened.first, .{ .index = 6, .count = 8 });
}

test "every crash of the open after a crash, points 8 of 8" {
    try everyCrashOfTheNextOpen(.{}, null, Reopened.first, .{ .index = 7, .count = 8 });
}

test "every crash of the open after a crash, the older of two segments compacted" {
    var s: Reopened = .{};
    const written = try s.runWhole(null, Reopened.rotated);
    defer written.deinit();
    const disk = try written.fs().snapshot();
    defer disk.deinit();
    try everyCrashOfTheNextOpen(s, disk, Reopened.compacts, .{});
}

/// A truncation point that is in its file and no sync has covered, as a
/// process killed before its sync leaves it: read by the next open as any
/// other, and lost by a power cut.
const Unsynced = struct {
    const id = Points.ids[1];

    fn run(base: Io, sim: *shakedown.Sim) !void {
        const gpa = sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        defer h.destroy();
        const io = h.io();
        {
            const journal = try Journal.open(gpa, io, "log", options());
            defer journal.deinit(io);
            for (1..5) |n| _ = try journal.append(io, .fromRaw(@intCast(n)), event(n), .{ .stream = .{ .id = Points.stream(1) } });
            try journal.truncateStreamBefore(io, Points.stream(1), .fromRaw(2));
        }
        {
            const file = try Io.Dir.cwd().openFile(io, "log/truncations", .{ .mode = .write_only });
            defer file.close(io);
            try file.writePositionalAll(io, "{\"s\":\"" ++ id ++ "\",\"tb\":3}\n", (try file.stat(io)).size);
        }
        const journal = try Journal.open(gpa, io, "log", options());
        defer journal.deinit(io);
        try expect.failure(error.StreamCompacted, journal.readStream(io, Points.stream(1), .fromRaw(2)));
        // The event of version 2 leaves the files here.
        try journal.compact(io, chronicle.beginning);
    }

    fn check(base: Io, sim: *shakedown.Sim) !void {
        const gpa = sim.allocator();
        const h = try Seam.create(gpa, base, .{ .trace = .off });
        defer h.destroy();
        const io = h.io();
        const journal = try Journal.open(gpa, io, "log", .{ .access = .read, .verify = .full });
        defer journal.deinit(io);
        try expect.failure(error.StreamCompacted, journal.readStream(io, Points.stream(1), .fromRaw(2)));
        const kept = try journal.readStream(io, Points.stream(1), .fromRaw(3));
        defer kept.deinit();
        for (3..5) |version| try expect.equal(version, (try kept.next(io)).?.stream.?.version.raw());
        try testing.expect(try kept.next(io) == null);
    }
};

test "a truncation point is durable before a compaction takes the events below it out of the files" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .watchdog = null });
    defer sim.deinit();
    try finished(sim, Unsynced.run, .{ sim.io(), sim });
    try sim.fs().crash(.lose_all);
    const disk = try sim.fs().snapshot();
    defer disk.deinit();

    const after = try shakedown.Sim.init(testing.allocator, .{ .fs = .{ .names = names }, .watchdog = null });
    defer after.deinit();
    after.fs().restore(disk);
    try finished(after, Unsynced.check, .{ after.io(), after });
}
