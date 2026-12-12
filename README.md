# zipc

A ZIP archive reader and writer in one C11 file.
No libraries, no shelling out.

```
zipc -c [-0] [-D] [-Z] [-f ARCHIVE] PATH...   write an archive of PATH...
zipc -t|-T|-x [-v] [-f ARCHIVE] [-C DIR]
  -c  create; directories are recursed in sorted order
  -0  store, do not deflate; without it each member is deflated and falls
      back to stored when deflating made it bigger
  -D  write each member's sizes and CRC in a descriptor after its data
      rather than in its local header; read support is unconditional
  -Z  force the Zip64 shape on every member and on the end record
      whatever the sizes are; not yet available together with -D
  -t  list the central directory; -tv long-form
  -T  test: decompress every member and check its CRC-32, write nothing
  -x  extract into -C DIR, or the current directory
  -C  where -x writes; created if it is missing, one level as `unzip -d` is
  -f  archive file; '-' or omitted means stdin for -t/-T, stdout for -c
```

Exit status: 0 success, 1 a member was refused or skipped, 2 the archive is
not parseable or the command line is wrong, 3 a size or a member count
would need Zip64, which `-Z` does not lift.

## What does not work

- **Deflating, beyond greedy matching.** `-c` deflates, with a per-member
  fallback to stored and a per-member choice between RFC 1951's fixed code
  table and dynamic Huffman codes built from that member's own symbol
  counts, whichever of the two costs fewer bits. What is left is the match
  finder, which is greedy with no lazy evaluation, and one block per member
  however the file changes partway through. That costs output size and
  nothing else. Over the 210 KB of word soup the determinism fixture uses,
  zipc writes 35,125 bytes where `zip -9` writes 33,281 and `zip -1`
  48,317; with fixed codes only it was 45,149. Over the round-trip tree it
  is 1,632,889 bytes against `zip -9`'s 1,633,000 and `zipc -c0`'s
  6,360,532, where with fixed codes only it was 1,817,387.

  Those last two totals are 111 bytes apart and that is not a claim about
  the encoder. That tree is 5 MB of mixed binary and 300 KB of urandom,
  both of which neither archiver can do much with, and zipc deflates three
  of its members where `zip -9` deflates four. The one-member comparison is
  the one with anything in it: 5.5 per cent above `zip -9`, where the fixed
  codes cost 35 per cent.
- **Extracting.** `-x` works now, so this bullet is about what it will not
  do. A member already present in the destination is refused rather than
  overwritten: the leaf is created with `O_CREAT|O_EXCL`, so there is no
  `-o`, no prompt and no second extraction into the same tree. A symlink
  member is refused outright rather than created, which is a non-goal
  below. Nothing but the 0777 bits of a member's mode is restored, and
  nothing at all of its timestamps. Those bits were restored on files and
  not on directories for one commit, and the check listed `find -type f`,
  so it agreed about every row it had while `unzip` was putting 0700 on a
  directory member and zipc 0755. `-x` used to read the archive, extract
  nothing, and exit 0.
- **Zip64 on write is in**, which leaves this bullet about what no reader
  grades rather than about what is missing. `-Z` writes the shape for
  every member and both end records, and with `-D` as well the
  descriptor's two sizes are eight bytes each. What no reader here can
  grade is the twelve
  bytes inside one: `unzip -t` needs the sixteen bytes to be present, and
  measured with a descriptor holding `0xdeadbeef` and a size of 999, it is
  accepted by `unzip -t`, by `testzip()` and by `zipc -T`, because all
  three extract from the central directory. `funzip` is the one reader
  that has to use the descriptor and cannot: with bit 3 set it compares
  against the zero CRC in the local header and exits 4, and it refuses
  `zipfile`'s own data-descriptor archive in the same words.
  On the read side, data descriptors are also
  checked against an archive zipfile wrote through a non-seekable stream,
  and the Zip64 EOCD record and locator against one of 65536 empty members,
  which is one more than the 32-bit record can count. The Zip64 extra field
  in a central directory entry is forged for the same reason: no archiver
  writes one without 4 GB of data behind it. Three shapes, since the
  field's length is not fixed. With all three fields saturated, zipc,
  `unzip` and `zipfile` all read the real values out of it. With a size
  saturated and no field to correct it, the entry says a three-byte member
  is 4,294,967,295 bytes and zipc refuses it on the per-member cap, read
  off the directory before anything is decompressed; `unzip -t` accepts
  that archive and `zipfile` names the member bad. With room in the field
  for one of two saturated sizes, all three refuse: `unzip` calls the extra
  field corrupt and `zipfile` raises rather than naming a bad member.

  `-Z` is what grades our own writing of all that, since the forges above
  only grade our reading. Over the round-trip tree it saturates both size
  fields of all 37 local headers, all three fields of every directory
  entry with a 24-byte 0x0001 field behind them, the version-needed field
  at 4.5, and the 32-bit end record's counts and sizes, with the real
  numbers in a Zip64 end record a locator points at. `unzip -t` accepts
  it, `unzip` and `zipfile` extract it to a tree `diff -r` calls identical
  to the input, `zipinfo -v` names the 0x0001 subfield on all 37 members
  and its reading of the directory is diffed against ours, and the same
  holds with `-0` as well, where both saturated sizes are the same number.

  `-Z` with `-D` is the one shape with no field to check it against:
  nothing in a data descriptor says whether its sizes are four bytes or
  eight, so a reader has to have decided that from the entry being Zip64,
  and agreeing with ourselves would prove nothing. A third implementation
  writing the same shape is what settles it, and `zipfile` does, through a
  sink whose `seekable()` says no with `force_zip64` on every member, a
  combination no archiver here produces. Both reduce to the same two lines
  of flag bits, local extra length, version needed, descriptor length,
  signature and the local field's two sizes, the second line being the
  non-ASCII name where bit 11 is set as well. `zipc -T` also reads
  `zipfile`'s own such archive, which is the direction that would catch us
  reading our own convention back rather than the format's. Watched red
  with the descriptor written in the 4-byte form, and with the local
  0x0001 field carrying the real sizes while bit 3 is set: 3 each, the
  comparison against `zipfile` among them. Swapping the descriptor's two
  sizes survives, which is the divergence below arriving again: nothing
  reads the contents of a descriptor in either form.

  `zipinfo -v` is 8 bytes out about the gap, and only about the gap. It
  reports "an extra 16 bytes preceding this file" for a member that
  follows a 24-byte Zip64 descriptor, where the gap really is 24, and it
  says 16 for the 16-byte form too. `unzip -t` and `unzip` extracting are
  both right, because both find the next member through the central
  directory.
  Watched red five ways: the Zip64 end record not written (11), the
  locator not written (11), the directory field's offset and compressed
  size swapped (7), the local header's field left out (6), and the version
  left at 1.0 and 2.0 (1, which is the only assertion that can see it).
  The 32-bit record being saturated matters on its own: a reader that
  knows nothing of Zip64 then refuses the archive rather than believing
  65,535 entries, and the assertion that `-c` without `-Z` writes no
  Zip64 record at all is what stops this passing while `-Z` does nothing.

  Writing anything that would need Zip64 --
  a member or an archive over 4 GB, or more than 65534 members -- exits 3
  before a byte is written, rather than truncating a size field and
  producing an archive that decodes to the wrong length. `-Z` does not
  lift that: it writes the 64-bit fields, so the format could carry a 5 GB
  member, but no fixture here can hold one and an untested path writing a
  64-bit length is worse than a refusal.
- **Appending, updating, deleting, member selection, junking paths.** None
  of it. An archive is written once from a list of paths.
- **Overwriting on extract.** There is no `-o` and no prompt. The leaf is
  created with `O_CREAT|O_EXCL`, so a name already present in the
  destination is refused and a second extraction into the same tree refuses
  every member. A member whose DEFLATE stream is cut short is not written as
  a short file either: the decoder says so before anything reaches the disk,
  so the member is absent and the rest of the archive is complete, where
  `unzip` writes the 65536 bytes it managed to inflate of a member declaring
  200000 and reports the failure afterwards. An archive holding the same name twice is refused on the
  second one for the same reason: neither oracle objects to such an archive
  (`unzip -t` exits 0, `testzip()` returns None, and `zipc -T` exits 0,
  because both members decompress and both CRCs are right), but `unzip -o`
  keeps the second member's bytes where zipc keeps the first and says it
  refused. Both answers are defensible; only one of them says it chose.
- **Member order is ours, not an oracle's.** Each directory's entries are
  sorted and then recursed into, so two runs over the same tree give
  byte-identical archives. Info-ZIP cannot confirm that choice: `zip -r`
  writes files before subdirectories, in neither sorted nor readdir order.
  That order is byte order on the whole path with `/` compared below every
  other character, which is not the same as a plain byte sort:
  `w/a/b/c/deep.txt` comes before `w/a..b/..x` because the writer is inside
  `w/a` when it reaches either, while a plain sort puts `a..b` first. The
  suite compared against a plain sort until the corpus gained a name that
  could tell the two apart, and it now requires the corpus to hold one.
- **Timestamps on extract.** A member's DOS date and time is read, listed
  and diffed against `zipinfo`, and `-x` does not put it back on the file it
  writes. `unzip` does, so the two trees differ in mtime and `diff -r` does
  not look at mtime, which is why this is written down here rather than
  caught by a check.
- **One block per member**, so a 5 MB file is one DEFLATE block rather
  than the 32 KB blocks `zip` emits. Nothing in the format objects and both
  oracles read it; it means the whole member is in memory anyway, which it
  already was.

## The oracle

Nothing here is graded against zipc's own reader. An archive zipc writes
that only zipc can read proves one program agrees with itself.

Reading, over archives written by Info-ZIP's `zip` at every compression
level and by Python's `zipfile`:

- `unzip -t`: against `zipc -T`, member by member, CRC by CRC.
- `unzip` extracting: against `zipc -x`, by `diff -r` over two destinations,
  for `zip -0`, `zip -1`, `zip -9`, `zipfile` stored, `zipfile` deflated,
  `zipfile`'s data-descriptor archive and zipc's own. The file count is
  asserted against a literal beside each archive and against `unzip -Z1`'s
  in one assertion, because a `diff -r` of two empty directories is clean.
- `zipinfo -v`: against `zipc -tv`, and that is why the long form prints
  method, sizes, ratio, CRC-32, DOS date/time and local-header offset in a
  diffable layout.
- Python's `zipfile`: a second independent implementation, in case
  `zipc` and Info-ZIP were wrong in the same direction. All three of its
  writer's modes are read: stored, deflated and the non-seekable
  data-descriptor path, plus `force_zip64=True`, which saturates both
  sizes in each local header and puts the real ones in a 0x0001 extra
  field over members of six and seven bytes. That last one had been in
  `t/oracle.py` since it was written and nothing called it: the forge
  roster check covers the `craft_` functions and says nothing about the
  writer's modes.
- `funzip`, which is a third Info-ZIP binary and the only reader here that
  has to use a data descriptor rather than the central directory.

Writing, over `t/oracle.py`'s round-trip tree -- a 5 MB file, a 1.6 MB file
that compresses to almost nothing, 300 KB of urandom that does not compress
at all, a file holding every byte value, an empty file, an empty directory,
a 200-character path, a name with a space and a name with a diaeresis:

- `unzip -t` accepts the archive, and `unzip` extracts it to a tree
  `diff -r` says is identical to the one that went in.
- `zipfile.testzip()` returns None, `extractall()` gives an identical tree
  as well, and `read()` is compared against the file on disk member by
  member.
- Every name, CRC-32 and uncompressed size in our central directory is
  diffed against the one Info-ZIP's own `zip -0 -X -r` computes for the
  same tree. The CRC in our directory is therefore checked against a
  number Info-ZIP computed, not one our own reader agrees with.

The write corpus is deflated as well as stored, which is the one direction
where an oracle has to accept bytes zipc invented rather than agree about
bytes a third program wrote: `unzip -t`, `unzip` extracting, `testzip()`
and `read()` all run over the deflated archive too, and the methods are
counted off `zipfile`'s reading of them so that a deflater which never ran
and a fallback which never fired are both red.

No oracle can grade the encoder's *choices*, only its output's legality, so
that half rests on the output being a function of the input and on a digest
written down here. Over a 210 KB fixture of words drawn by a linear
congruential generator with a fixed seed, the member's compressed bytes are
`ecf8abc1...` and 35,125 of them; with the match-finder chain walked 8 deep
instead of 128 the same file comes out 44,009 bytes with a different
digest, and `unzip`, `zipinfo` and `zipfile` accept both without a word.
That assertion and the size beside it are the only two in the suite that go
red for it, measured. The literal therefore has to be edited by hand
whenever the encoder is deliberately changed, which is what makes it worth
having: `derx`'s determinism check compared two fuzzer logs, and the logs
differ on the line that echoes the seed, so it passed while `--seed` was
unwired.

The deflater is deterministic by construction and not by a flag: one
thread, one chain walked in one order, the first longest match wins, and
the hash heads are cleared between members. `gitobj` had the other end of
this problem, where git's own delta search is threaded and the same pack
came out 76 entries one run and 75 the next. Clearing the heads turns out
not to be observable, which is written down in the suite beside the
assertion rather than left as a fixture that looked like it would work: a
stale head holds a position index, and an index is only used after the
distance has been checked against the window and the bytes at it compared,
and it indexes the current member's own buffer where it is a candidate the
fresh chain already holds. Deleting the reset leaves the digest where it
was, with the small member first and with it last.

`make test`: **677 passed, 0 failed**, and then `make overread`, `make
ubsan` and `make oom`, which are below. `make test-asan` rebuilds the same suite under ASan
and UBSan and must also be green: 677 there too, in 92 seconds, with nothing
on stderr. That run is the one the DEFLATE sweep made worth repeating, since
it walks the decoder's error paths rather than only its successful ones.

`make ubsan` is three runs of one plant, a shift by a negative amount in
`main`. UBSan reports and then continues by default, so a finding can reach
stderr while the program exits with the status it was going to exit with
anyway and a harness comparing stdout and exit status stays green. `tarx`
printed "shift exponent is negative" while reporting 283 passed and 0
failed, for exactly that reason. `exitcode=86` alone does nothing, since the
code is only used if UBSan halts.

- plant, `halt_on_error=1`: exit 86
- plant, the flag unset: exit 2, the finding on stderr and unheard
- no plant, `halt_on_error=1`: exit 2, nothing on stderr

The second run is what makes the first mean something: both end in the exit
status `-tf /dev/null` was going to produce, so the only difference the flag
makes is the 86. zipc's `SANOPT` has had `halt_on_error=1` since the
sanitiser build went in, so this target records a gap that was already
closed rather than one it found; the target is here because nothing had ever
watched it be load-bearing. Watched red by taking the flag out of `SANOPT`:
the plant then exits 2 with the finding printed and the target says so.

What the suite itself does with a halt was then measured rather than
inferred from that exit status. The same plant, built under
`-fsanitize=address,undefined`, with the whole file run against it twice:

- `halt_on_error=1`: **152 passed, 320 failed**
- the flag unset: **467 passed, 5 failed**

So the flag is worth 315 assertions. The five that fail without it are not
the sanitiser being noticed: every one of them reads stderr as text, and the
UBSan line is on stderr. Two compare a run's stderr against the empty
string, one compares a refusal's message, and two read the first two lines
of the usage text, which the finding now sits above. A plant anywhere the
suite does not read stderr would have left all 472 green, which is what
happened to `tarx`.

That count is the sum of two different claims, so the suite prints the
second one beside it. The whole file runs again with a stand-in in zipc's
place, a shell script that prints nothing and exits 0, and **262 of the 674
assertions pass against it**. Those 262 are not reading zipc:

- 120 name an oracle, a forge or `zipc.c` in their own description, and are
  facts about those rather than about the binary. `unzip -t` accepting an
  archive `zip` wrote, `zipfile` refusing the commented archive, the forge
  having built the tree it was asked for, how many distinct diagnostics the
  source holds. Several are the known divergences below, which are
  assertions that an oracle gets something wrong. (Counted by that word
  appearing in the assertion's name, which is a mechanical rule and not a
  judgement about each one.)

  All three numbers are asserted in the suite against literals now, and the
  rule is the two greps that produce them rather than this prose. They had
  been 100, 114 and 6 beside a headline of 247, which is 27 short, and the
  only thing that could have noticed was a reader adding them up.
- 136 pass because doing nothing is indistinguishable from the right
  answer: `-c` exiting 0 and saying nothing, `-t` exiting 0, `-x` exiting 0 over
  each of the seven archives in section 8, the canary outside the
  destination going untouched, the DEFLATE sweep's "every run exits 0 or 1",
  "every deflated member is one final block of type 1 or 2" over two
  archives that are not there.
  Each is paired with an assertion that does read zipc, and that is the one
  which goes red: the sweep's pair is the count of how many it accepted,
  which is 3 against zipc and 882 against the stand-in.
- 6 are the harness checking itself, including the assertion count.

The number is pinned to a literal and goes up when an assertion stops
reading zipc, which is the thing worth being told about. It went 88 to 101
with the extraction section, and the fourteenth of those was a defect
rather than an exit status: the member count the extraction diff is guarded
by came from `unzip -Z1` over an archive zipc had written, so with no
archive there both sides were 0 and the comparison beside it was a `diff
-r` of two empty directories. `sqlr` counted 52
of its 194 "agreements with SQLite" without ever invoking the program under
test; they were preconditions on the oracle, and nothing said so.

All 50 forges `t/oracle.py` offers are invoked by the suite, and that is
checked rather than counted by hand: each is called through a wrapper that
records the tag, and the set is diffed at the end against the set the forge
module lists. Four of them had sat uncalled for weeks -- `crc-bad`,
`bomb-declared`, `bomb-lying` and the round-trip tree -- and each time this
README or `PLAN.md` described the property they exist to check as covered.
The comparison is made at run time and not by grepping this file, because a
list read out of the harness agrees with the harness whether or not the call
ran. Watched red by adding a forge and calling it from nowhere.

13 mutations were planted in the write side when it stored and did not
deflate, and all 13 turned the suite red: a zeroed CRC, a directory member without its trailing slash, an EOCD
count one short, bit 11 never set and always set, a local-header offset
off by one, the pre-1980 clamp removed, a short name length, the sort
removed, empty members dropped, a central-directory size that disagrees
with the local header, the unsafe-name check removed, and the symlink
refusal removed. The sort was the one that needed a new assertion written
for it: readdir order is stable within a run, so the "same tree twice gives
identical bytes" check could not see it.

The deflater and `-D` have not had a sweep of that kind. What they have is
one plant each, watched going red and written down beside the work: the
Huffman code written LSB-first instead of MSB-first (10 red, every one of
them an oracle reading the archive), the per-member fallback forced on for
every member (3 red), the chain depth changed from 128 to 8, which only the
pinned digest and the size beside it can see, the descriptor left out while
bit 3 stays set (13 red, `unzip -t` among them) and bit 3 left out of the
central directory so only the local header carries it (5 red).

UBSan found `qsort(NULL, 0, ...)` on the empty directory, which the -O2
build sorts without complaint. ASan is still able to see a read past the
end of the archive: moving the backwards EOCD scan 21 bytes past where it
belongs turns 52 assertions red with a heap-buffer-overflow, which is only
true because `slurp()` reallocs the buffer down to the archive length (see
below). Moving it 3 bytes survives, and is equivalent: the record is 22
bytes long, so a scan starting that far in still reads only inside the
file.

That realloc did not travel, and the file has six of these buffers. `-T`
decompresses every member into one and `-c` reads each file being archived
into another, both grown by `bneed()`, which rounds the capacity up to the
next power of two from 64 KiB. So a 4000-byte member sat in 64 KiB of
allocation and a read one byte past its data was tens of kilobytes inside a
live block.

`make overread` measures it rather than arguing about it: one source, three
builds, two runs each, a planted read at `o.p[o.n]` on the read side and at
`data.p[data.n]` on the write side.

- buffers rounded up to 64 KiB: no diagnostic, exit 0, both cases
- buffers sized to the data: `heap-buffer-overflow ... READ of size 1`,
  exit 86, both cases
- no plant, buffers sized: tests the archive and writes the archive clean,
  exit 0

The third build is why the second one means anything. Nothing in the suite
could see the difference: `make test` printed the same count both ways,
which is what the sanitizer being blind means. Nothing in zipc reads past
either length today, so this was a blind spot rather than a live bug; `-x`
is the code that will read out of the decompression buffer, and it can now
be written under a sanitizer that can see the end of it.

The other three buffers, the deflate stream a member is compressed into,
the archive being assembled and its central
directory, are trimmed on the same reasoning and have no planted read
against them. They hold bytes zipc produced rather than bytes somebody else
chose, which makes them the least interesting of the five, and this says so
rather than implying all five were measured.

There is a sixth, and it is the one no `realloc` reaches. `Huf.sym` is 288
entries because that is the largest a literal/length table gets, while a
distance table has 32 symbols in it and the code length table 19, so for
those two the array is eight to fifteen times bigger than its contents. A
read one past the last symbol stays inside the same object, which is the
same rule as the three above applied to a fixed member rather than to a
rounded-up buffer: `httpd` found the identical case in a `char in[8192]`
inside a `struct conn`. `ZIPC_HUF_EXACT` gives the table its own allocation
of exactly the symbols in it, which is `jsonc`'s answer, and `make
overread` runs a read at `sym[nsym]` under both:

- the 288-entry array: no diagnostic, exit 0
- `ZIPC_HUF_EXACT`: `heap-buffer-overflow`, exit 86
- no plant, exactly sized: decodes the archive to the same `-Tv` output the
  default build produces, exit 0

The plant fires only for a table that does not fill the array, and that was
measured the other way round first: with `nsym` at 288 the read is one past
the end of the object and ASan reports a `global-buffer-overflow` on
`fixlit` with the fixed array still in place. So the blind spot is the
array being bigger than its contents, not where the array lives. Nothing in
zipc reads past a Huffman table today either, so this is a blind spot and
not a live bug, and with the sizing reverted the target says the read is
invisible both ways, which is how it was watched going red.

### The deflater's bounds, swept the same way

Eleven more constant bounds arrived with the deflater, so the sweep was run
again over those, one deletion at a time, the whole suite each time. Four
turn the `-O2` suite red on their own: the 32,768-byte window (13 red), the
cap of 6 on code-length symbol 16 (17), the cap of 138 on symbol 18 (4),
and the depth limit's retry loop, which is reached by the code-length
alphabet needing 8 of its 7 bits over the write corpus. The two block-type
arms and the three dynamic-header fields are in the commit that added them.

Seven survived, and the question `cc`'s own sweep ended on is the one that
matters for a survivor: not whether this program reaches the bound, but
whether a different program could. Two could, and both have a fixture now.

A member in which the matcher finds nothing at all reaches the floor of 1
under HDIST, because that field counts distance codes minus one and has no
way to say zero. The fixture is a de Bruijn sequence of order 3 over
sixteen symbols: every three-byte window appears exactly once, so there is
no match to find, and sixteen roughly equal symbol counts make the dynamic
code four bits against the fixed code's eight, so the block comes out
dynamic rather than falling back to stored. Without the floor the field
says 0, which the 5 bits carry as 31, and all three readers refuse:
`unzip` says "invalid compressed data to inflate", `zipfile` raises "too
many length or distance symbols", and zipc calls the code-length tree
over-subscribed. With the fixture in place that deletion is 5 red; without
it, it was 0.

The same sequence with three bytes from its middle appended has exactly one
match, so exactly one distance code, which reaches the pair of codes forced
for a one-symbol alphabet. Without that line the distance tree holds one
code of length 1, which is an incomplete tree. `unzip` 6.00, zlib through
`zipfile` and zipc's own decoder all pad an incomplete table and accept it,
so what the line buys is a reader that does not, and the written bytes
differ. `t/oracle.py dynhdr` decodes the block header and counts the
nonzero distance code lengths, which is 2 with the line and 1 without, and
that assertion is the only thing in the suite that can say it is still
being done: deleting the line is 1 red, and it is that one.

Two are over-reads that `-O2` cannot see and the sanitiser can. Deleting
`if (i + k + DMIN > n)` from the loop that inserts the positions inside a
match reads up to two bytes past the member, and so does lowering the
three-byte minimum before the hash; both leave the `-O2` suite at 635
passed, 0 failed, and under `make test-asan` they are 578 and 584 passed
with a heap-buffer-overflow in `dhash`. The de Bruijn fixtures are what
makes the second one reachable at all: it needs a member whose last byte is
coded as a literal, and a member that ends inside a match never hashes the
final position.

Three are redundant, which is a result and not a gap:

- the requirement that a hash chain link decrease. The window check
  already refuses a stale link, since a position from an earlier member
  gives a distance that underflows past 32,768, and `DCHAIN` bounds the
  walk, so nothing observable moves.
- the floor of 257 under HLIT, which is provably redundant. The trim walks
  down while the entry is zero, and the entry for 256 is the end-of-block
  symbol that every block uses, so it stops at 257 whatever the floor says.
- the floor of 4 under HCLEN, which is neither reached nor proven
  unreachable. It would need code-length symbols 16, 17, 18 and 0 all
  unused, which means a member using every literal/length and every
  distance code with no run of three equal code lengths anywhere. No
  fixture was found for it.

### One bound the suite cannot see without the sanitiser

Every constant bound in `zipc.c` was deleted, one at a time, and the whole
suite run against each: eight of them, measured rather than read. `vtparse`
had found a guard that could not be observed at all, a 16-bit mask with a
16-parameter maximum, so the bit it declined to set was `1u << 16`, which
is zero.

Seven of the eight turn the `-O2` suite red. The eighth,
`if (left < 0) return -1` in the middle of `hbuild`'s Kraft loop, leaves it
at **597 passed, 0 failed**, and the reason is worth more than the result.
`hbuild` ends in `return left` and every caller tests `< 0`, so the early
exit is redundant for *detecting* an over-subscribed Huffman tree. What it
actually prevents is the next iteration evaluating `left <<= 1` on a
negative int, which is undefined behaviour; at `-O2` that shift keeps
doubling the negative value, so the refusal still arrives by accident.
Under `make test-asan` it halts, found by flipping the fourth byte of a
dynamic-Huffman stream:

    zipc.c:331: runtime error: left shift of negative value -2
       #0 hbuild zipc.c:331

`make test-asan` with that line deleted is 578 passed and 3 failed: 11 of
the 882 archives in the DEFLATE sweep halt at 86, and all three
"over-subscribed ... tree" messages leave the diagnostic count. So the
sanitiser build has a specific thing it is the only witness to, rather than
a general reason to exist. `dist-before-start`, a read before the start of
the output buffer, is the near miss: at `-O2` the only assertions that move
are two message counts, and the sanitiser turns it into 40 halts.

## Where the oracles are wrong

An archive comment holding the four bytes `PK\x05\x06` is the one place the
three readers disagree, and `zip -z` writes it, so this is not a forgery.

Info-ZIP's `unzip` takes the last occurrence of the signature that has 22
bytes of file after it and believes the record there, without checking that
its comment-length field accounts for the rest of the file. Put the decoy
near the end of the comment and unzip skips it and reads the archive
correctly, which zipc matches member for member. Move it further from the
end and `unzip -t` exits 3 on an archive Info-ZIP's own `zip` produced.

Python's `zipfile` fails earlier. `_EndRecData` calls `rfind`, gets one
candidate, finds fewer than 22 bytes of record there and returns None rather
than continuing the scan, so it refuses even the near-end archive that unzip
reads.

zipc requires the comment length to account for exactly the bytes that
follow the record, and the directory offset to land on a central directory
header. The suite asserts both divergences rather than skipping them, so if
either tool is fixed the suite says so instead of quietly agreeing. An
attacker who controls the whole comment can still build a decoy that passes
both filters and carries a second complete central directory; the file then
has two readings, and zipc takes the last one in the file, which is
Info-ZIP's choice.

The DEFLATE decoder is the one from `inflate`, a sibling in this collection,
vendored, not linked.

## What it writes

- local file headers, member data, the central directory and the EOCD
- method 0 (STORE) and method 8 (DEFLATE), the second as one fixed-Huffman
  block per member with greedy matches out of a hash chain, falling back to
  stored for any member the deflater did not make smaller
- the CRC-32 and both sizes in every header, or, under `-D`, three zeros in
  the local header and the real values in a descriptor after the data
- the version needed to extract, per member: 2.0 for a deflated one and
  1.0 for a stored one, which is what `zip` writes member by member over
  the same tree and is asserted on its archives as well as on ours
- the mtime as a DOS date and time, clamped at both ends: a pre-1980 mtime
  is written as 1980-01-01 rather than wrapped into the 2060s
- general-purpose bit 11 on a member name that is valid UTF-8 and not
  ASCII. This is not optional on the write side even though PLAN.md lists
  Unicode path flags as a non-goal: without it `zipfile` decodes the name
  as cp437 and extracts a file called something else, so the round trip
  produces a different tree.
- an external attributes field holding the st_mode, with "made by Unix 3.0"
  so that unzip believes it

An absolute path, a path with a `..` component, a symbolic link and
anything that is not a regular file or directory are refused with a
`REFUSING` line and exit 1, and do not appear in the archive. Invariant 2
in `PLAN.md` is about extraction, but an archive full of names that climb
out of the destination is not one this tool is going to produce either.
`zip` strips the leading slash and warns; that leaves the caller with an
archive whose contents are not what they asked for.

## Where the oracles disagree about what we wrote

A member name that is not valid UTF-8 -- a Latin-1 filename, which the
filesystem will happily hold -- is stored as the bytes it is, with bit 11
clear, because the format says a name is bytes. `unzip` writes those bytes
back out and `diff -r` is clean. `zipfile` cannot: an unflagged name is
decoded as cp437, so Python's idea of the name differs from what is in the
file, and it extracts to a different filename. The suite asserts that
divergence in both directions rather than avoiding the case.

Neither `unzip -t` nor `zipfile.testzip()` compares a member's declared
uncompressed size against what comes out of it. A member declaring 3 GB and
inflating to sixteen bytes is accepted by both, with a correct CRC, so no
oracle backs the declared-size caps: zipc refuses it on its own authority at
1 GB per member and 2 GB over the archive, before anything is decompressed.

No oracle backs the expansion-ratio cap either. `unzip -t` inflates all 64
MiB of a member that is nothing but zeros and says it is fine, and so does
`zipfile.testzip()`. zipc refuses it at 50:1, but only for a member
declaring more than 8 MiB, and the floor is the part that makes the rule
honest rather than a loophole in it. Measured on this suite's own fixtures,
the 64 MiB of zeros deflates 1029:1 at level 6 but only 229:1 at level 1,
while `d/squishy.txt` is real text and goes 376:1 and the write corpus's
megabyte of repeating text goes 287:1.

The bomb's worst case is below two honest files', so no single ratio
separates them and only the size floor does. With the floor set to 0, ten
assertions go red, six of them over archives `zip` and `zipfile` wrote. The
suite also keeps 4 MiB of the same zeros as a member that must be accepted,
so the rule cannot drift into "refuse anything that compresses well". What
the cap costs: an honest 10 MB file that compresses better than 50:1 is
refused, and the numbers are fixed rather than options.

Those three fixtures are 1029:1, 376:1 and a member under the floor, so for
a long time they pinned the cap's direction and not its value. Measured,
with `RATIO_CAP` changed from 50 to 2 and nothing else touched: 381 passed,
0 failed, which was the whole suite at that commit. A 2:1 cap refuses any
member over 8 MiB that does not halve, which is most real data, and all 381
assertions passed anyway. There are now two
members above the floor, 16 MiB each, urandom and zeros mixed to aim either
side of the cap and landing at 44:1 and 54:1, with the sizes the forge
achieved printed and asserted rather than assumed. The first must be
accepted and the second refused, which pins the cap to the range 44..54. A
setting of 48 or 52 is still invisible, and saying so is cheaper than two
more 16 MiB fixtures for a number that is a judgement to within a few per
cent. At 2:1 four assertions go red, at 100:1 three.

The same question asked of the two declared-size caps comes out differently,
and it is worth writing down rather than leaving as a number nobody has
checked. The per-member cap is pinned between 200 MiB and 3 GiB: below that
the twenty 200 MiB members of `bomb-total` trip the per-member cap instead
of the whole-archive one and the assertion naming the message goes red,
above it `bomb-declared`'s 3 GiB is accepted. The whole-archive cap is
pinned only from below, at the 64 MiB of `bomb-ratio`, which must reach the
ratio check rather than being refused on the total first. Measured, with
`TOTAL_CAP` set from 2 GiB to 65 MiB and nothing else touched: 397 passed, 0
failed, the whole suite as it stood at that commit. Closing that would need an archive declaring just under 2 GiB that
has to be ACCEPTED, and to clear the ratio check on the way it would need
about 40 MB of real compressed data in it. No fixture that size is going
into this repository, so the gap is stated instead.

Info-ZIP's `unzip -t` does not compare the central directory's compressed
size against the local file header's. An archive whose directory says
`csize+1` while the data and the local header are correct is accepted by
`unzip -t` and by `zipfile`, and refused by `zipc -T`. That is invariant 1:
zipc extracts using the directory, so a directory that disagrees with the
member is a refusal and not a warning.

Both disagreement fixtures are run through `-x` as well, which is the mode
the invariant is about: nothing is written for either. `unzip` warns about
the size one and extracts the member with exit 1, and on the name one says
it is "continuing with the central filename version" and exits 0, which is
the same choice zipc makes about which header to believe. It writes the
file afterwards; zipc does not. With the disagreement check deleted, 6
assertions go red and one of them is the extraction.

## What it refuses to read

`-T` runs every name in the central directory through the same rule `-c`
applies to a path, before the local header is read and before directory
members are skipped. So
`../escape`, `a/b/../../../escape`, `/escape`, `..\..\escape`,
`a/..\../escape`, `C:\escape` and `..` are each exit 1 with a `REFUSING`
line naming the reason. A backslash component and a drive letter are in the
rule because an archive gets carried between extractors: `..\..\escape` is
one legal filename here and three components climbing out on Windows. A
backslash that does not escape, `weird\name.txt`, is accepted and tested,
which is what stops the rule becoming "refuse every backslash".

The drive rule bites a single letter and a colon whether or not a backslash
follows, so `a:b.txt` is refused too. That is deliberate and it costs
something: `a:b.txt` is one legal filename here, and on Windows it is
`b.txt` on drive A, wherever that drive happens to be sitting, which is
outside the destination as surely as `..` is. `unzip` on Unix extracts it
verbatim, so the divergence is asserted in both directions. Colons that are
not in drive position are accepted and tested, `12:30.log` and `ab:cd.txt`,
and `unzip` extracts those under their own names: without them the rule
could be "refuse every colon", and with it widened that way, measured, the
suite before this was **240 passed, 0 failed**.

Six names that contain `..` and escape nothing are accepted and tested as
well: `a..b`, `..x`, `x..`, `...`, `..a/b` and `a/..b/c`. `unzip` extracts
all six under their own names, so Info-ZIP is the authority for calling
them safe rather than our own reading of the rule. They are here because
the rest of this section only ever proves zipc refuses, and a sweep with no
accept direction cannot tell a rule that refuses the right names from one
that refuses too many. The loose version of this rule is one word away, a
component that contains `..` rather than one that is `..`, and it was
measured before the assertions were written: **215 passed, 0 failed with
all six refused**. `tarx` had the same gap and the same loosening left its
fifteen hostile archives green while it refused `a..b`, `..x`, `x..` and
`...`, all of which GNU tar extracts.

An embedded NUL and an empty name are exit 2 rather than exit 1, because
the directory entry is rejected before there is a member to skip: a
length-counted name field holding a NUL is two names, and which one a reader
believes depends on where it stops.

`-t` lists all of them. Refusing to list a hostile archive helps nobody,
and the listing is what a caller uses to decide.

No oracle backs any of this. `unzip -t` exits 0 on all twelve of the
hostile archives, names included, because it checks CRCs and never looks at
a name. `unzip` extracting them writes nothing outside the destination,
which is the half that matters, but it gets there by rewriting the name:
`../escape` arrives as `escape`, `a/b/../../../escape` as `a/b/escape`,
`..` as `__`, and `/escape` as `escape` with exit 1. Silent sanitisation is
the behaviour invariant 1 rules out here, since the file written then has a
different name from the one the listing showed.

All eighteen forged archives are covered now, under -T and under -x: the
thirteen hostile ones are extracted into a fresh destination whose parent is
counted, and the five safe ones are extracted by zipc and by unzip and the
two trees diffed, which is the direction that catches a rule refusing too
much. With unsafe_name widened to refuse every backslash and every colon,
12 assertions go red and 6 of them are that leg. `symlink` and `symlink-dir`,
the two-member attack where a symlink out of the destination is followed by
a member written through it, have perfectly safe names, so no name rule can
reach either: both are refused on the member's mode instead, which is the
bullet below. What is left of invariant 2 is a symlink already sitting in
the destination, and that is closed now too: a symlink planted at a
component of a member's path, and at the leaf, is refused in both cases and
nothing is written through it.

Info-ZIP is no oracle for that one. `unzip` 6.00 follows a symlink standing
at a path component and writes every member through it, into a directory
beside the destination, exit 0 and no diagnostic. It refuses such a
component only when the link points at a file, where the descent fails with
ENOTDIR for reasons that have nothing to do with symlinks. At the leaf it is
safe, by unlinking the name before it creates it, so the link is replaced
rather than followed.

## The window between deciding a component is safe and the last write to it

There is none, and what establishes that is a syscall trace rather than a
reading of the code. A directory member's mode is applied after every file
has been written, since a mode with no write bit in it would otherwise stop
the members inside being created, so the last operation on a component
happens long after the descent that decided it was safe. `tarx` found GNU
tar's defect in exactly that gap: fed an archive through a pipe, the harness
decides when a member's data arrives, so a directory can be swapped for a
symlink while tar is blocked on bytes, and the deferred `chmod` at the end
follows it. Measured there, a directory outside the destination went from
0777 to the archive's 0700, exit 0, no diagnostic.

An extraction of a two-level archive with a 0700 directory member makes
sixteen syscalls that take a name. Two of them are paths: the archive, and
the destination. Every other one is relative to a descriptor:

```
openat(AT_FDCWD, "st/b.zip", O_RDONLY)
mkdir("st/d", 0777)
openat(AT_FDCWD, "st/d", O_RDONLY|O_DIRECTORY)
mkdirat(4, "s", 0777)
openat(4, "s", O_RDONLY|O_NOFOLLOW|O_DIRECTORY)
mkdirat(5, "deep", 0777)
openat(5, "deep", O_RDONLY|O_NOFOLLOW|O_DIRECTORY)
openat(4, "x.txt", O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW, 0644)
mkdirat(4, "s", 0777)                              <- the deferred pass
openat(4, "s", O_RDONLY|O_NOFOLLOW|O_DIRECTORY)       starts again from
fchmod(5, 0700)                                       the destination fd
mkdirat(4, "s", 0777)
openat(4, "s", O_RDONLY|O_NOFOLLOW|O_DIRECTORY)
mkdirat(5, "deep", 0777)
openat(5, "deep", O_RDONLY|O_NOFOLLOW|O_DIRECTORY)
fchmod(4, 0755)
```

The deferred pass does not remember the descriptor from the first pass and
does not resolve a path either: it descends again, under `O_NOFOLLOW` each
time, and the mode goes on with `fchmod` on the descriptor it arrived at. So
a swap of a component for a symlink is refused if it happens before the
descent and does nothing if it happens after, because `fchmod` names an
inode and not a name. The destination's own `openat` carries no
`O_NOFOLLOW`, deliberately: `-C DIR` is the caller's choice and may be a
symlink.

The pipe that opened tar's window does not open one here, for a reason that
is already checked rather than argued: the whole archive is read before
anything is written, so the truncation sweep's 969 cuts are each an
extraction that writes nothing at all. A member is written only once the
central directory and the member's own bytes are both in memory.

Section 8e plants the symlink where a directory member's own path lands and
checks the mode of the directory outside. With `O_NOFOLLOW` dropped from the
descent, measured: 14 assertions go red and that directory outside the
destination goes from 0777 to 0700, which is tar's defect reproduced in zipc
as a plant. With the `fchmod` replaced by an `fchmodat` on the member's
name, 2 assertions go red and both are greps over `zipc.c`: every
behavioural assertion in the suite passes, because telling an `fchmodat` by
name from an `fchmod` on a descriptor needs a rename inside a window a few
microseconds wide. That is why the fd-versus-name property is guarded by a
grep and measured by the trace above, and the README says so rather than
implying a check covers it.

## What it refuses, deliberately

Each of these is a refusal, not a best effort, because a wrong answer
about an archive is worse than no answer:

- Encryption. Neither the traditional PKWARE cipher nor AES. An encrypted
  member (general-purpose bit 0) is refused, not extracted as garbage.
- Methods other than 0 and 8. No bzip2, LZMA, XZ, Zstandard, Deflate64,
  Shrink/Reduce/Implode.
- Symlink members, on both sides. `-c` refuses one by its `st_mode`, and
  `-T` refuses one by the mode in the top 16 bits of `external_attr`, each
  with a `REFUSING` line and exit 1. The rule is gated on the host byte in
  `version_made_by`: those bits are a `st_mode` only for a Unix-made
  entry, and `unzip` reads them the same way, so the same bits under a DOS
  host byte are accepted and `unzip` extracts that member as an ordinary
  file. Refusing on the bits alone would refuse an archive for a
  coincidence, and the suite has that case as `symlink-dos`.

  `unzip -t` accepts all of them, since testing a member never follows a
  target, so this is an asserted divergence. `unzip` extracting the
  one-member forge creates `link -> /etc/passwd`. On the two-member attack,
  a symlink `out -> ..` followed by a member `out/escape`, it creates the
  link, refuses the second member with `checkdir error: out exists but is
  not directory` and exit 2, and writes nothing outside. It gets there
  because it defers every symlink to the end of the run, so `out` is not a
  directory when `out/escape` is written: the order it works in, not a
  check on the path.

  The rule stops at symlinks and does not grow into `-c`'s, which refuses
  anything that is not a regular file or a directory. A member whose mode
  says fifo, socket or device is accepted and tested, because a mode cannot
  make a file appear anywhere; it only decides permission bits. `unzip`
  extracts all of those as ordinary files. The expensive case is a member
  with no mode at all: `zipfile` leaves `external_attr` at 0 for a bare
  `ZipInfo`, so most of the forges in this suite carry no mode and `S_IFMT`
  reads as 0 on every one. With the rule widened to "not regular and not a
  directory", measured, **17 assertions go red**, every one of them an
  archive `zipfile` wrote. They were defending the edge of this rule by
  accident and none of them said so, which is why `modes-ok` is a forge of
  its own now.
- Multi-disk and split archives. A nonzero disk number in the EOCD is exit
  2, naming the disk it was told it is on. `unzip` refuses the same forged
  archive.

The whole archive is read into memory. That format puts its index at the end,
so streaming would be a pretence; `PLAN.md` says so instead of implying
otherwise.

## Archives nothing here wrote

Every archive the suite reads is one it built, one `t/oracle.py` forged, or
one `zip` or `zipfile` wrote to order, so the corpus is the shape of what
somebody thought to ask for. `cc` found a false reject by compiling a
269,395-line file off this machine instead, which stopped on a `$` inside a
`#if 0` block because tokenizing runs over the whole file before any
conditional is evaluated. No fixture anyone writes has that shape.

Section 8f is the same move here: whatever archives the installed packages
ship, read by `-T`, listed field for field against `zipinfo -v` and
`zipfile`, and extracted beside `unzip` into two destinations that must
`diff -r` identical. On this machine that is seven archives holding 1,781
members, Go's `zoneinfo.zip` and its FIPS module zip, the `pip` and
`setuptools` wheels, and three gettext jars. Nothing disagreed about any of
them, which is a negative result and is recorded as one.

The number found is a property of the machine, so none of it touches the
pass counter: one assertion covers however many there are, the roster is
printed with each archive's size and member count, and a machine with none
of them prints a `SKIP` line saying the section checked nothing. `zstdf`
reported 57,541 of 57,541 over a third of its corpus on a clone because its
machine files were counted in the headline; this cannot. Point `ZIPC_REAL`
at a directory to add archives of your own. Watched red by passing zipc's
own listing through `sed` before the comparison: 7 of 7 disagree.

## How many of those refusals the suite provokes

**73 of 76.** Three messages zipc.c can print are still not printed once by
the whole run, and the run prints which three they are rather than leaving
the figure to be worked out by hand. It was 32 when the measurement went
in.

Every diagnostic goes through `die`, `bad`, `warn_` or `refuse`, and each of
those appends what it is about to print to `$ZIPC_DIAGLOG` when the
environment names a file: the format string, or the refusal reason, rather
than the rendered line, so the comparison against the literals in the source
is string equality. `t/diag.py` pulls the message argument of those four out
of `zipc.c`, plus every reason a function returns, and diffs the two sets.
Section 9 of the suite asserts all three numbers against literals, and the
denominator moving is the moment to ask whether the new message has a fixture.

The log held 2,003 messages on the run that first measured this, so the
forty-three it missed were not a thin run: they are paths nothing in the
corpus reaches. Two messages are nothing but conversions, `"%s: %s"` at seven
sites and `"%s: %s: %s"` at two, and are in neither number because no log
line can say which site printed one.

**100 call sites, 22 of them behind a shared message text.** The unit above
is a distinct message, not a place in the source, and a message counts as
reached as soon as one of its sites prints it. Eight texts are shared here:
`out of memory` at seven sites, `%s: %s` at seven, `write failed` at four,
`truncated: repeat` and `%s: %s (skipped)` at three each, and `an absolute
path`, `a symbolic link` and `%s: %s: %s` at two. So a site in a branch
nothing reaches is indistinguishable from a provoked one, and `cc` found
twelve of its own that way, 26 of its 125 sites sharing text with a twin.
The site count is asserted too, which is the only number here that can see
one being added: watched red by putting a second `an absolute path` in a
branch no input reaches, which leaves the two message counts where they
were and moves the site count up by one.

Keying the inventory on line numbers instead is the obvious repair and the
wrong one. The key would change on every edit above a site, throwing the
reached set away whenever the file moves, and two sites on one line would
still collide.

`sqlr` did this first and found 28 of its 68 error formats reached, with five
bounds checks that had no file aimed at them. zipc's unreached set was the
same shape. Twenty-one of the first forty-three were the DEFLATE decoder's,
which only a corrupt compressed stream reaches, and every deflated member in
the corpus is one `zip` or `zipfile` wrote correctly; a twenty-second,
trailing bytes after the end of a stream, was the same gap one level up.
Those twenty-two are closed, by the sweep below. Nine were structural
refusals in the central-directory, Zip64 and local-header parsers, which
need a forged field rather than a cut archive, since a cut is refused by the
backwards scan before any of them is reached; all nine are closed too, seven
of them in section 1a and the two local-header ones at the end of section 3,
where `-t` still lists the archive because the directory is sound and only
the mode that goes to the member refuses. The two header-disagreement cases
invariant 1 is about, for the compression method and the data-descriptor
flag, are closed as well: only the compressed size and the name had a forge,
so two of the four branches of one rule had never run. The write side's
Zip64 refusal is closed too, by 65535 empty files, which is a claim this
README had made since the write side landed with nothing running it. Of the
three left, one is `out of memory`, and it turned out to be reachable: a
`ulimit -v` of 4 MiB against a 2 MiB archive makes `realloc` return NULL
where it is checked, and `make oom` is that measurement, both directions,
with the same archive exiting 0 and silent without the limit.

It is a separate target rather than a case in the suite because of the
sanitiser build. ASan reserves about 15 TB of shadow address space before
`main`, so any limit small enough to make `malloc` fail stops the program
loading: measured, "failed to map segment from shared object" and exit 127
under `-v 4000`, and a `ReserveShadowMemoryRange` abort at 134 under a
larger one. A case inside the suite would move the numerator under `make
test` and not under `make test-asan`, and the literal cannot be right in
both, so section 9 still says 73 of 76 and `make oom` says the
seventy-fourth is reachable. Watched red two ways: with `bneed`'s NULL
check removed the limited run exits 2 with "read: Bad address" instead, and
with `die`'s `dlog` call disabled the message reaches stderr and never the
log, which is the arm saying section 9 could not count this message at
all even if a fixture provoked it.

The other two cannot fire at any input. `unsafe_name`'s `empty name` is
unreachable because `read_cd` refuses a zero-length name with exit 2 before
the name rule runs, and on the write side a name is built from a path that
was opened; `member name longer than 65535 bytes` wants a 64 KB name where
`PATH_MAX` caps a path at 4096. Both checks are correct and neither is
testable, which is worth saying plainly rather than wrapping in a fixture
that cannot be built.

The method disagreement is invariant 1 at its sharpest. The data is stored
and the local header says DEFLATE, so believing one header inflates the
bytes and believing the other copies them: the two readings produce
different files rather than different error messages. `unzip -t` refuses it
too; `zipfile` reads it happily, from the directory. The flag one both
oracles accept, `unzip` at exit 0 without a word, and with the check deleted
`-x` writes all four entries of that archive.

### The decoder's error paths, by cutting and flipping every byte

882 archives, one per cut and per flipped byte of three DEFLATE streams,
picked for the three block types RFC 1951 has: a dynamic Huffman block from
repetitive text, the smallest stream zlib will emit, and stored blocks from
seeded pseudo-random bytes. The cut at zero bytes is in the range on
purpose, since that is a member declaring 860 bytes of output and carrying
no stream at all. The 883rd is packed by hand: a fixed Huffman block whose
first symbol is length code 286, which only the fixed table defines, so no
encoder writes one and a corrupted dynamic tree cannot reach that refusal
either. It is the truncation sweep one level down, the compressed stream
inside a member rather than the archive.

26 distinct diagnostics come out of it, which is every refusal the decoder
has, plus the output cap, the CRC mismatch and the generic wrapper. Each run
has to exit 0 or 1, never on a signal and never on a timeout, and exactly
three are accepted: the cuts at full length, which are the original
archives. Without that last count the sweep would pass against a decoder
that refused everything.

Then `make test-asan` runs the same 882 under ASan and UBSan, which is the
first time the decoder's error paths have been walked under a sanitizer at
all. 498 passed, 0 failed, nothing reported. A negative result, and
`dbginfo`'s 3,600 mutants are the precedent for saying so rather than
leaving the run unmentioned.

zipc and `unzip` disagree about exactly one of the 882, asserted by name
rather than allowed for: `fix-cut-0004`, the three-byte member whose stream
is one byte short. `unzip -t` accepts it and so does `zipfile.testzip()`,
because the member's three bytes are already decoded by the time the stream
runs out and neither looks for the end-of-block symbol. zipc reads on, finds
the padding bits, and refuses with "bad literal/length code". The decoded
bytes are correct and their CRC is correct, so this is zipc being stricter
than both oracles about a member it could have accepted, in the same way the
trailing-bytes refusal is.

Six of the first forty-three got a case before that: a fifo in the tree, a
directory `opendir` refuses, a write that fails part way, a directory handed
to `-t` on stdin, and the two option-parser refusals, in section 8d. Four of
the six were written in the same commit as the code they refuse and had
never run. Info-ZIP's `zip` is the oracle for two of them and only for the
member list: it leaves the fifo out as well and keeps the unreadable
directory's own entry, both times exiting 0 without a word, where zipc names
what it skipped and exits 1. There is no oracle for the other four. `zip`
appends `.zip` to a name with no extension, so it cannot be pointed at
`/dev/full` at all.

The fifo case is under `timeout`, because its red path is a hang rather than
a wrong answer: with the refusal deleted, `emit` opens the fifo for reading
and nothing will ever write to it. Measured, with the refusal under `if (0)`:
the suite stops dead. `sha2` has the same shape recorded as a mutant that
scored as a survivor because it crashed before printing.

Two cannot fire at any input, which is worth more than a fixture would be:

- `unsafe_name`'s "empty name" is unreachable from `-T` and `-x`, because
  `read_cd` rejects a directory entry with a zero-length name with exit 2
  before there is a member to run the name rule over, and on the write side
  a name is built from a path that was opened, so it has at least one
  character in it.
- "member name longer than 65535 bytes" needs a name over 64 KB, and a name
  on the write side is a path `lstat` succeeded on, which `PATH_MAX` caps at
  4096. The field is 16 bits and the check is correct; nothing this program
  can be handed reaches it.

Three more cannot fire on this kernel, which is a different claim, and all
three were found by asking httpd's question of this resolver: its
containment check had a second half no request could reach, and with the
boundary test deleted a file outside the document root was served while its
suite reported 346 passed and 0 failed. Here the halves are errno arms, and
the suite stays green with each of them deleted, measured at 538
passed, 0 failed, which was the whole suite at that commit:

- `descend` refuses on `ELOOP || ENOTDIR`. Linux checks `O_DIRECTORY`
  before `O_NOFOLLOW`, so `openat` on a symlink standing at a path
  component returns ENOTDIR, and the ELOOP arm never runs. POSIX specifies
  ELOOP for `O_NOFOLLOW` on a symlink, and FreeBSD and macOS return it, so
  the arm stays.
- the leaf's `EEXIST || ELOOP` is the same thing one function on. With
  `O_CREAT|O_EXCL` a symlink under the member's name is EEXIST, which POSIX
  requires, so ELOOP cannot arrive. Deleting EEXIST instead fails 3.
- `O_NOFOLLOW` on the leaf `openat` makes no observable difference for the
  same reason: `O_CREAT|O_EXCL` already refuses the link. It is kept as the
  second of two flags rather than removed to leave the refusal resting on
  one, and the comment in the source used to claim the refusal did not
  depend on O_EXCL alone, which is the opposite of what was measured.

## Still to come

A less greedy match finder, and more than one DEFLATE block per member.
Both are output size and neither is correctness. The deflater is finished as far as the codes go:
fixed and dynamic blocks, one per member, chosen by counting the bits each
would take. What is left of it is a less greedy match finder and more than
one block per member. Extraction
landed: every component of a member name is opened relative to a directory
fd held on the destination, under `O_NOFOLLOW`, and the leaf is created
with `O_CREAT|O_EXCL`, so a symlink in the destination is refused by the
kernel rather than analysed. No path is canonicalised and there is no
window between the check and the write. The
truncation sweep covers two shapes. Every byte offset of a 323-byte
archive, 646 cuts, and the 161 structural boundaries of the 6 MB write
corpus, 966 runs, each fed to `-t`, `-T` and `-x` under a timeout. The 735
that are a cut, or a splice below the directory, must exit 2 with no signal
and no hang, which they do, as does `unzip -t`; the other 231 are the
splices at or above the directory, where the file can be sound, and they
are the paragraph after next. None of the 323 extractions of a cut, and
none of the cuts or below-directory splices of the large one, wrote a file:
the backwards scan refuses each before a member is reached, and the
destination is checked empty after the sweep rather than per run.

That both sweeps ran used to be two floors, `trruns -ge 600` over 646 runs
and `bn -ge 100` over 161 offsets. A count with slack in it is somewhere a
defect can sit: with `bounds` truncated to the first 20 members, measured,
`bn` is 123 and the floor is green while 17 members are no longer being cut
at. Both are exact now, and the second one asks what the offsets are rather
than how many came back: every member's local header offset and the central
directory's must be among them, 38 of them, and every offset in the list
must have been run. Those two facts are one assertion, because split in
two the run count is `0 = 0` against a stand-in that writes no archive.

A prefix of a ZIP never carries an end-of-central-directory record, so every
one of those cuts is refused by the backwards scan and nothing past it runs.
So each boundary below the directory is also spliced: the bytes up to the
cut, then the whole directory and the EOCD, which does carry a record whose
directory offset now points past the end of a shorter file. Deleting
`cd_plausible`'s bounds check kills 158 of the spliced runs with SIGSEGV and
is caught by nothing else in the suite.

The 77 offsets at or above the directory are a different shape, since the
prefix already holds the directory the EOCD points at and the splice can be
a sound archive. The sweep used not to build those at all, which took its
whole accept side out with it: nothing said the splicing produced a
readable file at any offset. With the directory spliced on from 99 bytes
past where it starts, measured, all 322 spliced runs were rubbish, all of
them collected the exit 2 the sweep wanted, and it reported **222 passed, 0
failed**. The splice at the directory offset is the archive itself byte for
byte, so that is now checked with `cmp`, and `zipc` and `unzip` must list
the same members in it. The other 76 are run with 0 and 2 both allowed and
neither a signal nor a hang allowed at any: zipc reads 80 of those 154 runs
and refuses 74. `unzip` refuses 76 of the 77 with "not enough memory for
bomb detection" and exit 4, its bomb heuristic running out of room rather
than a judgement on the structure, so it is no oracle for them either
way. Under `-x`, 40 of those 77 offsets extract a tree and 37 refuse, 28
of them because a splice at or above the directory leaves a partial copy of
the central directory in the prefix with a whole copy after it, so a member
name repeats and the second is refused. The splice at the directory offset
is the archive itself, and `-x` on it writes the corpus back. `PLAN.md`
tracks the rest as numbered items.

GPL-3.0-or-later.
