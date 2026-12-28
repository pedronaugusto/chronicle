//! Who writes next, for tasks whose work one of them can do for all: the first
//! to come leads, and takes with it whatever the others have asked by the time
//! it begins. Those that come while it works wait, and one of them leads next.
//!
//! A task asks with a `Place`, which lies on its own stack until it is
//! answered. One that nobody waits beside makes no call to the system here.
const std = @import("std");
const Io = std.Io;
const List = std.DoublyLinkedList;
const aegis = @import("aegis");

const Turns = @This();

queue: aegis.BlockingGuarded(Queue) = .init(.{}),

const Queue = struct {
    /// The places not taken yet, in the order they came.
    waiting: List = .{},
    /// Whether a task leads, or has been told to.
    led: bool = false,
};

/// One task's request in the queue. Embedded in what it asks, which the leader
/// finds with `@fieldParentPtr`.
pub const Place = struct {
    node: List.Node = .{},
    /// Changed under the queue's lock.
    stands: enum { waiting, leads, taken } = .waiting,
    /// Set when the place is to lead, and when it has been answered: once,
    /// whichever comes.
    told: aegis.Signal(void) = .init(),

    pub fn of(node: *List.Node) *Place {
        return @fieldParentPtr("node", node);
    }
};

pub const Turn = enum {
    /// The task leads: it calls `take`, does the work, and calls `answer`; or
    /// it calls `leave`.
    leads,
    /// A leader has done this task's work.
    answered,
};

/// Queue `place` and wait until it leads or has been answered.
///
/// `error.Canceled` when the caller was canceled before a leader took the
/// place: nothing was done for it. One canceled later waits for the answer,
/// and the cancel is its next cancelation point's to report.
pub fn wait(turns: *Turns, io: Io, place: *Place) Io.Cancelable!Turn {
    {
        var guard = turns.queue.acquireUncancelable(io);
        defer guard.deinit(io);
        const queue = guard.value();
        queue.waiting.append(&place.node);
        if (!queue.led) {
            queue.led = true;
            place.stands = .leads;
            return .leads;
        }
    }
    _ = place.told.wait(io) catch |err| switch (err) {
        error.Canceled => {
            {
                var guard = turns.queue.acquireUncancelable(io);
                defer guard.deinit(io);
                switch (place.stands) {
                    .waiting => {
                        guard.value().waiting.remove(&place.node);
                        return error.Canceled;
                    },
                    .leads => {
                        guard.value().waiting.remove(&place.node);
                        handOn(guard.value(), io);
                        return error.Canceled;
                    },
                    .taken => {},
                }
            }
            _ = place.told.waitUncancelable(io);
            io.recancel();
            return .answered;
        },
    };
    // Only this task and the one that told it, which has, touch the place now.
    return if (place.stands == .leads) .leads else .answered;
}

/// Give up a lead, with nothing taken: the next in the queue leads.
pub fn leave(turns: *Turns, io: Io, leader: *Place) void {
    var guard = turns.queue.acquireUncancelable(io);
    defer guard.deinit(io);
    aegis.assert.invariant(leader.stands == .leads, "only the leader gives up the lead");
    guard.value().waiting.remove(&leader.node);
    handOn(guard.value(), io);
}

/// Everything asked by now, the leader's own among it, in the order it came.
/// None of it can be withdrawn from here on.
pub fn take(turns: *Turns, io: Io) List {
    var guard = turns.queue.acquireUncancelable(io);
    defer guard.deinit(io);
    const taken = guard.value().waiting;
    guard.value().waiting = .{};
    var each = taken.first;
    while (each) |node| : (each = node.next) Place.of(node).stands = .taken;
    return taken;
}

/// Tell each of `taken` but the leader that its work is done, and the next in
/// the queue that it leads. A place told is its task's again: nothing of
/// `taken` is read after this.
pub fn answer(turns: *Turns, io: Io, taken: List, leader: *Place) void {
    var each = taken.first;
    while (each) |node| {
        // Read first: the task may be gone, and its stack with it, once told.
        each = node.next;
        const place: *Place = .of(node);
        if (place != leader) tell(place, io);
    }
    var guard = turns.queue.acquireUncancelable(io);
    defer guard.deinit(io);
    handOn(guard.value(), io);
}

/// The first in `queue` leads. Told under the lock, which it takes before it
/// can leave.
fn handOn(queue: *Queue, io: Io) void {
    const first = queue.waiting.first orelse {
        queue.led = false;
        return;
    };
    const next: *Place = .of(first);
    next.stands = .leads;
    tell(next, io);
}

fn tell(place: *Place, io: Io) void {
    aegis.assert.invariant(place.told.set(io, {}), "a place is told once");
}

const testing = std.testing;
const expect = @import("shakedown").expect;

/// Work for the tests: numbers added up by whoever leads.
const Sum = struct {
    turns: Turns = .{},
    total: u64 = 0,
    rounds: u64 = 0,

    const Request = struct {
        place: Place = .{},
        number: u64,
        total: u64 = 0,
    };

    fn add(sum: *Sum, io: Io, number: u64) Io.Cancelable!u64 {
        var request: Request = .{ .number = number };
        if (try sum.turns.wait(io, &request.place) == .answered) return request.total;
        const taken = sum.turns.take(io);
        sum.rounds += 1;
        var each = taken.first;
        while (each) |node| : (each = node.next) {
            const asked: *Request = @fieldParentPtr("place", Place.of(node));
            sum.total += asked.number;
            asked.total = sum.total;
        }
        sum.turns.answer(io, taken, &request.place);
        return request.total;
    }
};

test "a task alone leads each time" {
    var sum: Sum = .{};
    try expect.equal(@as(u64, 3), try sum.add(testing.io, 3));
    try expect.equal(@as(u64, 7), try sum.add(testing.io, 4));
    try expect.equal(@as(u64, 2), sum.rounds);
}

test "those that come while one leads are taken together by the next" {
    const io = testing.io;
    var turns: Turns = .{};
    var places: [4]Place = @splat(.{});
    // The first leads, and has taken only itself when the others come.
    try expect.equal(Turn.leads, try turns.wait(io, &places[0]));
    const first = turns.take(io);
    try expect.equal(@as(usize, 1), first.len());
    // Queued as `wait` does, which would stop this task.
    {
        var guard = turns.queue.acquireUncancelable(io);
        defer guard.deinit(io);
        for (places[1..]) |*place| guard.value().waiting.append(&place.node);
    }
    turns.answer(io, first, &places[0]);
    try testing.expect(places[1].told.get() != null and places[1].stands == .leads);
    try testing.expect(places[2].told.get() == null and places[3].told.get() == null);
    const second = turns.take(io);
    try expect.equal(@as(usize, 3), second.len());
    turns.answer(io, second, &places[1]);
    try testing.expect(places[2].told.get() != null and places[3].told.get() != null);
    try testing.expect(places[2].stands == .taken and places[3].stands == .taken);
    // Nobody waits: the next to come leads at once.
    var last: Place = .{};
    try expect.equal(Turn.leads, try turns.wait(io, &last));
}

test "a lead given up goes to the next, and to nobody when there is none" {
    const io = testing.io;
    var turns: Turns = .{};
    var first: Place = .{};
    var second: Place = .{};
    try expect.equal(Turn.leads, try turns.wait(io, &first));
    {
        var guard = turns.queue.acquireUncancelable(io);
        defer guard.deinit(io);
        guard.value().waiting.append(&second.node);
    }
    turns.leave(io, &first);
    try testing.expect(second.told.get() != null and second.stands == .leads);
    turns.leave(io, &second);
    var third: Place = .{};
    try expect.equal(Turn.leads, try turns.wait(io, &third));
}

test "every number of many tasks is added once" {
    const io = testing.io;
    var sum: Sum = .{};
    const Adder = struct {
        fn run(inner: Io, to: *Sum) Io.Cancelable!void {
            for (0..200) |_| _ = try to.add(inner, 1);
        }
    };
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..4) |_| try group.concurrent(io, Adder.run, .{ io, &sum });
    try group.await(io);
    try expect.equal(@as(u64, 800), sum.total);
}
