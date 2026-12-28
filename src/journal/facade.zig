//! The owners of walks, reads of streams, followers and named readers.
const std = @import("std");
const Io = std.Io;
const Seq = @import("values.zig").Seq;

pub fn ReplayOwner(comptime State: type, comptime PositionType: type) type {
    return struct {
        /// Private: the walk, where the journal made it. It stays here:
        /// its records' allocator is its own arena.
        state: State.Replay,

        /// Where a walk is, for `rearmAt` and `Journal.replayAt`.
        pub const Position = PositionType;
        const Self = @This();
        fn inner(self: *Self) *State.Replay {
            return &self.state;
        }
        fn view(self: *const Self) *const State.Replay {
            return &self.state;
        }
        /// Release the walk and every record it owns. Its journal must still be alive.
        pub fn deinit(walk: *Self, io: Io) void {
            const gpa = walk.state.scan.gpa;
            walk.state.deinit(io);
            gpa.destroy(walk);
        }

        /// Start another pass after `position`, keeping this walk's scan
        /// buffer, line buffer, segment storage and record arenas. Call
        /// after the previous pass has ended or when its remaining records
        /// are no longer needed. Any record returned by `next` is invalid
        /// after this call. On error, re-arm or deinit before calling
        /// `next` again.
        ///
        /// The position is checked against the record it names on every
        /// pass. A changed or removed record is `error.StalePosition`.
        pub fn rearmAt(walk: *Self, io: Io, at: Position) State.ReplayAtError!void {
            return State.Replay.rearmAt(walk.inner(), io, at);
        }

        /// The next record, or null at the end of the log. It is valid
        /// until the next call to `next` or to `deinit`.
        pub fn next(walk: *Self, io: Io) State.ReplayError!?State.Record {
            return State.Replay.next(walk.inner(), io);
        }

        /// Where this walk got to: after the last record `next` returned,
        /// or the last one it stepped over on the way to the first. A
        /// walk that ends in an error is at the last record it read
        /// without one, so a walk from here reads the bad one again.
        pub fn position(walk: *const Self) Position {
            return State.Replay.position(walk.view());
        }
    };
}

pub fn ReplayBackOwner(comptime State: type) type {
    return struct {
        /// Private: the walk, where the journal made it. It stays here: what
        /// reads its file holds an address inside it.
        state: State.ReplayBack,

        const Self = @This();

        /// Release the walk and the record it last returned. Its journal
        /// must still be alive.
        pub fn deinit(walk: *Self, io: Io) void {
            const gpa = walk.state.journal.gpa;
            walk.state.deinit(io);
            gpa.destroy(walk);
        }

        /// The record before the last one returned, or null when there is
        /// none. It is valid until the next call to `next` or to `deinit`.
        ///
        /// A record that is damaged, missing or out of place is the error a
        /// `replay` that comes to it from the front returns. After an error,
        /// release the walk; `replayBack` from the last record it returned
        /// meets the same one again.
        pub fn next(walk: *Self, io: Io) State.ReplayError!?State.Record {
            return State.ReplayBack.next(&walk.state, io);
        }
    };
}

pub fn FollowerOwner(comptime State: type) type {
    return struct {
        /// Private: the follower, where the journal made it. It stays here:
        /// the allocator of its records is an arena inside it.
        state: State.Follower,

        const Self = @This();

        /// Release the follower and the record it last returned. Its journal
        /// must still be alive.
        pub fn deinit(follower: *Self, io: Io) void {
            const gpa = follower.state.journal.gpa;
            follower.state.deinit(io);
            gpa.destroy(follower);
        }

        /// The next record, or null when there is none yet; call again after
        /// `wait`. It is valid until the next call to `next` or to `deinit`.
        ///
        /// Only records the journal has published are returned, up to
        /// `lastSeq`: never the bytes a write that failed left past them. On
        /// a `.read` journal that is what `refresh` last found. Records whose
        /// durability is deferred are included.
        ///
        /// A `compact`, a `retain` or a `dropSegmentsBefore` beside it does
        /// not end it. It goes on from its cursor wherever the records are
        /// now, and over those that were removed before it had read them,
        /// which `lost` reports.
        ///
        /// `error.HistoryRewritten` says that a `truncateAfter` cut a record
        /// the follower had returned, or the newest record of the journal
        /// where it started at that one. What was built from the records is
        /// of a history that is gone: release the follower, and follow again
        /// from a record both histories hold. Records read ahead of the cut
        /// may still come before the error. Where the record after the last
        /// one returned has been removed too, nothing is left to tell a cut
        /// by, and `lost` reports what is missing.
        ///
        /// After any other error `next` reads the same record again. A
        /// `.read` journal whose writer compacts in another process meets
        /// files that have gone, until its `refresh`.
        ///
        /// Not to be called from inside a sink.
        pub fn next(follower: *Self, io: Io) State.FollowError!?State.Record {
            return State.Follower.next(&follower.state, io);
        }

        /// Until there is a record after `cursor`, a `nudge`, or the timeout.
        /// `.none` waits as long as it takes. A `truncateAfter` ends no wait:
        /// the `next` after it is what tells.
        pub fn wait(follower: *Self, io: Io, timeout: Io.Timeout) State.WaitError!void {
            return State.Follower.wait(&follower.state, io, timeout);
        }

        /// The first of the records missing before what the last `next`
        /// returned; null when none is. Records are missing when they were
        /// removed before the follower had read them, by a `compact`, a
        /// `retain`, a `dropSegmentsBefore` or the truncation of their stream,
        /// those gone before it started included.
        ///
        /// Where everything after the cursor is gone and nothing newer
        /// exists, `next` returns null and `lost` says so already; it says it
        /// again with the next record there is.
        pub fn lost(follower: *const Self) ?Seq {
            return follower.state.missing;
        }

        /// The last record read, or passed over because it is gone.
        pub fn cursor(follower: *const Self) Seq {
            return follower.state.at;
        }
    };
}

pub fn StreamReadOwner(comptime State: type) type {
    return struct {
        /// Private: the read, where the journal made it.
        state: State.StreamRead,

        const Self = @This();

        /// Release the read and the record it last returned. Its journal
        /// must still be alive.
        pub fn deinit(walk: *Self) void {
            const gpa = walk.state.journal.gpa;
            walk.state.deinit();
            gpa.destroy(walk);
        }

        /// The stream's next record, or null when the records it held when
        /// the read began are done: one the journal has dropped since is
        /// stepped over, one a compaction moved is read where it is now. It
        /// is valid until the next call to `next` or to `deinit`. After an
        /// error, `next` reads the same record again.
        pub fn next(walk: *Self, io: Io) State.StreamReadError!?State.Record {
            return State.StreamRead.next(&walk.state, io);
        }
    };
}

pub fn StreamReadBackOwner(comptime State: type) type {
    return struct {
        /// Private: the read, where the journal made it.
        state: State.StreamReadBack,

        const Self = @This();

        /// Release the read and the record it last returned. Its journal
        /// must still be alive.
        pub fn deinit(walk: *Self) void {
            const gpa = walk.state.journal.gpa;
            walk.state.deinit();
            gpa.destroy(walk);
        }

        /// The stream's record before the last one returned, or null when
        /// there is none left. It is valid until the next call to `next` or
        /// to `deinit`. After an error, `next` reads the same record again.
        pub fn next(walk: *Self, io: Io) State.RefreshError!?State.Record {
            return State.StreamReadBack.next(&walk.state, io);
        }
    };
}

pub fn TailerOwner(comptime State: type, comptime ReplayType: type) type {
    return struct {
        /// Private: the reader, where the journal made it.
        state: State.Tailer,

        /// The walk `replay` returns.
        pub const Replay = ReplayType;
        const Self = @This();
        fn inner(self: *Self) *State.Tailer {
            return &self.state;
        }
        /// Where this reader has got to, copied under the journal lock.
        /// Safe to call from any task or thread, except from inside a sink.
        pub fn cursor(tail: *Self, io: Io) Io.Cancelable!Seq {
            return State.Tailer.cursor(tail.inner(), io);
        }

        /// Release the owner and its name. The cursor file stays on disk; that is
        /// the point of it.
        pub fn deinit(tail: *Self) void {
            const gpa = tail.state.gpa;
            tail.state.deinit();
            gpa.destroy(tail);
        }

        /// A walk over every record after the committed cursor, read from
        /// the disk. `Journal.replay(io, try tailer.cursor(io))`, named.
        /// The cursor and scan are taken under the journal's lock, so
        /// a concurrent `commit` cannot move the cursor during the choice.
        pub fn replay(tail: *Self, io: Io) State.ReplayError!*Replay {
            const walk = try tail.state.gpa.create(Replay);
            errdefer tail.state.gpa.destroy(walk);
            try State.Tailer.replay(tail.inner(), io, &walk.state);
            return walk;
        }

        /// Record `seq` as where this reader has got to, durably, and move
        /// `cursor` to it.
        ///
        /// The file is written beside the log and renamed into place, so a
        /// crash leaves either the whole old cursor or the whole new one —
        /// never a number that was never reached. A writer first makes the
        /// records through `seq` durable, whatever `Options.sync` asks of
        /// appends, with one sync where any of them is not: a cursor on the
        /// disk never speaks for records a crash can take. A failure of that
        /// sync latches the journal as an append's does, and until
        /// `reconcile` a commit past the durable records is `error.Poisoned`.
        ///
        /// A `.read` journal cannot vouch for another process's records:
        /// beside a writer that does not sync each one before it is read
        /// (`Durability.deferred`, `.every`, `.on_segment`, `.never`), commit
        /// there only what the writer has made durable.
        ///
        /// Safe to call from any task or thread.
        pub fn commit(tail: *Self, io: Io, seq: Seq) State.TailerError!void {
            return State.Tailer.commit(tail.inner(), io, seq);
        }

        /// Remove this reader's cursor file, so that the next `tailer`
        /// under this name starts from zero. The tailer itself is left at
        /// the cursor it had; `deinit` is still how it ends.
        ///
        /// Safe to call from any task or thread.
        pub fn forget(tail: *Self, io: Io) State.TailerError!void {
            return State.Tailer.forget(tail.inner(), io);
        }

        /// This reader's immutable name, borrowed until deinit.
        pub fn name(tail: *const Self) []const u8 {
            return tail.state.name;
        }
    };
}
