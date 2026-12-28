//! Sequence, checksum and atomic-batch continuity across segment boundaries,
//! for a walk from the oldest record on (`State`) and from the newest back
//! (`Back`).
const aegis = @import("aegis");
const envelope = @import("envelope.zig");
const values = @import("values.zig");

const Seq = values.Seq;

pub fn State(comptime Header: type, comptime ReadError: type, comptime Boundary: type) type {
    return struct {
        const Self = @This();
        pub const Error = ReadError;
        pub const SegmentBoundary = Boundary;
        pub const RecordHeader = Header;
        cursor: Seq,
        expected: ?Seq = null,
        link: ?u32 = null,
        /// The atomic batch the walk is inside, from its first record to
        /// its last.
        batch: ?envelope.Batch = null,
        /// Whether a record has been walked yet: the first one may be
        /// inside a batch whose start the walk began after, or that a
        /// compaction cut.
        walked: bool = false,

        pub fn beginSegment(walk: *Self, boundary: SegmentBoundary) Error!void {
            // A batch is never split across segments.
            if (walk.batch != null) return error.BrokenBatch;
            if (walk.expected) |want| {
                if (boundary.base_seq != want) return error.DiscontinuousSeq;
            }
            if (walk.link) |previous| {
                if (boundary.root != previous) return error.BrokenChain;
            }
            walk.expected = boundary.base_seq;
            walk.link = boundary.root;
        }

        /// Takes the walk up again at a segment whose predecessors, or the
        /// rest of whose predecessor, it left out: its first record has
        /// nothing before it to be checked against. A batch is never split
        /// across segments, so one the walk left is over.
        pub fn restart(walk: *Self) void {
            walk.expected = null;
            walk.link = null;
            walk.batch = null;
        }

        /// Whether this record is one to hand on. False means it is at or
        /// behind the cursor and has been stepped over.
        pub fn accept(walk: *Self, header: RecordHeader) Error!bool {
            // The header comes off a disk by way of the envelope reader, which
            // refuses anything else; a walk that is handed one that is not has
            // a broken reader, and stops rather than number records from it.
            aegis.assert.invariant(header.seq != values.beginning, "a record is numbered from one");
            aegis.assert.invariant(header.seq.compare(values.newest_possible) != .gt, "a record is numbered no higher than an i64");
            if (header.batch) |batch| {
                aegis.assert.invariant(batch.first.compare(header.seq) != .gt, "a batch starts at or before its record");
                aegis.assert.invariant(header.seq.compare(batch.last) != .gt, "a batch ends at or after its record");
            }
            if (walk.expected) |want| {
                if (header.seq != want) return error.DiscontinuousSeq;
            }
            if (walk.link) |previous| {
                if (header.p != previous) return error.BrokenChain;
            }
            try walk.acceptBatch(header);
            walk.expected = values.following(header.seq);
            walk.link = header.c;
            return header.seq.compare(walk.cursor) == .gt;
        }

        /// A batch's records come one after another, each naming the
        /// batch, from its first to its last, and nothing else does.
        fn acceptBatch(walk: *Self, header: RecordHeader) Error!void {
            defer walk.walked = true;
            if (walk.batch) |inside| {
                const named = header.batch orelse return error.BrokenBatch;
                if (named.first != inside.first or named.last != inside.last) return error.BrokenBatch;
                if (header.seq == inside.last) walk.batch = null;
                return;
            }
            const named = header.batch orelse return;
            if (header.seq != named.first and walk.walked) return error.BrokenBatch;
            if (header.seq != named.last) walk.batch = named;
        }
    };
}

/// `State` for a walk from the newest record to the oldest: the same three
/// things held of the same records, each link from its other end. A record's
/// checksum is what the one after it, read before it, says was before that.
pub fn Back(comptime Header: type, comptime ReadError: type, comptime Boundary: type) type {
    return struct {
        const Self = @This();
        pub const Error = ReadError;
        pub const SegmentBoundary = Boundary;
        pub const RecordHeader = Header;

        /// The next record to read; `beginning` once there is none before.
        expected: Seq,
        /// The checksum it has to have; null where nothing after it was read.
        link: ?u32 = null,
        /// The atomic batch the walk is inside, from its last record to its
        /// first.
        batch: ?envelope.Batch = null,
        /// Whether a record has been walked yet: the first one may be
        /// inside a batch whose end the walk began before.
        walked: bool = false,

        pub fn accept(walk: *Self, header: RecordHeader) Error!void {
            if (header.seq != walk.expected) return error.DiscontinuousSeq;
            if (walk.link) |after| {
                if (header.c != after) return error.BrokenChain;
            }
            try walk.acceptBatch(header);
            walk.expected = values.predecessor(header.seq) orelse values.beginning;
            walk.link = header.p;
        }

        fn acceptBatch(walk: *Self, header: RecordHeader) Error!void {
            defer walk.walked = true;
            if (walk.batch) |inside| {
                const named = header.batch orelse return error.BrokenBatch;
                if (named.first != inside.first or named.last != inside.last) return error.BrokenBatch;
                if (header.seq == inside.first) walk.batch = null;
                return;
            }
            const named = header.batch orelse return;
            if (header.seq != named.last and walk.walked) return error.BrokenBatch;
            if (header.seq != named.first) walk.batch = named;
        }

        /// The walk has reached the front of a segment. `oldest`: the log
        /// begins there, so a batch whose start is not in it was cut by what
        /// dropped the records before, as a walk from there takes it.
        pub fn endSegment(walk: *Self, boundary: SegmentBoundary, oldest: bool) Error!void {
            if (walk.batch != null and !oldest) return error.BrokenBatch;
            walk.batch = null;
            const before = values.predecessor(boundary.base_seq) orelse values.beginning;
            if (walk.expected != before) return error.DiscontinuousSeq;
            if (walk.link) |after| {
                if (boundary.root != after) return error.BrokenChain;
            }
            walk.link = boundary.root;
        }
    };
}
