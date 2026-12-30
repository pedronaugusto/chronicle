# chronicle

chronicle stores typed events in an append-only journal of JSON Lines segments. Sequence
numbers and chained CRC32C checksums let replay detect altered records and gaps before
folding them into state.

## Install

Requires Zig 0.17.1. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/chronicle#v0.14.0"`, then
obtain the `chronicle` module through `b.dependency` and add it to your executable's
imports. Forward your target and optimize settings.

## Stability

chronicle is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.10 to 0.11), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

<!-- BEGIN GENERATED zig build docs -- quickstart -->
```zig
const std = @import("std");
const chronicle = @import("chronicle");

const Event = union(enum) {
    deposited: struct { cents: i64 },
    withdrawn: struct { cents: i64 },
};
const Ledger = chronicle.Journal(Event);

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const ledger = try Ledger.open(init.gpa, io, "ledger", .{});
    defer ledger.deinit(io);

    const now = try chronicle.Time.fromTimestamp(std.Io.Clock.real.now(io), .down);
    _ = try ledger.append(io, now, .{ .deposited = .{ .cents = 5_000 } }, .{});
    _ = try ledger.append(io, now, .{ .withdrawn = .{ .cents = 1_250 } }, .{});

    // Every event the journal holds, those of earlier runs too.
    const events = try ledger.replay(io, chronicle.beginning);
    defer events.deinit(io);
    var cents: i64 = 0;
    while (try events.next(io)) |record| switch (record.event) {
        .deposited => |e| cents += e.cents,
        .withdrawn => |e| cents -= e.cents,
    };
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("balance: {d} cents\n", .{cents});
    try stdout.interface.flush();
}
```
<!-- END GENERATED -->

[examples/usage.zig](examples/usage.zig) defines `Ledger` as `chronicle.Journal(Event)`
and a `Balances` fold over account, deposit and withdrawal events. It opens the journal
at `path` with the supplied allocator and `std.Io`.

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const chronicle = @import("chronicle");

var balances: Balances = .{};
var last: chronicle.Seq = chronicle.beginning;
{
    const ledger = try Ledger.open(gpa, io, path, .{ .schema_version = 1 });
    defer ledger.deinit(io);

    try ledger.subscribe(io, &.{&balances.sink}, chronicle.beginning);

    const now = try chronicle.Time.fromTimestamp(std.Io.Clock.real.now(io), .down);
    _ = try ledger.append(io, now, .{ .account_opened = .{ .id = 1, .owner = "ada" } }, .{});

    const follower = try ledger.follow(io, chronicle.beginning);
    defer follower.deinit(io);
    _ = (try follower.next(io)).?;

    last = (try ledger.appendAll(io, &.{
        .{ .at = now, .event = .{ .deposited = .{ .id = 1, .cents = 5_000 } } },
        .{ .at = now, .event = .{ .withdrawn = .{ .id = 1, .cents = 1_250 } } },
    }, .{})).seq;
    var followed: usize = 0;
    while (try follower.next(io)) |_| followed += 1;
    if (followed != 2) return error.ReplayMismatch;

    try ledger.snapshot(io, std.mem.asBytes(&balances.totals));
    try ledger.compact(io, last);

    _ = try ledger.append(io, now, .{ .deposited = .{ .id = 1, .cents = 700 } }, .{});
}

const reopened = try Ledger.open(gpa, io, path, .{ .schema_version = 1 });
defer reopened.deinit(io);

var restored: Balances = .{};
var from: chronicle.Seq = chronicle.beginning;
if (try reopened.loadSnapshot(gpa, io)) |snapshot| {
    defer snapshot.deinit();
    restored.totals = std.mem.bytesToValue(Totals, snapshot.state[0..@sizeOf(Totals)]);
    from = snapshot.seq;
}
try reopened.subscribe(io, &.{&restored.sink}, from);
```
<!-- END GENERATED -->

## Design

chronicle depends on a pinned strand package for record encoding and decoding: an
`Event` is any type `strand.json` writes and reads back, a tagged union of structs being
the expected shape, and a type with a meaning of its own declares strand's
`strandSerialize` and `strandDeserialize`. A `chronicle.Raw`, as the event or in a field of
one, is any JSON kept as its bytes, whatever names it repeats, however deep it goes and
however long its numbers are, up to `max_record_bytes` for the record. A journal
takes an allocator that must outlive it and owns a directory, active segment files, a
bounded in-memory tail and a mutex. Journal, replay, follower, tailer, copied batch and
reader-list results are opaque pointer owners: release each exactly once. Release
replays, followers and tailers before the journal. `finish` makes the active segment durable and
reports what failed, leaving the journal open; `deinit` releases it, writing the same as
best it can.

`append` takes the time from the caller, a `chronicle.Time` (milliseconds since the
Unix epoch). With the default `sync = .always`, it syncs the record before publishing it
or returning its sequence number; `appendAll` shares a record sync across a batch,
and appends from several tasks share one too: those that arrive while a sync is made are
written together after it, and each returns once the sync that covers it has. A `.group` batch cut by a crash leaves a prefix; an
`.atomic` batch names its first and last records in each of its records, stays in one
segment, and is dropped whole by an open that finds the log ending inside it. Readers
beside the writer read an atomic batch only once it is whole. With `.expect`, either
appends only while the newest record is still the one the caller expected, and otherwise
returns `error.WrongExpectedSeq`; `.diagnostics` then says what the newest is. With
`.durability = .deferred`, either publishes at once and syncs nothing: the records are
durable with the next append that is, a rotation, a snapshot or `finish`. The
`.on_segment` policy syncs at sealing and at `finish`, and `.every` also as soon as so many
records or bytes wait, or the oldest has waited so long; `.never` leaves record writeback to the
operating system. Structural replacement flushes still apply under all of them. After a
power cut a `.never` journal may not open; `.on_segment` is the cheap policy whose journal
always does. A `.never` journal opened later under another policy has what was never synced
made durable by its first commit. That is read from the records, so it does not hold for
those written by 0.11, nor for a journal copied by another program without a sync:
`backup` makes a copy that is durable. After a sync of the directory fails, the journal
cannot prove that a segment's name reached the disk, even when a later sync succeeds.

Under `.every`, `Appended.durable` says whether a record was durable as its append returned,
`status().durable` is the newest that is, and `sync` makes all of them. With
`.records = 100` a power cut takes at most the last 99. Time passes with no append to look at
it, so `keepSynced` is for a task of the program's own:

<!-- BEGIN GENERATED zig build docs -- every -->
```zig
// A sync for a hundred records, or once the oldest has waited 50 ms.
const ledger = try Ledger.open(gpa, io, path, .{
    .sync = .{ .every = .{ .records = .fromRaw(100), .after = .fromRaw(50) } },
});
defer ledger.deinit(io);
var syncing = try io.concurrent(Ledger.keepSynced, .{ ledger, io });
```
<!-- END GENERATED -->

Durable writes are [airlock](https://github.com/pedronaugusto/airlock)'s: `fcntl(F_FULLFSYNC)`
on macOS, `fsync` on Linux and `NtFlushBuffersFile` on Windows, with the data-only sync
(`fdatasync`, `NtFlushBuffersFileEx(DATA_SYNC_ONLY)` on NTFS) for writes into reserved
space. A filesystem that declines the call gets the strongest one it takes, and
`status().flushed` says what the records reached (`chronicle.flush` where nothing
declined). Before a snapshot or a writer's named cursor is published, the records it
covers are made durable, under every policy. A new journal's directory, a new segment, a compaction, a snapshot and a
cursor are each made durable under their name, the directory included, on every
platform: Windows flushes the directory too. Segments are removed one at a time, each
removal durable before the next, so a crash never leaves a hole in the log. A snapshot, a cursor and a compacted segment are written under a
temporary name drawn at random and renamed into place; a writer's open removes the
temporaries a crash left once they are an hour old. A backup writes each copy under a
temporary beside its name, a clone where the filesystem shares extents, and makes them
durable together, a writeout of each and one flush of the device on macOS and Windows,
before renaming each over its name.

Opening drops a commit that did not finish: the records of one sync are cut from the first
that did not reach the disk whole, an `.atomic` batch is dropped whole, and
`status().dropped_bytes` counts it. `.on_truncated = .fail` refuses instead. A record
written over records not yet durable says so, so damage to records that were synced is
told from what a power cut takes, and is refused. Only in the last commit before an
unclean stop can the two not be told apart. A refused journal is refused again:
[docs/design.md](docs/design.md) says what can be done by hand, and what it costs.
Quick verification checks the active segment and older segment headers; full
verification checks the history. Failed persistence blocks later appends until
`reconcile` determines whether the attempted write survived, and after a failed sync writes
what the disk may have lost again. The next open cannot know of a failed sync: reconcile, or
stop using the journal, before going on. Schema versions newer than
the reader are refused; older records require a migration hook or an `unknown` arm.

Many streams share one journal, as an event store's do. With `.stream = .{ .id = stream,
.expect = ... }`, `append` and `appendAll` append into a `chronicle.Stream` at its next
versions only while the stream holds what the caller expected (`.any`, `.no_stream`,
`.exists`, or `.exact` with a version), and otherwise return `error.WrongExpectedVersion`
and write nothing. A stream's id is 1 to 255
bytes of printable ASCII without `"` or `\`, so it has one spelling in JSON. Each record
carries its stream and `StreamVersion` (`s`, `sv`) inside its checksum, and a global
`replay` sees them in `Record.stream`. `readStream` reads one stream oldest first, and
`readStreamBack` newest first. Beside
each sealed segment a stream index (`.sdx`) holds a bloom filter over its streams and each
stream's records, so a read opens only the segments that may hold the stream; a missing or
damaged index is rebuilt from its segment. `Options.stream_heads` bounds the stream heads
kept in memory.

`streams` lists the streams a journal holds, from those indexes and with no record read. A
stream whose records are all gone is in it, `first` one past `newest`:

<!-- BEGIN GENERATED zig build docs -- streams -->
```zig
const held = try ledger.streams(gpa, io);
defer held.deinit();
for (held.items()) |span| {
    try output.print("{s}: {} to {}\n", .{ span.stream.bytes, span.first.raw(), span.newest.raw() });
}
```
<!-- END GENERATED -->

`truncateStreamBefore` makes a stream's older records unreadable at once and durably; the
stream keeps its version. The next `compact` rewrites the segments holding them, replacing
each record with a stub: its place in the sequence and in its stream, a checksum of its
own (`sc`), and the original record's `c` unchanged, so the chain and every record after it
still verify. Until that compaction a global `replay` still shows the records; afterwards
it steps over the stubs. What stays of a removed record is its checksum, in the stub or, once
`compact` drops the record itself, in the link of what comes after it. A segment with stubs
is format 2, which chronicle 0.10 and older refuse by its header.

An event declares its field indexes as `pub const chronicle = .{ .indexes = &.{
chronicle.index("account", 1, .exact, accountOf) } }`: each a name, a version, a kind
(`.exact`, or `.ordered` for keys with an order) and a function giving a record's key or
null. As records are appended the active segment's keys are kept in memory, within
`Options.index_memory`, past which the segment seals early; when a segment seals, each
index is written beside it as `<base>.<name>.cdx`. `readIndexed(io, "account", 42, from)`
reads the records with one key, and `readRange(io, "amount", lo, hi, from)` those whose
key lies between two, oldest first. A read opens only the segments whose summary (a Bloom
filter, or the lowest and highest key) admits the key, reads only the records the index
file names, and checks each one by its offset, its sequence number and its key computed
again. A segment without a file that describes it is read whole. The files are a cache.
`buildIndexes` writes the files a sealed segment lacks, one segment a call (a segment
sealed before an index was declared, or before its version was raised, has none), and
`indexStatus` counts per index the segments with and without one. A read by key is not ended by a compaction
beside it: it reads the records compaction keeps.

`subscribe` streams disk history and then live appends through the same sink. A long
history is read without the journal lock, so appends go on beside it. A `Sink` is embedded
in the fold it feeds; its records last for the callback, which must not call back into the
journal. A sink may fail, and the append stands: the sink is then stale, which
`status().stale_sinks` counts, and `recover` hands it what it missed, or has it start
again through its `resetFn`. Where the history it needs was compacted away or cut, that is
`error.HistoryDropped` or `error.HistoryRewritten`, never a fold that is silently partial.
`follow` returns a reader that goes on as the log grows, across compactions: `wait` waits
for the next record, and `lost` names the first of those removed before it read them.
`replayBack` walks the other way, from the newest record or from the one before a sequence
number, and checks each record, its number and its links as `replay` does:

<!-- BEGIN GENERATED zig build docs -- back -->
```zig
// The ten newest records, newest first, with nothing before them read.
const back = try ledger.replayBack(io, null);
defer back.deinit(io);
for (0..10) |_| {
    const record = try back.next(io) orelse break;
    try output.print("{}: {t}\n", .{ record.seq.raw(), record.event });
}
```
<!-- END GENERATED -->

Replay records last until the next read, re-arm or replay release. `position`
and `rearmAt` resume a replay after validating its prior record; changed history can
yield `StalePosition`. `copySince` returns an independent owned batch from the memory
tail; check `complete()` before treating it as the whole interval.

A sequence number is a `chronicle.Seq`, a size is a `chronicle.Bytes` and a count of
records is a `chronicle.Records`: [aegis](https://github.com/pedronaugusto/aegis) types
that cannot be mixed or added across kinds. `Seq.fromRaw(n)` and `raw()` cross to a plain
integer, and `chronicle.beginning` is the place before the first record, which a cursor
that has handled nothing stands at. Arithmetic on them is checked in every build. What the
package reads raw, and why, is in [docs/design.md](docs/design.md).

Snapshots store caller-supplied state bytes and the sequence they cover. `loadSnapshot`
hands one out at any time: restore the bytes, then subscribe after that sequence. `open`
refuses a journal whose snapshot cannot be read, and leaves every record as it was, since
after a compaction the snapshot is the only copy of the start; `.check_snapshot = false`
opens it for the records that are left. Named tailers persist committed cursors.

`retain` keeps a journal short: it drops the oldest whole segments while the log is past an
age, a size or a count, and never one with a record after `keep_after`.

<!-- BEGIN GENERATED zig build docs -- retention -->
```zig
// A month or a gigabyte, whichever is less, and in either case whatever a
// named reader has yet to read.
const dropped = try ledger.retain(io, .{
    .before = a_month_ago,
    .max_bytes = .fromRaw(1 << 30),
    .keep_after = try ledger.minCursor(io),
});
```
<!-- END GENERATED -->

`dropSegmentsBefore` drops the segments through a sequence number, and `compact` cuts inside
one. All three are explicit calls: the journal drops nothing by itself.
Before anything goes, the oldest segment kept is made to say that the log begins there
(format 3 in its header, which chronicle 0.13 and older refuse by name). So a log that was
cut on purpose opens, and `oldestSeq` says where it begins, while one whose first files are
gone is `error.HistoryMissing`; `.on_missing = .accept` opens what is left of it. A log
that 0.13 or older cut opens too, and `status().history` is `.unknown`: nothing in it tells
the two apart.
[examples/migrate.zig](examples/migrate.zig)
exercises schema migration.

## Scope

- It does not provide transactions spanning journals, or across appends: one atomic
  batch is the unit that is all or nothing.
- It does not replicate a journal or coordinate writers across machines.
- It does not query event fields beyond the indexes an event declares: a read by key reads
  one index by one key or one range, with no joins across indexes and no other order than
  the records'.
- It does not serialize the application's snapshot state for it.
- It does not drop history by itself, nor protect it from a call that does.
- It does not build for 32-bit x86.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library; nothing is linked.
- [aegis](https://github.com/pedronaugusto/aegis) supplies the types that keep sequence
  numbers, byte counts and record counts apart, and the checked arithmetic on them.
- [strand](https://github.com/pedronaugusto/strand) reads and writes each record's
  line.
- [airlock](https://github.com/pedronaugusto/airlock) makes the files durable: every
  sync, atomic replace and backup batch, and the identity that tells two directories
  apart.
- [shakedown](https://github.com/pedronaugusto/shakedown) supplies the tests' doubles:
  faulted and counted `Io` calls and allocators, and airlock's syncs through
  `airlock.testing`, its test seam. Only the tests import them, so a project depending
  on chronicle never fetches them. preflight and shakedown are dev dependencies, which
  [bay](https://github.com/pedronaugusto/bay) gives chronicle's own development.
- [preflight](https://github.com/pedronaugusto/preflight) runs the source checks,
  the tests and CI.

## Testing

Development runs through bay.

`bay test` runs the unit suite, writer-lock helper and examples in Debug by
default. Tests cover crash prefixes, checksum and chain failures, recovery, replay,
snapshots, retention, concurrency and allocation cleanup. Appends, a group commit, a
compaction and a truncation also run inside a [shakedown](https://github.com/pedronaugusto/shakedown)
simulation, airlock's calls routed onto its simulated disk, through `everyCrash`: a
power loss at every step and every state the disk could come back in, each reopened by
a writer and checked whole, a prefix of what was appended, holding every append that
returned. `bay examples` runs the
examples separately; `bay check` compiles the suite, helper and examples without
running them. CI also runs `bay docs -- usage --check`, and
`bay check-consumer` builds a project that depends on chronicle with only aegis,
strand, airlock and warp fetched.

[CI](.github/workflows/ci.yml) has three tiers. The ci tier, on every push to main and every
landing, runs the source checks, the documented snippets and the Debug suite with the examples
on `ubuntu-latest`, `macos-latest` and `windows-latest`. The release tier, which a tag requires,
adds ReleaseSafe on all three hosts and ReleaseFast on Ubuntu, the cross compile job, the
Windows SDK and macOS links, and `bay hardened` (the suite with safety on and
`std.testing.allocator` on shakedown's quarantine). The nightly tier runs those again, the
Debug suite on `ubuntu-24.04-arm`, musl and FreeBSD's own kernel under KVM, ReleaseSafe on
`windows-11-arm` and, in four jobs, on riscv64 Linux under QEMU, `bay hardened-fuzz` (the
properties under Zig's fuzzer), `bay hardened-tsan` (the suite under ThreadSanitizer), coverage
and the fuzz job, and the Debug suite on Ubuntu with Zig master, a job that reports and never
blocks.

`bay bench` builds the benchmarks in [bench/](bench/) in ReleaseFast under
`zig-out/bench` and runs each, one after another, over every workload it has; each says
at its top how to run one workload alone. `bay test` runs each once with
`--smoke`; CI times nothing.

The release tier's cross compile job covers `x86_64-linux-gnu`, `aarch64-linux-gnu`, `x86_64-linux-musl`,
`x86_64-windows-gnu`, `aarch64-windows-gnu`, `x86_64-macos` and `aarch64-macos`.
CRC32C uses [warp](https://github.com/pedronaugusto/warp), which selects its hardware
kernel at run time, including in baseline builds. Additional Linux builds select
`x86_64_v2` and `cortex_a72` CPUs.

## Licence

MIT. See [LICENSE](LICENSE).
