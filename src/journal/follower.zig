//! A reader that goes on as its journal grows: pass after pass over the files
//! from the record it stands at, each chosen anew, so that what a compaction
//! moved is found where it is now and what it removed is counted as lost.
//!
//! This file is internal. `chronicle.zig` documents what a follower promises.

const Io = @import("std").Io;
const values = @import("values.zig");
const Seq = values.Seq;

/// The follower of a journal `J`: the owner of the lock and the log, whose
/// `Replay` reads the records.
pub fn Follower(comptime J: type) type {
    return struct {
        journal: *J,
        /// The walk each pass is made with, its buffers and the record last
        /// returned kept in it.
        walk: J.Replay,
        /// Whether `walk` is part-way through a pass.
        reading: bool = false,
        /// How often the journal had moved its records when the pass was
        /// chosen: a pass that fails after it moved them again says nothing
        /// of the files.
        moves: u64 = 0,
        /// The last record read, or passed over because it is gone.
        at: Seq,
        /// The checksum of the record `at`, which the record after it links
        /// back to; null where none was read.
        link: ?u32,
        /// Where the record `at` lies, for the next pass to start behind it;
        /// null when that is not known.
        last: @FieldType(J.Replay, "last") = null,
        /// The first record missing since the one before the last returned.
        missing: ?Seq = null,
        /// Whether the last `next` returned a record.
        returned: bool = false,

        const Self = @This();

        pub fn deinit(follower: *Self, io: Io) void {
            follower.walk.deinit(io);
            follower.* = undefined;
        }

        pub fn next(follower: *Self, io: Io) J.FollowError!?J.Record {
            // What a null came with is still missing before the next record.
            if (follower.returned) follower.missing = null;
            follower.returned = false;
            while (true) {
                return follower.read(io) catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory, error.HistoryRewritten => |e| return e,
                    // The journal may have moved the records from under the
                    // pass. Each turn is one such move.
                    else => |e| if (try follower.moved(io)) continue else return e,
                };
            }
        }

        pub fn wait(follower: *const Self, io: Io, timeout: Io.Timeout) J.WaitError!void {
            _ = try follower.journal.waitPast(io, follower.at, timeout);
        }

        /// The next record from the pass under way, and from a new one where
        /// there are records past it.
        fn read(follower: *Self, io: Io) J.FollowError!?J.Record {
            errdefer follower.reading = false;
            while (true) {
                if (!follower.reading) {
                    if (!try follower.arm(io)) return null;
                    follower.reading = true;
                }
                if (try follower.walk.next(io)) |record| {
                    if (values.predecessor(record.seq)) |before| follower.pass(before);
                    follower.stand(record.seq);
                    follower.returned = true;
                    return record;
                }
                follower.reading = false;
                const bound = follower.walk.bound.?;
                if (bound.parted) return error.HistoryRewritten;
                const reached = follower.walk.position().cursor;
                // Files that end before what the journal published: cut short
                // by another program, or rearranged since the pass was chosen.
                if (values.below(reached, bound.through)) return error.DiscontinuousSeq;
                // Removed records at the end of the pass, their places kept.
                if (values.below(follower.at, reached)) {
                    follower.pass(reached);
                    follower.stand(reached);
                }
            }
        }

        /// Chooses the next pass, from the record after `at` to the newest
        /// published. False when there is none after it.
        fn arm(follower: *Self, io: Io) J.FollowError!bool {
            while (true) {
                {
                    var guard = try follower.journal.state.acquire(io);
                    defer guard.deinit(io);
                    const s = guard.value();
                    follower.moves = s.moves;
                    if (follower.link) |link| {
                        // Cut back to before the record read last, or to it
                        // and another put in its place.
                        if (values.below(s.seq, follower.at)) return error.HistoryRewritten;
                        if (s.seq == follower.at) {
                            if (J.tip(s)) |newest| if (newest != link) return error.HistoryRewritten;
                        }
                    }
                    follower.passGone(s.log.baseSeq());
                    if (!values.below(follower.at, s.seq)) return false;
                    follower.walk.choose(s, io, .{ .cursor = follower.at, .last = follower.last }) catch |err| switch (err) {
                        // The segment is gone: found by number instead.
                        error.StalePosition => {
                            follower.last = null;
                            continue;
                        },
                        else => |e| return e,
                    };
                    follower.walk.bound = .{
                        .through = s.seq,
                        .at = follower.at,
                        // Read back below where its place is known.
                        .link = if (follower.last == null) follower.link else null,
                    };
                }
                const last = follower.last orelse return true;
                follower.walk.readBack(io, last) catch |err| switch (err) {
                    error.StalePosition => {
                        follower.last = null;
                        continue;
                    },
                    else => |e| return e,
                };
                return true;
            }
        }

        /// Whether the journal has moved its records since the pass was
        /// chosen.
        fn moved(follower: *const Self, io: Io) Io.Cancelable!bool {
            var guard = try follower.journal.state.acquire(io);
            defer guard.deinit(io);
            return guard.value().moves != follower.moves;
        }

        /// The records up to `base` are out of the log: those not read yet
        /// are missing, and there is nothing at `base` to link back to.
        pub fn passGone(follower: *Self, base: Seq) void {
            if (!values.below(follower.at, base)) return;
            follower.pass(base);
            follower.link = null;
            follower.last = null;
        }

        /// Moves to `seq` over records that cannot be read.
        fn pass(follower: *Self, seq: Seq) void {
            if (!values.below(follower.at, seq)) return;
            if (follower.missing == null) follower.missing = values.following(follower.at);
            follower.at = seq;
        }

        /// Takes `seq`, the last record the walk read, as where the follower
        /// is.
        fn stand(follower: *Self, seq: Seq) void {
            const last = follower.walk.last.?;
            follower.at = seq;
            follower.link = last.checksum;
            follower.last = last;
        }
    };
}
