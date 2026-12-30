# Design

What chronicle keeps apart, what it checks and where it reads a number raw. The
promises a user relies on are in the README; the invariants the tests hold are
in `ci/invariants.md`.

## Three kinds of number

A journal talks about where a record sits in the sequence, how many bytes
something is, how many records there are, and when a record happened. The first
three are `u64`s on the disk
and in the first versions of this code were `u64`s everywhere, so a sequence
number could stand where an offset was wanted and compile. They are
[aegis](https://github.com/pedronaugusto/aegis) types now, declared once in
`src/journal/values.zig` and named in the public API:

- `Seq` (`aegis.id.Id`): a position in the sequence. Record 1 is the first of a
  journal that has never been compacted, and zero is the place before it, which
  `beginning` names. It has equality and an order, and nothing else: it cannot
  be added to a count or passed for a byte offset. A cursor, what an append
  expects, a snapshot's `seq`, a segment's name and a record's number are all `Seq`.
- `Bytes` (`aegis.units.Bytes`): a length or an offset in a file or a buffer,
  and every size in `Options`.
- `Records` (`aegis.units.Count`): how many records, whether a segment's limit,
  a tail's, a `verify`'s result or the entries an index holds.
- `Duration` (`aegis.units.Duration(.millisecond, u32)`): how long a record may
  wait for its sync. The monotonic readings it is measured between are a
  `Moment`, inside the package alone.
- `Time` (`aegis.units.Instant(.real, .millisecond, i64)`): when the caller
  said a record happened, milliseconds since the Unix epoch. chronicle stores
  what it is handed and never reads that clock; the index's bisection treats the
  times as ordered only when they are. A record's `at`, an `Entry`'s, a
  segment's lowest and highest and `seqAtOrAfter`'s argument are all `Time`.

The relations between the kinds are not in aegis: a sequence number moved by
a count of records, the count between two sequence numbers, the sequence number a
count of records ends at. `values.zig` writes them once on aegis's checked integers
(`successor`, `advance`, `span`, `lastOf`, `back`) beside the few helpers that
read as the code does (`below`, `atMost`, `lesser`, `greater`, `plus`, `minus`).
Nothing else in the package does arithmetic on a raw sequence number, offset or
count.

### Where a number comes from decides what a bad one does

- From outside the process (a segment's name, an index's header, a record's
  line, a cursor or snapshot document, an option): checked at the boundary, and
  refused with the error or the fallback that boundary already had. A segment
  file named for a number no record can carry is not a segment. An index that
  counts records past the last sequence number a record can carry is a stale
  cache and is rebuilt. A record count that cannot belong to its segment is
  `error.CorruptRecord`. A sequence that has run out is
  `error.SequenceExhausted`, from the log as well as the journal.
- From the package's own bookkeeping (a segment's length plus a record, a
  scan's position): `values.plus` and `values.minus` stop the program with a
  message in every build rather than wrap in a release one. These are lengths
  and counts of one segment, far inside 64 bits.
- An option that is a limit and may be any number (`preallocate_bytes`,
  `max_record_bytes`): a sum that passes what a file can hold is cut to the
  limit it was going to be cut to anyway.

### Where a number is read raw

`raw()` and `fromRaw` appear at four kinds of place, and nowhere else.

- **The wire.** Every on-disk integer keeps its width: the segment header's
  `base`, `root` and version, an index header and its 24-byte entries, a
  record's `seq`, `bf` and `bl`, the snapshot and cursor documents. They are
  read and written as `u64`, `i64` and `u32` and wrapped or unwrapped in the
  function that does it, so nothing about the format changed.
- **The operating system.** `setLength`, `readPositionalAll`, `seekTo`,
  `writePositionalAll`, `limited`, and the offsets strand's line reader reports
  are `u64`s or `usize`s.
- **`values.zig`.** The relations above, `limit` and `memory`, which turn a count
  into a length in memory with a checked cast, and `following`, the saturating
  place after a number. They are the one place each of those is written.
- **Tests and benchmarks.** They build expectations with plain integers and
  turn them into the types at the call, or read an answer back with `raw()` to
  count with it. Neither does arithmetic on a `raw()` of an aegis value inline.

### What stays a plain integer

- The slot numbers and byte positions inside one index file
  (`indexEntryAt`, `bisectSeq`, the proof's read loop). They are bounded by the
  file's measured length, and the numbers that matter (the entry count) are
  `Records` at the boundary.
- Checksums and schema versions, `u32`s. They are compared with others of their
  own kind and with nothing else.
- Counters that exist for the tests (`index_opens`, `segment_scans`, ...), the
  count of segments, and the sizes of in-memory buffers once they are lengths:
  a slice's length is a `usize`.

## Bytes off a disk

Everything a scan returns, and every file read whole, is a `values.Unparsed`
(`aegis.input.Untrusted([]const u8)`). It cannot be read as a record, a segment
header or a sequence number without handing it to the reader that answers for it,
whose result is a refined value, a named refusal or `OutOfMemory`: `envelope.read` for a
record's members (`Fields`, from which `head`, `stamp`, `backLink` and `batchOf`
are taken), `parseHeader` for a record's envelope with its checksum checked,
`parseSegmentHeader` for a file's first line, `streams.Index.parse` for a
stream index. The places that use the bytes
themselves (copying a record into a compacted segment, keeping a copy in the tail)
say why in a comment.

A line is read once, through strand's member iterator (`json.Members`), in any
spelling JSON allows: members in any order, whitespace anywhere, names escaped.
There is no second reader for the spelling chronicle writes. The read checks that
the line is one JSON object, refuses a member of the envelope given twice, and
takes the checksum where the object's last member is `c`: it covers the line up
to the separator before `c`, the same bytes the writer checksummed. A line whose
damage breaks the JSON is `CorruptRecord` before any checksum is read; a line that
reads as a record and does not match its checksum is `ChecksumMismatch`. A final
line holding zeros (space a writer reserved and never filled) is torn, whatever
else it holds.

Where two segments meet decides whether older ones go, so nothing is removed on
a number alone. The last line of a sealed segment is checked against its checksum
before its `seq` or `c` is taken. A segment whose root does not link to the one
before it is `BrokenChain`, whatever it holds, and nothing is removed because of
one. A segment that overlaps the one before it replaces it only when both end in the
same record. Everything else there is refused, and the files are left.

**What an event may hold.** A `Raw` is JSON the journal keeps for someone else, so the
journal asks one thing of it: that it is JSON. Whether a name may come twice, how deep a
value goes and how long a number is are for whoever reads the bytes as something, and a
journal that refused them would lose what it was given or, worse, not open. What is read
into a type is held to strand's limits as it always was, in the same record too, since
there the reader is this package: a field given twice has no one meaning. strand says the
two apart with one option (`raw = .syntax`), set where a record is written, where its
envelope is read, and where its event is parsed, which one function's options do for every
read (`eventParse`). The envelope's read goes over every member's value, the event's
included, before any type is known, so it checks all of them as JSON alone and the parse
of the event says the rest.

A `Raw` is as deep as the record's size allows: two bytes a level, so 524 000 levels in the
1 MiB a record may be by default. Its check is a loop, not a call a level, and holds one bit
a level: 1024 of them on the stack and the rest on the journal's allocator until the value
is passed, 64 KiB for that record and up to twice as much while the list grows. So a
record's envelope can want memory, and running out of it is `OutOfMemory` everywhere a line
is read, never a line that is no record: an open that took the one for the other would call
a good journal damaged, or cut its last record off.

A header's event span is cut from the line it was read from; handing `eventFrom`
a pair that do not belong together is refused in every build, not only in Debug.

## What an unfinished commit leaves, and what an open drops

A commit is one record, an `.atomic` batch or a `.group` batch, written and then
synced as `Options.sync` says. Pages written before a sync need not reach the disk in
order, so a power cut can leave a hole in the unsynced part of the newest segment with
whole records after it. An open has to tell that from damage to records that were
synced, and the records say which it is.

**A record says when what is before it was not durable.** It carries `"u":1`, inside
its checksum, when some record before its commit, or the name of the segment it is in, was
not known to be durable as it was written; its commit is the record itself, or its atomic
batch. A record without `u` says that everything before its commit is durable. So:

- A record appended on its own under `.always`, and an atomic batch after a synced
  record, carry nothing.
- The records of a `.group` batch after its first, the records after a
  deferred append, those of `.on_segment` after the first of a segment, and nearly all of
  `.never` carry it.
- The first record of a segment comes after the rotation, which syncs what is before it
  and the new name, or under `.never` neither. So whether a record starts a segment is
  settled before what it says (`Log.admit`), and once: `u` changes how long its line is.
- A record written before `u` existed has none and is read the same way: a hole
  before it is damage.
- A stub has none: the rewrite that makes one syncs the segment.

The log decides it from the newest record known to be durable (`Log.durable`). One
function moves that forward (`syncRecords`): it syncs the sealed segments not known to be
durable, the newest segment's name, and the newest segment, in that order.

**An open derives it from the records.** The newest whole record without `u` says that
everything before its commit is durable, under whatever policy it was written, so the log
starts there, unless the newest segment's index says that all of it was synced (below).
What comes after may be what a process that has ended never synced, and the first record
that is to be durable goes after a sync of it, sealed segments included, under every
policy but `.never`. So that record never carries `u`, and proves what it found. If it
did carry one, a program that appends one record in each run would write a segment of
them, and damage in the middle of it would pass for a power cut. The price is one more
sync after a kill, once in an open, and only in one that appends. The same goes for the
first record into a segment that holds nothing but its header, or nothing but records
with `u`.

A record appended with `.durability = .deferred` as the first of such an open carries `u`: it waits
for no sync. A stub says nothing: its record's `u` went with its event.

Not covered, since the files cannot say it, and each taken for durable:

- Records written by 0.11, which carry no `u` whatever was before them, and the name of a
  segment 0.11 began.
- A journal copied by another program and not synced.
- The directory of a journal 0.11 or earlier made, where the process that made it died before
  syncing its name, or never synced it (0.7.2 and earlier, and `.never`): its lock file is
  there, which now says that the path was synced first.
- The name of a directory on the journal's path that this process may not open or sync, and
  what a symbolic link on that path points at: whoever made those syncs them.
- A sync that failed in a process that ended without `reconcile`.
- The name of a segment after a sync of the directory failed. A file's bytes can be written
  again; a name cannot. After such a failure the journal cannot prove that a segment's name
  reached the disk, even when a later sync succeeds.

**One rule for what is dropped.** Only a writer's open under `.drop`, only in the
newest segment, and only once:

- A *hole* is a line with a zero byte in it, however long it is: what a page that was
  never written leaves. The log is cut at the first hole, unless a whole record after it
  proves the place durable: one with no `u` whose commit starts past the hole. Then the
  hole is damage and the open is refused.
- A cut inside an atomic batch goes back to the batch's first record, so a batch is
  there whole or not at all. A `.group` batch keeps the prefix before the cut.
  This is a crash's cut: `truncateAfter` inside a batch is `error.SeqInsideBatch`,
  asked of the records on both sides of the cut before any file is changed.
- The final line may also be cut short, or not match its checksum with no zero byte in
  it: it is dropped. Anywhere else a mismatch is no power cut, and is refused: by the read
  that meets it, or by the open when there is something to cut as well, whichever record
  it is in.

What is dropped is counted in `dropped_bytes`. Under `.fail`, and by a reader, the same
log is refused. A refused open leaves every segment as it was: what is to be cut or
removed is written down as the files are read (`Log.pending`) and done last, once nothing
is left that could refuse (`Log.settle`). Two things are written before that, and neither
holds a record: a newest segment's first line, where it never reached the disk, and an
index built again.

**The way past a refusal.** The open refuses the same files each time, and so does
`reconcile`; nothing it does by itself drops a record that was durable. A backup is the
first way past. Without one, there are two cases:

- The last record was synced, as its segment's `.idx` says, and does not read back.
  Deleting that `.idx` takes the statement away: the next open reads the segment, takes
  the record for one a power cut left, and drops it. It was acknowledged, and is the price.
- A record further back is damaged, and there is an unfinished end to cut as well. What
  follows the last newline of the newest segment can be cut off by hand; with nothing left
  to cut the journal opens, and the damaged record is refused by the reads that meet it.

One case cannot be told apart: after an unclean stop, a zeroed sector in the last commit
looks like a power cut inside it, and the commit is cut from there though its sync may
have returned. The next commit closes that for the one before it.

**A segment with no header line.** A new segment's header is synced before a record or
reserved space follows it, by the open after a crash too (`Log.head_unsynced`), so a newest
file without one, shorter than the longest header line (96 bytes), is a rotation that did
not happen, and is undone. A longer one is refused, all zeros or not. `.never` syncs no
header, so after a power cut a journal under it may be refused here; `.on_segment` is the
cheap policy whose journal always opens.

**A write that failed is taken back durably.** The bytes of a refused batch that reached
the file are cut off and the cut is synced, or the old lines could come back in the place
of the records written next. Under `.never` the cut waits for the operating system, as
the records do.

**After a sync that failed, a second one proves nothing.** An operating system may take the
pages it could not write for written, and the next sync then answers for bytes the disk
never had. So `reconcile` reads back every segment not known to be durable, writes the same
bytes over it and syncs that, before a sink or a waiter is told of a record it found. What
it reads comes from the same cache, so it checks each record before writing it, and leaves
alone a segment with one that does not hold. Until it has, no sync of the records is made at
all (`syncRecords`), whoever asks: `finish` is refused, as an append is. A process that ends after the failure and
before that leaves nothing for the next open to know it by.

**An interrupted compaction is an ordinary journal.** `compact` that keeps nothing starts its
new segment with the chain tip of the last record as root, then removes the older segments,
oldest first. Stopped between the two, by a crash or an error, it leaves a journal with some
old segments still in it: one unbroken run up to the newest record, which every open takes
for the journal, and which the next `compact` removes. An open does not finish it. A `compact`
whose cut falls inside a segment leaves the rewritten segment beside the one it replaces,
ending in the same record: a writer's open or `reconcile` that finds the two removes the
older segments. Once `compact` has returned nothing comes back, as each unlink is synced
before the next and the last before it returns. The root is that record's checksum, which
stays in the header after the record is gone, as a kept record's `p` and a stub's `p` and
`c` do.

**An index keeps that record.** The `.idx` header (format 4) holds the first record of the
newest commit without `u` in its segment, so an open that has to look at an older segment
reads no records. It holds the checksum of the segment's last record too, which must be
the root of the segment after it: after a power cut an older index can come back that is
of other records, as many and as long. A CRC covers the header, and its spare bytes must
be zero. An index that is lost, or not of these records, is built again from them, for one
read of the segment.

**An index also says that its segment was synced.** One bit in the header, set by a
rotation, `finish` or a close once a sync of the segment has come back clean, and by nothing
else: not under `.never`, unless a cursor or a snapshot had it synced, not after a sync that
failed, not in an index built again, and not for an empty segment whose first line no sync
covered. A journal closed while it is latched seals no index at all: the file may hold part
of an atomic batch, or zeros where records were taken back, and the next open has to read it
to know. A writer's open takes the newest segment's index only with that bit, and then takes
every record for durable, reads none of them but the last, and carries on with no sync of
its own. A last record that does not read back is damage there, and refused: no power cut
takes a record that was synced. That holds for an open with another `index_interval_bytes`
too, which builds the index again and cuts nothing. Without the bit the segment is read
once, because a power cut may have left a hole in it that its length and its last record do
not show. The header stays as it is until a record is appended, so an open that is refused,
or killed before it appends, loses nothing.

An index that outlives its records could come to describe others: `truncateAfter` can
bring a segment back to a length it had, a segment can take the name of one that was
removed, and a stub can be as long as the record it replaces. So every index beside the
segment, a stream's and a field's too, is removed, durably, before the segment is cut,
named or replaced, and one that cannot be removed stops the change. A writer's open that
finds an `.idx` describing more bytes than its segment has, or finds none, removes and syncs
in the same way before it creates one: written over, the old one would be out of sight and
still on the disk, for a power cut to bring back once the segment was as long as it says.

**A reader keeps what it proved.** `refresh` reads the directory again, and a sealed
segment's file only when it is not the one read before (`Log.keepProven`): its inode, its
length and its two times say so. The length alone would not, since a stub can be as long as
its record, nor the inode, which a file that is gone leaves to the next. A change in the
tick of the filesystem's clock that the last one was made in would not show either, so a
file is remembered only when the newest segment's is from a later tick. The index beside
the segment is proved again by the next lookup, since another process may have built it
again. A writer reads them all: it does so at its open, and after a change or a failure.

**The segments known are described ones.** The directory is read into a list of its
own, and until each segment in it has been read the log keeps the one it had: a refresh
that fails part-way leaves a list whose every segment says what it holds. A segment a
truncation unlinks or shortens is taken out of the list or shortened there with its file.

**A removal waits for the newest segment's name.** An open cannot tell whether the name of
the segment it found was ever synced, and a power cut can keep an unlink and lose a name
made before it. So `dropSegmentsBefore` and `compact` sync the directory before their first
unlink when it is not known (`Log.syncUnlinks`), as an open that finishes a compaction does:
otherwise the directory could be left with no segment, and the numbers start again at one.

## Where a log begins

A chain of checksums proves every record after the first it holds, and says nothing of what
was before that one. A log whose oldest segment starts at record 1000 and links to a record
nobody has could be a log 999 records were dropped from, or one whose first files were lost.
So a drop says that it was one.

**On disk.** The version in a segment's header is one of three:

| `chronicle` | the segment holds | |
| --- | --- | --- |
| 1 | records | the log goes on from the segment before it |
| 2 | records and stubs | the same |
| 3 | records and stubs | the log may begin here: what was before it was dropped on purpose |

`base` is then the first record the log keeps, and `root` the checksum of the record dropped
before it, which `base`'s own `p` repeats. chronicle 0.13 and before read 1 and 2, and
refuse a 3 by name, `UnsupportedFormat`. A mark in the header, and not a file beside the
segments, is copied, backed up and lost with the segment it speaks of.

A segment that a rotation begins has one more member, `oldest`: the first record the log
held then. chronicle 0.13 and before never wrote it and read past it. It is what tells a
log that lost its first files from one they dropped them from without a word.

**When it is written.** `dropSegmentsBefore`, `retain` and `compact` mark the oldest segment
they keep before they unlink the first they drop (`Log.markStart`), and sync the mark under
every policy, `.never` too: an unlink that reached the disk without it would be a loss. The
mark is one digit written over another in the header's line, so a power cut leaves the old
one or the new, the file is as long as it was, and no index of it changes. A segment
`compact` writes is marked as it is written. A mark says that a log *may* begin at the
segment, so one that a drop never got to remove anything before is harmless, and is left.

**What an open checks** (`Log.checkStart`), and `Status.history` says:

| the oldest segment | | |
| --- | --- | --- |
| starts at record 1 | `.whole` | |
| starts later, and one is marked | `.dropped` | |
| starts later, none is marked, and one's `oldest` is before it | lost | `HistoryMissing`, from a writer and a reader |
| starts later, and none says anything | `.unknown` | 0.13 or before left it so |

The mark counts wherever it is: a drop unlinks oldest first, so one cut short leaves
unmarked segments with the marked one after them. Their history was on its way out, so the
open takes them, and a writer's marks the oldest before it does anything else. An open
removes nothing because of a mark. `truncateAfter` marks the oldest segment of such a log
before it cuts, as the mark that speaks for it may be in what it removes.

A log of the last kind is not refused: every one that 0.13 or before dropped from is of it,
and nothing was lost since. It is not marked either, by any open or cut, since a mark would
say what nobody knows. The segments begun in it from then on carry the `oldest` it had, so
what it loses later is known to be lost, and a drop marks it as it does any other.

**The way past a refusal** is the caller's word: `Options.on_missing = .accept` opens the
log from where it does begin, and a writer's open marks it, so it is asked once.

Not covered: newest segments that are gone, whose records the log then never had, and every
segment gone, which is a new journal, since no file is left to say it; and files lost from
before a mark that a drop wrote and never got to unlink for, since it speaks for them too.

**Retention** is one call, `retain`, that takes the limits and drops the whole oldest
segments that pass any of them: older than a moment, more bytes than so many, more records
than so many. The caller says when, and what the time is; chronicle does not ask, and
starts no task for it. It never drops the newest segment, so the numbers go on, nor one
holding a record after `keep_after`, which is where a reader's cursor or a snapshot goes. It
is `dropSegmentsBefore` with the number worked out under the same lock, so it
raises streams' points, marks and unlinks as that does. An age is held against a segment's
newest `at`, which its index has; a segment goes only when all of it is past the limit.

## Streams

A record in a stream carries `s` (its id) and `sv` (its version) before `ev`,
inside the checksum. Ids are restricted to printable ASCII without `"` or `\`, so
an id has one spelling in JSON and the bytes between its quotes are the id: the
envelope reports where they sit (`InStream.id`), and a record built from a copy
of the line takes its id from the copy.

Versions are an aegis id of their own (`StreamVersion`, moved by `Versions`), so
a stream's version cannot stand for a `Seq`. They are written as JSON integers and
end at `last_version` (`maxInt(i64)`); an append that would pass it is
`StreamVersionExhausted`. Every step from one version to the next is checked.

**Where a stream's records are.** The active segment's are kept in memory (the
book's `placed`, read again from the segment whenever the book may be stale, such
as after an append that failed). An open reads none of them: the first call that names
a stream does, so a journal with no streams pays nothing, and damage in that segment is
refused there. A close that leaves the whole segment durable writes its stream index
beside it, and a call after the next open takes that one instead of the segment, when the
`.idx` says these bytes were synced and nothing was appended since. An open that finds no
such word removes the stream index, durably, before it appends: what a power cut left
could grow to the length it describes with other records. Each sealed segment has a
stream index beside it too,
`<base>.sdx`, written when it is sealed, or by the first lookup that needs it where no
call had named a stream by then: the field index format's exact index
named `stream` (below, under Field indexes), its keys the streams' ids, kept
whole, its extra column each record's version, written under a temporary name
and renamed into place with no sync. It is read whole through
`aegis.own.readFile`, at most the segment's length and a header, and
`streams.Index.parse` is its one reader: the field index's checks, then each id a
valid stream id and each stream's versions rising from 1. What it refuses is
rebuilt from the segment, a stream index in the format before among it;
a segment that cannot give an index `parse` accepts is `CorruptRecord`. An index
`parse` accepted is walked without checks, and lists the streams a segment holds.

**Heads.** A stream's newest version is the active segment's, else the newest
segment whose index holds it, read newest first. The ones found are kept in an
LRU sized by `Options.stream_heads`; one that could not be kept is looked up again. The
filter of each stream index read is kept among the summaries the field indexes use
(below), under `Options.summary_memory`, so a segment that cannot hold a stream is passed
over with no file opened: a new stream's first append reads no index that has been read
since the segments last changed.

**Reading one.** A read finds where the stream's records are when it begins and takes
each line by its place as it goes, checked against the record's sequence number,
stream and version. A compaction between two of them can rewrite a segment under the
place, so a line that is not the record's sends the read back to the indexes for the
places left: the records that are gone leave it, and none appended since joins it.

**Listing them.** `streams` gathers every id from the stream indexes, the active segment's
records and the points, with the newest version of each and the first one a read may start
at. A stream whose records were all truncated or dropped is in the list, its first version
one past its newest: its versions go on from there, so it is still a stream of the journal.
It reads each segment's index once, never the records, and holds an entry a stream. The
book, the points and which segments are sealed are taken under the lock and the indexes read
without it, so appends go on; the lock is taken again to build an index that is not there.
A sealed segment's index says the same until the records are moved (`State.moves`), so a
list whose reading saw none moved is of the moment it was begun. One that did begins again,
and after four such passes reads under the lock.

**Truncation.** `truncateStreamBefore` records the point in the `truncations` file
(one `{"s":..,"tb":..}` line each, a stream's last line being its point)
before it returns; a read starts at the point. The first point a journal moves after its
open is written with all the others through a temporary renamed into place, and so are the
points a compaction moves; one moved after that is a line added at the end and synced,
until most lines are of points that have moved since, and the file is written whole again.
So truncating many streams writes a line or two for each. An added line lies within 512
bytes that a disk writes all of or none of: one that would cross into the next starts there,
after empty lines synced before it. So a power cut leaves the old point or the new one, and
a torn end has no newline: it is of a call that never returned, and is passed over. A line
that has its newline and does not read is `CorruptRecord`, the last one too. An open cannot tell a line that was synced from one
that was not, so a compaction that is to make stubs by points it only read writes them all
first. Should the file not be written,
the point in memory is put back as it was, which allocates nothing. `compact` and
`dropSegmentsBefore` raise the point of every stream whose records they drop to
just past the newest dropped, before dropping them, and put every point back when
the file cannot be written: a stream's version is the newest of its records or its
point, so it never goes back. A reader reads the file again whenever it reads the
segments again, after them, so a cut its segments show has its point there.

**Stubs.** `compact` rewrites each sealed segment holding a record below its
stream's point (the active segment is sealed first) through airlock's
publish-by-rename. Such a record becomes `{seq,at,v,p,[bf,bl],s,sv,"x":1,"sc":..,"c":..}`:
`sc` is the checksum of the stub's bytes before it and `c` is the record's own,
unchanged, which the record after it links to. Nothing after a stub is
rewritten, and `verify` checks a stub against `sc` and the chain through `c`. The
stream index does not say which records are stubs, so the book keeps, in memory, the
point each stream had when a compaction last made them: no record is ever appended below
its stream's point, so what is below that one is stubs, and a compaction looks only for
records between it and a point that has moved since. After an open it looks once at every
segment that may hold one, and writes none where nothing changes. A
segment with a stub in it is format 2 in its header, or format 3 where the log begins
with it (below), so chronicle 0.10 refuses it rather than read a stub as a record.

Sealing the active segment for its stubs leaves a newest segment with no record until the
next append, as a rotation stopped before its record does. Its name says which record comes
next, and the log ends before it: a tail that keeps nothing begins its walk there, reads
nothing and is whole.

## Field indexes

A field index of a sealed segment is a file of its own beside it,
`<base>.<name>.cdx` (`journal/index/format.zig`), and like the stream index a
cache: written when the segment seals and rebuilt from it whenever it does not
describe it. Its header binds it to the segment (first record, length) and to
the index (name, version, kind, whether it keeps an extra column); then the
index's name, its summary, its keys and its postings, every part of a fixed
width so a lookup bisects in place, and a CRC-32C.

An exact index compares keys for equality. Its summary is a split-block Bloom
filter (`journal/index/filter.zig`, Parquet's layout: 256-bit blocks, eight
salted bits a key, so a lookup reads one cache line), sized at twelve bits a key,
about one false positive in two hundred, never a false negative; its hash is
std's XxHash3 with a seed of its own, a hash for a filter and not a checksum.
Every key is stored whole, at most 255 bytes (a stream id's longest): a table
sorted by key, each entry where its bytes lie in the key heap after it, where its
postings start and how many, so an index lists its keys and a lookup is exact. A
posting is a seq, an offset and, where the index keeps one, an extra `u64`. An
ordered index keeps keys with an order as `u64`s that keep it (a signed integer's
sign bit flipped); its summary is the lowest and the highest key, and its
postings, each a key, seq and offset, are sorted by key and then seq, which a
range bisects.

**Declared indexes** (`journal/index/declare.zig`): an event declares its field
indexes as `pub const chronicle = .{ .indexes = &.{ index(...) } }`, each checked
when `Journal(Event)` is made: its name, unique and not `stream`, its key function
a function of the event giving `?Key`, its key type one its kind can hold. An
append computes each record's keys before anything is written, refusing a key
past 255 bytes, and notes them after the record is staged, at its offset.

**The active segment's index** (`journal/index/build.zig`) is built in memory as
records are appended: each distinct key once, whole, in a table found by the
key's hash and compared byte for byte, and per record its key's number, seq,
offset and extra column. Two keys sharing a hash are two entries of the table, so
the seal files every record under its own key and reads nothing back. Its lists
and table are std's, and allocate through a budget allocator (`build.Budget`,
over the journal's allocator, limit `Options.index_memory`) that charges every
allocation, resize and remap before it happens, refuses one past the limit, and
credits every free: what is charged is what is held, spare capacity and a
growth's old storage beside its new included. Before records are staged, room is
made for them (`reserveExact`, `reserveOrdered`), so noting them allocates
nothing; a refused reservation makes the next record start a segment
(`Log.requestRotation`), counted as an early seal. A cleared index keeps its
storage, charged, for the next segment. The default limit is what a full segment
really allocates (`build.fullSegment`): `max_segment_bytes` over 32 bytes records,
and per record of an exact index half again its entry (20), span (12) and key, 2.5
table slots of 5 bytes, and the larger of the entry and the key for a growth's
old storage; of an ordered one half again its entry (24) and the entry again;
plus 4 KiB an index. For a default 8 MiB segment of distinct keys that is
24.25 MB with `u64` keys, 183.0 MB with 255-byte keys and 15.7 MB for an ordered index
(measured peak 12.4 MB). An exact index's records of one key are linked, each to the one
before it, so a lookup looks at its own key's alone, from the newest back to where it is to
start; an ordered index's lookup looks at every record of the segment. The indexes are stale, and
their segment seals without index files, when they may not hold all its records:
it held records when the journal opened, a batch was taken back, the log was read
again, compacted, rewritten or cut (`truncateAfter`), or the active segment is one a
cut left there and the indexes never saw its first records. A key past
255 bytes is refused before its record is written. Index files are written under
a temporary name and renamed into place with no sync (`Log.writeCache`): a crash
costs a rebuild, never a wrong answer.

`Index.parse` is the one reader, of untrusted bytes: the checksum, the segment and
index named, the parts filling the file exactly (every size and count checked as
read), keys in strict order each with at least one posting taken in turn, each
key's seqs rising, every seq at or after the segment's first and every offset
inside it, an ordered index's postings in order between its lowest and highest,
every exact key in its filter. What it refuses is no index. The tests hold a
round trip by key and by range against the entries given, refuse every shorter
file and every flipped bit, and fuzz the reader with any bytes and with good
files changed and their checksum made to hold again.

**Reads by key** (`readIndexed`, `readRange`; `journal/index/read.zig` and the
`Replay` in `journal.zig`) are a `Replay` that walks segment by segment from
where it stands, each segment chosen under the journal's lock and read without
it. The active segment's postings come from its indexes in memory, at most to the
last committed record. A sealed segment's summary (its filter, or its lowest and
highest key) is held in memory, keyed by the segment's first record and length,
under `Options.summary_memory`, one drawn at random dropped past it. (Reads ask
the segments in the same order each time, so the least recently used would be the
one asked for next, and past the limit no summary would be found held.) A
segment it rules out is passed over with no file opened. One it admits has its
index file read whole and parsed, and its postings past where the read stands
read in seq order (an ordered index's range is sorted from key order), each by a
seek of the walk's scan to its offset. A record found so must start at the
offset, carry the posting's seq, not be a stub, and give the asked key when its
event is decoded; one that does not marks the summary stale and the rest of the
segment is read whole, past the last record handed on. A segment with no index
file `parse` accepts, or with a stale mark, or the active one when its indexes
are stale, is read whole, each record's key computed from its event, and counted
per index. Where a read stands is its position's cursor: it has every record it
asks for up to there, and the position names the last record it read, which a
re-arm reads back first, as `replayAt` does. Reading again, compacting, cutting
or rewriting segments clears the summaries. The tests hold every read, from any
position and from where a read stopped, equal to a full replay filtered by its
key, over random appends, batches, reopens, cuts, compactions and index files
removed, cut short, flipped and swapped, and one index whose checksum holds while
its postings lie.

**Time ranges** (`replayBetween`, `seqAtOrBefore`) read the stream index's
times: `replayBetween(lo, hi)` starts at the lowest seq whose `at` reaches `lo`;
past it a segment whose times miss the window is left out unopened, one whose
times rose is left at its first record past `hi`, and in the rest the records
outside are stepped over. `seqAtOrBefore` skips a segment whose lowest `at` is
past the moment, and halves or walks the one that holds the answer.

**Building** (`buildIndexes`): a sealed segment lacks an index's file when the
summaries hold a stale mark for it, or hold nothing and its file is missing or
refused by `parse` (a file `parse` accepts has its summary kept, so the next
check opens nothing). The oldest such segment is chosen under the lock, read
without it (each record decoded, a stub passed over, its keys computed as an
append computes them, an exact key too long being no key), and its files written
under the lock, through `format.encode` as a seal does, so a built file and a
sealed one are the same bytes; a segment whose length changed or that went while
it was read is left for the next call. An index whose records, keys' bytes or
filter's bytes pass the header's 32-bit counts (`error.IndexTooLarge`) has no
file: `buildIndexes` notes it and goes on, and its segment is read whole. The
active segment seals early before its keys' bytes come that far. `indexStatus`
counts per index the sealed segments with and without a current file, by the summaries or else by each
file's header and name read into the stack (it allocates nothing; a file that
cannot be read is missing), the segments reads read whole, the files built, and
the early seals for `index_memory`.

## State that is checked in every build

- `Segment.count` is `span(base_seq, last_seq)` and a segment's last record is
  at most one before its first.
- `continuity.State.accept` refuses a header whose number is zero, above an
  `i64`, or outside its batch.
- `encode` refuses to write a record with such a number: it would be durable
  before anything read it back.
- `Log.stageLine` stops at a line with a newline in it. The newline is what ends a
  record, so one inside it would leave two lines, neither of them a record. strand
  escapes one in a string and writes one between the tokens of a `Raw` as a space, so
  none comes; the check is on the bytes that go to the file, and costs a pass over
  them.
- `Builder.wants` and the log's offsets use checked subtraction, so a record
  that moves backwards in its segment stops the program.

## One lock, and what it guards

Everything about a journal that changes once it is open sits in one `State`
(`journal.zig`) behind aegis's `BlockingGuarded`: the log and its segments, the
tail, the sinks and how far each has got, the newest sequence number, the
failed-write latch, the nudge count, the count of times the records were moved and
the buffers a record is written through. `BlockingGuarded` is an
`Io.Mutex` that owns its data: there is no way to the state but a guard, and a
guard is released explicitly with the `Io` it was taken with. What does not
change after open, the allocator and the `Options`, is read without it.

Because the state is only reachable through a guard, a helper that needs the lock
says so in its signature and cannot be called without one. A method that only
reads or changes state is a method of `State` (`feed`, `tailSince`, `clearTail`,
`dropTailBefore`, `unstage`); one that also needs the allocator or the options
takes the journal and the state (`fillTail`, `encode`, `writeGroup`, `deliver`).

### The wait

`waitPast` lets the lock go and takes it back, and it does so through aegis's
`Condition`:

```zig
const deadline = timeout.toDeadline(io);
while (values.atMost(guard.value().seq, cursor) and guard.value().nudges == nudged) {
    guard.wait(&self.changed, io, deadline) catch ...;
}
```

The deadline is taken once, before the loop: a wake that was for nothing does not
start the timeout again.

`wait` registers the waiter, releases the guard's lock, parks, and returns with the
lock held again on every path, a cancellation included. A borrow of the state does
not survive the call, which is why the loop reads `guard.value()` again after it.
An append or a nudge broadcasts under the lock, after it has published what the
reader is waiting for, so a reader that has checked and not yet parked cannot be
missed: it registers before it lets the lock go.

The condition looks for a pending cancellation before it parks and after it wakes,
and forwards a signal it was given if it is canceled;
`a reader stopped as a record arrives is stopped` runs three thousand rounds of
exactly that race against it. Its waiter registry is unlimited here (`changed` is
made with the largest limit): a waiter is a caller's stack frame, so the callers
bound it, and `waitPast` has no error to report a limit with.

`recover` and `unsubscribe` wait the same way on a second condition, `recovered`,
for a sink that another task is subscribing or recovering.

An append that nobody waits on costs the condition's own lock taken and released,
and no system call; the suite counts the `Io`'s futex calls through shakedown's
`FaultIo` to hold that.

### Appends that share a sync

A sync covers everything written before it, so appends waiting for one another have no
reason to make one each. An append puts its request, which lies on its own stack, in a queue
with a lock of its own (`journal/Turns.zig`). The first to come leads: it waits for the
journal's lock, takes all of the queue, places, encodes and stages each request in turn,
writes them, syncs once, publishes the records and lets the lock go. Then it tells each how
its own went, and the first of those that came meanwhile that it leads next. Those that wait
do so for that word and not for the journal's lock, so an answered one leaves at once, and
does not stand in the way of the next group. The appends that arrive during a sync therefore
share the next one. One that nobody waits beside costs an uncontended lock taken three times
and no call to the system, and there is no task, no delay and no option for it.

- **A caller is told its record is durable when it is.** An answer is given after the sync
  that covers it, never before.
- **Each request is judged as if it were alone.** It sees the records staged before it as
  written: `.expect` and a stream's version are held against those. One that is refused is
  taken back to where it began, and the others stand.
- **A sync or a write that fails is everybody's.** Every request with a record staged gets
  the error, none is published, and the journal latches as it does for one append. A
  request not staged yet is `PersistenceFailed`, as it would be a moment later.
- **On disk** they are the records of so many appends: those after the first carry `u`,
  since the one before was not durable as they were written, and no open can tell them from
  a `.group`. Each atomic batch is still whole or absent.
- A caller canceled before its request is taken withdraws it. Once taken it is answered,
  and the cancellation is handed on to the caller's next call.
- Sinks are fed by whoever leads, before the lock is let go, so a sink may run in another
  appender's task. It never runs in two at once.

### A sync every so many

`Sync.every` is the same mechanism with fewer syncs: a group is written and published, and
synced only if it brings what is not durable to a limit in `records` or `bytes`, or finds
the oldest of it older than `after`. Between two syncs it is `.on_segment`. An append says
in `Appended.durable` whether its record was durable as it returned (a `.deferred` one
counts like any other, or the bound would not hold), `Status.durable` is the
newest record that is, and `sync` makes all of them. `records = 100` therefore means that a
power cut takes at most 99 records whose appends returned, and never one that was told
otherwise.

Time passes with no append to look at it. `keepSynced` is the loop that does, run by the
caller in a task of its own until it is canceled: it sleeps until the oldest record not
durable has waited `after`, and syncs. chronicle starts no task, so without it `after` is
looked at by appends alone. The clock is read only where `after` is set; it is the
monotonic one, and nothing of it is written.

### What takes the lock for no state

`openedWith` and `Tailer.cursor` read values the lock does not protect (the options
are fixed at open; a tailer's committed cursor moves only under its own `commit`,
which holds the lock). They take it anyway: an observation of the journal waits its
turn and is canceled there like every other call, and the tests hold the lock to
prove that.

## A sink's place

`journal/subscriptions.zig` holds, for each sink, the last record it has and
whether it can be relied on, and does no I/O. A record goes to a sink only if it is
the next after the sink's own place, and the place moves only when the call
succeeded. So one sink's failure is its own: the others are handed the record, and
the append that made it returns, since the record is committed.

**An append feeds sinks from the tail and nowhere else.** One that failed is offered
its record again with the next append, for as long as the tail holds it; one the tail
does not reach back to waits for `recover`. What an append costs for a sink that is
behind is bounded by `tail_records` and `tail_bytes`, never by the history.

**A fold with a `resetFn` is void once a call to it failed.** It may have changed half
of itself, so nothing is handed to it until `recover` has it start again. That runs in
`recover` and not in the next append, which would hold the lock for the whole history,
and which may be hours away while the fold is read. A fold without one promises to be
as it was before the record it failed at.

**What is gone is an error.** A sink whose next record was compacted away is
`HistoryDropped`, at `subscribe` too, from `beginning` as from anywhere else. One that
had a record a `truncateAfter` cut is stale from the cut: its number will be another
record's. A stale sink does not hold a compaction back, or a broken fold would let the
log grow for ever.

**A long history is read without the lock.** `subscribe` and `recover` have the sinks
to themselves, on places of their own, and walk the files pass after pass while
appends go on: each pass is chosen under the lock and ends at the newest record
published then. Once at most 1024 records are left, or four passes were made, the rest
is handed on under the lock, in the hold that gives the sinks back, so the next append
follows the last record read. A pass that fails is an error only if the journal has
not moved its records since the pass was chosen (`State.moves`); if it has, the next
pass begins where that one got to. A cut made meanwhile is noted with the sink and
looked at before each pass and at the end. It is held against any sink that is past
it: a record read during the cut may be the one that was cut or the one that took its
number, and the walk cannot say which.

## A follower

`follow` is `replay` that goes on. Each pass is a walk bounded by the newest record
published, so bytes a failed write left are never read as records. Between passes it
keeps the last record's place, number and checksum: the place finds the next record
without a search, and where a compaction moved it, the number does. The checksum is
what tells a history that was cut and grown again: the record after the last one read
links back to it, or its segment's root does, and a compaction keeps both.

It reports removed records through `lost` and not as an error, because the reader goes
on. Once the record after its own has been removed as well, no link names its record,
and a cut before that is reported as records lost.

## Reading backwards

`replayBack` hands on the records before a number, newest first, and `readStreamBack` those
of one stream. A segment is read from its end in blocks by strand's `Tail`, one block held
at a time, so a reader that stops after ten records has read about ten records. Where the
walk begins inside a segment the index finds the place, with at most one index interval read
forwards. A whole walk reads the bytes `replay` reads, once each. Each segment is looked up
and opened under the lock when the walk comes to it, by the number of the record wanted, so
a compaction beside it moves nothing under it: an open file stays what it was, and the next
one is found where it is now. What has been dropped by then ends the walk.

**It proves what `replay` proves.** Going forwards a record is checked against the one
before it; going backwards the same link is held from the other end: the record's checksum
must be the `p` of the one read before it, its number one less. At the front of a
segment its first record must link to the header's `root`, and the next segment back must
end in the record that root names. The first link of all, between the record the walk starts
at and the one after it, is checked too where there is one after. A batch is checked when its
last record is met. Each line goes through the same parser, so a damaged record is the same
error from either side: `replay` and `replayBack` stop on the two sides of the same line.

A stream's walk takes its places from the stream indexes one segment at a time, newest
first, and each line is checked against its place as `readStream` does. It ends at the
stream's point, where `readStream` would begin.

## What was left out, and why

- **Queries over several indexes, or expressions over fields.** That is a query
  engine: an application intersects two reads, and full text is probe's.
- **An index over the whole journal** (a global B-tree or LSM). An index per
  segment is what compaction, cuts and rebuilds already work with; a global one
  would need durability and recovery of its own, and pruning by summaries keeps
  reads of selective keys close to it.
- **Unique constraints.** A journal records what happened; uniqueness is the
  application's, through an append's `.expect`.

- **Compressed sealed segments.** The proof is of lines as they were written, and
  an index names a place in the file.
- **Retention by itself.** An option that dropped segments at a rotation would drop
  history from inside an append, by a limit set in another place. `retain` is one line where
  the caller wants it.

- **`own.Owned` for an encoded record.** A `Built` record's arena moves from a
  local to the tail array, whose elements are moved by `removePrefix`, or is
  released after the write. Owned binds to an address and checks in Debug only; the
  `held` flag is the same discipline, and in every build.
- **`bounded.Limit`.** It takes a raw representation, where every limit here is
  already `Bytes` or `Records`.
- **`handle` and `err`.** No pool or slot map is kept, and errors are named Zig
  sets that carry no context beyond their name.
