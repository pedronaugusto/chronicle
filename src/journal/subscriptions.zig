//! The sinks registered with a journal, and how far into the sequence each
//! has got. It holds sinks and positions and does no I/O of its own: the
//! journal reads the records and hands them on through here, which decides
//! who takes each one.
//!
//! This file is internal. `chronicle.zig` names the sink.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const aegis = @import("aegis");
const values = @import("values.zig");
const Seq = values.Seq;

/// What a sink may answer a record with, or a call to start again.
pub const SinkError = error{ OutOfMemory, Failed };

/// Why a sink is stale after a call that was to bring it to the newest record.
pub const Failure = SinkError || error{ HistoryDropped, HistoryRewritten };

/// The sinks of a journal whose records are `Record`, a struct with a `seq`.
pub fn Subscriptions(comptime Record: type) type {
    return struct {
        /// In the order they were registered, which is the order each record
        /// is handed to them in.
        places: std.ArrayList(Place),

        const Self = @This();

        pub const Sink = struct {
            /// One record, in order. The record is borrowed for the call. On
            /// an error the sink is stale.
            applyFn: *const fn (*Sink, Io, Record) SinkError!void,
            /// Puts the fold at a state it can start from, and returns the
            /// last record that state holds (`beginning` for an empty fold).
            /// A fold that has one may leave itself half changed when
            /// `applyFn` fails; a fold that has none must be as it was before
            /// the record.
            resetFn: ?*const fn (*Sink, Io) SinkError!Seq = null,
        };

        /// One sink and where it is. The registered ones are in `places`; a
        /// `subscribe` or a `recover` works on copies of its own.
        pub const Place = struct {
            sink: *Sink,
            /// The last record the sink holds, while it `holds` records.
            at: Seq,
            holds: Holds = .records,
            /// Whether a `subscribe` or a `recover` has the sink. Nobody else
            /// calls it until that gives it back.
            held: bool = false,
            /// Whether what has it is the `subscribe` that brings it in: it
            /// is behind because it is new.
            joining: bool = false,
            /// The lowest end a truncation gave the sequence while the sink
            /// was held.
            cut: ?Seq = null,
            /// Whether it takes the records of the delivery under way.
            taking: bool = false,
            /// Why it was left behind, until it is offered records again.
            failure: ?Failure = null,

            /// Whether a call that failed or a cut keeps it from holding every
            /// record up to `newest`.
            fn isStale(place: *const Place, newest: Seq) bool {
                return !place.joining and (place.holds != .records or values.below(place.at, newest));
            }

            /// It could not be brought on. What a fold that can start again
            /// holds now is not to be relied on.
            fn fail(place: *Place, err: Failure) void {
                place.failure = err;
                place.taking = false;
                if (place.sink.resetFn != null) place.holds = .nothing;
            }

            /// The sequence was cut to end at `newest`: a sink past it holds
            /// a record that is gone, and whose number another will take.
            fn lose(place: *Place, newest: Seq) void {
                if (place.holds != .records or values.atMost(place.at, newest)) return;
                place.holds = if (place.sink.resetFn != null) .nothing else .cut_records;
            }
        };

        const Holds = enum {
            /// The records from where it started up to `at`.
            records,
            /// Nothing: it takes no record until its `resetFn` has been called.
            nothing,
            /// A record that was cut, and it has no `resetFn` to leave it by.
            cut_records,
        };

        /// Who took a record that was handed on.
        pub const Taken = enum {
            /// Every sink that was still taking records.
            by_all,
            /// Not every one, but some go on.
            by_some,
            /// None takes any more.
            by_none,
        };

        pub const empty: Self = .{ .places = .empty };

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.places.deinit(gpa);
        }

        pub fn count(self: *const Self) usize {
            return self.places.items.len;
        }

        /// How many sinks do not hold every record up to `newest`.
        pub fn staleCount(self: *const Self, newest: Seq) usize {
            var stale: usize = 0;
            for (self.places.items) |*place| stale += @intFromBool(place.isStale(newest));
            return stale;
        }

        fn find(self: *const Self, sink: *const Sink) ?*Place {
            for (self.places.items) |*place| if (place.sink == sink) return place;
            return null;
        }

        fn registered(self: *const Self, sink: *const Sink) *Place {
            return self.find(sink) orelse aegis.assert.never("a sink brought on is registered");
        }

        /// Copies for `sinks`, each holding the records up to `from`. A sink
        /// that is registered already, or is there twice, is a caller's
        /// mistake, and is stopped at in every build.
        pub fn fresh(self: *const Self, sinks: []const *Sink, from: Seq, places: []Place) void {
            for (sinks, places, 0..) |sink, *place, i| {
                const twice = self.find(sink) != null or std.mem.findScalar(*Sink, sinks[0..i], sink) != null;
                aegis.assert.invariant(!twice, "a sink is registered once");
                place.* = .{ .sink = sink, .at = from };
            }
        }

        pub fn reserve(self: *Self, gpa: Allocator, more: usize) Allocator.Error!void {
            return self.places.ensureUnusedCapacity(gpa, more);
        }

        /// Take in the sinks of `places`, after those already here: they are
        /// the caller's to call until `giveBack` registers them where they
        /// have got to, or `leave` drops them. Room for them was reserved.
        pub fn join(self: *Self, places: []const Place) void {
            for (places) |place| {
                self.places.appendAssumeCapacity(.{ .sink = place.sink, .at = place.at, .held = true, .joining = true });
            }
        }

        /// Drop the sinks of `places`, which the caller had.
        pub fn leave(self: *Self, places: []const Place) void {
            for (places) |place| {
                self.registered(place.sink).held = false;
                self.remove(place.sink);
            }
        }

        /// Drop `sink`, if it is registered. The others keep their order.
        pub fn remove(self: *Self, sink: *const Sink) void {
            for (self.places.items, 0..) |*place, i| if (place.sink == sink) {
                aegis.assert.invariant(!place.held, "nothing has a sink that is dropped");
                _ = self.places.orderedRemove(i);
                return;
            };
        }

        /// The sequence now ends at `newest`, before where it did.
        pub fn cutTo(self: *Self, newest: Seq) void {
            for (self.places.items) |*place| {
                if (place.held) place.cut = values.lesser(place.cut orelse newest, newest);
                place.lose(newest);
            }
        }

        //-------------------------------------------------------- handing on

        /// A new delivery to the registered sinks: one that failed in the
        /// last is offered its record again.
        pub fn offerAgain(self: *Self) void {
            for (self.places.items) |*place| place.failure = null;
        }

        /// Choose who, of `places`, takes the records after its position up
        /// to `newest`: every sink that is behind it, but one that has failed,
        /// one that must start again first, one a `subscribe` or a `recover`
        /// has, and one whose next record is at or before `reach`, which are
        /// not there to hand on. Returns the position of the one furthest
        /// behind, or null when none is chosen.
        pub fn begin(places: []Place, reach: Seq, newest: Seq) ?Seq {
            var from: ?Seq = null;
            for (places) |*place| {
                place.taking = !place.held and place.failure == null and place.holds == .records and
                    values.atMost(reach, place.at) and values.below(place.at, newest);
                if (!place.taking) continue;
                from = values.lesser(from orelse place.at, place.at);
            }
            return from;
        }

        /// Hand `record` to each of `places` that takes it and is not past
        /// it, in order. One that fails takes no more of this delivery.
        pub fn hand(places: []Place, io: Io, record: Record) Taken {
            var failed = false;
            var going_on = false;
            for (places) |*place| {
                if (!place.taking) continue;
                if (values.below(place.at, record.seq)) {
                    apply(place.sink, io, record) catch |err| {
                        place.fail(err);
                        failed = true;
                        continue;
                    };
                    place.at = record.seq;
                }
                going_on = true;
            }
            if (!going_on) return .by_none;
            return if (failed) .by_some else .by_all;
        }

        /// There is no record left to hand on up to `seq`: those that take
        /// records stand there, past the numbers whose records are gone.
        pub fn passed(places: []Place, seq: Seq) void {
            for (places) |*place| if (place.taking) {
                place.at = values.greater(place.at, seq);
            };
        }

        /// The error of the first of `places` that was not brought on.
        pub fn firstFailure(places: []const Place) ?Failure {
            for (places) |*place| if (place.failure) |err| return err;
            return null;
        }

        /// A sink's call runs to its end: what it does to its fold is not for
        /// a cancel to cut short.
        fn apply(sink: *Sink, io: Io, record: Record) SinkError!void {
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            return sink.applyFn(sink, io, record);
        }

        //------------------------------------------------------- bringing on

        /// Whether a `subscribe` or a `recover` has any of `sinks`.
        pub fn anyHeld(self: *const Self, sinks: []const *Sink) bool {
            for (sinks) |sink| if (self.registered(sink).held) return true;
            return false;
        }

        /// Whether a `subscribe` or a `recover` has `sink`; false for one not registered.
        pub fn isHeld(self: *const Self, sink: *const Sink) bool {
            const place = self.find(sink) orelse return false;
            return place.held;
        }

        /// How many of `sinks` do not hold every record up to `newest`.
        pub fn staleAmong(self: *const Self, sinks: []const *Sink, newest: Seq) usize {
            var stale: usize = 0;
            for (sinks) |sink| stale += @intFromBool(self.registered(sink).isStale(newest));
            return stale;
        }

        /// Take those of `sinks` that are stale into `places`, as many as
        /// `staleAmong` counted, in their order: they are the caller's to call
        /// until `giveBack`. One whose next record is gone, `base` being the
        /// last that is, starts again if it can.
        pub fn take(self: *Self, sinks: []const *Sink, base: Seq, newest: Seq, places: []Place) void {
            var taken: usize = 0;
            for (sinks) |sink| {
                const place = self.registered(sink);
                aegis.assert.invariant(!place.held, "a sink is named once in a recover");
                if (!place.isStale(newest)) continue;
                const restarts = place.sink.resetFn != null and values.below(place.at, base);
                places[taken] = .{
                    .sink = sink,
                    .at = place.at,
                    .holds = if (restarts) .nothing else place.holds,
                };
                taken += 1;
                place.held = true;
                place.cut = null;
            }
            aegis.assert.invariant(taken == places.len, "every stale sink was counted");
        }

        /// Have each of `places` that holds nothing start again. One that
        /// cannot is not asked twice.
        pub fn reset(places: []Place, io: Io) void {
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            for (places) |*place| {
                if (place.holds != .nothing or place.failure != null) continue;
                const resetFn = place.sink.resetFn orelse aegis.assert.never("only a sink with a resetFn holds nothing");
                place.at = resetFn(place.sink, io) catch |err| {
                    place.fail(err);
                    continue;
                };
                place.holds = .records;
            }
        }

        /// Take the cuts made since `places` were taken, or since the last
        /// call, into them. True when one of them must start again for it.
        pub fn overtaken(self: *Self, places: []Place) bool {
            var again = false;
            for (places) |*place| {
                const kept = self.registered(place.sink);
                if (kept.cut) |newest| place.lose(newest);
                kept.cut = null;
                if (place.holds == .nothing and place.failure == null) again = true;
            }
            return again;
        }

        /// Whether the next record of one of `places` is gone, `base` being the
        /// last that is.
        pub fn anyDropped(places: []const Place, base: Seq) bool {
            for (places) |*place| if (place.holds == .records and values.below(place.at, base)) return true;
            return false;
        }

        /// Give each of `places` that no record can bring on the reason:
        /// `base` is the last record that is gone from the log's front.
        pub fn judge(places: []Place, base: Seq) void {
            for (places) |*place| {
                if (place.failure != null) continue;
                switch (place.holds) {
                    .records => if (values.below(place.at, base)) place.fail(error.HistoryDropped),
                    .nothing => aegis.assert.never("a sink that holds nothing was asked to start again"),
                    .cut_records => place.fail(error.HistoryRewritten),
                }
            }
        }

        /// The sinks of `places`, joined or taken, are the journal's to call
        /// again, from where they have got to.
        pub fn giveBack(self: *Self, places: []const Place) void {
            for (places) |place| {
                const kept = self.registered(place.sink);
                aegis.assert.invariant(kept.held, "a sink given back was joined or taken");
                const cut = kept.cut;
                kept.* = .{ .sink = place.sink, .at = place.at, .holds = place.holds };
                if (cut) |newest| kept.lose(newest);
            }
        }
    };
}

//========================================================================
// Tests.
//========================================================================

const shakedown = @import("shakedown");
const testing = std.testing;
const expect = shakedown.expect;

/// A record of the model: which history it is of tells it from another that
/// took its number after a cut.
const Counted = struct { seq: Seq, history: u32 };
const Model = Subscriptions(Counted);

/// A fold that is the records themselves, and fails when it is told to.
const Kept = struct {
    records: std.ArrayList(Counted) = .empty,
    /// Its next call fails.
    fails: bool = false,
    calls: usize = 0,
    /// Called for each record, in the order the sinks are.
    name: u8 = 0,
    heard: ?*std.ArrayList(u8) = null,
    sink: Model.Sink = .{ .applyFn = apply },

    fn deinit(kept: *Kept) void {
        kept.records.deinit(testing.allocator);
    }

    fn apply(sink: *Model.Sink, _: Io, record: Counted) SinkError!void {
        const kept: *Kept = @fieldParentPtr("sink", sink);
        kept.calls += 1;
        if (kept.heard) |heard| try heard.append(testing.allocator, kept.name);
        if (kept.fails) {
            // A fold that can start again may be left in pieces.
            if (sink.resetFn != null) kept.records.clearRetainingCapacity();
            return error.Failed;
        }
        try kept.records.append(testing.allocator, record);
    }

    fn reset(sink: *Model.Sink, _: Io) SinkError!Seq {
        const kept: *Kept = @fieldParentPtr("sink", sink);
        if (kept.fails) return error.Failed;
        kept.records.clearRetainingCapacity();
        return values.beginning;
    }
};

/// The journal around the sinks: its records, in memory, and which of them
/// the tail still has.
const Around = struct {
    held: Model = .empty,
    records: std.ArrayList(Counted) = .empty,
    history: u32 = 0,
    /// The tail holds the records after this one.
    tail_from: usize = 0,
    /// The records up to this one are gone.
    base: usize = 0,

    fn deinit(around: *Around) void {
        around.held.deinit(testing.allocator);
        around.records.deinit(testing.allocator);
    }

    fn newest(around: *const Around) Seq {
        return .fromRaw(around.records.items.len);
    }

    fn deliver(around: *Around, places: []Model.Place, reach: usize) void {
        const from = Model.begin(places, .fromRaw(reach), around.newest()) orelse return;
        for (around.records.items[@intCast(from.raw())..]) |record| {
            if (Model.hand(places, testing.io, record) == .by_none) return;
        }
        Model.passed(places, around.newest());
    }

    fn append(around: *Around, records: usize) !void {
        for (0..records) |_| {
            try around.records.append(testing.allocator, .{ .seq = .fromRaw(around.records.items.len + 1), .history = around.history });
        }
        around.held.offerAgain();
        around.deliver(around.held.places.items, around.tail_from);
    }

    fn cut(around: *Around, to: usize) void {
        around.records.shrinkRetainingCapacity(to);
        around.history += 1;
        around.tail_from = @min(around.tail_from, to);
        around.held.cutTo(around.newest());
    }

    fn subscribe(around: *Around, sinks: []const *Model.Sink, from: usize) !void {
        const places = try testing.allocator.alloc(Model.Place, sinks.len);
        defer testing.allocator.free(places);
        around.held.fresh(sinks, .fromRaw(from), places);
        try around.held.reserve(testing.allocator, places.len);
        around.held.join(places);
        errdefer around.held.leave(places);
        around.deliver(places, around.base);
        if (Model.firstFailure(places)) |err| return err;
        around.held.giveBack(places);
    }

    fn recover(around: *Around, sinks: []const *Model.Sink) !void {
        const places = try testing.allocator.alloc(Model.Place, around.held.staleAmong(sinks, around.newest()));
        defer testing.allocator.free(places);
        around.held.take(sinks, .fromRaw(around.base), around.newest(), places);
        defer around.held.giveBack(places);
        while (true) {
            Model.reset(places, testing.io);
            if (!around.held.overtaken(places)) break;
        }
        Model.judge(places, .fromRaw(around.base));
        around.deliver(places, around.base);
        if (Model.firstFailure(places)) |err| return err;
    }
};

test "a record is handed to the sinks in the order they were registered, one removed left out" {
    var heard: std.ArrayList(u8) = .empty;
    defer heard.deinit(testing.allocator);
    var folds: [3]Kept = undefined;
    for (&folds, "abc") |*fold, name| fold.* = .{ .name = name, .heard = &heard };
    defer for (&folds) |*fold| fold.deinit();
    var around: Around = .{};
    defer around.deinit();
    try around.subscribe(&.{ &folds[0].sink, &folds[1].sink }, 0);
    try around.subscribe(&.{&folds[2].sink}, 0);
    try around.append(2);
    try testing.expectEqualStrings("abcabc", heard.items);

    heard.clearRetainingCapacity();
    around.held.remove(&folds[1].sink);
    // One that is not registered is not one that can be dropped.
    around.held.remove(&folds[1].sink);
    try around.append(1);
    try testing.expectEqualStrings("ac", heard.items);
}

test "a sink stands where its last successful call left it, and only a cut below there touches it" {
    var fold: Kept = .{};
    defer fold.deinit();
    var around: Around = .{};
    defer around.deinit();
    try around.subscribe(&.{&fold.sink}, 0);
    try around.append(3);
    fold.fails = true;
    try around.append(2);
    // One failed call, and none for the record after it.
    try expect.equal(@as(usize, 4), fold.calls);
    try expect.equal(Seq.fromRaw(3), around.held.places.items[0].at);
    around.cut(3);
    try expect.equal(@as(usize, 0), around.held.staleCount(around.newest()));
    around.cut(2);
    try expect.equal(@as(usize, 1), around.held.staleCount(around.newest()));
    try expect.failure(error.HistoryRewritten, around.recover(&.{&fold.sink}));
}

test "a sink cut below while it starts again starts once more" {
    var fold: Kept = .{};
    fold.sink.resetFn = Kept.reset;
    defer fold.deinit();
    var around: Around = .{};
    defer around.deinit();
    try around.append(5);
    try around.subscribe(&.{&fold.sink}, 0);
    around.cut(4);

    var places: [1]Model.Place = undefined;
    around.held.take(&.{&fold.sink}, values.beginning, around.newest(), &places);
    try testing.expect(around.held.isHeld(&fold.sink));
    // It started from a snapshot of four records, and two of them went.
    places[0].at = .fromRaw(4);
    places[0].holds = .records;
    around.cut(2);
    try testing.expect(around.held.overtaken(&places));
    Model.reset(&places, testing.io);
    try testing.expect(!around.held.overtaken(&places));
    try expect.equal(values.beginning, places[0].at);
    // And one that is given back before it is asked is told then.
    places[0].at = .fromRaw(2);
    around.cut(1);
    around.held.giveBack(&places);
    try testing.expect(!around.held.isHeld(&fold.sink));
    try expect.equal(@as(usize, 1), around.held.staleCount(around.newest()));
}

test "a sink that joins is nobody else's to call, and is told of a cut below where it has got to" {
    var fold: Kept = .{};
    defer fold.deinit();
    var around: Around = .{};
    defer around.deinit();
    try around.append(3);
    var places: [1]Model.Place = undefined;
    around.held.fresh(&.{&fold.sink}, values.beginning, &places);
    try around.held.reserve(testing.allocator, places.len);
    around.held.join(&places);
    // It is behind, and no append brings it on; nor is it stale for it.
    try around.append(1);
    try expect.equal(@as(usize, 0), fold.calls);
    try expect.equal(@as(usize, 0), around.held.staleCount(around.newest()));

    around.deliver(&places, around.base);
    try expect.equal(@as(usize, 4), fold.calls);
    around.cut(2);
    around.held.giveBack(&places);
    try expect.equal(@as(usize, 1), around.held.staleCount(around.newest()));
    try expect.failure(error.HistoryRewritten, around.recover(&.{&fold.sink}));

    // One that leaves is not registered, and may join again.
    around.held.remove(&fold.sink);
    around.held.fresh(&.{&fold.sink}, .fromRaw(2), &places);
    around.held.join(&places);
    around.held.leave(&places);
    try expect.equal(@as(usize, 0), around.held.count());
    try testing.expect(!around.held.isHeld(&fold.sink));
}

test "a sink that failed takes no more until it is offered records again" {
    var fold: Kept = .{ .fails = true };
    defer fold.deinit();
    var around: Around = .{};
    defer around.deinit();
    try around.append(3);
    var places: [1]Model.Place = undefined;
    around.held.fresh(&.{&fold.sink}, values.beginning, &places);
    // Pass after pass, one failed call.
    for (0..3) |_| around.deliver(&places, around.base);
    try expect.equal(@as(usize, 1), fold.calls);
}

test "random failures, appends and recovers leave every fold equal to a replay" {
    try shakedown.check(testing.allocator, {}, randomly, .{ .cases = 256 });
}

fn randomly(_: void, c: *shakedown.Case) anyerror!void {
    const s = c.source;
    const gen = shakedown.gen;
    var around: Around = .{};
    defer around.deinit();
    // Two that can start again and two that cannot.
    var folds: [4]Kept = @splat(.{});
    defer for (&folds) |*fold| fold.deinit();
    for (folds[0..2]) |*fold| fold.sink.resetFn = Kept.reset;
    var sinks: [folds.len]*Model.Sink = undefined;
    for (&folds, &sinks) |*fold, *sink| sink.* = &fold.sink;
    try around.subscribe(&sinks, 0);

    while (s.more(40)) {
        for (&folds) |*fold| fold.fails = gen.intRange(s, u8, 0, 3) == 3;
        switch (gen.intRange(s, u8, 0, 5)) {
            0, 1 => {
                for (&folds) |*fold| fold.calls = 0;
                try around.append(gen.intRange(s, u8, 1, 3));
                // A sink that fails is called once an append, never more.
                for (&folds) |*fold| if (fold.fails) try testing.expect(fold.calls <= 1);
            },
            // The tail lets its oldest go.
            2 => around.tail_from = gen.intRange(s, usize, around.tail_from, around.records.items.len),
            3 => around.cut(gen.intRange(s, usize, around.base, around.records.items.len)),
            // The log's front is removed, and the tail's with it.
            4 => {
                around.base = gen.intRange(s, usize, around.base, around.records.items.len);
                around.tail_from = @max(around.tail_from, around.base);
            },
            else => {
                const which = gen.intRange(s, usize, 0, folds.len - 1);
                around.recover(sinks[which..][0..1]) catch |err| switch (err) {
                    error.Failed => try testing.expect(folds[which].fails),
                    error.HistoryDropped => try testing.expect(around.base != 0),
                    error.HistoryRewritten => try testing.expect(folds[which].sink.resetFn == null and around.history != 0),
                    else => return err,
                };
            },
        }
        // A sink that is not stale is a replay of the log; one that is and
        // says it holds records holds the start of one.
        var stale: usize = 0;
        for (&folds, around.held.places.items) |*fold, *place| {
            if (place.holds != .records) {
                stale += 1;
                continue;
            }
            const at: usize = @intCast(place.at.raw());
            if (at < around.records.items.len) stale += 1;
            try expect.equalSlices(Counted, around.records.items[0..at], fold.records.items);
        }
        try expect.equal(stale, around.held.staleCount(around.newest()));
    }

    // Made whole, or told why not: no fold is wrong and silent.
    for (&folds, &sinks) |*fold, *sink| {
        fold.fails = false;
        if (around.recover(sink[0..1])) {
            try expect.equalSlices(Counted, around.records.items, fold.records.items);
        } else |err| switch (err) {
            error.HistoryDropped => try testing.expect(around.base != 0),
            error.HistoryRewritten => try testing.expect(fold.sink.resetFn == null),
            else => return err,
        }
    }
}
