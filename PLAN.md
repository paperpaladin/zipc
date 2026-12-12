# zipc

## Contract

`zipc` is a ZIP archive reader and writer: one C11 file, no libraries, no
shelling out.

As of the last commit the write side deflates with both fixed and dynamic
Huffman codes, one block per member. This section describes the finished tool, the
thing a plan is for; "Status, as of the last commit" below says what the
binary actually does, and the binary itself refuses the unimplemented modes
instead of accepting them silently. The pointer is here because this was
the first thing a reader saw and it read as a feature list. It also said
the write side did not exist for several commits after it did.

```
zipc -c|-t|-T|-x [-v] [-0] [-D] [-Z] [-f ARCHIVE] [-C DIR] [PATH...]
```

* `-c` writes an archive of `PATH...` (directories recursed, sorted).
* `-t` lists it from the central directory; `-tv` lists it long-form with
  method, sizes, ratio, CRC-32, DOS date/time and local-header offset, so the
  output can be diffed against `zipinfo -v`.
* `-T` tests it: every member is decompressed and its CRC-32 checked, nothing
  is written. This is `unzip -t`.
* `-x` extracts it, refusing rather than overwriting anything already in
  the destination.
* `-f FILE` names the archive; `-` or omitted means stdin/stdout.
* `-C DIR` is the extraction destination.
* `-0` stores instead of deflating. Without it, members are deflated and each
  one individually falls back to STORE when deflating made it bigger.
* `-D` writes data descriptors (general-purpose flag bit 3), not sizes
  in the local header. Read support is unconditional.
* `-Z` forces Zip64 on every member and on the end-of-central-directory, so
  the Zip64 path is reachable without a 4 GB archive.

In scope, on both sides:

* local file headers, the central directory, the end-of-central-directory
  record, and the Zip64 EOCD record plus its locator
* methods 0 (STORE) and 8 (DEFLATE)
* CRC-32 verification on every member read
* DOS date/time, including the pre-1980 clamp
* the Zip64 extra field (0x0001) for uncompressed size, compressed size and
  local-header offset
* data descriptors, with and without the 0x08074b50 signature, in both the
  4-byte and 8-byte size forms
* an archive comment, including one that contains the EOCD signature

Exit status: 0 success, 1 something was skipped or refused, 2 the archive is
not parseable, 3 a size or a member count would need Zip64, which `-Z`
does not lift: nothing is written rather than a length field truncated.

## Status, as of the last commit

The read side works, and the write side stores and deflates. `-t`
lists the central directory and `-T` decompresses every member and checks
its CRC-32, both compared against `unzip`, `zipinfo -v` and Python's
`zipfile` over archives written by `zip` at every compression level.

`-c -0` writes an archive of a tree: local headers, member data, the
central directory and the EOCD, directories recursed in sorted order.
Info-ZIP `unzip -t` accepts it, `unzip` and `zipfile` both extract it to a
tree `diff -r` says is identical to the input, `zipfile.testzip()` returns
None, and every name, CRC-32 and size in our directory matches the one
Info-ZIP's own `zip -0` computes for the same tree. So the round trip now
exists in both directions, which is what the rest of the write side can be
graded against.

`-x` extracts, into `-C DIR` or the current directory. Every component of a
member name is opened relative to a directory fd held on the destination,
with `O_NOFOLLOW` on the descent and `O_CREAT|O_EXCL` on the leaf, so there
is no path to canonicalise and no window between deciding a component is
safe and writing through it. Seven archives are extracted by zipc and by
`unzip` and the two trees diffed, and the write corpus round-trips back to
`diff -r` identical.

`-c` deflates: one block per member, greedy matches out of a hash chain,
and a fallback to stored for a member the deflater did not make smaller.
The block is fixed-code or dynamic-code, whichever costs fewer bits for
that member's own symbol counts, and both arms fire on the corpus: the
61-byte member takes fixed codes and the long ones dynamic, read out of
the first byte of each stream. Info-ZIP `unzip -t` accepts those archives,
`unzip` and `zipfile` extract them to a tree `diff -r` calls identical to
the input, and both oracles read the methods back the way zipc wrote them:
the corpus's 300 KB of urandom stored, its 1.6 MB of repeating text
deflated to under a twentieth. What the greedy matching costs is 5.5 per
cent over the 210 KB determinism fixture, 35,125 bytes against `zip -9`'s
33,281.

`-D` writes general-purpose bit 3: three zeros in the local header and the
real crc and sizes in a descriptor after the member's data, with the
central directory carrying the real values. Both oracles read it at both
methods. `-Z` writes the Zip64 shape on every member and on both end
records, with the 32-bit one saturated, and is graded by all three readers
in section 6h; with `-D` as well the descriptor's two sizes are eight bytes
each and the shape is diffed against zipfile's own, in section 6i. Writing
anything that would need Zip64 (a member or an archive
over 4 GB, or more than 65534 members) still exits 3 before a byte is
written rather than truncating a size field, and `-Z` does not lift that:
no fixture here can hold a member that size.

Invariant 3 is closed: the per-member and whole-archive declared-size caps,
the expansion ratio with its size floor, and the decompressor's output
limit. Invariant 2 is closed on the write side, and on the read side every
central-directory name goes through the same rule and a symlink member is
refused on its mode. The resolver is in as well, as `openat` under
`O_NOFOLLOW` rather than as a lexical analysis, and a symlink planted at a
component of a member's path or at the leaf is refused in both cases. So
invariant 2 is closed. Info-ZIP is no oracle for that last piece: `unzip`
6.00 follows such a link and writes every member through it, outside the
destination, exit 0.

Of the oracles, both directions of the `unzip`/`zipinfo` and `zipfile`
differentials are wired up for STORE. The malicious-archive sweep covers
all eighteen forges, by name and by mode, and the truncation sweep covers
every byte of a small archive and every structural boundary of a 6 MB one;
and both have their `-x` leg now. Section 8f reads the archives the
installed packages ship, which is seven holding 1,781 members here and
nothing this suite wrote; all three readers agree about every one. Section
6g holds two members the matcher can find nothing in, which exist because
a bound sweep left survivors a different program could reach.

Of the 677 assertions, 262 pass against a stand-in that prints nothing and
exits 0, which is printed beside the total on every run.

73 of the 76 distinct diagnostics zipc.c can print are provoked by the run,
and the run prints the three that are not. They come from 100 call sites, 22
of them behind a text another site shares, and that number is asserted too.
The denominator has moved four times: the refusal of `-c` without `-0` went
when the deflater landed, `-D` brought one back, `-Z` brought two, and one
of those two went again when the Zip64 data descriptor landed.
Section 9 measures that and asserts all three numbers.

## Hard invariant

1. The central directory is authoritative. Every size, CRC and method
used to extract a member comes from the central directory, never from the
local file header. The local header is read, and checked against the central
directory, only so that a disagreement can be *reported*. An extractor that
believes the local header can be made to write a different file than the one
its own listing shows.

2. No member can ever be written outside the destination. Not by an
absolute path, not by a `..` component, not by a backslash that a
Windows-aware extractor would treat as a separator, not by a drive letter,
not by a symlink member whose target climbs out, and not through a symlink
sitting in the destination already. The response is refusal with a nonzero
exit, never silent sanitisation.

3. A hostile size cannot exhaust memory or disk. The declared
uncompressed size is checked against a per-member and a whole-archive cap
*before* anything is decompressed, the expansion ratio is capped, and the
decompressor is additionally handed a hard output limit so that a header
which lies about its size stops the inflate, not the machine.

## Oracle

Ranked, strongest first. None of the three is a build dependency; all three
are only ever invoked by `t/run.sh`.

1. Info-ZIP `unzip` 6.00, bidirectionally. `unzip -t` must validate every
   archive `zipc -c` writes, at every combination of `-0`/deflate, `-D` and
   `-Z`, and `unzip` must extract it to a tree `diff -r` says is identical to
   the input. In the other direction `zipc -x` must read what `zip 3.0`
   writes at `-0`, `-9`, `-X` and `-r` over a nested tree. `zipinfo -v` gives
   the per-member method, CRC, sizes and local-header offset, which are
   diffed against `zipc -tv`'s. `unzip`/`zip` define the format, so a
   disagreement means zipc is wrong.
2. Python's `zipfile`, a third independent implementation. It must read
   ours: `testzip()` returning `None` on every archive we write, and
   `read()` byte-identical, and we must read what it writes, including the
   `force_zip64=True` and non-seekable (data-descriptor) paths that `zip`
   itself will not produce.
3. The malicious-archive sweep. `zipfile` lets a member name be written
   verbatim, which is how the hostile archives are built: `../escape`,
   `/abs/escape`, `..\..\escape`, `a/../../escape`, `C:\escape`, a name with
   an embedded NUL, and a symlink member whose target is `/etc/passwd`. Each
   asserts a nonzero exit, a `REFUSING` line, that nothing appeared beside
   the destination, and that a canary file outside the destination was
   neither modified nor read (checked by mtime *and* atime).
4. The truncation sweep. A real archive cut at every structural boundary,
   and then at every single byte offset of a small one, fed to `-t`,
   `-T` and `-x`. Every run must exit 2 and no run may die on a signal or
   fail to terminate.
5. ASan + UBSan over the whole harness (`make test-asan`). We parse
   attacker-controlled offsets and lengths out of a byte buffer, the
   exact shape of problem that produces archiver CVEs. This one was listed
   here for several commits while being both red (LeakSanitizer, on every
   successful run) and blind (the archive buffer was rounded up to a power
   of two, so a read past the end of the file was inside the allocation).
   Both are fixed; see the EOCD item below for how that came out.
   It was blind a second time in the same way, and fixing slurp() had not
   fixed it: -T decompresses every member into a buffer bneed() rounds up
   to a power of two from 64 KiB, so a read one byte past the member's data
   was invisible as well. `make overread` is the witness, and it is part of
   `make test`: the same planted read of o.p[o.n] exits 0 with the rounded
   buffer and 86 with the buffer sized to the member.
   Then the rest of the file, because one fix is not a sweep. There are
   six of these buffers: the archive (slurp), the decompression output,
   the file -c reads each member from, the deflate stream -c produces, the
   archive being assembled with its central directory, and Huf.sym. The
   third is measured by the write half of `make overread`, planted at
   data.p[data.n]; the next two are trimmed on the same reasoning with no
   planted read against them, and the Makefile says so rather than implying
   four measurements. The deflater's two tables are not of this shape and
   are not in the count: dhead and dprev are indexed by a hash and by a
   masked position, so every slot is addressable and there is no end of the
   data to read past.
   Huf.sym is the one no realloc reaches: 288 entries because that is the
   largest a literal/length table gets, while a distance table holds 32 and
   the code length table 19, so a read one past the last symbol of either
   stays inside the same object. Same case as httpd's char in[8192] inside
   a struct conn. ZIPC_HUF_EXACT gives the table its own allocation of
   exactly the symbols in it, which is jsonc's answer, and the third case
   of `make overread` requires the planted read to be invisible with the
   array and a heap-buffer-overflow without it, with the exactly sized
   build decoding to the same -Tv output.
   found: the plant has to be on a table that does not fill the array. With
   nsym at 288 the read is one past the end of the object and ASan reports
   a global-buffer-overflow on fixlit with the fixed array in place, so the
   first version of this measurement was watching the wrong thing. The
   blind spot is the array being bigger than its contents, not where the
   array lives.

### Every constant bound in the file, deleted one at a time

vtparse found a guard that could not be observed at all: a 16-bit mask with
a 16-parameter maximum, so the bit it declined to set was `1u << 16`, which
is zero. Deleting it left everything green and both sanitisers silent,
because it had been written against the wrong quantity. The question asked
here is whether any bound in zipc.c has that shape, and it was asked by
deleting each of the eight, one at a time, and running the whole suite
rather than by reading them.

Seven go red in the `-O2` build. `huf-oversubscribed` does not: with
`if (left < 0) return -1` deleted from the middle of `hbuild`'s Kraft loop,
`make test` is 597 passed, 0 failed.

The reason is not that the guard does nothing. `hbuild` ends in
`return left`, and every caller tests `< 0`, so the early exit is redundant
for *detecting* an over-subscribed tree. What it is really doing is
stopping the next iteration from evaluating `left <<= 1` on a negative int,
which is undefined behaviour. At `-O2` that shift happens to keep doubling
the negative value, so the final `return left` is still negative and the
refusal still arrives. Under the sanitiser build it halts:

    zipc.c:331: runtime error: left shift of negative value -2
       #0 hbuild zipc.c:331
       #1 inflate_raw zipc.c:456
       #2 member_bytes zipc.c:1125

found by flipping one byte of a dynamic-Huffman stream, at the fourth byte,
where the code-length counts stop being a Kraft-complete tree. `make
test-asan` with the guard deleted is 578 passed and 3 failed: 11 of
section 5d's 882 archives halt at 86, and all three "over-subscribed ...
tree" messages leave the diagnostic count.

So the bound is load-bearing and no assertion in the `-O2` suite can see
it, which is a reason for `make test-asan` to exist that is specific rather
than general. It is also the one place where this file's vendored copy of
../inflate's decoder has something to say about ../inflate, and nothing
here has been changed to say it.

The other seven, for the record, with what each costs when deleted:

    repeat-overrun       -O2: 4 red   asan: 8 of the 882 halt
    length-code-286      -O2: 4 red
    distance-code-30     -O2: 4 red
    no-end-of-block      -O2: 4 red
    entry-count-space    -O2: 4 red, one of them naming the record
    name-len-65535       -O2: 2 red, both of them the diagnostic count
    dist-before-start    -O2: 4 red   asan: 40 of the 882 halt

Two of those are worth reading twice. `name-len-65535` is the guard already
recorded below as unreachable at any input, so the only thing that notices
its absence is the count of diagnostics the source can print, which is a
fact about the source rather than about a run. And `dist-before-start` is
a read before the start of the output buffer: at `-O2` the only assertions
that move are the two message counts, and it takes the sanitiser build to
turn it into 40 halts.

## Non-goals

* Encryption. Neither the traditional PKWARE cipher nor AES; an encrypted
  member (general-purpose bit 0) is refused, not silently extracted as
  garbage.
* Methods other than 0 and 8. No bzip2 (12), LZMA (14), XZ (95), Zstandard
  (93), Deflate64 (9), Shrink/Reduce/Implode (1-6).
* Multi-disk and split archives. A nonzero disk number is an error.
* Creating symlinks on extract. A symlink member is refused outright, which
  removes a whole class of escape instead of analysing it.
* Appending to or updating an existing archive, deleting members, member
  selection on extract, `--exclude`, `-j`/junk-paths, `--strip-components`.
* Streaming. The whole archive is read into memory, because the format puts
  its index at the end and the design does not pretend otherwise.
* Unicode path flags (bit 11) and the `up`/`ux` extra fields. Names are
  stored and read as bytes.
* Preserving ownership, or any permission bits beyond the 0777 set. Nor a
  member's mtime on extract: the DOS date and time is read, listed and
  diffed against zipinfo, and -x leaves the file with the time it was
  written. unzip restores it, and `diff -r` does not compare mtimes, so no
  check here can see the difference; the README says so rather than the
  suite implying otherwise.
* Being fast. One hash-chain match finder, one Huffman pass per 32 KB block.

## Commit sequence

- [x] skeleton: buffer, CRC-32, usage, Makefile, an empty harness
      why: the harness has to exist and be seen to print "0 failed" before
      anything claims to pass it.
- [x] end-of-central-directory location by backwards scan
      files: zipc.c (find_end, cd_plausible, slurp), t/run.sh section 1,
      t/oracle.py (craft_eocd_in_comment, craft_eocd_in_comment_saturated),
      Makefile (SANOPT)
      proves: eight assertions, all of them watched failing against a
      find_end that cannot find anything. Info-ZIP `zip -z` writes the
      interesting archive itself, so the hard case is not a forgery: a
      comment holding 0x06054b50 within 22 bytes of the end is read by
      `unzip` and by zipc with the same member list, name for name.
      found: Info-ZIP writes an archive Info-ZIP cannot read. Move the same
      decoy further from the end and `unzip -t` exits 3 on its own output,
      because its scan takes the last signature with 22 bytes of file after
      it and never checks the comment length. Python's zipfile is worse: its
      rfind() finds one occurrence, sees too few bytes, and gives up rather
      than scanning on, so it refuses the near-end archive unzip reads.
      Both are asserted as divergences, not skipped.
      found: the old comment test compared two member counts, and both went
      to zero together when find_end was deleted, so it passed against a
      reader that found nothing. Every assertion in the section now compares
      names, and against unzip's names where it can.
      found: the comment-length filter was dead weight as far as the suite
      was concerned. Deleting it passed all 74 other assertions, because
      cd_plausible caught every decoy on its own. The saturated decoy
      (0xFFFF counts, which cd_plausible must pass through to Zip64) is the
      archive that makes it load-bearing.
      found: `make test-asan` had been red since the first commit, 30 of 69
      assertions failing on LeakSanitizer alone, so nothing had ever read
      its output. zipc never frees on purpose; detect_leaks=0.
      found: and once it ran, it could not see the bug it exists for. slurp
      rounded its buffer up to the next power of two, so a read past the end
      of the archive landed in memory the allocator owned. An off-by-three
      in the backwards scan reported 76 passed under ASan. slurp now
      reallocs down to the archive length and the same defect is a
      heap-buffer-overflow.
- [x] central directory parse and `-t` listing
      done in d62fb80; `-t`, `-tv` and `-tvv` diffed against zipinfo -v and
      zipfile. These five boxes were left unticked by the commits that
      closed them, which is why this item was picked up a second time.
- [x] local file headers, and the disagreement check against the central dir
      done in 472c998
      also done: both disagreement fixtures under -x, which is the mode
      invariant 1 is about. Neither writes anything. unzip extracts the
      member in both cases, exit 1 on the size disagreement and 0 on the
      name one, where it says it is continuing with the central directory's
      name, which is the same choice zipc makes about which header to
      believe; it writes the file afterwards. With the disagreement check
      deleted, 6 assertions go red and one is the extraction.
- [x] stored extraction
      done in 9bcac44
- [x] deflate extraction, decoder vendored from ../inflate
      done in 352747c
- [x] CRC-32 verification and `-T`
      done in 352747c; crc_agree compares the CRC zipc computes against the
      one zipinfo -v reports, which Info-ZIP wrote.
      found: that was the only comparison. zipc itself computed the CRC,
      printed it under -Tv and never checked it against the central
      directory, with a comment in the source saying the comparison was the
      next commit. The box was ticked anyway. t/oracle.py's craft_crc_bad
      had been sitting unused since it was written; against it, unzip -t
      exits 2 and zipfile's testzip names the member, and zipc -T exited 0.
- [x] the path resolver and its refusals
      landed: the name half, shared with -c. unsafe_name now also refuses a
      backslash component that climbs out and a drive letter, both of which
      matter because an archive is carried between extractors, and -T runs
      every central directory name through it before the local header is
      read and before the isdir skip. A backslash that does not escape is
      accepted, which is the case that stops the rule being "refuse every
      backslash"; watched red both ways.
      landed: the symlink member, which is the half no name can judge. -T
      refuses one on the mode in the top 16 bits of external_attr, gated on
      the host byte in version_made_by, which is the only thing that makes
      those bits a st_mode. That reaches both the one-member forge and the
      two-member attack, since the attack's symlink is the first member and
      the refusal does not depend on its target. unzip -t accepts all three
      archives, so it is an asserted divergence; unzip extracting the
      one-member forge creates link -> /etc/passwd.
      found: refusing on the mode bits alone refuses an archive for a
      coincidence. craft_symlink_dos is the same bits with a DOS host byte,
      where they are not a st_mode, and unzip extracts that member as an
      ordinary file. With the host-byte gate dropped, two assertions go
      red; with the refusal dropped, five.
      found: unzip is safe about the two-member attack by the order it
      works in. It defers every symlink to the end of the run, so `out` is
      not a directory when out/escape is written and checkdir refuses it
      with exit 2. Nothing lands outside, and no path is examined to get
      there.
      found: the rule must not travel to -c's, which refuses anything that
      is not a regular file or a directory. A member whose mode says fifo,
      socket or device cannot make a file appear anywhere, so the read side
      accepts and tests one, and unzip extracts all of them as ordinary
      files. With the read rule widened that way, measured: 17 assertions
      go red, every one over an archive zipfile wrote, because zipfile
      leaves external_attr at 0 for a bare ZipInfo and S_IFMT reads as 0.
      Seventeen assertions were holding this rule's edge by accident and
      none of them said so, which is what craft_modes_ok is for.
      landed: -x, and the resolver with it. Not a destination realpath and
      not a lexical check: the destination is opened once as a directory fd
      and every component of a member name is opened relative to it with
      O_NOFOLLOW, the leaf with O_CREAT|O_EXCL. There is nothing to
      canonicalise and no window between deciding a component is safe and
      opening it by name, because the kernel refuses to traverse the link
      instead. tarx has the same choice queued as a rewrite of code that
      already works and left its box unticked on the grounds that the two
      designs accept and refuse the same archives, so a partial slice has
      no observable behaviour; here there was no extraction at all, so the
      behaviour is new and watchable in both directions.
      checks: seven archives extracted by zipc and by unzip into separate
      trees and diffed, with the file count joined to unzip -Z1's in one
      assertion; the write corpus round-tripped against the tree that went
      in, empty directory included; the 0777 bits against the ones unzip
      restores; -C creating one missing level and refusing a missing parent,
      which unzip -d also refuses. Watched red: dropping the last byte of
      every member fails 8, ignoring the stored mode fails 2, and moving
      the write above the CRC check fails 1.
      found: the 0777 bits were restored on files and not on directories,
      and the assertion for them listed `find -type f`, so it agreed about
      every row it had. unzip puts 0700 on a directory member where zipc
      left 0755. The fixture now holds a 0700 directory and a 0500 one with
      a file inside it, and lists directories as well as files; the second
      of those decides when the mode is applied rather than whether, since
      applied at mkdirat time it stops the member inside being created.
      Directory members are a second pass after every file now, which is
      what unzip does. Watched red both ways: 2 assertions with the chmod
      removed, 4 with it moved back into the first pass.
      found: the count guarding those diffs was read off `unzip -Z1`, which
      over w.zip is a count of an archive zipc wrote. Against the stand-in
      there was no archive, so unzip listed 0, zipc extracted 0, and both
      the count and the diff beside it passed over two empty directories.
      The expected count is a literal per archive now, joined to unzip's in
      one assertion.
      landed: the symlink already sitting in the destination, watched in
      both directions. Section 8a plants a symlink at s and at s/sub of a
      destination cd0.zip's two members walk through, pointing at a real
      directory beside it: both are refused with exit 1, nothing appears
      outside, the link is still a link, and the file outside is unmodified
      and unread by mtime and atime. The leaf case is the same plant where
      the member's own file goes, refused by O_CREAT|O_EXCL rather than by
      O_NOFOLLOW. The accept direction is a destination that already holds
      the real directories, extracted into normally and diffed against what
      unzip wrote into an empty one; without it the rule could be "refuse a
      component that already exists".
      Watched red: with O_NOFOLLOW dropped from descend(), 9 assertions go
      red and the two plants put a.txt and sub/b.txt in the directory
      outside; with the leaf opened O_CREAT|O_TRUNC instead, 4 go red and
      the file outside is overwritten with the member's bytes.
      found: no oracle refuses any of this, and the plant had to point at a
      directory to find that out. Info-ZIP unzip 6.00 follows a symlink
      standing at a path component and writes every member through it, into
      a directory beside the destination, exit 0 and no diagnostic, with the
      link target absolute or relative. It refuses such a component only
      when the link points at a FILE, where the descent fails with ENOTDIR
      for reasons that have nothing to do with symlinks; the first version
      of this check pointed at a file, saw unzip refuse, and recorded an
      agreement that was not there. unzip is safe at the leaf, by unlinking
      the name before creating it, so the link is replaced rather than
      followed. That is the only part of invariant 2 where Info-ZIP writes
      outside the destination it was given.
      So invariant 2 is closed on both sides.
      landed: the deferred directory pass, in section 8e, which is the last
      operation extraction performs on a component and is separated from the
      descent that decided the component was safe. tarx found GNU tar's
      defect in that gap: through a pipe the harness chooses when a member's
      data arrives, a directory can be swapped for a symlink while tar is
      blocked on bytes, and the deferred chmod follows it, taking a
      directory outside the destination from 0777 to the archive's 0700 at
      exit 0. Section 8a plants a symlink at a component FILE members walk
      through; 8e plants one where a DIRECTORY member's own path lands and
      checks the mode of the thing outside.
      found: zipc has no such window, and a syscall trace is what says so
      rather than a reading of the code. An extraction makes sixteen calls
      that take a name, two of them paths (the archive and the
      destination) and the rest relative to a descriptor under O_NOFOLLOW;
      the deferred pass descends again from the destination fd and calls
      fchmod on the descriptor it arrives at. The trace is in the README.
      The pipe that opened tar's window cannot open one here: the whole
      archive is read before anything is written, which the truncation
      sweep's 969 cuts already check by writing nothing.
      found: unzip is half of GNU tar on this shape. It follows the link,
      writes the member outside and creates the intermediate component out
      there, exit 0 and silent, but it does NOT chmod the directory
      outside, because it applies a directory member's mode only to a
      directory it created itself. Both halves are asserted.
      watched red: with O_NOFOLLOW dropped from descend(), 14 assertions go
      red and the directory outside the destination goes from 0777 to 0700,
      which is tar's defect reproduced here as a plant. With fchmod(dfd)
      replaced by fchmodat(destfd, name), 2 go red and both are greps over
      zipc.c: every behavioural assertion passes, because telling the two
      apart needs a rename inside a window a few microseconds wide. The
      fd-versus-name property is therefore guarded by a grep and measured
      by the trace, and the README says so instead of implying a check
      covers it.
- [x] the zip bomb caps
      done: the declared-size caps are in, 1 GiB per member and 2 GiB
      over the archive, checked over the whole central directory before
      anything is decompressed, on -T only. With the output limit already
      handed to the decompressor that covers both directions of a lying
      size field. The expansion ratio is in as well, 50:1 but only for a
      member declaring more than 8 MiB, which closes invariant 3.
      found: craft_bomb_declared asked for 8 << 30 in a 32-bit field, so it
      had never produced an archive. Nothing called it.
      found: craft_bomb_lying, the other direction of a lying size field,
      was uncalled too, so the output limit was claimed here and exercised
      by nothing. It works: a member declaring 1 KiB with 4 MiB of zeros
      behind it is refused mid-inflate, exit 1. Both oracles object to this
      one, unlike the three above, and by the other route: unzip inflates
      all 4 MiB and reports a bad CRC with exit 2, and zipfile's testzip
      names the member. So the exit status cannot tell stopping at 1024
      bytes from inflating four megabytes and then checking the CRC, and
      the refusal message is what pins it. With o->limit set to 0,
      measured: zipc reports the CRC mismatch and still exits 1, the two
      message assertions go red, and the suite before this commit was 248
      passed, 0 failed.
      found: neither oracle objects to either bomb. unzip -t exits 0 on a
      member declaring 3 GiB and inflating to sixteen bytes, and zipfile's
      testzip returns None, so the declared uncompressed size is checked
      against the output by neither. Asserted as a divergence.
      found: a ratio cap on its own cannot be set anywhere useful. Measured
      over this suite's fixtures: craft_bomb_ratio's 64 MiB of zeros deflates
      1029:1 at level 6 and 229:1 at level 1, while d/squishy.txt, which is
      real text, goes 376:1, and the write corpus's megabyte of repeating
      text goes 287:1. So the bomb's worst case is below two honest files'
      and any single threshold either passes the bomb or refuses the corpus.
      The size floor is what separates them, and it is checked both ways: 4
      MiB of the same zeros is accepted. With the floor set to 0, ten
      assertions go red, six of them over archives zip and zipfile wrote.
      found later: the three ratio fixtures pinned the cap's direction and
      not its value. 1029:1, 376:1 and a member under the floor leave every
      setting from 2:1 to 1028:1 refusing and accepting the same archives:
      measured, with RATIO_CAP set to 2 and nothing else touched, 381 passed
      and 0 failed, the whole suite at that commit, while a 2:1 cap refuses any member over 8 MiB that does
      not halve. Two 16 MiB members, urandom and zeros mixed to aim either
      side of the cap and landing at 44:1 and 54:1, now bracket it: 4
      assertions go red at 2:1 and 3 at 100:1. That pins it to 44..54 and
      not to 50, which the harness says rather than implying.
      found later: the whole-archive cap has 64x of slack and the fixtures
      cannot close it. It is pinned from below at bomb-ratio's 64 MiB, which
      has to reach the ratio check rather than being refused on the total,
      and from above at bomb-total's 4 GiB; measured, with TOTAL_CAP set
      from 2 GiB to 65 MiB, 397 passed and 0 failed, the whole suite at that
      commit. The per-member cap is
      narrower, 200 MiB to 3 GiB, because below 200 MiB bomb-total's members
      trip the wrong cap and the message assertion says so. Closing the
      first needs an archive declaring just under 2 GiB that must be
      accepted, carrying about 40 MB of real compressed data to clear the
      ratio check on the way, which is not a fixture this repository is
      going to hold. Stated rather than left as a number nobody checked.
      remaining: nothing for the invariant. The numbers are fixed rather
      than options, which makes a 2 GiB member unextractable and an honest
      10 MB file compressing 100:1 refusable; that is a shortcut comment in
      the source, not an open item.
- [x] `-c` writing stored members
      files: zipc.c (emit, add_path, finish, dos_from, utf8_name,
      unsafe_name, read_whole, top_name), t/run.sh section 6,
      t/oracle.py (flags, rawnames, tree)
      proves: 44 new assertions over oracle.py's round-trip tree, which is
      the corpus rule for this repo: a 5 MB file, a 1.6 MB file that
      compresses to almost nothing, 300 KB of urandom that does not
      compress at all, a file of every byte value, an empty file, an empty
      directory, a 200-character path, a name with a space, a name
      with a diaeresis, and a..b/..x. unzip -t accepts the archive, unzip and zipfile
      both extract it to a tree diff -r calls identical, testzip() returns
      None, and the whole name/CRC/size table matches what Info-ZIP's own
      zip -0 computes over the same tree.
      found: the corpus held no name containing "..", so the write side
      could not see a loosening of unsafe_name at all, which is the same
      rule -T uses. a..b/..x closes that, and adding it broke the member
      order assertion: it compared against a plain byte sort of the paths,
      and zipc sorts each directory and recurses, which is byte order with
      "/" below every other character. The two agreed over every other
      name in the corpus, so the old comparison was a true statement about
      a weaker claim than it read as. The suite now sorts with "/" demoted
      and requires the corpus to hold a name that tells the two apart.
      found: oracle.py's cmd_tree, written several commits ago and never
      called, had a wrong length assertion in it (the 200-character path
      is 196) and died a third of the way through building the tree. The
      first version of this section ran against a corpus with the three
      largest files missing and passed everything. The harness now checks
      the forge's exit status and counts the files it made.
      found: UBSan caught qsort(NULL, 0, ...) on the empty directory. The
      -O2 build sorts it without complaint; this is the same trap bwrite()
      already documents for memcpy.
      found: Info-ZIP's unzip -t does not compare the central directory's
      compressed size against the local header's. A mutation that writes
      csize+1 in the directory only, leaving the data and the local header
      correct, is accepted by unzip -t and by zipfile, and is caught by
      zipc -T and by the cross-check against zip -0's own numbers. That is
      invariant 1 earning its keep: zipc extracts from the directory, so a
      directory that disagrees with the member is a refusal here.
      found: 13 mutations planted, 13 caught. The one that needed a new
      assertion was deleting the sort: readdir order is stable within a
      run, so the two-runs-are-identical check could not see it, and
      Info-ZIP is no oracle for member order either (zip -r writes files
      before subdirectories, in neither sorted nor readdir order).
- [x] `-c` deflating, with per-member fallback to stored
      landed: fixed Huffman codes (RFC 1951 3.2.6), one block per member,
      greedy matches from a hash chain of 32768 buckets walked 128 deep,
      and a per-member fallback to stored when the stream came out no
      smaller than the file. Section 6d is the check, and it is the only
      place in the suite where the oracle has to accept bytes zipc
      invented rather than agree about bytes a third program wrote: unzip
      -t, unzip extracting to a tree diff -r calls identical, zipfile's
      testzip and read(), and the central directory diffed three ways.
      proves: the fallback both ways round off zipfile's own reading of
      the methods, not ours. 300 KB of urandom stored and 1.6 MB of
      repeating text deflated under a twentieth, so a deflater that never
      ran and a fallback that never fired are both red. Three fixtures for
      the encoder rather than for the tree: 100 KB of one byte, which is
      the overlapping copy at distance 1 and lengths at the 258 ceiling;
      every byte value, which uses the 9-bit half of the fixed literal
      code; and a 280-byte header repeated 32,280 bytes later, which costs
      7 bytes instead of 280 and so says the far end of the distance codes
      was reached.
      found: nothing wrong in Info-ZIP and nothing wrong here. The stream
      was accepted first time, which is worth recording because the
      failure mode it was written against is specific: a Huffman code
      travels most significant bit first while every other field is
      LSB-first, and writing it the other way gives a stream that is
      self-consistent and that nothing else reads. Watched red that way,
      with the reversal in wcode deleted: 10 assertions, every one of them
      an oracle reading the archive.
      watched red: the fallback forced on for every member fails 3, one of
      which is "no member was deflated to more than its own size", the
      assertion counted the safe way round. Seven members come out larger
      than the files they hold.
      landed: the determinism measurement, in section 6e. Two runs of -c
      byte-identical; the compressed bytes of one member against a sha256
      written down beside them; and the same member's stream unchanged
      when another member is compressed before it. The fixture is 210 KB
      of words drawn by a linear congruential generator with a written-down
      seed rather than by random.choice, so it is the same bytes in every
      version of Python, and it is mixed text rather than a pattern: over a
      repeating pattern the first chain entry already gives a
      maximum-length match and the encoder's choices stop mattering, which
      is why the first two fixtures could not see a change in the chain
      depth at all.
      found: the digest is the only thing in the suite that can see the
      encoder's choices. With DCHAIN at 8 instead of 128 the same member
      comes out 44,009 bytes instead of 35,125 with a different digest, and
      unzip, zipinfo and zipfile accept both without a word; that
      assertion and the size beside it go red and nothing else does.
      found: clearing the hash heads between members is not observable, so
      the assertion about it is not a witness that it is load-bearing. A
      stale head holds a position index, and an index is used only after
      the distance has been checked against the window and the bytes at it
      compared, and it indexes the CURRENT member's buffer, where it is a
      candidate the fresh chain already holds. Measured with the reset
      deleted and the small member both first and last: the digest does not
      move. The reset saves a wasted walk and makes the property true by
      construction; the property holds without it. Said here rather than
      left as a fixture that looked like it would work, which is sockv's
      lesson about a planted read a fixture cannot see.
      found: a pinned sha256 of the whole ARCHIVE is not reproducible,
      which the first version of this was. dos_from uses localtime_r, so
      the DOS date in the headers depends on TZ: the same tree under
      TZ=Asia/Tokyo gives a different archive digest. The digest is of the
      member's compressed bytes, which carry no date.
      landed: the version-needed field, which no comparison in the file
      had looked at: cd_agree diffs six fields and that is not one of them.
      2.0 for a deflated member and 1.0 for a stored one, per member.
      Info-ZIP is the oracle for that rather than our reading of APPNOTE:
      zip -9 over the same tree writes 10 on all 33 of its stored members
      and 20 on the 4 it deflated, and the suite asserts the rule on zip's
      archives as well as on ours, because "every deflated member says 20"
      is also true of an archive holding none. zipc deflates three of those
      members where zip -9 deflates four, so both counts are asserted and
      neither is compared against the other. Watched red by writing 10
      everywhere: 1, naming the three members that contradict the rule.
      found: two comments of mine made claims nothing tested, which is
      zstdf's finding arriving in code written the same day. One was this
      field's agreement with zip. The other said an empty data descriptor
      on a directory member is legal and read by unzip, which was true and
      unmeasured: with the flag extended to directories, unzip -t exits 0,
      unzip extracts the tree identically and testzip() returns None. Both
      comments say measured now, and the first one is a check.
      landed: dynamic Huffman codes (RFC 1951 3.2.7), and with them the
      answer to what the gap was made of. The match pass now fills a token
      array and counts the symbols, and the block is written with fixed
      codes or with code lengths built from those counts, whichever costs
      fewer bits. Two-queue Huffman over the leaves in frequency order,
      the lengths run-length coded with symbols 16, 17 and 18 and that
      sequence coded by a third Huffman code, and a depth limit enforced
      by halving every count and rebuilding.
      proves: unzip -t, unzip extracting to a tree diff -r calls
      identical, testzip(), read() member by member, the directory diffed
      three ways, and the block type read out of the first byte of each
      stream rather than claimed by zipc: bit 0 BFINAL, bits 1 and 2
      BTYPE. That last one is the assertion that the new path ran, which
      no oracle can supply because unzip, zipinfo and zipfile all read
      both block types without a word.
      found: the answer is that almost all of the gap was the codes. The
      210 KB determinism fixture goes from 45,149 bytes to 35,125 against
      zip -9's 33,281, so the greedy matching with no lazy evaluation is
      worth 5.5 per cent and the fixed codes were worth 35. Over the
      round-trip tree, 1,817,387 to 1,632,889 against zip -9's 1,633,000,
      which is 111 bytes apart and says nothing about either encoder: that
      tree is 5 MB of mixed binary and 300 KB of urandom.
      found: the 5 MB word soup the previous figures were measured over
      cannot be reproduced, because the fixture was never written down and
      three guesses at it give zip -9 totals of 651,318, 732,588 and
      814,012 against a recorded 356,279. The figures above are the
      suite's own two, which it builds and prints on every run.
      found: the depth limit is reached, and by the alphabet nobody would
      expect. Over the write corpus no literal/length tree goes past 9 of
      its 15, but the code-length tree needs 8 of its 7, so the halving
      loop fires on a real member rather than on a hypothetical one.
      Measured by printing every tree's depth, and watched red by
      returning before the retry: unzip -t and testzip both reject the
      archive, since an 8 does not fit in the 3-bit field that carries it.
      watched red: the cost comparison forced to dynamic, 1, which is the
      short member's block type; forced to fixed, 6, including the digest
      going back to b8cf150a, which is what says the two passes the
      commit before this one split out were byte-exact. HDIST written one
      too large, the extra bits after 16, 17 and 18 left out, and the
      code-length codes written LSB-first instead of MSB-first: each is 8
      or more, every one of them an oracle refusing bytes we invented.
      found: the bound sweep, re-run over the eleven constant bounds the
      deflater brought. Four go red at -O2 on their own: the 32768-byte
      window, the caps of 6 and 138 on code-length symbols 16 and 18, and
      the depth-limit retry. Seven survived, and the useful question for a
      survivor is cc's: not whether this program reaches the bound but
      whether a different one could. Two could and now have a fixture in
      section 6g, a de Bruijn sequence of order 3 over sixteen symbols,
      where every three-byte window appears once so the matcher finds
      nothing. It reaches the floor of 1 under HDIST, which exists because
      the field counts codes minus one and cannot say zero; without the
      floor the field says 0, carried in 5 bits as 31, and all three
      readers refuse: 5 red with the fixture, 0 without it. The same sequence with three bytes of its own middle
      appended has exactly one distance code and so reaches the pair of
      codes forced for a one-symbol alphabet; without that line the tree
      has one code of length 1 and is incomplete, which unzip 6.00, zlib
      through zipfile and zipc's own decoder all pad and accept, so the
      bytes differ and no reader here minds. t/oracle.py dynhdr counts the
      nonzero distance code lengths, 2 with the line and 1 without, and
      deleting the line is 1 red, that one.
      found: two of the survivors are over-reads invisible at -O2 and
      caught by the sanitiser, both in the match pass: the bound on
      inserting the positions inside a match, and the three-byte minimum
      before the hash. 635 passed 0 failed at -O2 each; 578 and 584 under
      make test-asan with a heap-buffer-overflow in dhash. The de Bruijn
      fixtures are what make the second reachable, since it needs a member
      whose last byte is a literal and a member ending inside a match
      never hashes its final position.
      found: three survivors are redundant rather than untested. The
      requirement that a chain link decrease is covered by the window
      check plus DCHAIN. The floor of 257 under HLIT is provably
      redundant, because the trim stops at the end-of-block symbol every
      block uses. The floor of 4 under HCLEN is neither reached nor proven
      unreachable: it needs code-length symbols 16, 17, 18 and 0 all
      unused, so a member using every literal/length and distance code
      with no run of three equal lengths, and no fixture was found.
      remains: a less greedy match finder, and more than one block per
      member. Both are size and neither is correctness.
- [x] data descriptors, read and `-D` write
      partly done: the read half is checked. zipfile's non-seekable path is
      the forge, since zip 3.0 will not write a data descriptor to a file,
      and zipc reads three stored members whose local headers carry three
      zeros, agreeing with zipinfo -v and zipfile field for field.
      found: nothing in the corpus had a data descriptor in it, and
      cmd_parse_zipinfo took zipinfo's "There are an extra 16 bytes
      preceding this file." note as the member's name. Every member after a
      data descriptor is 16 bytes further on than zipinfo counted, so two of
      the three rows were named after the note.
      found: unzip -t accepts the same archive with bit 3 cleared, where the
      three zeros in the local header are then a flat disagreement with the
      directory. Same family as it not comparing the two compressed sizes.
      landed: -D on write, section 6f, over both methods because bit 3 and
      the method are independent. The local header carries the flag and
      three zeros, the real crc and both sizes follow the data behind the
      optional 0x08074b50 signature, and the central directory carries the
      real values and the flag.
      proves: unzip -t, unzip extracting to a tree diff -r calls
      identical, testzip(), read() member by member and the directory
      diffed three ways, for -c -D and -c0 -D. The local header's own copy
      of the three fields is read out of the file rather than out of a
      ZipInfo, since every number in a ZipInfo comes from the central
      directory and zipfile cannot be asked the question. zipinfo -v
      reports "an extra 16 bytes preceding this file" for each of the ten
      members that follows a descriptor, which is Info-ZIP's own reading of
      its size.
      found: funzip is the only reader here that has to use the descriptor,
      and it cannot. It reads a member without the central directory, so
      with bit 3 set it compares against the zero CRC in the local header
      and refuses: exit 4, "invalid compressed data--crc error". It refuses
      zipfile's own data-descriptor archive in exactly the same words,
      asserted by comparing the two stderrs, so as far as the one reader
      that could tell them apart is concerned our shape is zipfile's shape.
      found: nothing reads the descriptor's contents. unzip -t needs the
      sixteen bytes to be there (with them left out and bit 3 still set, 13
      assertions go red and unzip -t is one), but a descriptor holding
      0xdeadbeef and a size of 999 is accepted by unzip -t, by testzip()
      and by zipc -T, because all three extract from the central directory.
      Asserted as a divergence rather than left as an implied check on
      twelve bytes nobody reads.
      watched red: the descriptor left out, 13; the flag left out of the
      central directory so only the local header carries it, 5, which is
      member_data's disagreement check doing its job.
- [x] Zip64: extra field, EOCD record, locator, and `-Z`
      partly done: the EOCD record and locator are checked on read, against
      an archive of 65536 empty members. That is one more than the 32-bit
      record can count, so zipfile has to write the Zip64 pair and no
      forgery is involved. A reader that ignores the locator lists 65535
      members and exits 0, which is what the count assertion is for; watched
      red that way.
      landed: the 0x0001 extra field in a central directory entry, section
      5e, which is the other half of read_extra. Three forges, because the
      field's length is not fixed and it carries only the fields that were
      saturated: all three saturated with a 24-byte field, a saturated size
      with no field at all, and two saturated sizes with room for one.
      The local header's copy of the same field was already reached, by
      zipfile's force_zip64 path.
      proves: with all three saturated, zipc, unzip -t, zipinfo -v and
      zipfile all read the real 3-byte size and the real offset out of the
      field, and the directory is diffed three ways. zipinfo -v naming the
      central-directory field is Info-ZIP saying it parsed it rather than
      ignored it.
      found: unzip -t accepts an entry whose size field says 4,294,967,295
      with no Zip64 field behind it, over a three-byte member. zipc refuses
      it on the per-member cap, which is the cap working off a declared
      size rather than a decompressed one, and zipfile names a.txt bad.
      Asserted as a divergence.
      found: read_extra's rule is "is there room", not "was the field
      saturated", because both archivers write usize and csize into the
      local header even when only one was saturated. The consequence is
      visible in the third forge: usize is corrected and csize is left
      saying 0xFFFFFFFF, which the local header then disagrees with, so
      the refusal arrives as a header disagreement rather than as anything
      about Zip64. unzip calls the field corrupt and zipfile raises; all
      three refuse, by three different routes, and that is asserted.
      watched red: the usize arm of read_extra deleted, 5.
      landed: -Z on write, section 6h. Every member gets 4.5 in its
      version-needed field, 0xFFFFFFFF in both local size fields with a
      20-byte 0x0001 field behind the name, 0xFFFFFFFF in all three
      directory fields with a 24-byte one, and the archive gets a Zip64
      end record and a locator with the 32-bit record saturated ahead of
      them.
      proves: unzip -t, unzip and zipfile both extracting to a tree diff
      -r calls identical, testzip(), read() member by member, the
      directory diffed three ways, and zipinfo -v naming a 24-byte 0x0001
      subfield on all 37 members, which is Info-ZIP saying it parsed the
      field rather than skipped it. With -0 as well, because the method
      and the Zip64 shape are independent the same way bit 3 and the
      method are. The fields are read out of the file rather than inferred
      from the sizes they resolve to: a reader ignoring the extra field
      would get the right answer too if the 32-bit fields still held the
      real numbers, so the assertion is on the 0xFFFFFFFF itself.
      found: the forges on the read side only ever graded our reading. -Z
      is the first thing that puts our own Zip64 writing in front of
      somebody else's reader, and it was accepted first time, which is
      worth recording because it is the same shape as the deflater: a
      claim nothing we believe can satisfy on its own.
      watched red: the Zip64 end record not written, 11; the locator not
      written, 11; the directory field's offset and compressed size
      swapped, 7; the local header's field left out, 6; the version left
      at 1.0 and 2.0, 1, which is the only assertion that can see it. And
      the other direction, so this cannot pass while -Z does nothing: -c
      without -Z has to write no Zip64 record and saturate nothing.
      landed: the Zip64 data descriptor, section 6i, which closes the
      item. With -Z and -D together the descriptor's two sizes are eight
      bytes each rather than four, so the record is 24 bytes and not 16,
      and the local header's 0x0001 field is written with both its sizes
      zero to match the three zeros the 32-bit fields carry.
      found: nothing in a data descriptor says which form it is in. A
      reader has to have decided that from the entry being Zip64, so there
      is no field to check the two halves of the archive against and
      agreeing with ourselves would prove nothing. What settles it is a
      third implementation writing the same shape, and zipfile does:
      through a sink whose seekable() says no, with force_zip64 on every
      member, which is a combination no archiver on this machine produces
      and which is a new writer mode in t/oracle.py. Over the round-trip
      tree both reduce to the same two lines of flag bits, local extra
      length, version needed, descriptor length, signature and the local
      field's two sizes: 0x0008 and 0x0808 at 20, 45, 24, 08074b50 and
      0/0. The second line is the non-ASCII name, where bit 11 is set too,
      and both writers set it on the same member.
      proves: unzip -t, unzip and zipfile both extracting to a tree diff
      -r calls identical, testzip(), read() member by member, the
      directory diffed three ways, and zipc -T reading zipfile's own
      Zip64-descriptor archive, which is the direction that would catch us
      reading our own convention back rather than the format's.
      found: Info-ZIP is 8 bytes out about the gap, and only about the
      gap. zipinfo -v says "an extra 16 bytes preceding this file" for a
      member that follows a 24-byte Zip64 descriptor, where the gap really
      is 24, and it says 16 for the 16-byte form as well. unzip -t and
      unzip extracting are both right, because both find the next member
      through the central directory. Asserted as a divergence.
      watched red: the descriptor written in the 4-byte form under -Z, 3,
      the shape comparison against zipfile among them; the local 0x0001
      field written with the real sizes while bit 3 is set, 3.
      found: swapping the descriptor's two sizes survives, and that is the
      divergence already recorded above arriving again. Nothing reads the
      contents of a descriptor, in either form, because all three readers
      extract from the central directory. What the shape comparison can
      see is the length, the signature and the fields around it, not the
      values inside.
- [x] oracle: unzip and zipinfo, both directions
      landed: both directions at every method and flag combination that
      exists. Reading, over archives zip wrote at -0, -1, -9 and -X and
      over zipfile's: unzip -t against -T member by member, unzip
      extracting against -x by diff -r over two destinations, and zipinfo
      -v against -tvv field for field. Writing, over the round-trip tree:
      unzip -t accepts -c0, -c, -c -D and -c0 -D, unzip extracts each to a
      tree diff -r calls identical, and zipinfo -v's reading of the
      directory is diffed against ours on all four.
      landed: funzip, which is a third Info-ZIP binary and the only reader
      here that has to use a data descriptor rather than the central
      directory. It refuses ours and zipfile's in the same words, which is
      in section 6f.
      landed: -Z, which was the one combination the oracle section named
      and nothing could grade. unzip -t accepts -c -Z and -c0 -Z, unzip
      and zipfile extract both to trees diff -r calls identical, and
      zipinfo -v's reading of the directory is diffed against ours on
      both.
      landed: -Z with -D, so every combination the oracle section names is
      graded in both directions now, and the item is closed.
- [x] oracle: Python zipfile, both directions, testzip
      done: every path this item names. testzip() returns None on the
      stored archive, the deflated one and both -D ones; read() is
      compared against the file on disk member by member on each;
      extractall() gives a tree diff -r calls identical to the input. In
      the other direction zipc reads what zipfile writes in all three of
      its modes, which is stored, deflated and the non-seekable
      data-descriptor path, plus force_zip64=True in section 5f.
      found: the writer's zip64 mode had never been called. It has been in
      t/oracle.py since it was written, this item named it, and the forge
      roster check covers the craft_ functions and says nothing about the
      writer's three modes. Four of the forges sat uncalled for weeks for
      the same reason and the roster check exists because of them; the
      writer's modes are outside what it can see, and that is the shape to
      watch rather than this instance.
      proves: four local headers with both sizes saturated and the real
      ones in a 0x0001 field, over members of six and seven bytes, written
      by a third implementation rather than forged. zipc, unzip and
      zipinfo all read the real sizes, and -x and unzip extract to
      identical trees.
      watched red: the read_extra call in member_data deleted, 4.
- [x] the malicious-archive and truncation sweeps
      partly done: the truncation sweep over every byte offset of a small
      archive, 646 cuts of a 323-byte archive written by zip -0, each fed to
      -t and -T under timeout. Every one exits 2, none on a signal, none
      hanging, and unzip -t refuses all 323 prefixes as well. Watched red by
      making a missing EOCD exit 0: 602 of the 646.
      also done: the drive rule's two directions. It refuses a single
      letter and a colon with no backslash after it as well, so a:b.txt is
      refused on purpose, which costs a legal Unix filename; unzip extracts
      that one verbatim and both sides are asserted. craft_colon_ok is the
      accept half, 12:30.log and ab:cd.txt, graded by unzip extracting them
      under their own names. Measured with the rule widened to refuse every
      colon: 240 passed, 0 failed before these went in.
      also done: the accept direction. The sweep proved only that zipc
      refuses, which accepts any amount of over-refusal: with the ".."
      rule loosened from a component that IS ".." to one that CONTAINS it,
      measured, 215 passed and 0 failed while zipc refused a..b, ..x, x..,
      ..., ..a/b and a/..b/c. unzip extracts all six under their own names,
      so dots-ok is now a forge and five assertions grade the acceptance
      against Info-ZIP. tarx had the same gap and the same loosening.
      also done: the name half of the malicious-archive sweep. Twelve of
      the fourteen forges are called now, 47 assertions: escape,
      escape-deep, absolute, backslash, backslash-mixed, drive and
      dotdot-only are refused with exit 1 and a REFUSING line naming the
      reason; nul and empty-name are exit 2, since read_cd rejects the
      directory entry before there is a member to skip; abs-canary carries
      the canary's own path and the canary is checked unmodified and unread
      by mtime and atime; backslash-ok is accepted and its bytes tested.
      found: no oracle refuses any of the twelve. unzip -t exits 0 on all
      of them, names included, because it checks CRCs and does not look at
      names. unzip extracting them writes nothing outside the destination,
      which is the half that matters, but it gets there by rewriting the
      name: ../escape becomes escape, a/b/../../../escape becomes
      a/b/escape, .. becomes __, and /escape is extracted as escape with
      exit 1. Safe by sanitising, which is the behaviour invariant 1 exists
      to rule out here.
      also done: both sweeps now prove they ran on what the offsets are
      rather than on a count under a bound. trruns -ge 600 over 646 runs
      and bn -ge 100 over 161 offsets were the two floors; with bounds
      truncated to the first 20 members, measured, bn is 123 and the floor
      is green while 17 members are not cut at. The byte sweep's count is
      the archive's own length now, and the boundary sweep requires all 37
      local header offsets and the directory offset to be among its
      offsets and every offset in the list to have been run. Those two are
      one assertion: split in two, the run count is 0 = 0 against a
      stand-in that writes no archive, and that is how it was caught.
      also done: the structural boundaries of a large archive, 644 runs
      over the 6 MB write corpus. 161 offsets from t/oracle.py's bounds,
      which reads them with zipfile: each local header's start, the end of
      its fixed part, the end of its name, the start and end of its data,
      the directory's start, the end of each entry's fixed part, the EOCD
      and one byte short of the file. Both -t and -T at every offset, under
      timeout, all exit 2, and unzip -t refuses every one of them too.
      found: a prefix of a ZIP never carries an end-of-central-directory
      record, so every cut in the byte sweep and in this one is refused by
      the backwards scan and nothing past it is reached. So each offset
      below the directory is also spliced -- the bytes up to the cut, then
      the whole directory and the EOCD -- which does carry a record, whose
      directory offset now points past the end of a shorter file. That is
      the shape that reaches cd_plausible. Deleting cd_plausible's bounds
      check kills 158 of the spliced runs with SIGSEGV and is caught by
      NOTHING else in the suite, the 646-cut byte sweep included.
      found: the first version spliced at every offset and demanded exit 2
      from all of them. The offsets at or above the directory are not that
      shape: the prefix already holds the directory the EOCD points at, so
      what follows the cut is a second copy of it and the file can be
      sound. unzip agreed with zipc on one of them, which is what showed
      the sweep was wrong rather than the reader. The response was to stop
      building those splices, which took the whole accept side of the sweep
      out with it. 77 of the 161 offsets, counted now rather than from the
      "19" this item used to claim.
      also done: those 77 are spliced and run again, 154 runs, with 0 and 2
      both allowed and a signal or a hang allowed at neither. zipc reads 80
      of them and refuses 74. unzip refuses 76 of the 77 with "not enough
      memory for bomb detection" and exit 4, which is its bomb heuristic
      running out of room rather than a judgement on the structure, so it
      is no oracle for those either way.
      found: nothing in the sweep said the splicing produced a readable
      file at any offset. Measured, with the directory spliced on from 99
      bytes past where it starts: 222 passed, 0 failed, all 322 spliced
      runs rubbish and all of them collecting the exit 2 the sweep wanted.
      The splice at the directory offset is the archive itself, byte for
      byte, so that is the accept direction: cmp against w.zip, and zipc
      and unzip listing the same members in it. The same plant now fails
      four assertions. Same shape as derx's agree() with its cmp replaced
      by true.
      also done: the two symlink forges, in section 6c. Both have safe
      NAMES, so the name rule cannot touch either, and the refusal is on
      the member's mode; see the resolver item. So all eighteen forges are
      called now.
      also done: the -x leg of the malicious sweep. All thirteen hostile
      forges are extracted rather than only tested, each into its own fresh
      destination with the destination's parent counted, which is where a
      "../escape" lands; the canary is checked unmodified and unread around
      the whole loop. The accept direction is the five safe forges extracted
      by zipc and by unzip into separate trees and diffed, with the file
      count joined to unzip's in one assertion.
      found: four of the hostile names are refused twice over. With the
      name rule unwired from -x and left on -T, 16 assertions go red and
      escape and escape-deep each put a file beside the destination, but
      absolute, dotdot-only, nul and empty-name are still refused: an
      absolute name makes the first component empty and mkdirat says ENOENT,
      and ".." as a whole name hits O_CREAT|O_EXCL on a directory that
      exists. So -T and -x share the loop, and where they would not the
      resolver catches some of it anyway.
      found: the accept direction catches the over-refusal that the
      thirteen cannot. With unsafe_name widened to refuse every backslash
      and every colon, 12 assertions go red, 6 of them in this leg.
      also done: two members with the same name, which the truncation sweep
      produces by accident and which no oracle objects to. unzip -t exits 0,
      zipfile's testzip returns None and -T exits 0, since both members
      decompress with the right CRC; the ambiguity only exists once
      something writes. unzip -o keeps the second member's bytes, zipc keeps
      the first and refuses the second on O_CREAT|O_EXCL, and the divergence
      is asserted on which bytes land rather than on the exit status.
      also done: the -x leg of both truncation sweeps, 966 runs where there
      were 644 and 969 cuts of the small archive where there were 646. Every
      cut and every below-directory splice is extracted as well as listed
      and tested, into one destination that has to be empty when the sweep
      ends; checked by the destination rather than per run, since 323
      assertions would all be making the same claim.
      found: the splices at or above the directory are not all 0 or 2 under
      -x. 40 of the 77 extract a tree and 28 exit 1, because such a splice
      leaves a partial copy of the directory in the prefix with a whole copy
      after it, so a member name repeats and the second is refused on
      O_CREAT|O_EXCL. Both numbers are counted and asserted rather than
      allowed, so a run where every splice collapsed into a refusal cannot
      hide inside the allowance; with O_EXCL dropped the 28 is 0 and the
      assertion goes red.
      found: the -x refusal check in the boundary sweep counted files where
      the byte sweep counts everything in its destination, so a defect
      creating a member's parent directories before the member was validated
      would have been invisible in one and visible in the other. Both count
      everything now. Nothing witnesses the difference inside the sweep,
      measured: with cd_plausible returning 1 unconditionally, which is what
      makes a prefix parse, nothing reaches a member at all. What does
      witness it is a truncated DEFLATE member under -x, which is checked by
      the member being absent rather than short: with the error path writing
      what it had inflated, 2 assertions go red and the member is on disk
      with 65536 of its 200000 bytes, which is what unzip leaves behind.
      also done: the accept direction for that leg, which is -x on the
      splice at the directory offset writing the corpus back to a tree
      diff -r calls identical.
      So item 17 is closed.
      also done: all forges oracle.py offers are invoked by the run, 36 at
      the time and 47 now, and
      the set is diffed against the set the module lists rather than counted
      by hand. Four had sat uncalled for weeks and the plan had claimed each
      one's property as covered. Nothing was uncalled this time, which is
      the result: the check is there so the next addition cannot be. Watched
      red by adding a forge and calling it from nowhere.
- [x] UBSan's halt flag, measured rather than read off the Makefile
      why: UBSan reports and continues by default, so a finding reaches
      stderr while the program exits with the status it would have exited
      with anyway, and a harness comparing stdout and exit status stays
      green. tarx's sanitiser build printed "shift exponent is negative"
      while reporting 283 passed and 0 failed. exitcode=86 alone does
      nothing: the code is only used if UBSan halts.
      done: SANOPT has carried halt_on_error=1 since the sanitiser build
      went in, so nothing was wrong here. What was missing is anything that
      watches the flag be load-bearing, so `make ubsan` is three runs of one
      plant, a shift by a negative amount in main: exit 86 with the flag,
      exit 2 with the finding on stderr without it, and exit 2 with nothing
      on stderr unplanted. The middle run is what makes the first mean
      something, since both end in the status -tf /dev/null produces anyway.
      It runs from make test, not only from make test-asan, because a target
      outside the suite is a target nobody runs.
      watched red: with halt_on_error removed from SANOPT the plant exits 2
      and the target names it.
      measured: what the SUITE does with a halt, which the target's own
      exit status does not say. The same plant under
      -fsanitize=address,undefined, the whole file run against it twice:
      152 passed and 320 failed with the flag, 467 passed and 5 failed
      without it. So the flag is worth 315 assertions. The five that fail
      without it all read stderr as text -- two against the empty string,
      one a refusal's message, two the first two lines of the usage text,
      which the finding now sits above -- so none of them is the sanitiser
      being noticed. A plant anywhere the suite does not read stderr would
      have left all 472 green, which is what happened to tarx.
- [x] every refusal zipc can emit, against the ones the suite provokes
      why: a refusal nothing provokes is not a failing assertion, it is an
      absent one, so no count this suite prints can report it. sqlr read
      every error format out of its own source and found 28 of 68 reached:
      forty error paths compiled and never executed by 11,982 invocations,
      five bounds checks with no file aimed at them and two guards that
      could not fire at any input. Ten of the eighteen defects recorded in
      this file were in the harness, and this is the class of harness defect
      that a passing run cannot show.
      landed: the measurement. Every diagnostic goes through die, bad, warn_
      or refuse, and each appends the format string or the refusal reason to
      $ZIPC_DIAGLOG when the environment names a file. t/diag.py pulls the
      message argument of those four out of zipc.c, plus every reason a
      function returns, and diffs the sets. The three direct fprintf(stderr)
      diagnostics were converted to warn_ so that the four reporters are the
      whole of it.
      found: 32 of 75, over a log holding 2,003 messages, so the forty-three
      that are missing are paths the corpus does not reach rather than a
      thin run. Twenty-one are the DEFLATE decoder's and nine are structural
      refusals in the directory and local-header parsers, which a cut
      archive cannot reach because the backwards scan refuses it first.
      landed: the last of the three, as `make oom` rather than as a case
      in the suite. A ulimit -v of 4 MiB against a 2 MiB archive makes
      realloc return NULL where bneed checks it, so the README's "needs an
      allocator that says no" had an answer all along, which is this
      collection's lesson about a BLOCKED note being a claim with a shelf
      life. Separate target because ASan reserves about 15 TB of shadow
      address space before main, so any limit small enough to make malloc
      fail stops the program loading: 127 with "failed to map segment from
      shared object" under -v 4000 and a ReserveShadowMemoryRange abort at
      134 under a larger one, both measured. A case in t/run.sh would
      therefore move the numerator under make test and not under make
      test-asan, and one literal cannot be right in both.
      watched red: bneed's NULL check removed, where the limited run exits
      2 with "read: Bad address" instead; and die()'s dlog call disabled,
      where the message reaches stderr and never the log, which is the arm
      saying section 9 could not count the message even with a fixture for
      it.
      found: two guards cannot fire at any input. unsafe_name's "empty name"
      is unreachable because read_cd rejects a zero-length name with exit 2
      before the name rule runs, and on the write side a name is built from
      a path that was opened. "member name longer than 65535 bytes" needs a
      64 KB name where PATH_MAX caps a path at 4096. Both checks are
      correct; neither is testable, and saying so is worth more than a
      fixture that cannot be built.
      watched red both ways: a `bad()` added under `if (0)` moves the
      denominator to 76 and fails 2, and dlog() returning early moves the
      numerator to 0 and fails 1. diag.py's own exit status is the third
      direction: a log line matching no inventory entry means the
      extraction missed a site, which was watched by appending one by hand.
      landed: the five with a case worth writing that cost nothing, in
      section 8d: a fifo in the tree, a directory opendir refuses, a write
      that fails part way on /dev/full, a directory handed to -t on stdin,
      and the two option-parser refusals. 32 -> 38. zip is the oracle for
      the first two and only for the member list: it leaves the fifo out
      and keeps the unreadable directory's entry, both times exit 0 and
      silent, where zipc says what it skipped and exits 1. No oracle for the
      other four, and zip appends .zip to a name with no extension so it
      cannot be aimed at /dev/full.
      found: the fifo case has to run under timeout. With the refusal under
      if (0), emit() opens the fifo for reading, nothing will ever write to
      it, and the whole suite stops there rather than going red. Watched
      both ways: 124 instead of 1 with the timeout, nothing at all without.
      Deleting the opendir warning instead fails 5 and takes the
      denominator with it.
      landed: the decoder's twenty-two, by section 5d. 882 archives, one
      per cut and per flipped byte of three DEFLATE streams chosen for RFC
      1951's three block types, plus one hand-packed fixed Huffman block
      whose first symbol is length code 286, which only the fixed table
      defines and which no encoder and no corrupted dynamic tree can reach.
      26 distinct messages out of the slice of the log it writes, every run
      exits 0 or 1 under timeout, and exactly three are accepted, those
      being the cuts at full length. 38 -> 60. Watched red by widening the
      length-code bound from 29 to 31: 25 messages instead of 26, and the
      section 9 count with it.
      found: one divergence in 882. unzip -t and zipfile.testzip() both
      accept fix-cut-0004, the three-byte member whose stream is one byte
      short, because its output is complete before the stream runs out and
      neither looks for the end-of-block symbol. zipc refuses it with "bad
      literal/length code" over the padding bits. Asserted by name in both
      directions rather than allowed for.
      found: nothing. make test-asan runs the same 882 under ASan and UBSan,
      which is the first time the decoder's error paths have been walked
      under a sanitizer, and reports 427 passed and no diagnostic. Said as
      measured rather than as reassurance, which is dbginfo's 3,600 mutants
      and 89 binaries all over again.
      landed: four of the nine structural refusals, in section 1a: a
      directory size that reaches past the EOCD record, an entry count the
      directory cannot hold, a Zip64 locator pointing at something that is
      not a Zip64 EOCD, and a locator naming another disk. These are the
      checks a cut archive cannot reach, which is why 1,935 truncation runs
      provoke none of them: a prefix carries no EOCD, so the backwards scan
      refuses it and nothing past the scan runs. unzip refuses all four, at
      exit 12, 3, 9 and 9, so Info-ZIP is the oracle rather than a
      divergence. 60 -> 64.
      found: zipfile accepts the entry count lie and testzip() returns
      None, because it stops when the directory runs out instead of
      comparing the count against the space. Asserted as a divergence.
      found: with the overlap check deleted, cd-overlaps is accepted at
      exit 0 rather than refused with a different message: the directory
      the EOCD describes holds one entry and reading stops there. With the
      entry-count check deleted the exit stays 2 and only the message
      changes, so the assertion naming the message is the load-bearing one
      of the pair. 5 red between them.
      landed: three more of the structural group, in the same section: two
      entries declared over a directory with room for one and a half, a
      name length of 500 over a 5-byte name, and a member whose entry says
      it is on another disk. 64 -> 67.
      found: both oracles accept the member on disk 1, and unzip extracts
      it out of this file, which is right about the bytes because the
      archive does hold them; the field it ignores is the one saying they
      are somewhere else. zipfile also accepts the 500-byte name length,
      reading the name by the length without comparing it against the end
      of the directory. Three divergences asserted.
      found: with the name-and-extra bound deleted, the 500-byte read is
      still refused, by the NUL check one line further down, with a
      different message, and nothing reaches ASan because the fixture's own
      bytes hold a NUL before the buffer ends. sockv's lesson about a
      fixture masking a planted read, arriving here as a reason the
      assertion naming the message is the load-bearing half of each pair.
      landed: the last two of the structural group, both in the local
      header: a name length of 65535, which is the field at its widest
      rather than an arbitrary value, and a compressed size of 100000 in a
      111-byte archive declared in both headers so that the bound fires and
      not the disagreement check two above it. -t exits 0 on both, since
      the directory is sound and a listing is a true answer; unzip refuses
      both at exit 12 and zipfile names a.txt as the bad member. 67 -> 69.
      landed: the two header disagreements, in section 3. Only the
      compressed size and the name had a forge, so two of the four branches
      of one rule had never run. The method one is invariant 1 at its
      sharpest: the data is stored and the local header says DEFLATE, so
      the two readings produce different FILES and not different error
      messages. unzip -t refuses that one and zipfile reads it happily out
      of the directory; both oracles accept the flag one, unzip at exit 0
      without a word. 69 -> 71.
      found: the -x leg of that section had the number of members unzip
      writes fixed at 1, which was true of both existing forges and is 3
      for the data-descriptor archive. A count that was a true statement
      about a smaller claim, caught by adding the third case.
      watched red: with the flag check deleted, 4 assertions and -x writes
      all four entries of the archive.
      landed: the write side's Zip64 refusal, by 65535 empty files, which
      is 65536 members with the directory and one more than the 32-bit EOCD
      can count. The other two conditions that reach it would mean writing
      4 GB. The README and this plan have claimed since the write side
      landed that such an archive is refused before a byte is written, and
      nothing had ever run it. 71 -> 72.
      found: the archive the refusal prevents is one both oracles read
      correctly. With the check removed, measured, zipc writes 65536
      members with a 16-bit count of 0, and unzip -Z1 and zipfile both
      report 65536, because they walk the directory rather than trust the
      count. A reader that believes the count finds no members at all, so
      the refusal is a judgement rather than a necessity, and what is
      claimed for it is only that it happens before a byte is written.
      Watched red: 4 assertions.
      landed: the other half of one message, in section 8a. descend()
      refuses on ELOOP or ENOTDIR and says "a symlink or a file is already
      in the destination where a directory has to be"; every case aimed at
      it was a symlink, so the file half of that sentence had never run. A
      plain file at s and at s/sub, two depths, 11 assertions. unzip
      refuses both at exit 2 with "exists but is not directory", so
      Info-ZIP is the oracle rather than a divergence, and neither
      extractor overwrites the file. The deep case also says the refusal is
      per member: s/a.txt is under a real directory and is written.
      This is httpd's finding asked of this resolver: its containment
      check had a second half no request could reach, and with the boundary
      test deleted a file outside the document root was served while the
      suite reported 346 passed and 0 failed.
      found: three arms that cannot fire on this kernel, which is what
      asking httpd's question properly turned up. descend refuses on
      ELOOP || ENOTDIR and Linux checks O_DIRECTORY before O_NOFOLLOW, so
      a symlink at a component is ENOTDIR and the ELOOP arm never runs:
      deleted, the suite is still 538 passed, 0 failed, where deleting
      ENOTDIR fails 8. The leaf's EEXIST || ELOOP is the same one function
      on, since O_CREAT|O_EXCL on a symlink is EEXIST by POSIX; deleting
      ELOOP is green and deleting EEXIST fails 3. And O_NOFOLLOW on the
      leaf openat makes no observable difference for that reason, which is
      the opposite of what the comment beside it claimed. All three are
      correct portable code and all three stay; what has gone is the claim
      that anything here tests them. Recorded in the README's
      cannot-fire list rather than given a fixture that cannot be built.
      landed: the one default arm in zipc.c with nothing aimed at its
      output, in section 4. method_name() returns "????" for a method it
      has no name for and -t prints it; the other two default arms are
      already provoked, being an unsupported method under -T and the
      option parser's usage text. tarx asked this question first and found
      a default arm covering two cases with one message and exit 0, so a
      member its oracle extracts went missing under a status saying the
      extraction had finished. Nothing of that shape here: -t lists the
      member at exit 0, which is a true answer about a sound directory,
      and -x exits 1 with nothing written. zipinfo is the oracle and lists
      it too, as u099 and "unknown (99)", both at exit 0. unzip -t exits
      81 and counts it skipped and zipfile raises rather than naming a bad
      member, so both statuses are written down. 9 assertions. Watched red
      with the arm returning "defl": the method column, and diag.py with
      it, since the inventory then holds that literal twice.
      remains: three, printed by the run. Two are the guards that cannot
      fire at any input, described above. The third is out of memory, which
      needs an allocator that says no: a ulimit -v small enough to make
      xmalloc fail is not the same number under the -O2 build and under the
      sanitiser build, which reserves its shadow map up front, so the suite
      cannot run one figure both ways. This line used to carry a second
      sentence listing six, left behind from when the figure was 69 of 75.
- [x] README
      why: a README that lists only successes is not finished, and this one
      is the deliverable as much as the binary is.
      done: every figure in it comes from a run rather than from arithmetic,
      and the three that moved most often are checked against each other:
      the assertion count, the stand-in count and the diagnostic inventory
      are each asserted inside the suite against a literal, so the README
      quoting them is quoting something that cannot drift silently.
      done: "What does not work" is the first section after the usage
      block, and it is the longest one. What is in it as of this commit:
      dynamic Huffman codes, -Z, one DEFLATE block per member rather than
      32 KB ones, no overwrite on extract, no mtime restored, no appending
      or member selection, and the twelve bytes inside a data descriptor
      that no reader here grades. The first of those has since landed, so
      that bullet is now about the greedy match finder.
      found: three claims in it had gone stale under this session's work
      and none of them would have failed a test. The buffer count was five
      where the deflater added a sixth; "13 mutations were planted in the
      write side" described a write side that only stored; and "method 0
      only" was still in the list of what it writes. Fixed here, and the
      figures are now the ones the run prints.
