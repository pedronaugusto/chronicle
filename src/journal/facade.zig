//! The owners of replay walks and named readers.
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
        /// (`Durability.deferred`, `.on_segment`, `.never`), commit there
        /// only what the writer has made durable.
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
