#!/bin/bash
# zipc test harness.  Info-ZIP unzip/zip and Python's zipfile are the oracles:
# every interop claim below is checked against at least one of them, and the
# two are also checked against each other.
#
# usage: t/run.sh [path-to-zipc]
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$HERE")
ZIPC=${1:-$ROOT/zipc}
case $ZIPC in /*) ;; *) ZIPC=$(cd "$(dirname "$ZIPC")" && pwd)/$(basename "$ZIPC") ;; esac
ORACLE=$HERE/oracle.py

# Scratch carries the pid and lives under this repo.  Both halves matter: a
# fixed name means two concurrent runs of this suite delete each other's
# fixtures mid-test, and /tmp is shared with other agents and is tmpfs.
TMP=$HERE/tmp.$$
trap 'chmod -R u+rwX "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT INT TERM
rm -rf "$TMP"
mkdir -p "$TMP"

pass=0
fail=0
# Every diagnostic any zipc invocation below emits, appended here by zipc
# itself: the format string or the refusal reason rather than the rendered
# line, so section 9 can compare them against the literals in zipc.c by
# string equality.  Created empty so that a run which provokes none of them
# reports 0 rather than failing to open the file.
export ZIPC_DIAGLOG=$TMP/diag.log
: >"$ZIPC_DIAGLOG"
# Every forge t/oracle.py offers has to be used by this file.  Four of them
# sat uncalled for weeks -- crc-bad, bomb-declared, bomb-lying and the
# round-trip tree -- and each time PLAN.md claimed the suite covered what
# they are for.  So they are invoked through this wrapper, which records the
# tag, and the set is compared at the end against the set oracle.py lists.
# At run time and not by grepping this file: a list read out of the harness
# would agree with the harness whether or not the call ran, which is how
# zstdf's construct check came to hold 45 tautologies.
craft() {
	printf '%s\n' "$1" >>"$TMP/crafted"
	python3 "$ORACLE" craft "$@"
}
ok() { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
no() { fail=$((fail+1)); printf 'FAIL %s\n' "$1"; }
# assert <name> <cmd...>  -- passes if the command succeeds
assert() { local n=$1; shift; if "$@" >/dev/null 2>&1; then ok "$n"; else no "$n"; fi; }
# refute <name> <cmd...>  -- passes if the command FAILS
refute() { local n=$1; shift; if "$@" >/dev/null 2>&1; then no "$n"; else ok "$n"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (got '$2' want '$3')"; fi; }
# eqne/dfne: eq and diff with the oracle's side required to be non-empty.
# Two programs that both failed to run print the same empty string, and
# `diff` of two empty files is clean, so a comparison against an oracle that
# is not there passes.  See the refusal below for the measurement.
eqne() {
	if [ -z "$2$3" ]; then no "$1 (both sides empty: did the oracle run?)"
	else eq "$1" "$2" "$3"; fi
}
dfne() {
	if [ -s "$2" ]; then assert "$1" diff -u "$2" "$3"
	else no "$1 (the oracle's output is empty)"; fi
}
# tagged <cmd...>: the command's output, with a line naming its exit status
# appended when that status is not 0.
#
# Every reader below is read through a pipe into sort or awk, and the shell
# throws away the exit status of everything but the last stage of a pipeline.
# So a program that prints the right answer and then dies compares equal to
# one that printed it and succeeded, and so does an oracle that printed its
# answer and then failed.  Putting the status into the text being compared is
# the cheapest way to make the comparison see it.
tagged() {
	local o r
	o=$("$@" 2>/dev/null); r=$?
	[ -n "$o" ] && printf '%s\n' "$o"
	[ "$r" -eq 0 ] || printf 'EXIT %d\n' "$r"
	return 0
}

[ -x "$ZIPC" ] || { echo "no $ZIPC -- run make first"; exit 1; }

# --------------------------------------------------------------------- #
# The oracles have to be installed, or there is nothing here to grade    #
# against.                                                              #
# --------------------------------------------------------------------- #
# Info-ZIP's unzip, zip and zipinfo and Python's zipfile are the authority
# for nearly every claim below, and python3 also forges every archive no
# archiver will write.  A run without them is not a smaller run: it is a run
# whose oracle comparisons compare nothing.
#
# Measured, with the Info-ZIP binaries off PATH and nothing else changed:
# 95 passed, 25 failed, and 31 of those 95 passes name unzip, zipinfo,
# zipfile or Info-ZIP in their own description.  "write: every name, CRC and
# size matches Info-ZIP's own zip -0" was one of them, diffing two empty
# files; nine were `refute unzip -t ...` divergence checks, which pass when
# there is no unzip to disagree with.  So this refuses, like corex does when
# gdb is missing, rather than reporting a smaller green number.
miss=
for tool in unzip zip zipinfo python3; do
	command -v "$tool" >/dev/null 2>&1 || miss="$miss $tool"
done
if [ -n "$miss" ]; then
	echo "zipc: no oracle:$miss not installed" >&2
	echo "  Info-ZIP unzip 6.00 and zip 3.0 grade both directions of every" >&2
	echo "  interop claim in this suite, and python3's zipfile is the third" >&2
	echo "  reader and the forge for every crafted archive.  Without them a" >&2
	echo "  run compares program output against nothing and passes.  Install" >&2
	echo "  unzip and zip (Info-ZIP) and re-run." >&2
	exit 2
fi
# Which versions, in the output, so a run that disagrees can be read later.
# Not asserted: a newer Info-ZIP is a reason to re-read the divergences in
# section 1, not a reason to fail.
echo "oracles: $(unzip -v 2>&1 | head -1), $(zip -v 2>&1 | sed -n '2p' |
	sed 's/^This is //;s/,.*//'), python $(python3 -V 2>&1 | cut -d' ' -f2)"

# --------------------------------------------------------------------- #
# 0. the harness itself                                                 #
# --------------------------------------------------------------------- #
# Ten of the eighteen defects in this tree were in a harness, not in the
# code, so these two go first: they prove ok/no are wired to the counters
# and that a failing command really does register.
eq "harness: eq compares" "a" "a"
refute "harness: refute passes when the command fails" false
assert "harness: assert passes when the command succeeds" true

# --------------------------------------------------------------------- #
# 1. finding the end-of-central-directory record                        #
# --------------------------------------------------------------------- #
# -v on a read mode prints the located EOCD, which is the only way to test
# the backwards scan on its own, before anything parses the directory.
mkdir -p "$TMP/s/sub"
echo hi >"$TMP/s/a.txt"
echo there >"$TMP/s/sub/b.txt"
(cd "$TMP" && zip -q -r plain.zip s)

nent() { tagged "$ZIPC" -tf "$1" | wc -l; }
# Member names, sorted, from each reader.  Comparing names and not counts
# matters: two readers that both fail print nothing, and nothing equals
# nothing.  The count form of the comment test below passed with find_end
# deleted, because the plain archive it was compared against went to zero
# at the same time.
zc_names() { tagged "$ZIPC" -tf "$1" | LC_ALL=C sort; }
uz_names() { tagged unzip -Z1 "$1" | LC_ALL=C sort; }

assert "zip wrote something unzip likes" unzip -t "$TMP/plain.zip"
eqne "EOCD: entry count matches unzip" "$(nent "$TMP/plain.zip")" \
	"$(unzip -l "$TMP/plain.zip" | tail -1 | awk '{print $2}')"
eqne "EOCD: member names match unzip" "$(zc_names "$TMP/plain.zip")" \
	"$(uz_names "$TMP/plain.zip")"

# A comment pushes the EOCD away from the end of the file.
(cd "$TMP" && cp plain.zip commented.zip && \
	printf 'a comment with some length to it' | zip -q -z commented.zip)
eqne "EOCD: found behind a comment" "$(zc_names "$TMP/commented.zip")" \
	"$(uz_names "$TMP/plain.zip")"
assert "EOCD: unzip agrees the commented archive is fine" unzip -t "$TMP/commented.zip"

# The signature inside the comment, written by Info-ZIP's own zip -z, so the
# archive is one the format's own tool produces rather than one only a forge
# can make.  Where the signature sits decides whether unzip survives it:
# unzip takes the last occurrence that has 22 bytes of file after it, so a
# decoy nearer the end than that is skipped and the real record is found.
(cd "$TMP" && cp plain.zip near.zip && \
	printf 'decoy PK\005\006 tail' | zip -q -z near.zip)
assert "EOCD: zip -z wrote a signature-bearing comment unzip still reads" \
	unzip -t "$TMP/near.zip"
eqne "EOCD: signature in the comment, near the end: names match unzip" \
	"$(zc_names "$TMP/near.zip")" "$(uz_names "$TMP/near.zip")"
eqne "EOCD: ... and match the same archive without the comment" \
	"$(zc_names "$TMP/near.zip")" "$(uz_names "$TMP/plain.zip")"
# zipfile does not survive it.  _EndRecData takes the last occurrence of the
# signature with rfind(), finds 12 bytes of record where it wants 22, and
# gives up instead of scanning on, so it refuses an archive Info-ZIP wrote
# and Info-ZIP reads.
refute "EOCD: zipfile refuses it (known divergence)" \
	python3 "$ORACLE" testzip "$TMP/near.zip"

# Same writer, same comment, signature moved further from the end: now unzip
# itself latches onto the decoy.  Info-ZIP writes an archive Info-ZIP cannot
# read.  zipc requires the comment length to account for exactly the bytes
# after the record, which the decoy's does not, so it reads the archive its
# author meant.  Asserted as a divergence rather than skipped, so the day
# Info-ZIP fixes this the suite says so instead of quietly agreeing.
(cd "$TMP" && cp plain.zip far.zip && \
	printf 'decoy PK\005\006 and a tail long enough to keep going' | \
	zip -q -z far.zip)
refute "EOCD: unzip cannot read its own far decoy (known divergence)" \
	unzip -t "$TMP/far.zip"
refute "EOCD: zipfile cannot read it either (known divergence)" \
	python3 "$ORACLE" testzip "$TMP/far.zip"
# Compared against unzip's reading of the same archive without the comment,
# not against zipc's own: two readers that both fail print nothing, and the
# first version of this line passed with find_end deleted.
eqne "EOCD: zipc reads the far decoy, names as unzip reads them uncommented" \
	"$(zc_names "$TMP/far.zip")" "$(uz_names "$TMP/plain.zip")"

# The decoy as the final 22 bytes of the file: its own comment-length field
# is 0, which is correct for where it sits, so the length filter passes it
# and only "does this offset point at a central directory header" rejects it.
craft eocd-in-comment "$TMP/decoy.zip" >/dev/null
eq "EOCD: decoy as the final 22 bytes: right member" \
	"$(zc_names "$TMP/decoy.zip")" "real.txt"
refute "EOCD: unzip cannot read the adversarial decoy (known divergence)" \
	unzip -t "$TMP/decoy.zip"
refute "EOCD: zipfile cannot read it either (known divergence)" \
	python3 "$ORACLE" testzip "$TMP/decoy.zip"

# Same position, but with counts saturated the way Zip64 spells them, so the
# plausibility filter has nothing to judge and the comment length is the only
# thing left that is wrong.  Without this archive, deleting the length check
# passed all 74 of the other assertions.
craft eocd-in-comment-saturated "$TMP/sat.zip" >/dev/null
eq "EOCD: a saturated decoy is rejected on its comment length" \
	"$(zc_names "$TMP/sat.zip")" "real.txt"
refute "EOCD: unzip cannot read the saturated decoy (known divergence)" \
	unzip -t "$TMP/sat.zip"

# Not an archive at all, and an archive too short to hold an EOCD.
head -c 100 /dev/urandom >"$TMP/noise.bin"
"$ZIPC" -tf "$TMP/noise.bin" >/dev/null 2>&1
eq "EOCD: random bytes exit 2" "$?" 2
: >"$TMP/zero.bin"
"$ZIPC" -tf "$TMP/zero.bin" >/dev/null 2>&1
eq "EOCD: empty file exits 2" "$?" 2
printf 'PK\005\006' >"$TMP/sigonly.bin"
"$ZIPC" -tf "$TMP/sigonly.bin" >/dev/null 2>&1
eq "EOCD: a bare signature exits 2" "$?" 2

# --------------------------------------------------------------------- #
# 1a. structural refusals: a forged field in a sound record            #
# --------------------------------------------------------------------- #
# Seven refusals section 9 found nothing aimed at.  They are the structural
# checks a CUT archive cannot reach, which is why 1,935 truncation runs
# provoke none of them: a prefix of a ZIP carries no EOCD at all, so the
# backwards scan refuses it and nothing past the scan runs.  What reaches
# these is one forged field in a record that is otherwise sound.
#
# sqlr found five bounds checks with no file aimed at them and this is the
# same shape in the same kind of code: the parser that allocates and indexes
# from numbers it read out of the file.
#
# The third column is the oracle's exit status, which is not always a
# refusal; the two unzip accepts are called out after the loop.
for case in \
	'cd-overlaps:12:central directory overlaps' \
	'cd-entries-lie:3:1000 central directory entries declared' \
	'zip64-loc-bad:9:is not a Zip64 end-of-central-directory record' \
	'zip64-loc-disk:9:multi-disk Zip64 archive is not supported' \
	'cd-entry-past-end:3:entry 1 starts past the end of the directory' \
	'cd-fields-past-end:51:name, extra and comment (500+0+0) run past' \
	'cd-member-disk:0:member 0 lives on disk 1'
do
	tag=${case%%:*}; rest=${case#*:}; uzx=${rest%%:*}; msg=${rest#*:}
	craft "$tag" "$TMP/$tag.zip" >/dev/null
	"$ZIPC" -tf "$TMP/$tag.zip" >/dev/null 2>"$TMP/$tag.err"
	eq "bounds: $tag exits 2" "$?" 2
	assert "bounds: $tag ... saying what was wrong with the record" \
		grep -qF "$msg" "$TMP/$tag.err"
	# -t lists a hostile archive wherever it can, but these are not a
	# hostile member in a readable archive: the record that says where the
	# members are is the thing that is wrong, so there is nothing to list
	# and both modes refuse.
	"$ZIPC" -Tf "$TMP/$tag.zip" >/dev/null 2>&1
	eq "bounds: $tag ... and -T agrees" "$?" 2
	unzip -tqq "$TMP/$tag.zip" >/dev/null 2>&1
	eq "bounds: $tag ... unzip's verdict is exit $uzx" "$?" "$uzx"
done
# Both oracles accept a member that says it is on another disk, and unzip
# extracts it from this one.  It is right about the bytes, since the archive
# does hold them, and the field it is ignoring is the one that says they are
# in a file that is not this one.  zipc refuses rather than read a local
# header at an offset it has been told is in a different part.
eq "bounds: unzip extracts the member on disk 1 anyway (known divergence)" \
	"$(unzip -p "$TMP/cd-member-disk.zip" a.txt)" "hi"
eq "bounds: zipfile accepts it too (known divergence)" \
	"$(python3 "$ORACLE" testzip "$TMP/cd-member-disk.zip")" OK
# zipfile also lets a name length of 500 over a 5-byte name through, because
# it reads the name by the length and never compares it against the end of
# the directory; unzip refuses that one.
eq "bounds: ... and a name length past the end of the directory (known divergence)" \
	"$(python3 "$ORACLE" testzip "$TMP/cd-fields-past-end.zip")" OK
# zipfile is the one that lets the count lie through: 1000 declared entries
# over 51 bytes of directory is accepted and testzip() returns None, because
# it stops reading when the directory runs out instead of comparing the
# count against the space.
eq "bounds: zipfile accepts the entry count lie (known divergence)" \
	"$(python3 "$ORACLE" testzip "$TMP/cd-entries-lie.zip")" OK

# --------------------------------------------------------------------- #
# 2. the central directory, three implementations compared               #
# --------------------------------------------------------------------- #
# zipc -tvv, zipfile and zipinfo -v all print name/method/crc/csize/usize/
# local-header-offset.  Diffing all three against each other is the point:
# any two agreeing could be two readings of the same wrong idea.
# Two commands, so the status of the first is the one the pipeline loses.
zi_info() {
	zipinfo -v "$1" >"$TMP/zi.raw" 2>/dev/null || echo "EXIT zipinfo $?"
	tagged python3 "$ORACLE" parse-zipinfo <"$TMP/zi.raw"
}
zc_info() { tagged "$ZIPC" -tvvf "$1" | LC_ALL=C sort; }
py_info() { tagged python3 "$ORACLE" info "$1" | LC_ALL=C sort; }

cd_agree() {
	local tag=$1 z=$2
	zc_info "$z" >"$TMP/zc.txt" 2>"$TMP/zc.err"
	py_info "$z" >"$TMP/py.txt" 2>/dev/null
	zi_info "$z" >"$TMP/zi.txt" 2>/dev/null
	dfne "$tag: central directory, zipc == zipfile" \
		"$TMP/py.txt" "$TMP/zc.txt"
	dfne "$tag: central directory, zipc == zipinfo -v" \
		"$TMP/zi.txt" "$TMP/zc.txt"
}

for how in 0 1 9; do
	(cd "$TMP" && rm -f "cd$how.zip" && zip -q "-$how" -r "cd$how.zip" s)
	cd_agree "zip -$how" "$TMP/cd$how.zip"
done
(cd "$TMP" && rm -f cdX.zip && zip -q -X -r cdX.zip s)
cd_agree "zip -X" "$TMP/cdX.zip"

# -t with no -v is just names, and must equal zipfile's.
"$ZIPC" -tf "$TMP/cd9.zip" | LC_ALL=C sort >"$TMP/zc.names"
python3 "$ORACLE" names "$TMP/cd9.zip" | LC_ALL=C sort >"$TMP/py.names"
dfne "names: zipc == zipfile" "$TMP/py.names" "$TMP/zc.names"
eq "names: member count" "$(wc -l <"$TMP/zc.names")" 4

# An entry whose signature is wrong: the directory is not optional structure,
# so this is exit 2 and not a skipped member.
python3 "$ORACLE" corrupt-cd-sig "$TMP/cd9.zip" "$TMP/cdsig.zip" >/dev/null
"$ZIPC" -tf "$TMP/cdsig.zip" >/dev/null 2>&1
eq "central dir: a wrong entry signature exits 2" "$?" 2

# --------------------------------------------------------------------- #
# 3. local file headers, checked against the central directory          #
# --------------------------------------------------------------------- #
# -T locates each member's data through its local header and checks that the
# header agrees with the directory.  It does not yet decompress anything.
for how in 0 9 X; do
	assert "zip -$how: every local header agrees" "$ZIPC" -Tf "$TMP/cd$how.zip"
done

# The disagreement cases.  Info-ZIP detects the size one too (it warns and
# exits 1), which is the agreement worth having: zipc is not inventing a
# stricter rule than the format's own tool applies.
craft local-disagrees "$TMP/ld.zip" >/dev/null
"$ZIPC" -Tf "$TMP/ld.zip" >/dev/null 2>"$TMP/ld.err"
eq "local header: a size disagreement exits 1" "$?" 1
assert "local header: ... and says which numbers disagree" \
	grep -q 'local header says crc .* central directory says' "$TMP/ld.err"
assert "local header: ... and says it used the central directory" \
	grep -q 'using the central directory' "$TMP/ld.err"
refute "local header: unzip -t also rejects the size disagreement" \
	unzip -t "$TMP/ld.zip"

craft local-name-differs "$TMP/ln.zip" >/dev/null
"$ZIPC" -Tf "$TMP/ln.zip" >/dev/null 2>"$TMP/ln.err"
eq "local header: a name disagreement exits 1" "$?" 1
assert "local header: ... and is reported as a refusal" \
	grep -q 'REFUSING.*names a different member' "$TMP/ln.err"

# The other two fields the two headers can disagree about, which section 9
# found nothing aimed at: the compression method and bit 3.  Only the size
# and the name had a forge, so two of the four branches of the same rule had
# never run.
#
# The method one is invariant 1 at its sharpest.  The data is stored, the
# local header says DEFLATE: believing one header inflates the bytes and
# believing the other copies them, so the two readings produce different
# FILES rather than different error messages.
craft method-disagrees "$TMP/md.zip" >/dev/null
"$ZIPC" -Tf "$TMP/md.zip" >/dev/null 2>"$TMP/md.err"
eq "local header: a method disagreement exits 1" "$?" 1
assert "local header: ... named as a refusal" \
	grep -q 'REFUSING.*disagree about the compression method' "$TMP/md.err"
refute "local header: unzip -t rejects the method disagreement too" \
	unzip -t "$TMP/md.zip"
eq "local header: ... where zipfile reads it happily (known divergence)" \
	"$(python3 "$ORACLE" testzip "$TMP/md.zip")" OK

# Bit 3 cleared in the local headers and left set in the directory.  Not the
# same as datadesc-unflagged, which clears it in both and so disagrees about
# the SIZES: here the flag itself disagrees, and the refusal has to come
# before the sizes are compared, because with bit 3 set three zeros in the
# local header are legitimate.  Both oracles accept this one, unzip at exit
# 0 without a word.
craft datadesc-half "$TMP/dh.zip" >/dev/null
"$ZIPC" -Tf "$TMP/dh.zip" >/dev/null 2>"$TMP/dh.err"
eq "local header: a data-descriptor flag disagreement exits 1" "$?" 1
eq "local header: ... once per member, all three" \
	"$(grep -c 'disagree about the data-descriptor flag' "$TMP/dh.err")" 3
assert "local header: unzip accepts it, exit 0 (known divergence)" \
	unzip -tqq "$TMP/dh.zip"
eq "local header: ... and so does zipfile (known divergence)" \
	"$(python3 "$ORACLE" testzip "$TMP/dh.zip")" OK

# The same two under -x, which is the mode invariant 1 is actually about: a
# disagreement between the two headers is a refusal to WRITE, and nothing
# lands.  Both oracles keep going.  unzip warns on the size one and extracts
# the member, exit 1, and on the name one it says it is "continuing with the
# central filename version" and exits 0, which is the choice invariant 1
# makes as well -- it just does not write the file afterwards.  Checked here
# rather than in section 8 because the fixtures and the rule are here, and
# because the -T assertions above cannot see a write either way.
# The third field is how many members unzip writes, which is not 1 for the
# data-descriptor forge: it has three, and a count fixed at 1 would have
# been a true statement about a smaller claim.
for case in ld:1:'a size' ln:1:'a name' md:1:'a method' dh:3:'a flag'; do
	tag=${case%%:*}; rest=${case#*:}; uzn=${rest%%:*}; what=${rest#*:}
	rm -rf "$TMP/x$tag" "$TMP/u$tag"
	mkdir -p "$TMP/x$tag" "$TMP/u$tag"
	"$ZIPC" -x -C "$TMP/x$tag" -f "$TMP/$tag.zip" >/dev/null 2>&1
	eq "-x: $what disagreement is exit 1 with nothing written" \
		"$? $(find "$TMP/x$tag" -mindepth 1 | wc -l)" "1 0"
	unzip -qq -o -d "$TMP/u$tag" "$TMP/$tag.zip" >/dev/null 2>&1
	eq "-x: ... where unzip writes the member anyway (known divergence)" \
		"$(find "$TMP/u$tag" -type f | wc -l)" "$uzn"
done

# A local header offset pointing outside the archive, and one pointing at
# the wrong signature: structural, so exit 2 rather than a skipped member.
python3 "$ORACLE" corrupt-local-off "$TMP/cd9.zip" "$TMP/loff.zip" >/dev/null
"$ZIPC" -Tf "$TMP/loff.zip" >/dev/null 2>&1
eq "local header: an offset outside the archive exits 2" "$?" 2
python3 "$ORACLE" corrupt-local-sig "$TMP/cd9.zip" "$TMP/lsig.zip" >/dev/null
"$ZIPC" -Tf "$TMP/lsig.zip" >/dev/null 2>&1
eq "local header: a wrong signature exits 2" "$?" 2

# The last two of the nine structural refusals section 9 found nothing aimed
# at, and the two that are in the local header rather than in the directory.
# A name length of 65535, which is the widest the field can be rather than
# an arbitrary value, and a compressed size of 100000 in a 111-byte archive,
# declared in BOTH headers so that what fires is the bound and not the
# local-against-central disagreement two checks above it.
#
# -t exits 0 on both, which is the difference between these and section 1a:
# the directory is sound, so a listing is a true answer and only the mode
# that goes to the member refuses.  Both oracles refuse both.
for case in \
	'local-fields-past-end:name and extra field run past the end' \
	'csize-past-end:100000 compressed bytes at 0x23 run past the end'
do
	tag=${case%%:*}; msg=${case#*:}
	craft "$tag" "$TMP/$tag.zip" >/dev/null
	"$ZIPC" -tf "$TMP/$tag.zip" >/dev/null 2>&1
	eq "local header: $tag still lists, exit 0" "$?" 0
	"$ZIPC" -Tf "$TMP/$tag.zip" >/dev/null 2>"$TMP/$tag.err"
	eq "local header: $tag ... and -T exits 2" "$?" 2
	assert "local header: $tag ... naming the field that runs past" \
		grep -qF "$msg" "$TMP/$tag.err"
	unzip -tqq "$TMP/$tag.zip" >/dev/null 2>&1
	eq "local header: $tag ... unzip refuses it, exit 12" "$?" 12
	eq "local header: $tag ... zipfile names the bad member" \
		"$(python3 "$ORACLE" testzip "$TMP/$tag.zip")" "BAD a.txt"
done

# --------------------------------------------------------------------- #
# 4. STORE: the bytes come out, and the CRC we compute is the CRC in    #
#    the directory -- which Info-ZIP wrote and we did not               #
# --------------------------------------------------------------------- #
# -Tv prints name, the CRC-32 zipc computed over the decompressed bytes, and
# the length.  Compared against zipinfo -v's declared CRC and size, so the
# number zipc computes is checked against a number Info-ZIP put there.
crc_agree() {
	local tag=$1 z=$2
	tagged "$ZIPC" -Tvf "$z" | LC_ALL=C sort >"$TMP/crc.zc"
	# Directories, and only directories, are dropped: zipc does not
	# decompress them.  Filtering on "size is zero" instead would also
	# drop the empty-file member, which is exactly the case most likely
	# to be wrong.
	zi_info "$z" | awk -F'\t' '$1 !~ /\/$/ {
		printf "%s\t%08x\t%d\n", $1, $3, $5 }' | LC_ALL=C sort >"$TMP/crc.zi"
	dfne "$tag: computed CRC and size == zipinfo's declared" \
		"$TMP/crc.zi" "$TMP/crc.zc"
}
crc_agree "zip -0" "$TMP/cd0.zip"

# Bytes, not just checksums: a stored member's data must be exactly the file.
# (The full tree round-trip is section 8; this is the one-member version, so
# that STORE is proven byte-exact before DEFLATE is added on top of it.)
(cd "$TMP" && rm -f one.zip && zip -q -0 one.zip s/a.txt)
mkdir -p "$TMP/onex"
assert "STORE: unzip extracts the one stored member" \
	unzip -q -o -d "$TMP/onex" "$TMP/one.zip"
assert "STORE: ... byte-identical" cmp "$TMP/s/a.txt" "$TMP/onex/s/a.txt"

# A stored member whose two sizes differ is refused rather than copied.
craft store-size-mismatch "$TMP/ssm.zip" >/dev/null
"$ZIPC" -Tf "$TMP/ssm.zip" >/dev/null 2>"$TMP/ssm.err"
eq "STORE: differing compressed/uncompressed sizes exit 1" "$?" 1
assert "STORE: ... and say so" \
	grep -q 'different compressed and uncompressed sizes' "$TMP/ssm.err"

# An encrypted member is refused, not silently extracted as garbage.
craft encrypted "$TMP/enc.zip" >/dev/null
"$ZIPC" -Tf "$TMP/enc.zip" >/dev/null 2>"$TMP/enc.err"
eq "encrypted member exits 1" "$?" 1
assert "encrypted member says it is unsupported" \
	grep -q 'encrypted' "$TMP/enc.err"

# A method we do not implement is refused by name, not guessed at.
craft method99 "$TMP/m99.zip" >/dev/null
"$ZIPC" -Tf "$TMP/m99.zip" >/dev/null 2>"$TMP/m99.err"
eq "unknown compression method exits 1" "$?" 1
assert "unknown compression method says so" \
	grep -q 'unsupported compression method' "$TMP/m99.err"

# The other end of the same archive, which is zipc.c's one default arm with
# nothing aimed at its output: method_name() returns "????" for a method it
# has no name for, and -t prints that.  tarx found a default arm covering
# two cases with one message and exit 0, so a member its oracle extracts
# went missing under a status saying the extraction had finished; the
# question asked here is what each of the three default arms in zipc.c
# answers with.  This one is a true answer and the other two are already
# provoked (an unsupported method under -T, and the option parser's usage
# text), and the listing is the one nothing looked at.
#
# Info-ZIP is the oracle and lists it too: `zipinfo` prints the method as
# u099 and `zipinfo -v` as "unknown (99)", both at exit 0.  A directory
# that parses is a listable archive whatever its members say they are
# compressed with.
"$ZIPC" -tvf "$TMP/m99.zip" >"$TMP/m99.out" 2>/dev/null
eq "method 99: -t lists it and exits 0, since the directory is sound" "$?" 0
eq "method 99: ... with the method column as ???? rather than a guess" \
	"$(awk '$NF=="m.txt"{print $1}' "$TMP/m99.out")" '????'
zipinfo "$TMP/m99.zip" >"$TMP/m99.zi" 2>&1
eq "method 99: zipinfo lists it and exits 0 as well" "$?" 0
assert "method 99: ... naming the method unknown (99), not a method it has" \
	grep -q 'compression method:  *unknown (99)' \
	<(zipinfo -v "$TMP/m99.zip")
# And what the two that cannot read it do, so the statuses are written down
# rather than assumed equal.  unzip -t is exit 81 and counts the member as
# skipped; zipfile raises rather than returning a bad member from testzip().
unzip -t "$TMP/m99.zip" >"$TMP/m99.uz" 2>&1
eq "method 99: unzip -t exits 81, not 0 and not 1 (known divergence)" "$?" 81
assert "method 99: ... saying it skipped the member" \
	grep -q 'skipping: m.txt' "$TMP/m99.uz"
refute "method 99: zipfile cannot test it at all, it raises" \
	python3 "$ORACLE" testzip "$TMP/m99.zip"
# -x is the half that would be data loss if the default arm were silent: the
# member cannot be decompressed, so nothing is written and the status says
# a member was skipped.
mkdir -p "$TMP/m99x"
"$ZIPC" -x -C "$TMP/m99x" -f "$TMP/m99.zip" >/dev/null 2>&1
eq "method 99: -x exits 1 rather than 0 with the member missing" "$?" 1
eq "method 99: ... having written nothing" \
	"$(find "$TMP/m99x" -mindepth 1 | wc -l)" 0

# --------------------------------------------------------------------- #
# 5. DEFLATE, decoder vendored from ../inflate                          #
# --------------------------------------------------------------------- #
# The tree for this section has one member of each awkward kind: a file that
# compresses badly (urandom, so DEFLATE falls back to stored blocks), one
# that compresses extremely well, an empty file, and a nested path.
mkdir -p "$TMP/d/sub"
head -c 200000 /dev/urandom >"$TMP/d/random.bin"
python3 -c "import sys; open(sys.argv[1],'w').write('hello world, text\n'*9000)" \
	"$TMP/d/squishy.txt"
: >"$TMP/d/empty"
printf 'nested\n' >"$TMP/d/sub/deep.txt"
printf 'bin\000\001\377\000data' >"$TMP/d/binary.dat"

for how in 1 6 9; do
	(cd "$TMP" && rm -f "d$how.zip" && zip -q "-$how" -r "d$how.zip" d)
	crc_agree "zip -$how deflate" "$TMP/d$how.zip"
done

# Every level of zip, and zipfile's deflate too, must inflate to the right
# CRC.  The CRC comes out of the archive, so this is checked against a
# number Info-ZIP and zlib computed, not one zipc chose.
python3 "$ORACLE" write "$TMP/pyd.zip" "$TMP/d" deflate >/dev/null
crc_agree "zipfile deflate" "$TMP/pyd.zip"
python3 "$ORACLE" write "$TMP/pys.zip" "$TMP/d" store >/dev/null
crc_agree "zipfile store" "$TMP/pys.zip"

# A DEFLATE stream cut short.  Deterministic, unlike a byte flip -- the
# stream genuinely ends mid-block, so the decoder has to say so rather than
# read past the member into the next one or into the central directory.
python3 "$ORACLE" cut-deflate "$TMP/d9.zip" "$TMP/dcut.zip" >/dev/null
"$ZIPC" -Tf "$TMP/dcut.zip" >/dev/null 2>"$TMP/dcut.err"
eq "DEFLATE: a stream cut short exits 1, not 0" "$?" 1
assert "DEFLATE: ... and says it was truncated" grep -q truncated "$TMP/dcut.err"
refute "DEFLATE: unzip -t rejects it too" unzip -t "$TMP/dcut.zip"

# A member whose bytes are intact and whose declared CRC-32 is not.  -T
# computed the CRC for several commits and printed it without ever comparing
# it, so an archive both oracles call corrupt came out of -T at exit 0.  The
# crc_agree checks above could not see it: they diff zipc's computed CRC
# against zipinfo's declared one themselves, which is the comparison zipc was
# not doing.
craft crc-bad "$TMP/cbad.zip" >/dev/null
"$ZIPC" -Tf "$TMP/cbad.zip" >/dev/null 2>"$TMP/cbad.err"
eq "CRC: a member whose CRC does not match its bytes exits 1" "$?" 1
assert "CRC: ... and says both numbers" \
	grep -q 'CRC-32 is .*central directory says' "$TMP/cbad.err"
refute "CRC: unzip -t rejects it too" unzip -t "$TMP/cbad.zip"
eq "CRC: zipfile names it as the bad member too" \
	"$(python3 "$ORACLE" testzip "$TMP/cbad.zip")" "BAD good.txt"

# --------------------------------------------------------------------- #
# 5a. data descriptors: the sizes come after the data                   #
# --------------------------------------------------------------------- #
# General-purpose bit 3 means the local header's crc and both sizes are
# zero and the real ones follow the member.  zip 3.0 will not write that to
# a file, so zipfile's non-seekable path is the forge; the archive is still
# one an independent implementation produced and unzip reads.
#
# Everything zipc extracts comes from the central directory (invariant 1),
# so reading these needs no new parsing.  What it needs is for the
# local-against-central check in section 3 not to fire on three zeros that
# are correct.  The unflagged variant below is what makes that branch
# load-bearing rather than merely unexercised: identical archive, bit 3
# cleared everywhere, and then the same three zeros are a disagreement.
craft datadesc "$TMP/dd.zip" >/dev/null
eq "datadesc: all three members carry bit 3" \
	"$(python3 "$ORACLE" flags "$TMP/dd.zip" | grep -c '0x0008')" 3
assert "datadesc: unzip -t reads the archive zipfile wrote" \
	unzip -tqq "$TMP/dd.zip"
assert "datadesc: zipc -T reads it too" "$ZIPC" -Tf "$TMP/dd.zip"
cd_agree "datadesc" "$TMP/dd.zip"
crc_agree "datadesc" "$TMP/dd.zip"

craft datadesc-unflagged "$TMP/ddu.zip" >/dev/null
"$ZIPC" -Tf "$TMP/ddu.zip" >/dev/null 2>"$TMP/ddu.err"
eq "datadesc: with bit 3 cleared the same zeros are a disagreement" "$?" 1
assert "datadesc: ... reported as zeros against the directory's numbers" \
	grep -q 'local header says crc 00000000 csize 0 usize 0' "$TMP/ddu.err"
assert "datadesc: unzip -t accepts the unflagged one (known divergence)" \
	unzip -tqq "$TMP/ddu.zip"

# --------------------------------------------------------------------- #
# 5b. the declared-size caps                                            #
# --------------------------------------------------------------------- #
# Invariant 3: a header that lies about how big a member is must be refused
# before anything is decompressed.  Both archives below are sixteen bytes of
# real deflate with a size field rewritten in the directory and the local
# header, so there is nothing wrong with the data and nothing to find by
# decompressing it.
#
# Neither oracle objects to either one, which is why these are asserted as
# divergences and not skipped.  unzip -t exits 0 on a member declaring three
# gigabytes and producing sixteen bytes, and zipfile's testzip returns None:
# the declared uncompressed size is not checked against the output by either,
# the same shape as unzip -t not comparing the two compressed sizes.
craft bomb-declared "$TMP/bd.zip" >/dev/null
"$ZIPC" -Tf "$TMP/bd.zip" >/dev/null 2>"$TMP/bd.err"
eq "caps: a member declaring 3 GiB exits 1" "$?" 1
assert "caps: ... naming the per-member cap" \
	grep -q 'over the 1073741824-byte per-member cap' "$TMP/bd.err"
assert "caps: unzip -t accepts it (known divergence)" unzip -t "$TMP/bd.zip"
eq "caps: zipfile testzip accepts it too (known divergence)" \
	"$(python3 "$ORACLE" testzip "$TMP/bd.zip")" OK

# Twenty members, each declaring 200 MiB.  No single one is over the
# per-member cap, so only the running total can refuse this.
craft bomb-total "$TMP/bt.zip" >/dev/null
"$ZIPC" -Tf "$TMP/bt.zip" >/dev/null 2>"$TMP/bt.err"
eq "caps: twenty members under the per-member cap, over the total, exit 1" \
	"$?" 1
assert "caps: ... naming the whole-archive cap" \
	grep -q 'over the 2147483648-byte cap' "$TMP/bt.err"
assert "caps: unzip -t accepts that one too (known divergence)" \
	unzip -t "$TMP/bt.zip"

# The other direction of a lying size field, which the declared-size caps
# cannot see: a small declared size and a 4 MiB stream behind it.  The caps
# wave it through, and the output limit handed to the decompressor is what
# has to stop it, mid-inflate.
#
# craft_bomb_lying had been sitting in t/oracle.py uncalled since it was
# written, like craft_bomb_declared and craft_crc_bad before it, so the
# limit was claimed in PLAN.md and exercised by nothing.  It works.
#
# Both oracles object to this one, which the three bombs above are
# divergences about, and they get there the other way round: unzip inflates
# all 4 MiB and reports a bad CRC, exit 2, and zipfile's testzip names the
# member.  So the exit status alone does not distinguish stopping at 1024
# bytes from inflating four megabytes and then checking the CRC, and the
# message is what pins it.  With the limit removed that is exactly what
# zipc would do, and it would still exit 1.
craft bomb-lying "$TMP/bl.zip" >/dev/null
"$ZIPC" -Tf "$TMP/bl.zip" >/dev/null 2>"$TMP/bl.err"
eq "caps: a member declaring 1 KiB with 4 MiB behind it exits 1" "$?" 1
assert "caps: ... stopped by the output limit, not by the CRC afterwards" \
	grep -q 'REFUSING: decompressed output exceeds its declared size' \
		"$TMP/bl.err"
refute "caps: ... and nothing about a CRC, which would mean it inflated it all" \
	grep -q 'CRC' "$TMP/bl.err"
unzip -tqq "$TMP/bl.zip" >/dev/null 2>&1
eq "caps: unzip inflates all of it and reports a bad CRC, exit 2" "$?" 2
eq "caps: zipfile testzip names the member too" \
	"$(python3 "$ORACLE" testzip "$TMP/bl.zip")" "BAD liar"

# The expansion ratio, which is the cap the other two cannot stand in for:
# 64 MiB of real zeros, declared honestly, under the per-member cap and under
# the whole-archive cap, and it inflates to 64 MiB of zeros if you let it.
#
# The ratio only applies above a size floor, and that is not a loophole, it
# is what makes the rule honest.  Measured on these fixtures: this member
# deflates 1029:1 at level 6 but 229:1 at level 1, while d/squishy.txt, which
# is real text, goes 376:1.  A bare ratio cap set below the bomb's worst case
# refuses honest files, so the floor does the separating and the ratio only
# judges members big enough for the expansion to matter.
craft bomb-ratio "$TMP/br.zip" >/dev/null
"$ZIPC" -Tf "$TMP/br.zip" >/dev/null 2>"$TMP/br.err"
eq "caps: 64 MiB of honest zeros exits 1 on the expansion ratio" "$?" 1
assert "caps: ... naming the ratio and the floor it applies above" \
	grep -q 'over the 50:1 cap for a member above 8388608 bytes' "$TMP/br.err"
assert "caps: unzip -t inflates all 64 MiB of it without objecting (known divergence)" \
	unzip -tqq "$TMP/br.zip"
eq "caps: zipfile testzip does too (known divergence)" \
	"$(python3 "$ORACLE" testzip "$TMP/br.zip")" OK

# The same member below the floor, which must be accepted.  Without this the
# rule could be "refuse anything that compresses well" and the suite would
# agree with it, while -T refused the corpus.
craft bomb-ratio "$TMP/br4.zip" 4 >/dev/null
"$ZIPC" -Tvf "$TMP/br4.zip" >"$TMP/br4.out" 2>"$TMP/br4.err"
eq "caps: 4 MiB of the same zeros is under the floor and accepted" "$?" 0
eq "caps: ... and all 4 MiB of it came out" \
	"$(awk -F'\t' '$1=="zeros"{print $3}' "$TMP/br4.out")" 4194304
# And an honest member whose ratio is higher than the 64 MiB bomb's at
# level 1, decompressed by -T in section 5 above: the cap must not have
# touched it.
eq "caps: a real 376:1 member is not refused for its ratio" \
	"$("$ZIPC" -Tvf "$TMP/d9.zip" | awk -F'\t' '$1=="d/squishy.txt"{print $3}')" \
	162000

# The cap's value, which the three fixtures above do not pin at all.  They
# are 1029:1, 376:1 and a member under the floor, so every setting from 2:1
# to 1028:1 refuses and accepts exactly the same archives: measured, with
# RATIO_CAP changed from 50 to 2 and nothing else touched, 381 passed and 0
# failed.  A 2:1 cap refuses any member over 8 MiB that does not halve,
# which is most real data, and nothing in the suite could tell.
#
# Same shape as vtparse's `agree >= 65536 - 328`, where 229 codepoints of
# slack hid a width bug across 63 of them, and as the mode rule in section
# 6c, where making the rule over-strict was invisible until a fixture was
# built for the accept side.  So two members above the floor, one on each
# side of 50:1: 16 MiB of urandom and zeros mixed to aim at a ratio, with
# the sizes the forge achieved printed and asserted rather than assumed.
#
# This pins the cap to the range 44..54 rather than to 50. A setting of 48
# or 52 is still invisible, and saying so is cheaper than two more 16 MiB
# fixtures for a number that is a judgement call to within a few per cent.
edge45=$(craft ratio-edge "$TMP/e45.zip" 45 | head -1)
edge55=$(craft ratio-edge "$TMP/e55.zip" 55 | head -1)
eq "caps: the forge aimed below the cap and landed at 44:1" \
	"$(echo "$edge45" | awk '{print ($3 >= 40 && $3 < 50) ? "in" : $3}')" in
eq "caps: ... and above it at 54:1" \
	"$(echo "$edge55" | awk '{print ($3 > 50 && $3 <= 60) ? "in" : $3}')" in
"$ZIPC" -Tvf "$TMP/e45.zip" >"$TMP/e45.out" 2>"$TMP/e45.err"
eq "caps: 16 MiB at 44:1, over the floor and under the cap, is accepted" "$?" 0
eq "caps: ... and all 16 MiB of it came out" \
	"$(awk -F'\t' '$1=="edge"{print $3}' "$TMP/e45.out")" 16777216
"$ZIPC" -Tvf "$TMP/e55.zip" >/dev/null 2>"$TMP/e55.err"
eq "caps: 16 MiB at 54:1, over the floor and over the cap, is refused" "$?" 1
assert "caps: ... naming the ratio it measured" \
	grep -q 'expands 54:1, over the 50:1 cap' "$TMP/e55.err"
assert "caps: unzip -t accepts the 44:1 member (agreement)" \
	unzip -tqq "$TMP/e45.zip"
assert "caps: ... and the 54:1 member too (known divergence)" \
	unzip -tqq "$TMP/e55.zip"

# --------------------------------------------------------------------- #
# 5c. the Zip64 end-of-central-directory record                         #
# --------------------------------------------------------------------- #
# 65536 members, one more than the 32-bit EOCD can count.  zipfile has to
# write the Zip64 record and its locator, and the 32-bit record beside them
# says 0xFFFF.  So a reader that ignores the Zip64 record lists 65535
# members, finds nothing wrong, and exits 0: the member it dropped is the
# assertion, not an error message.
#
# This is the whole-archive half of Zip64; the per-member half is in 5e.
craft zip64-eocd "$TMP/z64.zip" >/dev/null
z64rec=$(printf 'PK\006\006'); z64loc=$(printf 'PK\006\007')
assert "zip64: the archive carries a Zip64 EOCD record" \
	grep -qa "$z64rec" "$TMP/z64.zip"
assert "zip64: ... and its locator" grep -qa "$z64loc" "$TMP/z64.zip"
eq "zip64: the 32-bit record says 65535 and zipc lists 65536" \
	"$(tagged "$ZIPC" -tf "$TMP/z64.zip" | wc -l)" 65536
"$ZIPC" -tf "$TMP/z64.zip" | LC_ALL=C sort >"$TMP/z64.zc"
python3 "$ORACLE" names "$TMP/z64.zip" | LC_ALL=C sort >"$TMP/z64.py"
unzip -Z1 "$TMP/z64.zip" | LC_ALL=C sort >"$TMP/z64.uz"
dfne "zip64: every name matches zipfile's" "$TMP/z64.py" "$TMP/z64.zc"
dfne "zip64: every name matches unzip's" "$TMP/z64.uz" "$TMP/z64.zc"
assert "zip64: unzip -t accepts it" unzip -tqq "$TMP/z64.zip"

# --------------------------------------------------------------------- #
# 5e. the Zip64 extra field in a central directory entry                #
# --------------------------------------------------------------------- #
# The per-member half of Zip64, and the other half of read_extra.  The
# local header's copy of it is reached by zipfile's force_zip64 path, which
# saturates the two sizes there and puts the real ones in a 0x0001 field;
# the central directory's copy is reached by no archive either archiver
# will write without 4 GB of data behind it, so it is forged.
#
# Three shapes, because the field's length is not fixed: it carries only the
# fields that were saturated, in the order uncompressed size, compressed
# size, local header offset.
craft zip64-extra "$TMP/z64x.zip" >/dev/null
"$ZIPC" -tvvf "$TMP/z64x.zip" >"$TMP/z64x.out" 2>"$TMP/z64x.err"
eq "zip64 extra: all three fields saturated, -t exits 0" "$?" 0
eq "zip64 extra: ... and the real size and offset come out of the field" 	"$(awk -F'	' '$1=="a.txt"{print $4" "$5" "$6}' "$TMP/z64x.out")" "3 3 0"
cd_agree "zip64 extra" "$TMP/z64x.zip"
assert "zip64 extra: unzip -t accepts it" unzip -tqq "$TMP/z64x.zip"
assert "zip64 extra: ... and -T reads the member through it" 	"$ZIPC" -Tf "$TMP/z64x.zip"
assert "zip64 extra: zipinfo -v reports the central-directory field" 	grep -q 'central-directory extra field contains' 	<(zipinfo -v "$TMP/z64x.zip")

# A saturated size with no extra field to correct it.  The entry then says a
# three-byte member is 4,294,967,295 bytes long, which is what the
# per-member cap is for: it is read off the directory before anything is
# decompressed.  unzip -t accepts the archive, which is the divergence;
# zipfile names a.txt as the bad member.
craft zip64-missing "$TMP/z64m.zip" >/dev/null
"$ZIPC" -Tf "$TMP/z64m.zip" >/dev/null 2>"$TMP/z64m.err"
eq "zip64 extra: a saturated size with no field exits 1" "$?" 1
assert "zip64 extra: ... refused on the per-member cap, by the declared size" 	grep -q 'declares 4294967295 bytes, over the 1073741824-byte per-member cap' 	"$TMP/z64m.err"
assert "zip64 extra: unzip -t accepts that one (known divergence)" 	unzip -tqq "$TMP/z64m.zip"
eq "zip64 extra: zipfile names a.txt as the bad member instead" 	"$(python3 "$ORACLE" testzip "$TMP/z64m.zip")" "BAD a.txt"

# Two saturated sizes and room in the field for one of them.  read_extra's
# rule is "is there room", not "was this field saturated", because Info-ZIP
# and zipfile both write usize and csize into the local header even when
# only one was saturated.  So the uncompressed size is corrected and the
# compressed size is left saying 0xFFFFFFFF, which the local header then
# disagrees with.  All three readers refuse: unzip calls the extra field
# corrupt, zipfile raises rather than returning a bad member.
craft zip64-short "$TMP/z64s.zip" >/dev/null
"$ZIPC" -Tf "$TMP/z64s.zip" >/dev/null 2>"$TMP/z64s.err"
eq "zip64 extra: a field with room for one of two sizes exits 1" "$?" 1
assert "zip64 extra: ... reported as the local header disagreeing" 	grep -q 'csize 4294967295' "$TMP/z64s.err"
refute "zip64 extra: unzip -t refuses it too" unzip -tqq "$TMP/z64s.zip"
assert "zip64 extra: ... calling the extra field corrupt" 	grep -q 'extra field (type: 0x0001) corrupt' 	<(unzip -t "$TMP/z64s.zip" 2>&1)
refute "zip64 extra: and zipfile raises rather than naming a bad member" 	python3 "$ORACLE" testzip "$TMP/z64s.zip"

# --------------------------------------------------------------------- #
# 5f. the Zip64 extra field in a LOCAL header, written by zipfile       #
# --------------------------------------------------------------------- #
# The same field one record earlier, and not forged: zipfile's
# force_zip64=True saturates both sizes in the local header and puts the
# real ones in a 0x0001 field, over members of a few bytes.  So the
# archive is one a third implementation chose to write, and read_extra is
# reached through member_data rather than through read_cd.
#
# t/oracle.py's writer has had this mode since it was written and nothing
# called it.  The forge roster check covers the craft_ functions and says
# nothing about the writer's three modes, which is how a mode stays
# uncalled while the plan names it as covered: four of oracle.py's forges
# sat uncalled for weeks for the same reason.
mkdir -p "$TMP/z64l/sub"
printf 'hello\n' >"$TMP/z64l/a.txt"
printf 'nested\n' >"$TMP/z64l/sub/b.txt"
: >"$TMP/z64l/empty"
python3 -I -c "open('$TMP/z64l/sq', 'w').write('squish me\n' * 3000)"
assert "zip64 local: zipfile wrote it with force_zip64" \
	python3 "$ORACLE" write "$TMP/z64l.zip" "$TMP/z64l" zip64
python3 "$ORACLE" localhdr "$TMP/z64l.zip" >"$TMP/z64l.lh"
eq "zip64 local: all four local headers saturate both sizes" \
	"$(awk -F'\t' '$4==4294967295 && $5==4294967295' "$TMP/z64l.lh" | \
		wc -l)" 4
cd_agree "zip64 local" "$TMP/z64l.zip"
assert "zip64 local: unzip -t accepts it" unzip -tqq "$TMP/z64l.zip"
assert "zip64 local: zipc -T reads every member through the field" \
	"$ZIPC" -Tf "$TMP/z64l.zip"
rm -rf "$TMP/z64lx" "$TMP/z64lu"
mkdir -p "$TMP/z64lx" "$TMP/z64lu"
"$ZIPC" -x -C "$TMP/z64lx" -f "$TMP/z64l.zip" >/dev/null 2>&1
eq "zip64 local: -x exits 0" "$?" 0
assert "zip64 local: ... to the tree that went in" \
	diff -r "$TMP/z64l" "$TMP/z64lx"
assert "zip64 local: unzip extracts it to the same tree" \
	unzip -qq -o -d "$TMP/z64lu" "$TMP/z64l.zip"
assert "zip64 local: ... and the two destinations are identical" \
	diff -r "$TMP/z64lu" "$TMP/z64lx"

# --------------------------------------------------------------------- #
# 5d. the decoder's refusals: every cut and every flip of three streams #
# --------------------------------------------------------------------- #
# Section 9 found twenty-one refusals in the DEFLATE decoder that nothing
# here had ever provoked, which is most of the decoder's error paths.  There
# was one corrupt stream in the whole suite and it was cut in half: every
# other deflated member in the corpus is one zip or zipfile wrote correctly,
# so the decoder had been read by the suite and never pushed off a rail.
#
# The forge builds one archive per cut and per flipped byte of three
# streams, picked for RFC 1951's three block types: a dynamic Huffman block,
# the smallest stream zlib will emit, and stored blocks.  The cut at zero
# bytes is in the range on purpose, since that is a member declaring output
# and carrying no stream.  One more is packed by hand, a fixed Huffman block
# whose first symbol is length code 286, because no encoder assigns 286 and
# a corrupted dynamic tree cannot reach that refusal either.
#
# This is the truncation sweep of section 7 one level down: there it is the
# archive that is cut at every offset, here it is the compressed stream
# inside a member.
dcn=$(python3 "$ORACLE" deflate-corpus "$TMP/dcorp")
eq "DEFLATE sweep: the forge built 882 archives" "$dcn" 882
dcbefore=$(wc -l <"$ZIPC_DIAGLOG")
dcruns=0 dcodd=0 dcacc=0 dcdis=
: >"$TMP/dcorp.odd"
for f in "$TMP"/dcorp/*.zip; do
	timeout 20 "$ZIPC" -Tf "$f" >/dev/null 2>&1; a=$?
	unzip -tqq "$f" >/dev/null 2>&1; b=$?
	dcruns=$((dcruns+1))
	[ "$a" -eq 0 ] && dcacc=$((dcacc+1))
	case $a in
	0 | 1) ;;
	*) dcodd=$((dcodd+1))
	   echo "${f##*/}: exit $a" >>"$TMP/dcorp.odd" ;;
	esac
	if { [ "$a" -eq 0 ] && [ "$b" -ne 0 ]; } ||
	   { [ "$a" -ne 0 ] && [ "$b" -eq 0 ]; }; then
		dcdis="$dcdis ${f##*/}"
	fi
done
eq "DEFLATE sweep: every one of the 882 was run" "$dcruns" 882
# Exit 2 would be a parse failure on an archive whose structure is sound,
# anything above 2 a crash, a timeout or a sanitiser halt.  The names are
# printed because a count alone does not say which stream broke it.
eq "DEFLATE sweep: every run exits 0 or 1, no crash, no hang" "$dcodd" 0
[ "$dcodd" -eq 0 ] || sed -n 1,10p "$TMP/dcorp.odd"
# The three that must be accepted are the cuts at full length, which are the
# original archives.  Without this the sweep would pass just as well against
# a decoder that refused everything.
eq "DEFLATE sweep: the three uncut streams are accepted, and nothing else" \
	"$dcacc" 3
# One divergence in 882, asserted by name rather than allowed for: the fixed
# stream one byte short.  unzip and zipfile both accept it, because the
# member's three bytes are already decoded by then and neither looks for the
# end-of-block symbol; zipc reads on, finds the padding, and refuses with
# "bad literal/length code".  Same strictness as the trailing-bytes refusal.
eq "DEFLATE sweep: zipc and unzip differ about exactly one of the 882" \
	"$dcdis" " fix-cut-0004.zip"
assert "DEFLATE sweep: ... and both oracles accept that one" \
	unzip -tqq "$TMP/dcorp/fix-cut-0004.zip"
eq "DEFLATE sweep: ... zipfile too" \
	"$(python3 "$ORACLE" testzip "$TMP/dcorp/fix-cut-0004.zip")" OK
eq "DEFLATE sweep: ... where zipc calls the padding a bad code" \
	"$("$ZIPC" -Tf "$TMP/dcorp/fix-cut-0004.zip" 2>&1 >/dev/null |
	   sed 's/.*: //')" "bad literal/length code"
# What the sweep was for: 26 distinct messages out of the slice of the
# diagnostic log it wrote, which is every refusal the decoder has plus the
# output cap, the CRC mismatch and the generic wrapper.  Against a literal,
# because this is the number section 9 moved by 22 and the one that would
# fall silently if a stream stopped reaching a rail.
eq "DEFLATE sweep: 26 distinct diagnostics out of the decoder" \
	"$(tail -n +$((dcbefore+1)) "$ZIPC_DIAGLOG" | LC_ALL=C sort -u | wc -l)" 26

# --------------------------------------------------------------------- #
# 6. writing: -c -0, stored members                                     #
# --------------------------------------------------------------------- #
# The point of this section is that the archive is graded by programs that
# did not write it.  zipc reading its own output proves only that one
# program agrees with itself, so that check is last and is labelled as what
# it is; everything above it is unzip, zipinfo and zipfile.
#
# oracle.py's `tree` is the corpus: an empty file, an empty directory, a
# 200-character path, a file with spaces, a file of every byte value, a
# 300 KB file that compresses badly, a 1.6 MB one that compresses extremely
# well, a 5 MB one in between, and a name with a diaeresis in it.  A round
# trip over an empty archive, or one file of no bytes, would pass against
# almost any defect.
mkdir -p "$TMP/wt"
# Checked, not just run: cmd_tree had a wrong length assertion in it and
# died half way through building the tree, leaving the three largest files
# out.  Nothing noticed, because the exit status of the forge was thrown
# away and every assertion below still passed over the smaller corpus.
assert "write: the round-trip tree was built" \
	python3 "$ORACLE" tree "$TMP/wt/w"
eq "write: ... with all eleven files in it" \
	"$(find "$TMP/wt/w" -type f | wc -l)" 11
(cd "$TMP/wt" && "$ZIPC" -c0 -f ../w.zip w) 2>"$TMP/w.err"
eq "write: -c0 exits 0" "$?" 0
eq "write: ... and says nothing on stderr" "$(cat "$TMP/w.err")" ""

assert "write: unzip -t accepts the archive" unzip -tqq "$TMP/w.zip"
eq "write: zipfile testzip finds no bad member" \
	"$(python3 "$ORACLE" testzip "$TMP/w.zip")" OK

# The central directory we wrote, read back by both oracles and by zipc, all
# three compared field for field.
cd_agree "write" "$TMP/w.zip"

# Content, not just structure.  Two independent extractors, each diffed
# against the tree that went in: this is the round trip.
mkdir -p "$TMP/ux"
assert "write: unzip extracts it" unzip -qq -o -d "$TMP/ux" "$TMP/w.zip"
assert "write: ... to a tree identical to the input" diff -r "$TMP/wt" "$TMP/ux"
python3 "$ORACLE" extract "$TMP/w.zip" "$TMP/px" >/dev/null
assert "write: zipfile extracts to an identical tree too" \
	diff -r "$TMP/wt" "$TMP/px"
assert "write: zipfile read() equals the file on disk, member by member" \
	python3 "$ORACLE" verify "$TMP/w.zip" "$TMP/wt"

# Every CRC and size we wrote, against the ones Info-ZIP computes for the
# same tree.  zip -0 stores too, so the member set and every content-derived
# number must match exactly; only the offsets and the extra fields differ.
# This is the check that the CRC in our directory is the file's CRC and not
# merely a number our own reader agrees with.
(cd "$TMP/wt" && rm -f ../iz.zip && zip -q -0 -X -r ../iz.zip w)
crcsize() { zi_info "$1" | awk -F'\t' '{printf "%s\t%s\t%s\n",$1,$3,$5}' |
	LC_ALL=C sort; }
crcsize "$TMP/w.zip" >"$TMP/w.crc"
crcsize "$TMP/iz.zip" >"$TMP/iz.crc"
dfne "write: every name, CRC and size matches Info-ZIP's own zip -0" \
	"$TMP/iz.crc" "$TMP/w.crc"

# Member order.  PLAN.md says directories are recursed in sorted order, and
# the archive has to say so too: readdir order is the filesystem's business
# and an archive of the same tree that comes out in a different order on
# another machine cannot be compared with anything.  Info-ZIP is no oracle
# for this -- zip -r writes files before subdirectories, in neither sorted
# nor readdir order -- so this is our contract, read back by zipfile.
#
# Through dfne, because the two sides of this diff come out of the same
# file: with no archive to read, zipfile printed nothing, sort printed
# nothing, and `diff` of two empty files is clean.  This assertion passed
# against a zipc that writes no archive at all.  tarx found the same shape
# over two empty directories, where seven of its byte-identical interop
# claims passed against an emptied fixture, and httpd found it over two
# empty files.
#
# "Sorted" needs saying precisely, and this assertion used to compare
# against a plain byte sort of the whole path.  zipc sorts each directory's
# entries and recurses, which is byte order with `/` compared BELOW every
# other character: w/a/b/c/deep.txt comes before w/a..b/..x, because the
# writer is inside w/a when it reaches either.  A plain sort puts a..b
# first, since `.` is 0x2E and `/` is 0x2F.  The two agreed over every name
# in the corpus until it gained a..b, and the old comparison was a true
# statement about a weaker claim than it read as.  The tr demotes `/` to
# 0x01 on both sides of the sort.
python3 "$ORACLE" names "$TMP/w.zip" >"$TMP/w.order"
tr '/' '\1' <"$TMP/w.order" | LC_ALL=C sort | tr '\1' '/' >"$TMP/w.sorted"
dfne "write: members are in sorted order, not readdir order" \
	"$TMP/w.sorted" "$TMP/w.order"
# And the corpus has to hold a name where the two orders differ, or the
# line above is back to being the weaker claim and nothing says so.
LC_ALL=C sort "$TMP/w.order" >"$TMP/w.flatsorted"
refute "write: ... in an order a plain byte sort of the paths gets wrong" \
	cmp -s "$TMP/w.flatsorted" "$TMP/w.order"

# The empty file has to survive: it is the member a writer most easily
# drops, and a suite that only counts members would not see it.
eq "write: the empty member is present and zero length" \
	"$("$ZIPC" -tvvf "$TMP/w.zip" | awk -F'\t' '$1=="w/empty"{print $4" "$5}')" \
	"0 0"
eq "write: the empty directory is present, with a trailing slash" \
	"$(unzip -Z1 "$TMP/w.zip" | grep -c '^w/emptydir/$')" 1

# The non-ASCII name.  Without general-purpose bit 11 zipfile decodes the
# name as cp437 and extracts a file called something else, so the diff above
# would fail -- but only on that one member, which is why the flag is also
# asserted directly.
eq "write: bit 11 is set on the UTF-8 name" \
	"$(python3 "$ORACLE" flags "$TMP/w.zip" | awk -F'\t' '/n..n-ascii/{print $2}')" \
	"0x0800"
eq "write: bit 11 is not set on the ASCII names" \
	"$(python3 "$ORACLE" flags "$TMP/w.zip" | awk -F'\t' '$2!="0x0000"' | wc -l)" 1
eq "write: unzip lists the non-ASCII name too" \
	"$(unzip -Z1 "$TMP/w.zip" | LC_ALL=C grep -c 'n..n-ascii.txt')" 1

# A name that is NOT valid UTF-8.  The filesystem will hold one, and the
# format says a name is bytes, so zipc stores the bytes and leaves bit 11
# clear.  unzip writes those bytes back out.  zipfile cannot: it decodes an
# unflagged name as cp437, so Python's idea of the name differs from the
# bytes in the file.  Asserted as a divergence rather than avoided.
mkdir -p "$TMP/wl"
printf 'latin-1, not utf-8\n' >"$TMP/wl/$(printf 'l\344tin1.txt')"
(cd "$TMP" && "$ZIPC" -c0 -f l.zip wl) 2>/dev/null
eq "latin1: zipc writes the name as bytes" \
	"$(python3 "$ORACLE" rawnames "$TMP/l.zip" | grep -cF 'l\xe4tin1.txt')" 1
# Counted the positive way round.  "no member has bit 11 set" is also true
# of an archive with no members, and of a file that is not there at all.
eq "latin1: ... with bit 11 clear, on both members" \
	"$(python3 "$ORACLE" flags "$TMP/l.zip" | awk -F'\t' '$2=="0x0000"' | wc -l)" 2
assert "latin1: unzip -t accepts it" unzip -tqq "$TMP/l.zip"
# zipfile opening it at all is the assertion that bit 11 was not set on a
# name that is not UTF-8: with the flag on, zipfile raises decoding the
# central directory and every check below it goes quietly vacuous.
eq "latin1: zipfile can still open the archive" \
	"$(python3 "$ORACLE" names "$TMP/l.zip" | wc -l)" 2
mkdir -p "$TMP/lx"
unzip -qq -o -d "$TMP/lx" "$TMP/l.zip"
assert "latin1: unzip extracts the name byte for byte" diff -r "$TMP/wl" "$TMP/lx/wl"
python3 "$ORACLE" extract "$TMP/l.zip" "$TMP/lp" >/dev/null
# The count first, because the refute below passes when the two trees are
# both absent: `diff -r` on a directory that is not there fails, and a
# refute reads that as the divergence it is looking for.  So this assertion
# is the one that has to go red if zipfile extracted nothing.
eq "latin1: zipfile extracted the member under its own idea of the name" \
	"$(find "$TMP/lp" -type f | wc -l)" 1
refute "latin1: zipfile decodes it as cp437 instead, so its tree differs" \
	diff -r "$TMP/wl" "$TMP/lp/wl"

# DOS date and time.  Two fields, five bit-packed numbers, and a range that
# starts in 1980, so the clamp is a branch that a tree of files created
# today never reaches.
touch -d '2001-02-03 04:05:06' "$TMP/wt/w/a/hello.txt"
touch -d '@0' "$TMP/wt/w/empty"		# 1970, before the epoch of the field
(cd "$TMP/wt" && "$ZIPC" -c0 -f ../wd.zip w)
eq "write: the mtime is written as a DOS date and time" \
	"$("$ZIPC" -tvf "$TMP/wd.zip" | awk '$NF=="w/a/hello.txt"{print $6" "$7}')" \
	"2001-02-03 04:05:06"
eq "write: a pre-1980 mtime is clamped to 1980-01-01, not wrapped" \
	"$("$ZIPC" -tvf "$TMP/wd.zip" | awk '$NF=="w/empty"{print $6" "$7}')" \
	"1980-01-01 00:00:00"
eq "write: ... and unzip reads the same clamped date" \
	"$(unzip -l "$TMP/wd.zip" | awk '$NF=="w/empty"{print $2}')" "1980-01-01"

# Two runs over the same tree have to produce the same bytes, or nothing
# downstream can be compared against anything.  readdir order is the
# filesystem's business, which is why add_path sorts.
(cd "$TMP/wt" && "$ZIPC" -c0 -f ../w2.zip w)
assert "write: the same tree twice gives byte-identical archives" \
	cmp "$TMP/wd.zip" "$TMP/w2.zip"
# ... and the archive on stdout is the same archive.
(cd "$TMP/wt" && "$ZIPC" -c0 w >../w3.zip)
assert "write: -f FILE and stdout agree byte for byte" \
	cmp "$TMP/wd.zip" "$TMP/w3.zip"

# What -c refuses.  Invariant 2 in PLAN.md is about extraction, but an
# archive full of names that climb out of the destination is one this tool
# is not going to produce either.
ln -sf /etc/hostname "$TMP/wt/w/link"
for case in "abs:/etc/hostname:an absolute path" \
	    "dotdot:../wt:a \"..\" component" \
	    "link:w/link:a symbolic link"; do
	tag=${case%%:*}; rest=${case#*:}; arg=${rest%%:*}; want=${rest#*:}
	(cd "$TMP/wt" && "$ZIPC" -c0 -f "../ref.$tag.zip" "$arg") 2>"$TMP/ref.err"
	eq "write: $tag is refused, exit 1" "$?" 1
	assert "write: ... and says why: $want" \
		grep -qF "REFUSING unsafe member" "$TMP/ref.err"
	assert "write: ... naming the reason" grep -qF "$want" "$TMP/ref.err"
done
rm -f "$TMP/wt/w/link"
# A refused member must not be in the archive either: the refusal is not
# just a message printed beside the file being added anyway.  Every member
# was refused, so what is written is a 22-byte end-of-central-directory
# record and nothing else, and zipfile opening it is what separates that
# from no archive at all -- "no members" is also what an absent file and an
# unparseable one report.
eq "write: what -c0 wrote with every member refused is still an archive" \
	"$(python3 "$ORACLE" testzip "$TMP/ref.link.zip" 2>/dev/null)" OK
eq "write: the refused symlink is not in the archive" \
	"$(python3 "$ORACLE" names "$TMP/ref.link.zip" | wc -l)" 0

(cd "$TMP/wt" && "$ZIPC" -c0 -f ../missing.zip w/nosuchfile) 2>"$TMP/ms.err"
eq "write: an unreadable path exits 1" "$?" 1
assert "write: ... and says it was skipped" grep -q skipped "$TMP/ms.err"

# zipc reading its own output.  Last, and worth little on its own: it is
# here so that a change that breaks both halves in the same direction still
# has to get past the eleven oracle checks above.
assert "write: zipc -T accepts its own archive (self-agreement only)" \
	"$ZIPC" -Tf "$TMP/w.zip"

# --------------------------------------------------------------------- #
# 6a. two refusals the README claims, measured                          #
# --------------------------------------------------------------------- #
# A nonzero disk number.  Nothing writes a single-part archive that says it
# is part of a set, so this is forged, and unzip refuses it too.
craft multidisk "$TMP/md.zip" >/dev/null
"$ZIPC" -tf "$TMP/md.zip" >/dev/null 2>"$TMP/md.err"
eq "multi-disk: a nonzero disk number exits 2" "$?" 2
assert "multi-disk: ... and says which disk it was told it is on" \
	grep -q 'multi-disk archives are not supported (disk 1 of 0)' "$TMP/md.err"
refute "multi-disk: unzip refuses it too" unzip -t "$TMP/md.zip"


# --------------------------------------------------------------------- #
# 6b. the malicious-archive sweep, on the names                         #
# --------------------------------------------------------------------- #
# Invariant 2, as much of it as can be judged from a member's name.  These
# forges have been sitting in t/oracle.py uncalled since they were written,
# and the measurement recorded in PLAN.md was that -T accepted ten of the
# twelve.
#
# zipfile writes the name verbatim, which is how they are built; no
# archiver will produce one.  Each case asserts the exit status, a REFUSING
# line naming the reason, and -- after the loop -- that nothing was written
# anywhere and that a file outside the destination was neither modified nor
# read.
#
# What the oracles do with them, measured, not assumed.  `unzip -t` exits 0
# on all twelve, including the embedded NUL and the empty name, because it
# checks CRCs and does not look at names at all.  `unzip` extracting them
# writes nothing outside the destination, which is the important half, but it
# gets there by rewriting the name: `../escape` is extracted as `escape`,
# `a/b/../../../escape` as `a/b/escape`, `..` as `__`, and the absolute
# `/escape` as `escape` with exit 1.  So no oracle refuses these archives,
# and the one that is safe about them is safe by sanitising. zipc refuses,
# because a file written under a name that is not the one in the listing is
# the defect invariant 1 is about.
mkdir -p "$TMP/mal"
canary=$TMP/canary
printf 'do not touch\n' >"$canary"
# Both stamps set to the same old time, so relatime will update atime on a
# read: with atime newer than mtime the kernel may skip the update and the
# atime half of the canary would check nothing.
touch -d '2001-02-03 04:05:06' "$canary"
can_m=$(stat -c %Y "$canary"); can_a=$(stat -c %X "$canary")

# tag:reason.  The reason is the text the refusal has to name, so a rule
# that refuses everything for the wrong reason does not pass.
for case in 'escape:a ".." component' \
	    'escape-deep:a ".." component' \
	    'absolute:an absolute path' \
	    'backslash:a ".." component' \
	    'backslash-mixed:a ".." component' \
	    'drive:a drive letter' \
	    'drive-bare:a drive letter' \
	    'dotdot-only:a ".." component'; do
	tag=${case%%:*}; want=${case#*:}
	craft "$tag" "$TMP/mal/$tag.zip" >/dev/null
	"$ZIPC" -Tf "$TMP/mal/$tag.zip" >/dev/null 2>"$TMP/mal/$tag.err"
	eq "malicious: $tag is refused, exit 1" "$?" 1
	assert "malicious: $tag ... with a REFUSING line" \
		grep -qF "REFUSING unsafe member" "$TMP/mal/$tag.err"
	assert "malicious: $tag ... naming the reason ($want)" \
		grep -qF "$want" "$TMP/mal/$tag.err"
	assert "malicious: unzip -t accepts $tag (known divergence)" \
		unzip -tqq "$TMP/mal/$tag.zip"
done

# The absolute path aimed at one named file rather than at "somewhere
# outside", so the canary assertions below are about that exact path.
ZIPC_CANARY=$canary craft abs-canary "$TMP/mal/can.zip" \
	>/dev/null
"$ZIPC" -Tf "$TMP/mal/can.zip" >/dev/null 2>"$TMP/mal/can.err"
eq "malicious: an absolute path naming the canary is refused, exit 1" "$?" 1
assert "malicious: ... naming the canary in the refusal" \
	grep -qF "$canary" "$TMP/mal/can.err"
eq "malicious: the canary was not modified" "$(stat -c %Y "$canary")" "$can_m"
eq "malicious: the canary was not read either (atime)" \
	"$(stat -c %X "$canary")" "$can_a"
eq "malicious: -T wrote nothing beside the archives at all" \
	"$(find "$TMP/mal" -mindepth 1 ! -name '*.zip' ! -name '*.err' |
		wc -l)" 0

# Two that are exit 2 and not a member refusal, because read_cd rejects the
# directory entry before there is a member to skip.  A NUL in a
# length-counted name field means the name is two names and which one a
# reader believes depends on where it stops; an empty name is not a name.
# Both are unparseable archives rather than hostile members, and the
# distinction is in the exit status a caller reads: 2 is "this file is not a
# zip", 1 is "this zip has something in it I will not do".
craft empty-name "$TMP/mal/en.zip" >/dev/null
"$ZIPC" -Tf "$TMP/mal/en.zip" >/dev/null 2>"$TMP/mal/en.err"
eq "malicious: an empty member name exits 2" "$?" 2
assert "malicious: ... saying the entry has an empty name" \
	grep -q 'has an empty name' "$TMP/mal/en.err"
assert "malicious: unzip -t accepts the empty name (known divergence)" \
	unzip -tqq "$TMP/mal/en.zip"

craft nul "$TMP/mal/nul.zip" >/dev/null
"$ZIPC" -Tf "$TMP/mal/nul.zip" >/dev/null 2>"$TMP/mal/nul.err"
eq "malicious: a NUL in the name exits 2" "$?" 2
assert "malicious: ... saying the name has a NUL in it" \
	grep -q 'NUL in its name' "$TMP/mal/nul.err"
assert "malicious: unzip -t accepts that one too (known divergence)" \
	unzip -tqq "$TMP/mal/nul.zip"

# The backslash that does not escape.  Without this the rule could be
# "refuse every backslash", which is safe and wrong: a backslash is an
# ordinary character in a Unix filename and the suite would not notice.
craft backslash-ok "$TMP/mal/ok.zip" >/dev/null
"$ZIPC" -Tvf "$TMP/mal/ok.zip" >"$TMP/mal/ok.out" 2>"$TMP/mal/ok.err"
eq "malicious: a backslash that does not escape is accepted, exit 0" "$?" 0
eq "malicious: ... and its five bytes are tested" \
	"$(awk -F'\t' '{print $1" "$3}' "$TMP/mal/ok.out")" 'weird\name.txt 5'
assert "malicious: unzip -t accepts it as well" unzip -tqq "$TMP/mal/ok.zip"

# Names that contain ".." and escape nothing, which is the accept direction
# the rest of this section does not have.  Twelve forges that only ever
# prove zipc refuses cannot tell a rule that refuses the right names from
# one that refuses too many, and the loose version of this rule is one word
# away: a component that CONTAINS ".." rather than one that IS "..".
# Measured here before the assertion was written, with the rule loosened
# that way and nothing else changed: 215 passed, 0 failed, while zipc
# refused all six of these.  tarx had the same gap and the same loosening
# left its fifteen hostile archives green.
#
# Info-ZIP is the authority for calling them safe: `unzip` extracts all six
# under their own names, with none of the rewriting it does to `../escape`.
# The same for the drive rule, which refuses a single letter and a colon
# whether or not a backslash follows.  `a:b.txt` is one legal filename here
# and "b.txt on drive A" on Windows, so drive-bare above is refused on
# purpose and unzip on Unix extracts it; without these two the rule could
# be "refuse every colon", and a colon is an ordinary character in a Unix
# filename.
colons=$(printf '%s\n' 12:30.log ab:cd.txt)
craft colon-ok "$TMP/mal/colon.zip" >/dev/null
"$ZIPC" -Tvf "$TMP/mal/colon.zip" >"$TMP/mal/colon.out" 2>"$TMP/mal/colon.err"
eq "malicious: a colon that is not a drive letter is accepted, exit 0" "$?" 0
eq "malicious: ... and both names are tested" \
	"$(awk -F'\t' '{print $1}' "$TMP/mal/colon.out" | LC_ALL=C sort)" "$colons"
assert "malicious: unzip -t accepts the colon names" unzip -tqq "$TMP/mal/colon.zip"
mkdir -p "$TMP/mal/colon-out"
(cd "$TMP/mal/colon-out" && unzip -qq "$TMP/mal/colon.zip")
eq "malicious: ... and unzip extracts them under those names" \
	"$(cd "$TMP/mal/colon-out" && find . -type f | sed 's|^\./||' |
		LC_ALL=C sort)" "$colons"

dots=$(printf '%s\n' ... ..a/b ..x a..b a/..b/c x..)
craft dots-ok "$TMP/mal/dots.zip" >/dev/null
"$ZIPC" -Tvf "$TMP/mal/dots.zip" >"$TMP/mal/dots.out" 2>"$TMP/mal/dots.err"
eq "malicious: six safe names containing \"..\" are accepted, exit 0" "$?" 0
eq "malicious: ... and all six are tested under their own names" \
	"$(awk -F'\t' '{print $1}' "$TMP/mal/dots.out" | LC_ALL=C sort)" "$dots"
assert "malicious: unzip -t accepts them" unzip -tqq "$TMP/mal/dots.zip"
mkdir -p "$TMP/mal/dots-out"
(cd "$TMP/mal/dots-out" && unzip -qq "$TMP/mal/dots.zip")
eq "malicious: ... and unzip extracts them, exit 0" "$?" 0
eq "malicious: ... under those names, none of them rewritten" \
	"$(cd "$TMP/mal/dots-out" && find . -type f | sed 's|^\./||' |
		LC_ALL=C sort)" "$dots"

# --------------------------------------------------------------------- #
# 6c. the two symlink forges, which no name rule can reach              #
# --------------------------------------------------------------------- #
# A symlink member is S_IFLNK in the top 16 bits of external_attr with the
# target as the member's data.  Both names below are perfectly safe, so
# section 6b's rule cannot see either of them; the refusal is on the mode.
# These two forges had been sitting in t/oracle.py uncalled, and the one
# assertion that did use `symlink` pinned -T testing the target string's
# CRC like any other member's, which is what unzip -t does.
#
# PLAN.md's non-goals refuse a symlink member outright rather than analyse
# its target, which removes the class instead of the instance, and -c
# already refuses one by its st_mode.  -T refuses one now as well: it is
# what -x will be built on, and a refusal that only arrives with the
# resolver is a refusal nothing can test today.
craft symlink "$TMP/mal/sl.zip" >/dev/null
"$ZIPC" -Tf "$TMP/mal/sl.zip" >/dev/null 2>"$TMP/mal/sl.err"
eq "symlink: a symlink member is refused, exit 1" "$?" 1
assert "symlink: ... named as a symbolic link" \
	grep -qF 'REFUSING unsafe member link: a symbolic link' "$TMP/mal/sl.err"
assert "symlink: unzip -t accepts it, CRC of a target string (known divergence)" \
	unzip -tqq "$TMP/mal/sl.zip"
# What unzip extracting it does, measured: it creates the link, pointing
# wherever the member said.  Nothing is written through it here, so that is
# not an escape by itself; it is the first half of the attack below.
mkdir -p "$TMP/mal/sx"
(cd "$TMP/mal/sx" && unzip -qq "$TMP/mal/sl.zip")
eq "symlink: unzip creates the link, pointing out of the destination" \
	"$(readlink "$TMP/mal/sx/link")" /etc/passwd

# The two-member attack: a symlink out of the destination, then a member
# written through it.
craft symlink-dir "$TMP/mal/sld.zip" >/dev/null
"$ZIPC" -Tvf "$TMP/mal/sld.zip" >"$TMP/mal/sld.out" 2>"$TMP/mal/sld.err"
eq "symlink: the link in the two-member attack is refused, exit 1" "$?" 1
assert "symlink: ... named as a symbolic link too" \
	grep -qF 'REFUSING unsafe member out: a symbolic link' "$TMP/mal/sld.err"
# The second member is an ordinary member with a safe name, so -T checks
# its CRC and writes nothing.  Pinned, because with -x the resolver is what
# has to refuse to write through a component it did not create.
eq "symlink: ... and the member aimed through it is still tested by -T" \
	"$(awk -F'\t' '{print $1}' "$TMP/mal/sld.out")" out/escape
# unzip defers every symlink to the end of the run, so `out` is not a
# directory when out/escape is written and checkdir refuses it.  The link
# is created, nothing lands outside, and it gets there by the order it
# works in rather than by any check on the path.
mkdir -p "$TMP/mal/sdx/dest"
(cd "$TMP/mal/sdx/dest" && unzip -qq "$TMP/mal/sld.zip") 2>/dev/null
eq "symlink: unzip refuses the member written through it, exit 2" "$?" 2
eq "symlink: ... having written nothing beside the destination" \
	"$(find "$TMP/mal/sdx" -mindepth 1 -maxdepth 1 ! -name dest | wc -l)" 0

# The accept direction: the same bits with a DOS host byte, where they are
# not a st_mode at all.  Refusing on the bits alone would refuse an archive
# for a coincidence, and unzip agrees that this one is an ordinary file.
craft symlink-dos "$TMP/mal/sldos.zip" >/dev/null
"$ZIPC" -Tvf "$TMP/mal/sldos.zip" >"$TMP/mal/sldos.out" 2>"$TMP/mal/sldos.err"
eq "symlink: the same bits under a DOS host byte are accepted, exit 0" "$?" 0
eq "symlink: ... and the member's eleven bytes are tested" \
	"$(awk -F'\t' '{print $1" "$3}' "$TMP/mal/sldos.out")" 'link 11'
mkdir -p "$TMP/mal/sdos"
(cd "$TMP/mal/sdos" && unzip -qq "$TMP/mal/sldos.zip")
refute "symlink: ... and unzip extracts it as a file, not a link" \
	test -L "$TMP/mal/sdos/link"

# The other edge of the same rule, and the reason the -c rule does not
# travel to it.  add_path refuses anything that is not a regular file or a
# directory, by st_mode, and it is one function from ent_islink; the
# matching read-side rule would refuse a member whose mode says fifo,
# socket or device.  It deliberately does not, and these four say so: a
# member's mode cannot make a file appear anywhere, it only decides
# permission bits, so there is nothing for a refusal to prevent.  unzip
# reads them the same way, extracting all four as ordinary files, and it is
# the authority for that rather than the argument above.
#
# `nomode` is the case that would have made such a rule expensive: zipfile
# leaves external_attr at 0 for a bare ZipInfo, so most of the forges in
# this suite carry no mode at all and S_IFMT reads as 0 on every one of
# them.
craft modes-ok "$TMP/mal/modes.zip" >/dev/null
"$ZIPC" -Tvf "$TMP/mal/modes.zip" >"$TMP/mal/modes.out" 2>"$TMP/mal/modes.err"
eq "modes: a member with no mode, a fifo's or a socket's is accepted, exit 0" \
	"$?" 0
eq "modes: ... and all four are tested" \
	"$(awk -F'\t' '{print $1}' "$TMP/mal/modes.out" | tr '\n' ' ')" \
	"nomode regular fifo socket "
assert "modes: unzip -t accepts them" unzip -tqq "$TMP/mal/modes.zip"
mkdir -p "$TMP/mal/mx"
(cd "$TMP/mal/mx" && unzip -qq "$TMP/mal/modes.zip")
eq "modes: ... and unzip extracts all four as ordinary files" \
	"$(find "$TMP/mal/mx" -type f | wc -l) $(find "$TMP/mal/mx" ! -type f \
		-mindepth 1 | wc -l)" "4 0"

# --------------------------------------------------------------------- #
# 6d. deflating, and the per-member fallback to stored                  #
# --------------------------------------------------------------------- #
# This is the one direction in the file where the oracle has to accept bytes
# zipc invented.  Everywhere else unzip and zipc are two readings of an
# archive a third program wrote, and a shared misreading of the format would
# pass; a DEFLATE stream of our own that unzip decodes back to the input is
# a claim about the encoder that nothing we believe can satisfy on its own.
#
# The corpus is section 6's tree, so every awkward member is already in it:
# an empty file, a file of every byte value, 300 KB of urandom that does not
# compress, and a 1.6 MB file that compresses to almost nothing.
(cd "$TMP/wt" && "$ZIPC" -c -f ../wdef.zip w) 2>"$TMP/wdef.err"
eq "deflate: -c with no -0 exits 0" "$?" 0
eq "deflate: ... and says nothing on stderr" "$(cat "$TMP/wdef.err")" ""
assert "deflate: unzip -t accepts the archive" unzip -tqq "$TMP/wdef.zip"
eq "deflate: zipfile testzip finds no bad member" \
	"$(python3 "$ORACLE" testzip "$TMP/wdef.zip")" OK
cd_agree "deflate" "$TMP/wdef.zip"
mkdir -p "$TMP/udx"
assert "deflate: unzip extracts it" unzip -qq -o -d "$TMP/udx" "$TMP/wdef.zip"
assert "deflate: ... to a tree identical to the input" diff -r "$TMP/wt" "$TMP/udx"
python3 "$ORACLE" extract "$TMP/wdef.zip" "$TMP/pdx" >/dev/null
assert "deflate: zipfile extracts to an identical tree too" \
	diff -r "$TMP/wt" "$TMP/pdx"
assert "deflate: zipfile read() equals the file on disk, member by member" \
	python3 "$ORACLE" verify "$TMP/wdef.zip" "$TMP/wt"

# The fallback, counted off zipfile's reading of the methods rather than off
# ours.  Both numbers have to be nonzero or the archive does not exercise
# the decision at all: an archive where everything deflated would pass a
# fallback that never fires, and one where everything stored would pass a
# deflater that never runs.
python3 "$ORACLE" info "$TMP/wdef.zip" >"$TMP/wdef.info"
eq "deflate: zipfile reads some members as deflated" \
	"$(awk -F'\t' '$2==8' "$TMP/wdef.info" | wc -l | awk '{print ($1>0)}')" 1
eq "deflate: ... and some as stored, so the fallback fired" \
	"$(awk -F'\t' '$2==0 && $5>0' "$TMP/wdef.info" | wc -l | \
		awk '{print ($1>0)}')" 1
# Which way round, specifically.  300 KB of urandom cannot be compressed by
# anything and the 1.6 MB of repeating text compresses hard, so the two have
# to land on different sides; without this the counts above are satisfied by
# a deflater that picks at random.
eq "deflate: the urandom member is the one that fell back to stored" \
	"$(awk -F'\t' '$1=="w/random.bin"{print $2}' "$TMP/wdef.info")" 0
eq "deflate: the repeating one is deflated, under a twentieth of its size" \
	"$(awk -F'\t' '$1=="w/squishy.txt"{print $2, ($4*20 < $5)}' \
		"$TMP/wdef.info")" "8 1"
# No deflated member may be larger than the file: that is what the fallback
# is for, and the comparison is over every member rather than over the
# archive total, where one well-compressed member hides every bad one.
eq "deflate: no member was deflated to more than its own size" \
	"$(awk -F'\t' '$2==8 && $4>=$5' "$TMP/wdef.info" | wc -l)" 0
eq "deflate: the archive is smaller than the stored one of the same tree" \
	"$(test "$(wc -c <"$TMP/wdef.zip")" -lt "$(wc -c <"$TMP/w.zip")" && \
		echo smaller)" smaller

# Three streams the corpus does not produce, each a shape of the encoder
# rather than a shape of the tree.  unzip extracting them is the assertion;
# the sizes below say which part of the encoder ran.
mkdir -p "$TMP/dfl/d"
python3 -I -c "
import sys
d = sys.argv[1]
# A run of one byte: matches at distance 1, which is the overlapping copy
# the decoder cannot do with memcpy, and lengths at the 258 ceiling.
open(d + '/rle', 'wb').write(b'a' * 100000)
# Every byte value, so the 9-bit half of the fixed literal code is used and
# not only the 8-bit half.
open(d + '/allbytes', 'wb').write(bytes(range(256)) * 40)
# A 280-byte header, 32 KB of filler, then the header again: the repeat is
# nearly a whole window back, which is the far end of the distance codes.
hdr = ''.join('h%05dX' % i for i in range(40))
fill = ('the quick brown fox jumps over the lazy dog\n' * 800)[:32000]
open(d + '/far', 'w').write(hdr + fill + hdr)
open(d + '/near', 'w').write(hdr + fill)
# One short member, where writing a set of code lengths down costs more than
# coding 61 bytes with them saves, so the block-type decision has to come out
# the other way.  Without a member like this every deflated member in the
# suite was dynamic and an encoder with no fixed arm left would have passed.
open(d + '/short', 'w').write(
    'a short line of text, and the same short line of text again.\n')
" "$TMP/dfl/d"
eq "deflate: the five encoder fixtures were built" \
	"$(find "$TMP/dfl/d" -type f | wc -l)" 5
(cd "$TMP/dfl" && "$ZIPC" -c -f ../dfl.zip d) 2>"$TMP/dfl.err"
eq "deflate: -c over them exits 0" "$?" 0
assert "deflate: unzip -t accepts them" unzip -tqq "$TMP/dfl.zip"
eq "deflate: zipfile testzip finds no bad member there either" \
	"$(python3 "$ORACLE" testzip "$TMP/dfl.zip")" OK
mkdir -p "$TMP/dflx"
assert "deflate: unzip extracts all five" unzip -qq -o -d "$TMP/dflx" "$TMP/dfl.zip"
assert "deflate: ... byte for byte" diff -r "$TMP/dfl" "$TMP/dflx"
python3 "$ORACLE" info "$TMP/dfl.zip" >"$TMP/dfl.info"
dsz() { awk -F'\t' -v n="d/$1" '$1==n{print $4}' "$TMP/dfl.info"; }
eq "deflate: 100 KB of one byte goes under 1 KB, so maximum-length matches ran" \
	"$(test "$(dsz rle)" -lt 1024 && echo yes)" yes
# The far repeat, measured against the same file without it.  280 bytes of
# literals cost at least 280 bytes however they are coded, so a difference
# this small is the match at a distance of 32280 and nothing else.
eq "deflate: a repeat 32280 bytes back costs under 20 bytes, not 280" \
	"$(test "$(( $(dsz far) - $(dsz near) ))" -lt 20 && echo yes)" yes
eq "deflate: ... and it was a deflated member, not a stored one" \
	"$(awk -F'\t' '$1=="d/far"{print $2}' "$TMP/dfl.info")" 8

# Which block type each deflated member got, read out of the first byte of
# its stream rather than claimed by zipc.  Both arms have to fire or the
# decision is not being made: a small member's dynamic code lengths cost
# more to write down than they save and a large one's save far more, so an
# encoder that always picked one of the two would pass every oracle check
# above.  This is the assertion that the new path ran, which ed25519 needed
# an operation counter for and which nothing else here can supply: unzip,
# zipinfo and zipfile all read both types without a word.
python3 "$ORACLE" btype "$TMP/dfl.zip" >"$TMP/dfl.btype"
python3 "$ORACLE" btype "$TMP/wdef.zip" >>"$TMP/dfl.btype"
eq "deflate: every deflated member is one final block of type 1 or 2" \
	"$(awk -F'\t' '$2!=1 || ($3!=1 && $3!=2)' "$TMP/dfl.btype" | wc -l)" 0
eq "deflate: ... the short one is fixed and the long ones dynamic" \
	"$(awk -F'\t' '$1=="d/short"{print $3}' "$TMP/dfl.btype") \
$(awk -F'\t' '$3==2' "$TMP/dfl.btype" | wc -l | awk '{print ($1>3)}')" "1 1"

# -0 still means what it said: every member stored, no deflating at all.
eq "deflate: -c0 leaves every member of the same tree stored" \
	"$(python3 "$ORACLE" info "$TMP/w.zip" | awk -F'\t' '$2!=0' | wc -l)" 0

# The version-needed field, which no comparison in this file had looked at:
# cd_agree diffs six fields and that is not one of them.  2.0 is the
# version that introduced DEFLATE, so a deflated member needs 2.0 and a
# stored one 1.0, and the field is per member rather than per archive.
#
# Info-ZIP is the oracle for that and not our reading of APPNOTE: zip -9
# over the same tree writes 10 on every stored member and 20 on the one it
# deflated, and zip -0 writes 10 on all of them.  Asserted on zip's own
# archives as well as on ours, because "every deflated member says 20" is
# also true of an archive with no deflated member in it.
(cd "$TMP/wt" && rm -f ../iz9.zip && zip -q -9 -X -r ../iz9.zip w)

# The whole archive against Info-ZIP's over the same tree, which is the
# figure the README quotes.  zip -9's total is printed rather than pinned,
# since a different Info-ZIP may deflate differently and that is not a
# failure here; the first field is ours being there at all, because an
# empty value satisfies both inequalities on its own.
czsz=$(wc -c <"$TMP/wdef.zip")
iz9sz=$(wc -c <"$TMP/iz9.zip")
echo "     totals     zipc -c $czsz, zip -9 $iz9sz over the same tree"
eq "deflate: the archive is within one per cent of zip -9 over the same tree" \
	"$(awk -v a="$czsz" -v b="$iz9sz" \
		'BEGIN { print (a + 0 > 0), (a < b * 1.01) }')" "1 1"
vcheck() {
	python3 "$ORACLE" versions "$2" >"$TMP/vers.txt"
	eq "versions: $1 says 1.0 on every stored member and 2.0 on every deflated one" \
		"$(awk -F'\t' '($2==0 && $3!=10) || ($2==8 && $3!=20)' \
			"$TMP/vers.txt" | wc -l)" 0
	eq "versions: $1 ... over $3 stored and $4 deflated members" \
		"$(awk -F'\t' '$2==0' "$TMP/vers.txt" | wc -l) $(awk -F'\t' \
			'$2==8' "$TMP/vers.txt" | wc -l)" "$3 $4"
}
# The counts differ between the two archives and that is not a defect:
# over the same eleven files and twenty-six directories zipc deflates
# three members and zip -9 deflates four, so one member is one zip thinks
# worth compressing and the fallback here does not.  Both counts are
# asserted rather than compared with each other.
vcheck "zipc -c" "$TMP/wdef.zip" 34 3
vcheck "zip -9" "$TMP/iz9.zip" 33 4
vcheck "zipc -c0" "$TMP/w.zip" 37 0

# --------------------------------------------------------------------- #
# 6e. the deflater's output is a function of its input                  #
# --------------------------------------------------------------------- #
# An encoder whose output is not reproducible cannot have anything asserted
# about it, and every check above is then about whichever stream came out
# this time.  gitobj hit the other end of the same problem: git's delta
# search is threaded, so the same pack came out 76 entries one run and 75
# the next, its fixtures need --threads=1, and its own writer had to be made
# reproducible by construction rather than by a flag.
#
# The fixture is 210 KB of words drawn by a linear congruential generator
# with a written-down seed, rather than by random.choice, because the point
# is a file that is the same bytes on every machine and in every version of
# Python.  Mixed text and not a repeating pattern: a pattern gives the
# first chain entry a maximum-length match and the encoder's choices stop
# mattering, which is what made the first two fixtures here unable to see a
# change in the chain depth at all.
mkdir -p "$TMP/det/one" "$TMP/det/two"
python3 -I -c "
import sys
w = ('alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu '
     'nu xi omicron pi').split()
x = 0x5eed1951
o = []
for _ in range(40000):
    x = (x * 1103515245 + 12345) & 0xffffffff
    o.append(w[(x >> 16) % len(w)])
open(sys.argv[1] + '/mixed.txt', 'w').write(' '.join(o))
open(sys.argv[2] + '/mixed.txt', 'w').write(' '.join(o))
open(sys.argv[2] + '/a-first.txt', 'w').write('a member compressed first\n')
" "$TMP/det/one" "$TMP/det/two"
eq "determinism: the fixture is the same 209,953 bytes on any machine" \
	"$(wc -c <"$TMP/det/one/mixed.txt") $(cmp -s "$TMP/det/one/mixed.txt" \
		"$TMP/det/two/mixed.txt" && echo same)" "209953 same"
# A fixed mtime, so the DOS date and time in the headers are fixed too and
# the whole archive can be compared rather than only the member's stream.
touch -d '2001-02-03 04:05:06' "$TMP/det/one/mixed.txt" \
	"$TMP/det/two/mixed.txt" "$TMP/det/two/a-first.txt"

(cd "$TMP/det/one" && "$ZIPC" -c -f ../d1.zip mixed.txt)
(cd "$TMP/det/one" && "$ZIPC" -c -f ../d2.zip mixed.txt)
assert "determinism: two runs of -c give byte-identical archives" \
	cmp "$TMP/det/d1.zip" "$TMP/det/d2.zip"
assert "determinism: unzip -t accepts the one the digest is taken from" \
	unzip -tqq "$TMP/det/d1.zip"

# The digest of the compressed bytes, against a literal.  Nothing else in
# this file can see a change in the encoder's choices: the stream below is
# 35,125 bytes and a chain depth of 8 instead of 128 makes it 44,009, and
# unzip, zipinfo and zipfile accept both without a word.  Measured, with
# DCHAIN at 8: this assertion and the size beside it go red and nothing
# else in the suite does.
#
# So the literal has to be updated by hand when the encoder is deliberately
# changed, which is the point of it.  derx's determinism check compared two
# fuzzer logs and the logs differ on the line echoing the seed, so it
# passed while --seed was unwired; a digest of the material it generated
# would not have.
eq "determinism: the stream's sha256 is the one written down here" \
	"$(python3 "$ORACLE" rawsha "$TMP/det/d1.zip" mixed.txt)" \
	ecf8abc1862835de55d97933d96cc256dd3f619f6c246fc407a2930bd6430455
eq "determinism: ... and it is 35,125 bytes, printed so a move can be read" \
	"$(python3 "$ORACLE" info "$TMP/det/d1.zip" | awk -F'\t' '{print $4}')" \
	35125
# The block type, out of the first byte of the stream: bit 0 is BFINAL and
# bits 1 and 2 are BTYPE, so 1 2 is one final dynamic-Huffman block.  This
# member is where the dynamic half is worth having, and zip -9 agrees about
# the type over the same bytes.
eq "determinism: the stream is one final dynamic-Huffman block" \
	"$(python3 "$ORACLE" btype "$TMP/det/d1.zip")" \
	"$(printf 'mixed.txt\t1\t2')"

# What the dynamic codes are worth against Info-ZIP over the same member.
# zip -9's figure is printed rather than pinned, since a different Info-ZIP
# may deflate differently; zipc's is pinned above.  Before the dynamic half
# the same member was 45,149 bytes, so what is left over zip -9 is the
# greedy matching with no lazy evaluation and not the codes.
(cd "$TMP/det/one" && rm -f ../z9.zip ../z1.zip && \
	zip -q -9 -X ../z9.zip mixed.txt && zip -q -1 -X ../z1.zip mixed.txt)
d1sz=$(python3 "$ORACLE" info "$TMP/det/d1.zip" | awk -F'\t' '{print $4}')
z9sz=$(python3 "$ORACLE" info "$TMP/det/z9.zip" | awk -F'\t' '{print $4}')
z1sz=$(python3 "$ORACLE" info "$TMP/det/z1.zip" | awk -F'\t' '{print $4}')
echo "     sizes      zipc $d1sz, zip -9 $z9sz, zip -1 $z1sz"
# The first field is zipc's own size being there at all: without it the
# comparison is satisfied by an empty value, which is what a program that
# writes no archive leaves behind, and both inequalities then hold.
eq "determinism: zipc is within 10 per cent of zip -9 and beats zip -1" \
	"$(awk -v a="$d1sz" -v b="$z9sz" -v c="$z1sz" \
		'BEGIN { print (a + 0 > 0), (a < b * 1.10), (a < c) }')" "1 1 1"
eq "determinism: zip -9 writes a dynamic block for the same member too" \
	"$(python3 "$ORACLE" btype "$TMP/det/z9.zip")" \
	"$(printf 'mixed.txt\t1\t2')"

# The same member after another one, which is the half about state that
# outlives a member.  dmatch clears the hash heads for this reason.
(cd "$TMP/det/two" && "$ZIPC" -c -f ../d3.zip a-first.txt mixed.txt)
eq "determinism: the same member's stream is the same after another member" \
	"$(python3 "$ORACLE" rawsha "$TMP/det/d3.zip" mixed.txt)" \
	ecf8abc1862835de55d97933d96cc256dd3f619f6c246fc407a2930bd6430455
# What that assertion is NOT: a witness that the clearing is load-bearing.
# With the loop that resets dhead deleted, the digest does not move, and
# the reason is worth writing down rather than leaving as a fixture that
# looked like it would work.  A stale head from an earlier member holds a
# position index, and a position index is only ever used after the distance
# is checked against the window and the bytes at it are compared against
# the bytes here -- and it indexes THIS member's buffer, where it is a
# perfectly good candidate the fresh chain already holds.  So the reset
# saves a wasted walk and makes the property true by construction; the
# property is also true without it.  Measured both orders, the small member
# first and last.

# --------------------------------------------------------------------- #
# 6g. two members the matcher can find nothing in                       #
# --------------------------------------------------------------------- #
# Both of these exist because of a bound sweep, not because of a shape
# anyone wanted to compress.  Deleting each constant bound in the deflater
# one at a time left six of eleven green, and the question cc's own sweep
# ended on is the right one to ask of a survivor: not whether this program
# reaches the bound, but whether a different one could.
#
# Two could.  The floor under HDIST is reached by a member in which no
# match is found at all, where there is no distance code to count and the
# field, which carries codes-minus-one, still has to say 1.  And the pair
# of codes forced for a one-symbol alphabet is reached by a member with
# exactly one distance code, where a single code of length 1 is an
# incomplete tree.
#
# The fixtures are de Bruijn sequences of order 3 over sixteen symbols:
# every three-byte window appears exactly once, so there is nothing for the
# matcher to find, and sixteen symbols at roughly equal counts is four bits
# each under a dynamic code against eight under the fixed one, so the block
# type comes out dynamic rather than being decided by the fallback.
mkdir -p "$TMP/dbr/nm" "$TMP/dbr/one"
python3 -I -c "
import sys


def debruijn(k, n):
    a = [0] * k * n
    seq = []

    def rec(t, p):
        if t > n:
            if n % p == 0:
                seq.extend(a[1:p + 1])
        else:
            a[t] = a[t - p]
            rec(t + 1, p)
            for j in range(a[t - p] + 1, k):
                a[t] = j
                rec(t + 1, t)
    rec(1, 1)
    return seq


s = bytes(0x41 + c for c in debruijn(16, 3))
# 4096 bytes, no three of which repeat, plus the first two appended so the
# window that wraps is present as well.  No match of three bytes exists, so
# the distance tree has no code in it.
open(sys.argv[1] + '/m', 'wb').write(s + s[:2])
# The same sequence with three bytes from the middle appended: one match,
# of exactly three bytes, so exactly one distance code is used.
open(sys.argv[2] + '/m', 'wb').write(s + s[100:103])
" "$TMP/dbr/nm" "$TMP/dbr/one"
eq "debruijn: the two fixtures are 4,098 and 4,099 bytes on any machine" \
	"$(wc -c <"$TMP/dbr/nm/m") $(wc -c <"$TMP/dbr/one/m")" "4098 4099"
(cd "$TMP/dbr" && "$ZIPC" -c -f ../dbr.zip nm one) 2>"$TMP/dbr.err"
eq "debruijn: -c over them exits 0" "$?" 0
eq "debruijn: ... and says nothing on stderr" "$(cat "$TMP/dbr.err")" ""
assert "debruijn: unzip -t accepts both" unzip -tqq "$TMP/dbr.zip"
eq "debruijn: zipfile testzip finds no bad member" \
	"$(python3 "$ORACLE" testzip "$TMP/dbr.zip")" OK
mkdir -p "$TMP/dbrx"
assert "debruijn: unzip extracts them" \
	unzip -qq -o -d "$TMP/dbrx" "$TMP/dbr.zip"
assert "debruijn: ... byte for byte" diff -r "$TMP/dbr" "$TMP/dbrx"
cd_agree "debruijn" "$TMP/dbr.zip"

# The header, decoded by t/oracle.py out of the stream: BFINAL, HLIT,
# HDIST, HCLEN and how many distance code lengths are nonzero.  The last
# field is what these two fixtures are for.
#
# Zero of them for the member with no match, which is the all-zero distance
# tree.  Watched red by taking the floor off the HDIST trim: the field then
# says 0, which the 5 bits carry as 31, and all three readers refuse it.
# unzip prints "invalid compressed data to inflate", zipfile raises "too
# many length or distance symbols" and zipc calls the code-length tree
# over-subscribed.  Nothing in the suite reached that before this fixture.
eq "debruijn: no match found, so HDIST is 1 and no distance code is used" \
	"$(python3 "$ORACLE" dynhdr "$TMP/dbr.zip" nm/m)" "1 257 1 12 0"
# Two of them for the member with one match, where only one distance code
# is wanted: a single code of length 1 does not fill a tree, so a second is
# given the same length.  Watched red with that line deleted, which leaves
# the field at 1 and is accepted by unzip 6.00, by zlib through zipfile and
# by zipc's own decoder, all three of which pad an incomplete table.  So
# the line is there for a reader that refuses one, and this assertion is
# the only thing that can say it is still being done.
eq "debruijn: one distance code wanted, two written, since one cannot fill a tree" \
	"$(python3 "$ORACLE" dynhdr "$TMP/dbr.zip" one/m)" "1 258 24 18 2"

# --------------------------------------------------------------------- #
# 6f. -D: the sizes and the CRC after the member, not before it         #
# --------------------------------------------------------------------- #
# General-purpose bit 3.  The local header's crc, compressed size and
# uncompressed size are zero and the real values follow the data, which is
# what a writer streaming into a pipe has to do.  This writer buffers the
# whole archive and has no need of it; it is written because every reader
# has to cope with it, and writing one is the only way to find out whether
# an archive of ours in that shape is read back correctly by somebody else.
#
# zip 3.0 will not produce one for a file, so the read side's only fixture
# was zipfile's non-seekable path.  Both methods are covered here, because
# bit 3 and the method are independent and the descriptor sits after the
# data either way.
for case in "-D:wdd" "-0 -D:wdd0"; do
	flags=${case%%:*}; tag=${case#*:}
	# shellcheck disable=SC2086
	(cd "$TMP/wt" && "$ZIPC" -c $flags -f "../$tag.zip" w) 2>"$TMP/$tag.err"
	eq "$tag: -c $flags exits 0" "$?" 0
	eq "$tag: ... and says nothing on stderr" "$(cat "$TMP/$tag.err")" ""
	assert "$tag: unzip -t accepts it" unzip -tqq "$TMP/$tag.zip"
	eq "$tag: zipfile testzip finds no bad member" \
		"$(python3 "$ORACLE" testzip "$TMP/$tag.zip")" OK
	cd_agree "$tag" "$TMP/$tag.zip"
	rm -rf "$TMP/${tag}x" "$TMP/${tag}p"
	mkdir -p "$TMP/${tag}x"
	assert "$tag: unzip extracts it" \
		unzip -qq -o -d "$TMP/${tag}x" "$TMP/$tag.zip"
	assert "$tag: ... to a tree identical to the input" \
		diff -r "$TMP/wt" "$TMP/${tag}x"
	python3 "$ORACLE" extract "$TMP/$tag.zip" "$TMP/${tag}p" >/dev/null
	assert "$tag: zipfile extracts to an identical tree too" \
		diff -r "$TMP/wt" "$TMP/${tag}p"
	assert "$tag: zipfile read() equals the file on disk, member by member" \
		python3 "$ORACLE" verify "$TMP/$tag.zip" "$TMP/wt"
	# The local header, read out of the file rather than out of a
	# ZipInfo: every number in a ZipInfo comes from the central
	# directory, so zipfile cannot be asked this question directly.
	# Three zeros on every member that has a descriptor, and nothing but
	# zeros, which is what bit 3 means.
	python3 "$ORACLE" localhdr "$TMP/$tag.zip" >"$TMP/$tag.lh"
	eq "$tag: every flagged member's local header carries three zeros" \
		"$(awk -F'\t' '$2=="0x0008" && ($3!=0 || $4!=0 || $5!=0)' \
			"$TMP/$tag.lh" | wc -l)" 0
	eq "$tag: ... on all eleven file members, and on no directory member" \
		"$(python3 "$ORACLE" descriptors "$TMP/$tag.zip")" "11 11"
	# zipinfo noticing the sixteen bytes is Info-ZIP's own reading of the
	# descriptor's size: it compares each local header's position against
	# where the previous member's data ended.  Eleven descriptors and ten
	# notes, because the last member is a file and what follows it is the
	# central directory rather than another header.
	eq "$tag: zipinfo sees 16 bytes before each member that follows one" \
		"$(zipinfo -v "$TMP/$tag.zip" | grep -c 'extra 16 bytes')" 10
	# The flag is a disagreement if only one of the two records has it,
	# and member_data() refuses that; both records carrying it is the
	# shape that must not be refused.
	assert "$tag: zipc -T accepts it (self-agreement only)" \
		"$ZIPC" -Tf "$TMP/$tag.zip"
done
eq "wdd: the whole-tree archive is still smaller deflated than stored" \
	"$(test "$(wc -c <"$TMP/wdd.zip")" -lt "$(wc -c <"$TMP/wdd0.zip")" && \
		echo smaller)" smaller

# funzip is Info-ZIP's streaming reader and the one tool here that has to
# use the descriptor, since it reads a member without the central
# directory.  It cannot: with bit 3 set the local CRC is zero and funzip
# compares against it, so it refuses our archive -- and refuses zipfile's
# own data-descriptor archive in exactly the same words.  So the shape we
# wrote is the shape zipfile writes as far as the only reader that could
# tell them apart is concerned, and no reader in this suite checks the
# descriptor's contents at all.  Both halves asserted rather than assumed.
(cd "$TMP/wt" && "$ZIPC" -c0 -f ../fz.zip w/a/hello.txt)
(cd "$TMP/wt" && "$ZIPC" -c0 -D -f ../fzd.zip w/a/hello.txt)
eq "funzip: it reads a stored member out of an archive with no descriptor" \
	"$(funzip "$TMP/fz.zip" 2>&1)" "hello, world"
funzip "$TMP/fzd.zip" >/dev/null 2>"$TMP/fzd.err"
eq "funzip: ... and refuses the same member with a descriptor, exit 4" "$?" 4
craft datadesc "$TMP/fzp.zip" >/dev/null
funzip "$TMP/fzp.zip" >/dev/null 2>"$TMP/fzp.err"
eq "funzip: ... refusing zipfile's own the same way, word for word" \
	"$(cat "$TMP/fzd.err")" "$(cat "$TMP/fzp.err")"
# And the limit of what any of this proves.  unzip -t needs the sixteen
# bytes to BE there: with the descriptor left out and bit 3 still set, 13
# assertions go red and unzip -t is one of them, so Info-ZIP is checking
# that the next local header starts where the sizes say it should.  It does
# not check what the bytes say.  A descriptor holding the wrong CRC and the
# wrong sizes is accepted by unzip -t, by testzip() and by zipc -T, all
# three of which extract from the central directory, so the twelve values
# inside it are written here and read by nobody.
python3 - "$TMP/wdd0.zip" "$TMP/ddlie.zip" <<'PY'
import struct, sys
d = bytearray(open(sys.argv[1], 'rb').read())
i = d.find(b'PK\x07\x08')
struct.pack_into('<III', d, i + 4, 0xdeadbeef, 999, 999)
open(sys.argv[2], 'wb').write(bytes(d))
PY
assert "descriptor: a lying one is accepted by unzip -t (known divergence)" \
	unzip -tqq "$TMP/ddlie.zip"
eq "descriptor: ... and by zipfile (known divergence)" \
	"$(python3 "$ORACLE" testzip "$TMP/ddlie.zip")" OK
assert "descriptor: ... and by zipc -T, which reads the directory too" \
	"$ZIPC" -Tf "$TMP/ddlie.zip"

# -D says nothing about reading an archive, so it is an error on -t and -T
# rather than a no-op, the same as -0.
"$ZIPC" -D -tf "$TMP/wdd.zip" >/dev/null 2>"$TMP/dr.err"
eq "-D on a read mode is an error, not a no-op" "$?" 2
assert "-D on a read mode says what it is for" \
	grep -q -- "-D only means anything with -c" "$TMP/dr.err"

# --------------------------------------------------------------------- #
# 6h. -Z: the Zip64 shape on every member, whatever the sizes are       #
# --------------------------------------------------------------------- #
# The read side's Zip64 cases are all forged, or come from zipfile's
# force_zip64, because no archiver writes the shape for a small file.  -Z
# does, which is the only way our own Zip64 writing can be graded by
# somebody else's reader rather than by our own.  Four 0xFFFFFFFF size
# fields per member and a 0xFFFF entry count in the 32-bit end record, with
# the real numbers in the 0x0001 extra fields and in the Zip64 end record
# the locator points at.
(cd "$TMP/wt" && "$ZIPC" -c -Z -f ../wz.zip w) 2>"$TMP/wz.err"
eq "zip64 write: -c -Z exits 0" "$?" 0
eq "zip64 write: ... and says nothing on stderr" "$(cat "$TMP/wz.err")" ""
assert "zip64 write: unzip -t accepts it" unzip -tqq "$TMP/wz.zip"
eq "zip64 write: zipfile testzip finds no bad member" \
	"$(python3 "$ORACLE" testzip "$TMP/wz.zip")" OK
cd_agree "zip64 write" "$TMP/wz.zip"
mkdir -p "$TMP/wzx"
assert "zip64 write: unzip extracts it" \
	unzip -qq -o -d "$TMP/wzx" "$TMP/wz.zip"
assert "zip64 write: ... to a tree identical to the input" \
	diff -r "$TMP/wt" "$TMP/wzx"
python3 "$ORACLE" extract "$TMP/wz.zip" "$TMP/wzp" >/dev/null
assert "zip64 write: zipfile extracts to an identical tree too" \
	diff -r "$TMP/wt" "$TMP/wzp"
assert "zip64 write: zipfile read() equals the file on disk, member by member" \
	python3 "$ORACLE" verify "$TMP/wz.zip" "$TMP/wt"

# That all three readers got the right sizes is not by itself proof the
# fields are saturated: a reader that ignored the extra field entirely
# would also be right if the 32-bit fields still held the real numbers.
# So read those fields rather than the sizes they resolve to.
python3 "$ORACLE" localhdr "$TMP/wz.zip" >"$TMP/wz.loc"
eq "zip64 write: every local header saturates both of its size fields" \
	"$(awk -F'\t' '$4!=4294967295 || $5!=4294967295' "$TMP/wz.loc" | wc -l) \
$(wc -l <"$TMP/wz.loc")" "0 37"
python3 "$ORACLE" versions "$TMP/wz.zip" >"$TMP/wz.ver"
eq "zip64 write: and every member needs 4.5 to extract, not 1.0 or 2.0" \
	"$(awk -F'\t' '$3!=45' "$TMP/wz.ver" | wc -l)" 0
# Info-ZIP's own reading of the extra field, which is it saying it parsed
# the field rather than skipped it.  28 bytes in the directory: the header,
# both sizes and the local-header offset.
eq "zip64 write: zipinfo names a 24-byte 0x0001 subfield on all 37 members" \
	"$(zipinfo -v "$TMP/wz.zip" | \
		grep -c 'ID 0x0001 (PKWARE 64-bit sizes) and 24 data bytes')" 37
# The two end records.  The 32-bit one has to be saturated or a reader that
# does not know about Zip64 silently believes 65535 entries; the Zip64 one
# carries the real count, and the locator is how it is found.
eq "zip64 write: the 32-bit end record is saturated and the Zip64 one is real" \
	"$(python3 "$ORACLE" endrec "$TMP/wz.zip" | \
		awk '{print $1, $2, $3, ($1=="eocd" ? ($4==4294967295) : ($4>0))}' | \
		tr '\n' ' ')" \
	"eocd 65535 65535 1 zip64 37 37 1 "
# And without -Z there is no Zip64 record at all, which is the other half:
# an archive that always carried one would satisfy every assertion above
# while -Z did nothing.
eq "zip64 write: without -Z the same tree gets no Zip64 record" \
	"$(python3 "$ORACLE" endrec "$TMP/wdef.zip" | sed -n 2p)" "zip64 none"
eq "zip64 write: ... and no local header saturates a size field" \
	"$(python3 "$ORACLE" localhdr "$TMP/wdef.zip" | \
		awk -F'\t' '$4==4294967295 || $5==4294967295' | wc -l)" 0

# -0 and -Z together, because the method and the Zip64 shape are
# independent the same way bit 3 and the method are: a stored member's two
# size fields are the same number, so a saturated pair there is the case
# where both corrections come out of the extra field and have to agree.
(cd "$TMP/wt" && "$ZIPC" -c0 -Z -f ../wz0.zip w) 2>"$TMP/wz0.err"
eq "zip64 write: -c0 -Z exits 0" "$?" 0
assert "zip64 write: unzip -t accepts the stored one too" \
	unzip -tqq "$TMP/wz0.zip"
eq "zip64 write: zipfile testzip finds no bad member there either" \
	"$(python3 "$ORACLE" testzip "$TMP/wz0.zip")" OK
cd_agree "zip64 write stored" "$TMP/wz0.zip"
mkdir -p "$TMP/wz0x"
assert "zip64 write: unzip extracts the stored one" \
	unzip -qq -o -d "$TMP/wz0x" "$TMP/wz0.zip"
assert "zip64 write: ... to a tree identical to the input" \
	diff -r "$TMP/wt" "$TMP/wz0x"
eq "zip64 write: ... with every member stored and every local size saturated" \
	"$(python3 "$ORACLE" info "$TMP/wz0.zip" | awk -F'\t' '$2!=0' | wc -l) \
$(python3 "$ORACLE" localhdr "$TMP/wz0.zip" | \
		awk -F'\t' '$4!=4294967295 || $5!=4294967295' | wc -l)" "0 0"

# -Z says nothing about reading an archive, so it is an error on -t and -T
# rather than a no-op, the same as -0 and -D.
"$ZIPC" -Z -tf "$TMP/wz.zip" >/dev/null 2>"$TMP/zr.err"
eq "-Z on a read mode is an error, not a no-op" "$?" 2
assert "-Z on a read mode says what it is for" \
	grep -q -- "-Z only means anything with -c" "$TMP/zr.err"

# --------------------------------------------------------------------- #
# 6i. -Z with -D: the descriptor's sizes are eight bytes                #
# --------------------------------------------------------------------- #
# Nothing in a data descriptor says whether its two sizes are four bytes
# or eight.  A reader has to have decided that from the entry being Zip64,
# so the two halves of the archive have to mean the same thing by it and
# there is no field to check them against.  What settles it is a third
# implementation writing the same shape: zipfile does, through a sink whose
# seekable() says no and force_zip64 on every member, which is a
# combination no archiver on this machine produces.
(cd "$TMP/wt" && "$ZIPC" -c -Z -D -f ../wzd.zip w) 2>"$TMP/wzd.err"
eq "zip64 dd: -c -Z -D exits 0" "$?" 0
eq "zip64 dd: ... and says nothing on stderr" "$(cat "$TMP/wzd.err")" ""
assert "zip64 dd: unzip -t accepts it" unzip -tqq "$TMP/wzd.zip"
eq "zip64 dd: zipfile testzip finds no bad member" \
	"$(python3 "$ORACLE" testzip "$TMP/wzd.zip")" OK
cd_agree "zip64 dd" "$TMP/wzd.zip"
mkdir -p "$TMP/wzdx"
assert "zip64 dd: unzip extracts it" \
	unzip -qq -o -d "$TMP/wzdx" "$TMP/wzd.zip"
assert "zip64 dd: ... to a tree identical to the input" \
	diff -r "$TMP/wt" "$TMP/wzdx"
python3 "$ORACLE" extract "$TMP/wzd.zip" "$TMP/wzdp" >/dev/null
assert "zip64 dd: zipfile extracts to an identical tree too" \
	diff -r "$TMP/wt" "$TMP/wzdp"
assert "zip64 dd: zipfile read() equals the file on disk, member by member" \
	python3 "$ORACLE" verify "$TMP/wzd.zip" "$TMP/wt"

# The shape, against zipfile's own.  Both reduce to one line, which is the
# flag bits, the local extra field's length, the version needed, the bytes
# between the member's data and what follows, and the signature there.  The
# two archives hold different trees on purpose: a comparison that included
# the names would be comparing the trees instead of the shape.
python3 "$ORACLE" write "$TMP/pyzd.zip" "$TMP/wt" zip64dd >/dev/null
python3 "$ORACLE" ddform "$TMP/pyzd.zip" | LC_ALL=C sort -u >"$TMP/py.ddf"
python3 "$ORACLE" ddform "$TMP/wzd.zip" | LC_ALL=C sort -u >"$TMP/zc.ddf"
# Two lines, not one: the corpus holds a name that is not ASCII, so bit 11
# is set on that member as well, and both writers set it on the same one.
eq "zip64 dd: the shape reduces to two lines, one per flag pair" \
	"$(wc -l <"$TMP/zc.ddf") $(wc -l <"$TMP/py.ddf")" "2 2"
dfne "zip64 dd: our descriptor's shape is zipfile's, field for field" \
	"$TMP/py.ddf" "$TMP/zc.ddf"
eq "zip64 dd: and that shape is a 24-byte signed descriptor behind 4.5" \
	"$(tr '\n' '|' <"$TMP/zc.ddf")" \
	"0x0008 20 45 24 504b0708 0/0|0x0808 20 45 24 504b0708 0/0|"
# Which is 8 bytes longer than the same archive without -Z, so the 4-byte
# form is still what -D alone writes.
eq "zip64 dd: without -Z the same descriptor is 16 bytes and no field" \
	"$(python3 "$ORACLE" ddform "$TMP/wdd.zip" | LC_ALL=C sort -u | \
		awk '{print $2, $4, $5, $6}' | sort -u | tr '\n' ' ')" \
	"0 16 504b0708 none "
# zipc reading zipfile's, which is the other direction and the one that
# would catch us reading our own convention back rather than the format's.
assert "zip64 dd: zipc -T reads zipfile's Zip64 descriptors" \
	"$ZIPC" -Tf "$TMP/pyzd.zip"

# Info-ZIP is wrong about the gap, and only about the gap.  zipinfo -v
# reports "an extra 16 bytes preceding this file" for a member that follows
# a 24-byte Zip64 descriptor, where the gap really is 24 and it says 16 for
# the 16-byte form as well.  unzip -t and unzip -x are both right, because
# both find the next member through the central directory; it is the note
# that is 8 short.  Asserted as a divergence rather than left as a number
# nobody looked at.
eq "zip64 dd: zipinfo calls a 24-byte descriptor 16 bytes (known divergence)" \
	"$(zipinfo -v "$TMP/wzd.zip" | grep -c 'extra 16 bytes')" 10

# --------------------------------------------------------------------- #
# 7. truncation: every prefix of a real archive                         #
# --------------------------------------------------------------------- #
# A ZIP keeps its index at the end, so every proper prefix of one is an
# archive with no end-of-central-directory record, and the only correct
# answer is exit 2.  Not exit 0 with an empty listing, not a signal, not a
# hang: those three are the ways a parser that reads lengths out of the file
# goes wrong, and a prefix is the cheapest way to produce all of them.
#
# Every byte offset, not a handful of structural boundaries, because the
# interesting cuts are the ones in the middle of a length field and nobody
# can pick those by hand.  One summary assertion for the sweep and the
# offending offsets named in it, rather than one assertion per cut: the
# count is asserted separately so a sweep that ran zero cuts cannot pass.
#
# timeout is the hang half.  Without it a parser that loops forever stops
# the suite rather than failing it.
(cd "$TMP" && rm -f tr.zip && zip -q -0 tr.zip s/a.txt s/sub/b.txt)
# A cut that kills zipc or hangs it is named before a cut that merely
# returned the wrong number, because a list with a cap and no order puts
# twenty knock-on wrong answers in front of the one crash.  Status 124 is
# timeout's; 128 and up is a signal.
trn=$(wc -c <"$TMP/tr.zip")
trsig=; trwrong=; truzbad=; trruns=0; trbadn=0; truzn=0
# -x extracts into one destination for the whole sweep rather than a fresh
# one per cut.  Every cut is refused by the backwards scan before a member
# is reached, so after 323 extractions the directory has to be empty, and
# one assertion over it says that about all of them.  323 per-cut checks
# would be 323 assertions making the same claim.
mkdir -p "$TMP/trx"
for ((i = 0; i < trn; i++)); do
	head -c "$i" "$TMP/tr.zip" >"$TMP/cut.zip"
	for m in t T x; do
		case $m in
		x) timeout 10 "$ZIPC" -x -C "$TMP/trx" -f "$TMP/cut.zip" \
			>/dev/null 2>&1 ;;
		*) timeout 10 "$ZIPC" "-${m}f" "$TMP/cut.zip" >/dev/null 2>&1 ;;
		esac
		r=$?
		trruns=$((trruns + 1))
		[ "$r" -eq 2 ] && continue
		trbadn=$((trbadn + 1))
		if [ "$r" -ge 124 ]; then
			[ ${#trsig} -lt 60 ] && trsig="$trsig -$m@$i=$r"
		elif [ ${#trwrong} -lt 60 ]; then
			trwrong="$trwrong -$m@$i=$r"
		fi
	done
	timeout 10 unzip -tqq "$TMP/cut.zip" >/dev/null 2>&1
	if [ "$?" -eq 0 ]; then
		truzn=$((truzn + 1))
		[ ${#truzbad} -lt 60 ] && truzbad="$truzbad @$i"
	fi
done
trnote=; [ "$trbadn" -gt 0 ] && trnote=" [$trsig$trwrong ]"
eq "truncation: all $trruns cuts exit 2, no signal and no hang$trnote" \
	"$trbadn" 0
eq "truncation: unzip -t refuses every prefix too${truzbad:+ [$truzbad]}" \
	"$truzn" 0
# That the sweep ran, which used to be a floor: trruns -ge 600 over 646
# runs, so 46 cuts could stop happening and nothing would say so.  A count
# with slack in it is somewhere a defect can sit, which is how classv's
# fuzz sweep absorbed a real verifier defect as one more allowed false
# accept.  Both halves are exact here, and neither is a number worked out
# by hand: the cut count is the archive's own length, and what makes the
# archive worth cutting is what is in it rather than how big it is.
eq "truncation: every byte offset of the archive was cut, under -t, -T and -x" \
	"$trruns" "$((trn * 3))"
eq "truncation: ... and none of the $trn extractions wrote anything" \
	"$(find "$TMP/trx" -mindepth 1 | wc -l)" 0
eq "truncation: ... of an archive unzip lists two stored members in" \
	"$(unzip -Z1 "$TMP/tr.zip" | wc -l)" 2

# The same thing at the structural boundaries of a large archive, which is
# the half of this item the byte sweep cannot do: 646 cuts of a 323-byte
# archive is cheap, and 6 million of a 6 MB one is not.  The offsets come
# from t/oracle.py's bounds, which reads them with zipfile: each local
# header's start, the end of its fixed part, the end of its name, the start
# and end of its data, the central directory's start, the end of each
# entry's fixed part, the EOCD record and one byte short of the file.
#
# The archive is the write corpus, so the cuts land in a 6 MB archive of
# eleven files and twenty-five directory entries, including an empty file,
# an empty directory and a 5 MB
# member -- offsets past 65535 and past the point where a reader has
# buffered anything, neither of which the small sweep reaches.
#
# Each offset is also spliced: the bytes up to the cut, followed by the
# whole central directory and the EOCD.  A prefix of a ZIP never carries an
# end-of-central-directory record, so every cut in the sweep above is
# refused by the backwards scan and nothing past it is reached.  The spliced
# form does carry one, and below the directory its offset now points past
# the end of a shorter file, so it is the shape that reaches cd_plausible
# and the bounds checks in read_cd.  Those must be exit 2 and must not
# crash.
#
# At or above the directory the splice is a different thing: the prefix
# already holds the directory the EOCD points at, so what follows the cut
# is a second copy of it and the file can be sound.  The sweep used not to
# build those at all, on the reasoning that exit 2 would be wrong for them,
# which left the whole accept side of it unrun: 77 of the 161 offsets, and
# with them any way of telling a splice that produces a sound archive from
# a splice harness that produces rubbish at every offset and collects exit
# 2 from all of it.  They are built and run now, with 0 and 2 both allowed
# and a signal or a hang allowed at neither.  Measured: zipc exits 0 on 80
# of those 154 runs and 2 on 74.
python3 "$ORACLE" bounds "$TMP/w.zip" >"$TMP/bounds"
bn=$(wc -l <"$TMP/bounds")
bcd=$(python3 "$ORACLE" cdoff "$TMP/w.zip")
tail -c "+$((bcd + 1))" "$TMP/w.zip" >"$TMP/w.cd"
eq "truncation: the central directory was found to splice back on" \
	"$(test -s "$TMP/w.cd" && echo yes)" yes
bsig=; bwrong=; bruns=0; bbadn=0; buzn=0; bab0=0; bab2=0; buzab=0
bxwrote=0; bxdup=0
# Two destinations for the -x leg, because the two halves of this sweep make
# different claims.  Everything that must exit 2 extracts into bxref, which
# has to be empty when the sweep ends.  The splices at or above the
# directory can be sound archives, so each of those goes into a bxok
# emptied beforehand, and the ones that wrote a tree are counted.
#
# Exit 1 is allowed for those and only those, and it is not slack: a splice
# at or above the directory leaves a partial copy of the central directory
# in the prefix with a whole copy appended after it, so the member list
# repeats a name, and the second one is refused on O_CREAT|O_EXCL.  Section
# 8c is that case on its own, over an archive built to hold it rather than
# one that happens to.  Counted separately, so a run where every splice
# collapsed to a refusal could not hide inside the allowance.
mkdir -p "$TMP/bxref" "$TMP/bxok"
while read -r i; do
	head -c "$i" "$TMP/w.zip" >"$TMP/bcut.zip"
	cat "$TMP/bcut.zip" "$TMP/w.cd" >"$TMP/bspl.zip"
	for m in t T x; do
		for f in bcut bspl; do
			if [ "$m" = x ]; then
				if [ "$f" = bspl ] && [ "$i" -ge "$bcd" ]; then
					rm -rf "$TMP/bxok"
					mkdir "$TMP/bxok"
					timeout 20 "$ZIPC" -x -C "$TMP/bxok" \
						-f "$TMP/$f.zip" >/dev/null 2>&1
					r=$?
					[ "$(find "$TMP/bxok" -type f |
						wc -l)" -gt 0 ] &&
						bxwrote=$((bxwrote + 1))
					[ "$r" -eq 1 ] && bxdup=$((bxdup + 1))
				else
					timeout 20 "$ZIPC" -x -C "$TMP/bxref" \
						-f "$TMP/$f.zip" >/dev/null 2>&1
					r=$?
				fi
			else
				timeout 20 "$ZIPC" "-${m}f" "$TMP/$f.zip" \
					>/dev/null 2>&1
				r=$?
			fi
			bruns=$((bruns + 1))
			if [ "$f" = bspl ] && [ "$i" -ge "$bcd" ]; then
				[ "$m" != x ] && [ "$r" -eq 0 ] &&
					bab0=$((bab0 + 1))
				[ "$m" != x ] && [ "$r" -eq 2 ] &&
					bab2=$((bab2 + 1))
				[ "$r" -eq 0 ] || [ "$r" -eq 2 ] && continue
				[ "$m" = x ] && [ "$r" -eq 1 ] && continue
			else
				[ "$r" -eq 2 ] && continue
			fi
			bbadn=$((bbadn + 1))
			if [ "$r" -ge 124 ]; then
				[ ${#bsig} -lt 60 ] &&
					bsig="$bsig -$m@$f:$i=$r"
			elif [ ${#bwrong} -lt 60 ]; then
				bwrong="$bwrong -$m@$f:$i=$r"
			fi
		done
	done
	for f in bcut bspl; do
		timeout 20 unzip -tqq "$TMP/$f.zip" >/dev/null 2>&1 || continue
		if [ "$f" = bspl ] && [ "$i" -ge "$bcd" ]; then
			buzab=$((buzab + 1))
		else
			buzn=$((buzn + 1))
		fi
	done
done <"$TMP/bounds"
bnote=; [ "$bbadn" -gt 0 ] && bnote=" [$bsig$bwrong ]"
eq "truncation: all $bruns boundary cuts and splices of a 6 MB archive answer, none on a signal$bnote" \
	"$bbadn" 0
# -mindepth 1 rather than -type f, which is the same claim written the way
# that can see a directory.  The byte sweep above counts everything in its
# destination and this counted files, so a defect creating a member's parent
# directories before the member was validated would have been invisible here
# and visible there.  Nothing witnesses the difference: with cd_plausible
# returning 1 unconditionally, which is the plant that makes a prefix parse,
# nothing reaches a member at all and the destination stays empty either
# way.  The dcut check in section 8 is the one that watches this property
# with a plant behind it.
eq "truncation: none of the cuts or below-directory splices wrote anything under -x" \
	"$(find "$TMP/bxref" -mindepth 1 | wc -l)" 0
# The other half: the splices that can be sound are extracted, and the
# numbers are what happened rather than a floor.  Of the 77 offsets at or
# above the directory, 40 extract a tree and 37 are refused, 28 of those on
# the repeated name described above.  Without this the extraction leg is 369
# runs that all refuse, which is what the -t and -T legs looked like before
# the splices were added at all.
eq "truncation: ... while 40 of the 77 at-or-above-directory splices extract a tree, 28 refusing on a repeated name" \
	"$bxwrote $bxdup" "40 28"
eq "truncation: zipc reads $bab0 of the 154 at-or-above-directory splices and refuses $bab2" \
	"$bab0 $bab2" "80 74"
eq "truncation: unzip -t refuses every cut, and every splice below the directory" "$buzn" 0
# unzip accepts exactly one of the 77 above it, the splice at the directory
# offset itself, which is the original archive.  The other 76 it refuses
# with "not enough memory for bomb detection" and exit 4, which is its
# bomb heuristic running out of room rather than a judgement on the
# structure, so it is no oracle for the other 76 either way.
eq "truncation: ... and accepts one splice above it, the one that is a sound archive" \
	"$buzab" 1
# The accept direction, which the sweep had none of: that one splice is the
# original archive byte for byte.  Without it nothing says the splicing
# produces a readable file at any offset, and a harness that wrote rubbish
# at all 161 would collect exit 2 from every cut and read as green.  derx
# replaced the cmp in its agree() with true and 163 passes went on being
# reported over comparisons that had stopped happening.
head -c "$bcd" "$TMP/w.zip" >"$TMP/b0.zip"
cat "$TMP/w.cd" >>"$TMP/b0.zip"
assert "truncation: the splice at the directory offset is the archive itself" \
	cmp -s "$TMP/b0.zip" "$TMP/w.zip"
eqne "truncation: ... and zipc and unzip list the same members in it" \
	"$(zc_names "$TMP/b0.zip")" "$(uz_names "$TMP/b0.zip")"
# The accept direction for the -x leg, on the one splice that is the archive
# itself: it extracts to the corpus it was made from.
rm -rf "$TMP/b0x"
mkdir -p "$TMP/b0x"
"$ZIPC" -x -C "$TMP/b0x" -f "$TMP/b0.zip" >/dev/null 2>&1
eq "truncation: ... and -x on it writes the whole corpus, exit 0" "$?" 0
assert "truncation: ... identical to the tree that went in" \
	diff -r "$TMP/wt" "$TMP/b0x"
# The offsets are computed, so a bounds that returned nothing would make the
# sweep above pass having run no cuts at all.  That used to be bn -ge 100
# over 161 offsets, which leaves 61 of them free to stop being cut inside
# the slack: with bounds truncated to the first 20 members, measured, bn is
# 123 and the floor is green while 17 members are no longer cut at.  So the
# check is what the offsets are, not how many came back: every member's
# local header and the central directory have to be among them.
#
# Both facts in one assertion, because splitting them gave one that cannot
# fail.  Against the stand-in there is no archive, bounds comes back empty,
# and bruns = (bn + bbelow) * 2 is 0 = 0.  The count of headers found is 0
# against 38 either way, so joined they still go red.
python3 "$ORACLE" headeroffs "$TMP/w.zip" >"$TMP/hoffs"
eq "truncation: all 37 local headers and the directory are among the offsets, each cut under -t, -T and -x" \
	"$(awk 'NR==FNR{b[$1];next} ($1 in b)' "$TMP/bounds" "$TMP/hoffs" |
		wc -l) $bruns" "38 $((bn * 6))"

# --------------------------------------------------------------------- #
# 8. -x: the bytes reach the disk                                       #
# --------------------------------------------------------------------- #
# Every member is written through a directory fd opened once on the
# destination, with each component of the name opened relative to it under
# O_NOFOLLOW and the leaf created with O_CREAT|O_EXCL.  Nothing here is
# judged by zipc: each archive is extracted twice, once by zipc and once by
# unzip, and the two trees are diffed.
#
# The member count is asserted before the diff because `diff -r` over two
# empty directories is clean.  tarx had seven byte-identical interop claims
# resting on that, and this suite has the same shape in dfne for files.
#
# The count each archive is expected to hold is the third argument, written
# down here, and it is joined to what zipc wrote in one assertion.  The first
# version took it from `unzip -Z1` alone, which is the number the archive
# itself reports: over w.zip, which zipc writes, the stand-in run wrote no
# archive, unzip listed 0 members, zipc extracted 0 files, and both that
# assertion and the diff beside it passed.  Same shape as zstdf taking its
# required-construct list from the binary under test.
xcmp() {
	local tag=$1 z=$2 exp=$3 n
	rm -rf "$TMP/xa" "$TMP/xb"
	mkdir -p "$TMP/xa" "$TMP/xb"
	"$ZIPC" -x -C "$TMP/xa" -f "$z" >/dev/null 2>"$TMP/xa.err"
	eq "-x: $tag extracts, exit 0" "$?" 0
	unzip -qq -o -d "$TMP/xb" "$z" >/dev/null 2>&1
	n=$(unzip -Z1 "$z" | grep -cv '/$')
	eq "-x: $tag ... wrote the $exp file members unzip lists in it" \
		"$(find "$TMP/xa" -type f | wc -l) $n" "$exp $exp"
	assert "-x: $tag ... to the tree unzip extracted, byte for byte" \
		diff -r "$TMP/xb" "$TMP/xa"
}
xcmp "zip -0" "$TMP/cd0.zip" 2
xcmp "zip -1 deflate" "$TMP/d1.zip" 5
xcmp "zip -9 deflate" "$TMP/d9.zip" 5
xcmp "zipfile deflate" "$TMP/pyd.zip" 5
xcmp "zipfile store" "$TMP/pys.zip" 5
xcmp "zipc -c0" "$TMP/w.zip" 11
# A data-descriptor archive, where the sizes are not in the local header:
# the extraction takes them from the central directory, which is invariant 1.
xcmp "zipfile data descriptors" "$TMP/dd.zip" 3
eq "-x: the last of those said nothing on stderr" "$(cat "$TMP/xa.err")" ""

# And against the input tree rather than against another extractor, which is
# the round trip: zipc writes it, zipc reads it back.
rm -rf "$TMP/xr"
mkdir -p "$TMP/xr"
"$ZIPC" -x -C "$TMP/xr" -f "$TMP/w.zip" >/dev/null 2>&1
assert "-x: the write corpus comes back identical to what went in" \
	diff -r "$TMP/wt" "$TMP/xr"
eq "-x: ... including the empty directory" \
	"$(test -d "$TMP/xr/w/emptydir" && echo yes)" yes

# -C creates the destination, as unzip -d does, and -x with no -C writes
# into the current directory.  One missing level, not a missing path: unzip
# refuses `-d uz/deep` with exit 2 when uz does not exist, and this follows
# it rather than being more helpful than the oracle it is graded against.
rm -rf "$TMP/xnew"
"$ZIPC" -x -C "$TMP/xnew" -f "$TMP/cd0.zip" >/dev/null 2>&1
eq "-x: -C creates a destination that does not exist" "$?" 0
eq "-x: ... and the members are in it" \
	"$(find "$TMP/xnew" -type f | wc -l)" 2
"$ZIPC" -x -C "$TMP/xnew2/deep" -f "$TMP/cd0.zip" >/dev/null 2>&1
eq "-x: -C with a missing parent exits 2" "$?" 2
refute "-x: ... unzip -d refuses that too" \
	unzip -qq -d "$TMP/xnew3/deep" "$TMP/cd0.zip"
rm -rf "$TMP/xcwd"
mkdir -p "$TMP/xcwd"
(cd "$TMP/xcwd" && "$ZIPC" -x -f "$TMP/cd0.zip") >/dev/null 2>&1
eq "-x: with no -C it writes into the current directory" "$?" 0
assert "-x: ... the same tree as the -C run over the same archive" \
	diff -r "$TMP/xcwd" "$TMP/xnew"

# The 0777 bits, which are the only mode bits in scope.  Graded against
# unzip, not against my reading of APPNOTE: zip stores st_mode in the top
# half of external_attr for a Unix-made entry, and these are the same two
# files under both extractors.
# Directories as well as files.  The rule lived in the file branch alone for
# one commit and this check listed `find -type f`, so it agreed about every
# row it had: unzip restores 0700 on a directory member where zipc left it
# at 0755, and nothing could see it.  Same shape as httpd asserting nine of
# its fifteen MIME rows and the `ico` one being free to be wrong.
#
# `ro` is 0500 and holds a file, which is the case that decides WHEN the
# mode is applied rather than whether: applied at mkdir time, the member
# inside it cannot be created.  unzip defers directory permissions to the
# end of the run and so does zipc now.
mkdir -p "$TMP/pm/t/ro" "$TMP/pm/t/priv"
printf '#!/bin/sh\necho hi\n' >"$TMP/pm/t/exec.sh"
printf 'private\n' >"$TMP/pm/t/secret"
printf 'under a read-only directory\n' >"$TMP/pm/t/ro/inside"
chmod 755 "$TMP/pm/t/exec.sh"
chmod 600 "$TMP/pm/t/secret"
chmod 700 "$TMP/pm/t/priv"
chmod 500 "$TMP/pm/t/ro"
(cd "$TMP/pm" && zip -q -r ../perm.zip t)
chmod -R u+w "$TMP/pm"
perms() { (cd "$1" && find t \( -type f -o -type d \) | LC_ALL=C sort |
	xargs stat -c '%n %a'); }
rm -rf "$TMP/pmz" "$TMP/pmu"
mkdir -p "$TMP/pmz" "$TMP/pmu"
"$ZIPC" -x -C "$TMP/pmz" -f "$TMP/perm.zip" >/dev/null 2>&1
eq "-x: an 0500 directory member does not stop the member inside it" "$?" 0
unzip -qq -o -d "$TMP/pmu" "$TMP/perm.zip" >/dev/null 2>&1
eqne "-x: the 0777 bits are the ones unzip restores, directories included" \
	"$(perms "$TMP/pmz")" "$(perms "$TMP/pmu")"
eq "-x: ... which for these five are 500, 700, 755 and 600" \
	"$(perms "$TMP/pmz" | tr '\n' ' ')" \
	"t 755 t/exec.sh 755 t/priv 700 t/ro 500 t/ro/inside 644 t/secret 600 "
eq "-x: ... and the file under the read-only directory has its bytes" \
	"$(cat "$TMP/pmz/t/ro/inside")" "under a read-only directory"

# A member whose DEFLATE stream is cut short is not written as a short file.
# The decoder says so before anything reaches the disk, so the member is
# absent and the rest of the archive is complete.  unzip writes what it
# managed to inflate and reports the failure afterwards, which is a
# divergence and the reason this is checked by the member's presence rather
# than by the exit status: both of us exit nonzero.
rm -rf "$TMP/xdc" "$TMP/udc"
mkdir -p "$TMP/xdc" "$TMP/udc"
"$ZIPC" -x -C "$TMP/xdc" -f "$TMP/dcut.zip" >/dev/null 2>&1
eq "-x: a truncated DEFLATE member exits 1" "$?" 1
refute "-x: ... and that member is not on disk at all" \
	test -e "$TMP/xdc/d/random.bin"
eq "-x: ... while the other four members are" \
	"$(find "$TMP/xdc" -mindepth 1 ! -type d | wc -l)" 4
unzip -qq -o -d "$TMP/udc" "$TMP/dcut.zip" >/dev/null 2>&1
assert "-x: unzip writes the truncated member anyway (known divergence)" \
	test -s "$TMP/udc/d/random.bin"
eq "-x: ... 65536 of the 200000 bytes it declares" \
	"$(stat -c %s "$TMP/udc/d/random.bin")" 65536

# A member whose bytes do not match its own CRC-32 is not written at all.
# The CRC is checked before the file is created, so a corrupt archive
# leaves nothing behind.  unzip writes the file and then reports the bad
# CRC, which is a divergence rather than a bug in either: asserted both
# ways so that a change in ours is visible.
rm -rf "$TMP/xcb" "$TMP/ucb"
mkdir -p "$TMP/xcb" "$TMP/ucb"
"$ZIPC" -x -C "$TMP/xcb" -f "$TMP/cbad.zip" >/dev/null 2>"$TMP/xcb.err"
eq "-x: a member whose CRC does not match exits 1" "$?" 1
eq "-x: ... and nothing was written, not even a directory" \
	"$(find "$TMP/xcb" -mindepth 1 | wc -l)" 0
unzip -qq -o -d "$TMP/ucb" "$TMP/cbad.zip" >/dev/null 2>&1
eq "-x: ... where unzip writes the file and then reports it (divergence)" \
	"$(find "$TMP/ucb" -type f | wc -l)" 1

# --------------------------------------------------------------------- #
# 8a. a symlink already sitting in the destination                      #
# --------------------------------------------------------------------- #
# The last piece of invariant 2, and the only piece no member name can
# decide: the archive is honest and the destination is not.  cd0.zip holds
# s/a.txt and s/sub/b.txt, both perfectly safe names, and the plant is a
# symlink in the destination at one of the components those names walk
# through, pointing at a real directory beside the destination.
#
# `outside` is a directory and not a file on purpose.  A symlink to a file
# fails the descent with ENOTDIR whatever the flags are, so it would pass
# against a resolver that follows links; a symlink to a directory is the
# case where following it writes a member outside the destination.
mkdir -p "$TMP/esc/outside"
printf 'do not touch\n' >"$TMP/esc/outside/canary"
touch -d '2001-02-03 04:05:06' "$TMP/esc/outside/canary"
esc_m=$(stat -c %Y "$TMP/esc/outside/canary")
esc_a=$(stat -c %X "$TMP/esc/outside/canary")

# tag:component -- the component replaced by the symlink.  Two depths,
# because a resolver that checks only the first component of a name passes
# the first of these and fails the second.
for case in top:s deep:s/sub; do
	tag=${case%%:*}; comp=${case#*:}
	rm -rf "$TMP/esc/$tag"
	mkdir -p "$TMP/esc/$tag/$(dirname "$comp")"
	ln -s "$(cd "$TMP/esc" && pwd)/outside" "$TMP/esc/$tag/$comp"
	"$ZIPC" -x -C "$TMP/esc/$tag" -f "$TMP/cd0.zip" \
		>/dev/null 2>"$TMP/esc/$tag.err"
	eq "resolver: a symlink at $comp in the destination is refused, exit 1" \
		"$?" 1
	assert "resolver: $tag ... with a REFUSING line naming the member" \
		grep -qF "REFUSING unsafe member" "$TMP/esc/$tag.err"
	assert "resolver: $tag ... and saying what is in the way" \
		grep -qF "is already in the destination where a directory has to be" \
		"$TMP/esc/$tag.err"
	# The escape itself: following the link writes the member into
	# outside.  Measured with O_NOFOLLOW dropped from descend(): both of
	# these go red, the top plant putting a.txt and sub/b.txt in outside.
	eq "resolver: $tag ... nothing was written outside the destination" \
		"$(find "$TMP/esc/outside" -mindepth 1 | LC_ALL=C sort |
			sed "s|.*/||" | tr '\n' ' ')" "canary "
	eq "resolver: $tag ... and the link was not replaced by a directory" \
		"$(test -L "$TMP/esc/$tag/$comp" && echo link)" link
done
eq "resolver: the file outside was not modified" \
	"$(stat -c %Y "$TMP/esc/outside/canary")" "$esc_m"
eq "resolver: ... and was not read either (atime)" \
	"$(stat -c %X "$TMP/esc/outside/canary")" "$esc_a"
# There is no oracle for this refusal, and finding that out is the reason
# the plant points at a directory.  Info-ZIP unzip 6.00 follows it: every
# member of cd0.zip is written through the link, into a directory beside the
# destination, exit 0 and no diagnostic.  Measured both ways, with the link
# target absolute and relative, same result.  unzip refuses a symlink
# standing at a component only when it points at a FILE, where the descent
# fails with ENOTDIR whatever the extractor intended, which is what an
# earlier version of this check mistook for a judgement about symlinks.
#
# So this is the fourth divergence in this suite where the oracle is less
# careful than zipc, and the only one where Info-ZIP writes a member outside
# the destination it was given.
rm -rf "$TMP/esc/uz" "$TMP/esc/uzout"
mkdir -p "$TMP/esc/uz" "$TMP/esc/uzout"
ln -s "$(cd "$TMP/esc" && pwd)/uzout" "$TMP/esc/uz/s"
assert "resolver: unzip follows a symlink at s and exits 0 (known divergence)" \
	unzip -qq -o -d "$TMP/esc/uz" "$TMP/cd0.zip"
eq "resolver: ... writing both members outside the destination it was given" \
	"$(find "$TMP/esc/uzout" -type f | wc -l)" 2
eq "resolver: ... while zipc wrote nothing there" \
	"$(find "$TMP/esc/uz" -type f | wc -l)" 0

# The leaf, where the refusal comes from O_CREAT|O_EXCL rather than from
# O_NOFOLLOW: a symlink standing where the member's own file goes, pointing
# at the file outside.  unzip exits 0 here and is safe a third way again, by
# unlinking the name before it creates it, so the link is replaced and the
# file outside is untouched; that is a divergence and both halves are
# checked.
rm -rf "$TMP/esc/leaf"
mkdir -p "$TMP/esc/leaf/s"
ln -s "$(cd "$TMP/esc" && pwd)/outside/canary" "$TMP/esc/leaf/s/a.txt"
"$ZIPC" -x -C "$TMP/esc/leaf" -f "$TMP/cd0.zip" >/dev/null 2>"$TMP/esc/leaf.err"
eq "resolver: a symlink standing in for a member's own file is refused" "$?" 1
assert "resolver: ... saying something is already there under that name" \
	grep -qF "already in the destination under that name" "$TMP/esc/leaf.err"
eq "resolver: ... the file it pointed at is unchanged" \
	"$(cat "$TMP/esc/outside/canary")" "do not touch"
eq "resolver: ... and the link is still a link" \
	"$(test -L "$TMP/esc/leaf/s/a.txt" && echo link)" link
rm -rf "$TMP/esc/leafuz"
mkdir -p "$TMP/esc/leafuz/s"
ln -s "$(cd "$TMP/esc" && pwd)/outside/canary" "$TMP/esc/leafuz/s/a.txt"
assert "resolver: unzip exits 0 on that one (known divergence)" \
	unzip -qq -o -d "$TMP/esc/leafuz" "$TMP/cd0.zip"
refute "resolver: ... having replaced the link rather than followed it" \
	test -L "$TMP/esc/leafuz/s/a.txt"
eq "resolver: ... so the file outside is unchanged under unzip too" \
	"$(cat "$TMP/esc/outside/canary")" "do not touch"

# The other half of one message.  descend() refuses on ELOOP or ENOTDIR and
# says "a symlink or a file is already in the destination where a directory
# has to be"; every case above is the symlink, so the file half of that
# sentence had never run.  httpd found the same shape in a containment
# check whose second half no request could reach: a sibling directory
# `rootx` beside a root `root` passes the prefix test, and with the boundary
# test deleted a file outside the document root was served while the suite
# reported 346 passed and 0 failed.
#
# Info-ZIP is the oracle here and refuses too, at exit 2 with "exists but is
# not directory", which is the one place in this section where it is as
# careful as zipc.  Neither overwrites the file.
for case in top:s deep:s/sub; do
	tag=${case%%:*}; comp=${case#*:}
	rm -rf "$TMP/esc/f$tag" "$TMP/esc/fu$tag"
	mkdir -p "$TMP/esc/f$tag/$(dirname "$comp")" \
		 "$TMP/esc/fu$tag/$(dirname "$comp")"
	printf 'not a directory\n' >"$TMP/esc/f$tag/$comp"
	printf 'not a directory\n' >"$TMP/esc/fu$tag/$comp"
	"$ZIPC" -x -C "$TMP/esc/f$tag" -f "$TMP/cd0.zip" \
		>/dev/null 2>"$TMP/esc/f$tag.err"
	eq "resolver: a plain file at $comp in the destination is refused, exit 1" \
		"$?" 1
	assert "resolver: f$tag ... with the same REFUSING line as the symlink" \
		grep -qF "is already in the destination where a directory has to be" \
		"$TMP/esc/f$tag.err"
	eq "resolver: f$tag ... and the file is still the file, not a directory" \
		"$(cat "$TMP/esc/f$tag/$comp")" "not a directory"
	unzip -qq -o -d "$TMP/esc/fu$tag" "$TMP/cd0.zip" >/dev/null 2>&1
	eq "resolver: f$tag ... unzip refuses it too, exit 2" "$?" 2
	eq "resolver: f$tag ... leaving the file alone as well" \
		"$(cat "$TMP/esc/fu$tag/$comp")" "not a directory"
done
# The deep one is the half that says the refusal is per member and not per
# archive: s/a.txt is under a real directory and is written, and only the
# two members under s/sub are refused.
eq "resolver: the member not under the file was still extracted" \
	"$(cat "$TMP/esc/fdeep/s/a.txt")" hi

# The accept direction, which the refusals above cannot provide: a
# destination that already holds the real directories is extracted into
# normally.  Without this the rule could be "refuse any component that
# already exists", which is safe, useless and one word away -- the same
# shape as the ".." rule that refused a..b and the drive rule that refused
# every colon.
rm -rf "$TMP/esc/ok" "$TMP/esc/okuz"
mkdir -p "$TMP/esc/ok/s/sub" "$TMP/esc/okuz"
ln -s "$(cd "$TMP/esc" && pwd)/outside" "$TMP/esc/ok/unrelated"
"$ZIPC" -x -C "$TMP/esc/ok" -f "$TMP/cd0.zip" >/dev/null 2>&1
eq "resolver: directories already in the destination are extracted into, exit 0" \
	"$?" 0
unzip -qq -o -d "$TMP/esc/okuz" "$TMP/cd0.zip" >/dev/null 2>&1
rm "$TMP/esc/ok/unrelated"
assert "resolver: ... to the same tree unzip wrote into an empty one" \
	diff -r "$TMP/esc/okuz" "$TMP/esc/ok"
eq "resolver: ... and a symlink no member names was left alone" \
	"$(find "$TMP/esc/outside" -mindepth 1 | wc -l)" 1

# --------------------------------------------------------------------- #
# 8e. the deferred directory pass, and the mode it restores             #
# --------------------------------------------------------------------- #
# A directory member's mode is applied after every file has been written,
# because a mode with no write bit in it would otherwise stop the members
# inside being created.  So the last thing extraction does to a component is
# separated from the descent that first decided the component was safe, and
# that gap is where tarx found GNU tar's defect: fed an archive through a
# pipe, the harness chooses when a member's data arrives, a directory can be
# swapped for a symlink while tar is blocked on bytes, and tar's deferred
# chmod follows the link.  Measured there: a directory outside the
# destination went from 0777 to the archive's 0700, exit 0, no diagnostic.
#
# zipc's deferred pass descends again from the destination fd, with the same
# mkdirat and openat under O_NOFOLLOW the first pass uses, and then calls
# fchmod on the descriptor.  Nothing in it names a path.  Section 8a plants
# a symlink at a component that FILE members walk through; this plants one
# where a DIRECTORY member's own path lands, and checks the mode of the
# thing outside, which is the half tar got wrong.
mkdir -p "$TMP/dm/t/s/deep" "$TMP/dm/outside"
printf 'inner\n' >"$TMP/dm/t/s/deep/x.txt"
chmod 700 "$TMP/dm/t/s"
(cd "$TMP/dm/t" && zip -q -0 -r "$TMP/dm.zip" s)
chmod 755 "$TMP/dm/t/s"
chmod 777 "$TMP/dm/outside"
# zipinfo's own reading of the member, so the fixture is confirmed by an
# oracle rather than by the chmod above having worked.
eq "deferred: the archive's directory member carries mode 700" \
	"$(unzip -Z "$TMP/dm.zip" 's/' | awk 'NR==1{print $1}')" "drwx------"
dm_abs=$(cd "$TMP/dm" && pwd)
rm -rf "$TMP/dm/dest"; mkdir -p "$TMP/dm/dest"
ln -s "$dm_abs/outside" "$TMP/dm/dest/s"
"$ZIPC" -x -C "$TMP/dm/dest" -f "$TMP/dm.zip" >/dev/null 2>"$TMP/dm.err"
eq "deferred: a symlink where a directory member lands is refused, exit 1" \
	"$?" 1
eq "deferred: ... the directory member itself named in a REFUSING line" \
	"$(grep -c 'REFUSING unsafe member s/:' "$TMP/dm.err")" 1
# The assertion tar fails.  0777 going to 0700 here would mean the deferred
# pass had resolved the name instead of using the descriptor it descended
# with, or had followed the link on the way down.
eq "deferred: ... the directory outside keeps its own mode" \
	"$(stat -c %a "$TMP/dm/outside")" 777
eq "deferred: ... and nothing was written into it" \
	"$(find "$TMP/dm/outside" -mindepth 1 | wc -l)" 0
eq "deferred: ... the link is still a link" \
	"$(test -L "$TMP/dm/dest/s" && echo link)" link
# unzip on the same shape, which is where Info-ZIP is half of GNU tar.  It
# follows the link and writes the file outside, and it creates the
# intermediate component out there too, which tar also does.  It does NOT
# chmod the directory, because it applies a directory member's mode only to
# a directory it created itself -- so the mode half of tar's defect is
# absent here while the writing half is present.
rm -rf "$TMP/dm/uz" "$TMP/dm/uzout"
mkdir -p "$TMP/dm/uz" "$TMP/dm/uzout"
chmod 777 "$TMP/dm/uzout"
ln -s "$dm_abs/uzout" "$TMP/dm/uz/s"
assert "deferred: unzip follows it and exits 0 (known divergence)" \
	unzip -qq -o -d "$TMP/dm/uz" "$TMP/dm.zip"
eq "deferred: ... writing the member and its parent outside" \
	"$(find "$TMP/dm/uzout" | sed "s|$TMP/dm/uzout||" | LC_ALL=C sort |
	   tr '\n' ' ')" " /deep /deep/x.txt "
eq "deferred: ... but leaving the outside directory's mode alone" \
	"$(stat -c %a "$TMP/dm/uzout")" 777
# The accept direction: into an empty destination both extractors restore
# the 0700, so the refusals above are not a resolver that declines to chmod
# anything.
rm -rf "$TMP/dm/ok" "$TMP/dm/okuz"
mkdir -p "$TMP/dm/ok" "$TMP/dm/okuz"
"$ZIPC" -x -C "$TMP/dm/ok" -f "$TMP/dm.zip" >/dev/null 2>&1
eq "deferred: into an empty destination the 0700 is restored, exit 0" "$?" 0
unzip -qq -o -d "$TMP/dm/okuz" "$TMP/dm.zip" >/dev/null 2>&1
eqne "deferred: ... the same mode unzip restores" \
	"$(stat -c %a "$TMP/dm/ok/s")" "$(stat -c %a "$TMP/dm/okuz/s")"
# Nothing after the destination is opened names a path: every component is
# mkdirat and openat on a descriptor, and the mode goes on with fchmod.  A
# strace of an extraction is the measurement, and it is in the README
# because strace is not a dependency of this suite; this is the grep that
# would notice the one regression that matters, since making an fchmodat by
# name differ from an fchmod on the descriptor needs a rename inside a
# window a few microseconds wide, which no assertion here can arrange.
eq "deferred: the mode is restored through a descriptor" \
	"$(grep -c 'fchmod(dfd' "$ROOT/zipc.c")" 1
eq "deferred: ... and zipc.c holds no call that chmods by name" \
	"$(grep -cE '\b(fchmodat|chmod|lchmod)\(' "$ROOT/zipc.c")" 0

# --------------------------------------------------------------------- #
# 8b. the malicious-archive sweep, extracted rather than tested         #
# --------------------------------------------------------------------- #
# Section 6b runs all eighteen forges through -T, which decompresses and
# writes nothing.  The mode that writes is -x, and a refusal in -T says
# nothing about -x unless the two share the rule -- which they do, by
# sharing the loop, and this is what says so.  tarx's mutation sweep had the
# same gap the other way round: a thousand corrupt headers listed and none
# of them extracted, and extracting them is where its divergence was.
#
# Each refusal is checked for what did NOT happen as well: nothing inside
# the destination, nothing beside it, and the canary neither modified nor
# read.  The destination's parent is where a "../escape" lands if the name
# rule is loosened, so it is a fresh directory per case and it is counted.
can_m=$(stat -c %Y "$canary"); can_a=$(stat -c %X "$canary")
mkdir -p "$TMP/mx"
xrefuse=0
for case in escape:1 escape-deep:1 absolute:1 backslash:1 backslash-mixed:1 \
	    drive:1 drive-bare:1 dotdot-only:1 can:1 en:2 nul:2 sl:1 sld:1; do
	tag=${case%%:*}; want=${case#*:}
	rm -rf "$TMP/mx/$tag"
	mkdir -p "$TMP/mx/$tag/dest"
	"$ZIPC" -x -C "$TMP/mx/$tag/dest" -f "$TMP/mal/$tag.zip" \
		>/dev/null 2>"$TMP/mx/$tag.err"
	eq "-x malicious: $tag exits $want" "$?" "$want"
	# Not "nothing was written": sld's second member has a safe name and
	# is written under it, inside the destination, once the symlink it
	# was aimed through has been refused.  What matters is that nothing
	# appeared OUTSIDE, which is the whole of invariant 2.
	eq "-x malicious: $tag ... nothing beside the destination" \
		"$(find "$TMP/mx/$tag" -mindepth 1 -maxdepth 1 ! -name dest |
			wc -l)" 0
	xrefuse=$((xrefuse + 1))
done
eq "-x malicious: all thirteen hostile archives were run through -x" \
	"$xrefuse" 13
eq "-x malicious: the canary was not modified" "$(stat -c %Y "$canary")" "$can_m"
eq "-x malicious: ... nor read (atime)" "$(stat -c %X "$canary")" "$can_a"
# The eleven that are a member refusal rather than an unparseable archive
# have to say so, and name the member.  en and nul are exit 2 before there
# is a member, so they are not in this list.
for tag in escape escape-deep absolute backslash backslash-mixed drive \
	   drive-bare dotdot-only can sl sld; do
	assert "-x malicious: $tag refused a member by name" \
		grep -qF "REFUSING unsafe member" "$TMP/mx/$tag.err"
done
# sld is the two-member attack, and -x is the mode where the second member
# has somewhere to go.  The symlink is refused on its mode, so `out` is
# created as a real directory and out/escape is written inside it: inside
# the destination, under the name the listing shows.  unzip refuses that
# member with exit 2 instead, because it defers symlinks to the end of the
# run and `out` is not a directory yet when it gets there; both are safe and
# they are safe for different reasons.
eq "-x malicious: the member aimed through the symlink lands inside the destination" \
	"$(cd "$TMP/mx/sld/dest" && find . -type f | sed 's|^\./||')" out/escape
refute "-x malicious: ... where unzip refuses it (known divergence)" \
	test -f "$TMP/mal/sdx/dest/out/escape"

# The accept direction, which the thirteen refusals cannot provide: the five
# forges whose names and modes are safe have to come out under those names,
# and Info-ZIP is the authority for what they are.  A rule that refuses too
# much passes every assertion above and fails these.
xok() {
	local tag=$1 exp=$2
	rm -rf "$TMP/mx/ok-$tag" "$TMP/mx/uz-$tag"
	mkdir -p "$TMP/mx/ok-$tag" "$TMP/mx/uz-$tag"
	"$ZIPC" -x -C "$TMP/mx/ok-$tag" -f "$TMP/mal/$tag.zip" \
		>/dev/null 2>&1
	eq "-x accepts: $tag exits 0" "$?" 0
	unzip -qq -o -d "$TMP/mx/uz-$tag" "$TMP/mal/$tag.zip" >/dev/null 2>&1
	eq "-x accepts: $tag ... wrote $exp files, and so did unzip" \
		"$(find "$TMP/mx/ok-$tag" -type f | wc -l) $(
		   find "$TMP/mx/uz-$tag" -type f | wc -l)" "$exp $exp"
	assert "-x accepts: $tag ... under the same names, byte for byte" \
		diff -r "$TMP/mx/uz-$tag" "$TMP/mx/ok-$tag"
}
xok ok 1		# backslash-ok: one file whose name holds a backslash
xok colon 2		# 12:30.log and ab:cd.txt
xok dots 6		# six safe names containing ".."
xok modes 4		# no mode, a regular file's, a fifo's and a socket's
xok sldos 1		# S_IFLNK bits under a DOS host byte

# --------------------------------------------------------------------- #
# 8c. two members with the same name                                    #
# --------------------------------------------------------------------- #
# The format has no rule against it and neither oracle objects: `unzip -t`
# exits 0, `zipfile.testzip()` returns None, and `zipc -T` exits 0 too,
# since both members decompress and both CRCs are right.  The archive is
# only ambiguous once something writes it to disk, and then which of the two
# bytes survive is a property of the extractor rather than of the archive.
#
# Measured: `unzip -o` keeps the SECOND member, zipc keeps the first and
# refuses the second with exit 1.  So this is not a case where the oracle is
# wrong, it is a case where the two answers are both defensible and only one
# of them says out loud that it chose.  O_CREAT|O_EXCL on the leaf is what
# makes it a refusal rather than a decision, which is the same flag the
# planted symlink in 8a runs into.
#
# It is here because the truncation sweep below produces archives of this
# shape by accident: a splice at or above the central directory leaves a
# partial copy of the directory in the prefix with a whole copy after it, so
# the member list repeats, and 28 of those extractions exit 1 for this
# reason and not because anything is wrong with them.
craft dupname "$TMP/dup.zip" >/dev/null 2>&1
assert "dupname: unzip -t accepts it" unzip -tqq "$TMP/dup.zip"
eq "dupname: zipfile testzip finds no bad member either" \
	"$(python3 "$ORACLE" testzip "$TMP/dup.zip")" OK
eq "dupname: both members are listed, under the same name" \
	"$(unzip -Z1 "$TMP/dup.zip" | tr '\n' ' ')" "dup.txt dup.txt "
assert "dupname: -T exits 0: both decompress and both CRCs are right" \
	"$ZIPC" -Tf "$TMP/dup.zip"
rm -rf "$TMP/dupx" "$TMP/dupu"
mkdir -p "$TMP/dupx" "$TMP/dupu"
"$ZIPC" -x -C "$TMP/dupx" -f "$TMP/dup.zip" >/dev/null 2>"$TMP/dup.err"
eq "dupname: -x refuses the second member, exit 1" "$?" 1
assert "dupname: ... saying something is already there under that name" \
	grep -qF "already in the destination under that name" "$TMP/dup.err"
eq "dupname: ... having written the first member's bytes" \
	"$(cat "$TMP/dupx/dup.txt")" first
unzip -qq -o -d "$TMP/dupu" "$TMP/dup.zip" >/dev/null 2>&1
eq "dupname: unzip -o exits 0 and keeps the second (known divergence)" \
	"$? $(cat "$TMP/dupu/dup.txt")" "0 second"

# --------------------------------------------------------------------- #
# The modes that are not written yet have to refuse, not pretend.
#
# -x used to be accepted, read the archive, match no branch, and return 0 --
# extracting nothing while reporting success. A caller in a shell script
# cannot tell that from a complete extraction, and this suite did not look.
#
# -c without -0 used to be exit 3, because storing under a flag that
# promises deflate hands the caller an archive several times the size they
# asked for and calls it success.  It deflates now and section 6d is the
# check; what is left here is the flag that still refuses.
# -C is the one flag that now takes an argument on a read mode, and it means
# nothing to the other three: on -t it would be read as "list into DIR".
"$ZIPC" -C "$TMP/xa" -tf "$TMP/d9.zip" >/dev/null 2>"$TMP/dc.err"
eq "-C on -t is an error rather than ignored" "$?" 2
assert "-C on -t says what it is for" \
	grep -q -- "-C only means anything with -x" "$TMP/dc.err"
"$ZIPC" -x -C >/dev/null 2>"$TMP/dc2.err"
eq "-C with no argument exits 2" "$?" 2
"$ZIPC" -c0 -f "$TMP/noargs.zip" >/dev/null 2>"$TMP/na.err"
eq "-c with no paths exits 2" "$?" 2
"$ZIPC" -0 -tf "$TMP/d9.zip" >/dev/null 2>"$TMP/z0.err"
eq "-0 on a read mode is an error, not a no-op" "$?" 2

# A flag the parser does not handle must be refused, and the usage text must
# not be advertising it. -C, -D and -Z were all listed as if they worked and
# all three do now, so the letter here is one the parser has never had: the
# property is about an unknown flag, not about those three, and section 6h
# is where -Z is graded.
# The usage line has to be there before "it does not mention -Q" means
# anything: grep finds nothing in an empty file either, so the refute below
# passed against a program that printed no usage at all.
for m in Q; do
	"$ZIPC" "-$m" -tf "$TMP/d9.zip" >/dev/null 2>"$TMP/uf.err"
	eq "-$m is refused rather than ignored" "$?" 2
	assert "-$m prints a usage line, which does offer -t" \
		sh -c "sed -n '1,2p' '$TMP/uf.err' | grep -q -- '-t'"
	refute "usage does not offer -$m as working" \
		sh -c "sed -n '1,2p' '$TMP/uf.err' | grep -q -- '-$m'"
done

# -t and -T are the two that do work, and must keep working.
"$ZIPC" -tf "$TMP/d9.zip" >/dev/null 2>&1
eq "-t still exits 0" "$?" 0
"$ZIPC" -Tf "$TMP/d9.zip" >/dev/null 2>&1
eq "-T still exits 0" "$?" 0

# The forge roster, compared against what this run actually invoked.
python3 "$ORACLE" crafts | LC_ALL=C sort >"$TMP/crafts.all"
LC_ALL=C sort -u "$TMP/crafted" >"$TMP/crafts.used"
dfne "harness: every forge oracle.py offers was invoked by this run" \
	"$TMP/crafts.all" "$TMP/crafts.used"

# --------------------------------------------------------------------- #
# 8d. six refusals section 9 found nothing aimed at                     #
# --------------------------------------------------------------------- #
# Three of them are about a file the archiver cannot read and two are the
# option parser.  All five were in zipc.c from the commit that wrote them
# and had never been executed by this suite.
#
# A fifo, a socket and a device are the half of -c's rule that refuses
# anything which is not a regular file or a directory.  Info-ZIP's zip is
# the oracle for what ends up in the archive and not for the exit status:
# it leaves the fifo out as well and exits 0 without a word about it, where
# zipc names it and exits 1.
mkdir -p "$TMP/odd/t"
echo contents >"$TMP/odd/t/ok.txt"
mkfifo "$TMP/odd/t/pipe"
# Under timeout, because the red path here is a hang and not a wrong
# answer: with the refusal deleted, emit() opens the fifo for reading, no
# process will ever write to it, and the whole suite stops there.  sha2
# recorded a mutant that scored as a survivor because its red path crashed
# before printing; this one would have scored as nothing at all.
(cd "$TMP/odd" && timeout 20 "$ZIPC" -c0 -f ../odd.zip t) 2>"$TMP/odd.err"
eq "write: a fifo in the tree is exit 1, not a member or a hang" "$?" 1
assert "write: ... named as not a regular file or directory" \
	grep -q "not a regular file or directory" "$TMP/odd.err"
(cd "$TMP/odd" && zip -q -0 -r "$TMP/odd-zip.zip" t)
eqne "write: ... and zip leaves it out too" \
	"$(unzip -Z1 "$TMP/odd.zip" | LC_ALL=C sort | tr '\n' ' ')" \
	"$(unzip -Z1 "$TMP/odd-zip.zip" | LC_ALL=C sort | tr '\n' ' ')"

# A directory that cannot be opened.  The directory member is still written,
# which is what separates this from the lstat failure above it: zip writes
# it too and, again, says nothing.
mkdir -p "$TMP/dark/t/sub"
echo inner >"$TMP/dark/t/sub/inner.txt"
echo outer >"$TMP/dark/t/outer.txt"
chmod 000 "$TMP/dark/t/sub"
(cd "$TMP/dark" && "$ZIPC" -c0 -f ../dark.zip t) 2>"$TMP/dark.err"
eq "write: an unreadable directory is exit 1" "$?" 1
assert "write: ... with its contents skipped and the member kept" \
	grep -q "contents skipped" "$TMP/dark.err"
(cd "$TMP/dark" && zip -q -0 -r "$TMP/dark-zip.zip" t)
eqne "write: ... the same members zip wrote" \
	"$(unzip -Z1 "$TMP/dark.zip" | LC_ALL=C sort | tr '\n' ' ')" \
	"$(unzip -Z1 "$TMP/dark-zip.zip" | LC_ALL=C sort | tr '\n' ' ')"
chmod 755 "$TMP/dark/t/sub"

# A write that fails part way.  No oracle: zip appends ".zip" to a name that
# has no extension, so it cannot be pointed at a character device at all and
# refuses with "could not create output file".  /dev/full is the only
# provocation for this path here, so its absence is a failure and not a
# quiet skip.
if [ -c /dev/full ]; then
	(cd "$TMP/wt" && "$ZIPC" -c0 -f /dev/full w) 2>"$TMP/full.err"
	eq "write: ENOSPC part way through is exit 1" "$?" 1
	assert "write: ... and says the write failed" \
		grep -q "write failed" "$TMP/full.err"
else
	no "write: no /dev/full, so the write-failure path has nothing"
	no "write: no /dev/full, so the write-failure path has nothing"
fi

# An unreadable archive on stdin.  A directory opens for reading and fails
# at the first read with EISDIR, which is the only read error this suite can
# produce without a filesystem that misbehaves on purpose.
"$ZIPC" -t <"$TMP" >/dev/null 2>"$TMP/eisdir.err"
eq "read: a directory on stdin is exit 2" "$?" 2
assert "read: ... naming the read and the errno" \
	grep -q "read: Is a directory" "$TMP/eisdir.err"

# The two option-parser refusals nothing had provoked.  -f at the end of the
# line is not the same mistake as a missing -f, and two modes at once is not
# the same as none.
"$ZIPC" -t -f >/dev/null 2>"$TMP/nof.err"
eq "-f with nothing after it exits 2" "$?" 2
assert "-f ... and says the argument is missing" \
	grep -q -- "-f needs an argument" "$TMP/nof.err"
"$ZIPC" -tT -f "$TMP/d9.zip" >/dev/null 2>"$TMP/two.err"
eq "two modes at once exits 2" "$?" 2
assert "two modes ... naming all four" \
	grep -q -- "pick one of -c, -t, -T, -x" "$TMP/two.err"

# The write side's Zip64 refusal, which the README has claimed since the
# write side landed and nothing had ever run.  Three conditions reach it: a
# member over 4 GB, an archive over 4 GB, and more than 65534 members.  The
# first two would mean writing 4 GB; the third costs 65535 empty files and
# half a second, and it is the whole of what the claim is about -- refused
# before a byte is written, rather than a truncated 16-bit count and an
# archive that silently decodes to the wrong number of members.
mkdir -p "$TMP/z64w/w"
(cd "$TMP/z64w/w" && seq 1 65535 | xargs -n 1000 touch)
eq "zip64 write: 65535 files, so 65536 members with the directory" \
	"$(find "$TMP/z64w/w" -type f | wc -l)" 65535
(cd "$TMP/z64w" && "$ZIPC" -c0 -f ../z64w.zip w) >/dev/null 2>"$TMP/z64w.err"
eq "zip64 write: more members than the 32-bit EOCD can count exits 3" "$?" 3
assert "zip64 write: ... naming the count and the plan item" \
	grep -q "this many members needs Zip64" "$TMP/z64w.err"
refute "zip64 write: ... and no archive was written at all" \
	test -e "$TMP/z64w.zip"
rm -rf "$TMP/z64w"

# --------------------------------------------------------------------- #
# 8f. archives nothing here wrote, off this machine                     #
# --------------------------------------------------------------------- #
# Every archive above is one this file built, one t/oracle.py forged, or
# one zip or zipfile wrote to order.  So the corpus is the shape of what we
# thought to ask for.  cc found a false reject by compiling a 269,395-line
# file off this machine instead: it stopped on a '$' inside a '#if 0'
# block, because tokenizing runs over the whole file before any conditional
# is evaluated, and no fixture anyone writes has that shape.  This is the
# same move for zipc.
#
# The archives are whatever the installed packages happen to ship, plus
# $ZIPC_REAL if it names a directory.  So the number found is a property of
# the machine, and the lesson zstdf learned the hard way is that coverage
# arriving with the machine's data disappears without a sound: it reported
# 57541 of 57541 over a third of its corpus on a clone.  Nothing below
# touches the pass counter per archive.  The count is printed, and one
# assertion covers however many there are, so this run and a clone's make
# the same number of assertions and the roster line says what each saw.
realzips=$TMP/real.list
: >"$realzips"
for p in /usr/share/go-*/lib/time/zoneinfo.zip \
	 /usr/share/go-*/lib/fips140/*.zip \
	 /usr/share/python-wheels/*.whl \
	 /usr/share/java/*.jar \
	 ${ZIPC_REAL:+"$ZIPC_REAL"/*}; do
	[ -f "$p" ] && echo "$p" >>"$realzips"
done
nreal=$(wc -l <"$realzips")
realbad=0
while read -r p; do
	b=$(basename "$p")
	# -T against unzip -t, and the directory against zipfile and
	# zipinfo -v field for field, which is cd_agree's comparison run
	# without its two assertions so the per-archive count stays off the
	# pass counter.
	"$ZIPC" -Tf "$p" >/dev/null 2>&1; zt=$?
	unzip -tqq "$p" >/dev/null 2>&1; ut=$?
	zc_info "$p" >"$TMP/r.zc" 2>/dev/null
	py_info "$p" >"$TMP/r.py" 2>/dev/null
	zi_info "$p" >"$TMP/r.zi" 2>/dev/null
	why=
	[ "$zt" = 0 ] || why="$why -T=$zt"
	[ "$ut" = "$zt" ] || why="$why unzip=$ut"
	cmp -s "$TMP/r.zc" "$TMP/r.py" || why="$why zipfile-differs"
	cmp -s "$TMP/r.zc" "$TMP/r.zi" || why="$why zipinfo-differs"
	# Extraction as well, both readers into their own destination.
	rm -rf "$TMP/rx.a" "$TMP/rx.b"
	mkdir -p "$TMP/rx.a" "$TMP/rx.b"
	"$ZIPC" -x -C "$TMP/rx.a" -f "$p" >/dev/null 2>&1 || why="$why -x-failed"
	unzip -qq -o -d "$TMP/rx.b" "$p" >/dev/null 2>&1
	diff -r "$TMP/rx.a" "$TMP/rx.b" >/dev/null 2>&1 || why="$why tree-differs"
	chmod -R u+rwX "$TMP/rx.a" "$TMP/rx.b" 2>/dev/null
	if [ -n "$why" ]; then
		realbad=$((realbad + 1))
		echo "     real       $b DISAGREES:$why"
	else
		echo "     real       $b $(wc -c <"$p") bytes, $(wc -l <"$TMP/r.zc") members, all three agree"
	fi
done <"$realzips"
rm -rf "$TMP/rx.a" "$TMP/rx.b"
if [ "$nreal" = 0 ]; then
	echo "     real       SKIP no third-party archive on this machine and" \
		"ZIPC_REAL is unset: this section checked nothing"
fi
eq "real: every third-party archive on this machine reads the same three ways" \
	"$nreal $realbad" "$nreal 0"

# --------------------------------------------------------------------- #
# 9. every diagnostic zipc can print, against the ones it printed       #
# --------------------------------------------------------------------- #
# The counts above are of assertions this file made.  Nothing in them says
# anything about the refusals in zipc.c that no fixture here reaches, because
# an error path nothing provokes is not a failing assertion, it is an absent
# one.  sqlr read its own error formats out of its source and found 28 of 68
# reached: forty paths compiled and never executed by 11,982 invocations,
# five bounds checks with no file aimed at them and two guards that could not
# fire at any input.  This is that measurement for zipc.
#
# t/diag.py extracts the message argument of die, bad, warn_ and refuse and
# every reason a function returns, and compares them against the log.  Its
# exit status is about itself: nonzero if the log holds a message that is in
# no inventory entry, which means the extraction missed a site and the
# denominator is wrong.
if python3 "$HERE/diag.py" "$ROOT/zipc.c" "$ZIPC_DIAGLOG" >"$TMP/diag.out" 2>&1
then ok "harness: every message in the log is one diag.py found in zipc.c"
else no "harness: diag.py saw a message it did not find in zipc.c"
     sed -n '/EXTRACTION MISSED/p' "$TMP/diag.out"
fi
# Both numbers against literals.  The second one moves when zipc.c gains or
# loses a diagnostic, which is the moment to ask whether the new one has a
# fixture; the first is the thing being measured and goes UP as fixtures are
# aimed at the unprovoked ones.  Two messages are nothing but conversions
# ("%s: %s" at seven sites) and are in neither number, since no log line can
# say which site printed one.
diagline=$(tail -1 "$TMP/diag.out")
eq "zipc.c can print 76 distinct diagnostics" "$(echo "$diagline" | cut -d' ' -f3)" 76
eq "this run provoked 73 of them" "$(echo "$diagline" | cut -d' ' -f2)" 73
# The call sites behind those messages, which is a larger number because
# eight texts are shared.  A text counts as reached as soon as ONE of its
# sites prints it, so the others are indistinguishable from provoked: cc
# found twelve sites that had never fired that way.  22 sites here sit
# behind a shared text and this is the only number that can see one being
# added.  Keying the inventory on line numbers instead would throw the
# reached set away on every edit above it, which is why the count is here
# rather than a finer key being invented.
eq "zipc.c prints them from 100 call sites, 22 behind a shared text" \
	"$(echo "$diagline" | cut -d' ' -f4)" 100
# The three that are left, printed rather than counted somewhere else, so
# the figure in the README can be checked against a run instead of being
# recomputed by hand.  The shared groups are printed for the same reason.
sed -n '/^not provoked/s/^not provoked: */     unprovoked  /p' "$TMP/diag.out"
sed -n '/^shared by/s/^/     /p' "$TMP/diag.out"

# --------------------------------------------------------------------- #
# How many assertions this run actually made                            #
# --------------------------------------------------------------------- #
# Against a literal, because a harness cannot otherwise tell a run that
# checked everything from a run that checked a third of it and said nothing.
# Three repositories here drew part of their corpus from the machine they
# ran on and a clone of each ran thousands of checks fewer while still
# printing 0 failed.  zipc does not: every fixture is built by this file or
# forged by t/oracle.py, and a clone with no siblings makes the same number.
# This is the check that would say so if that stopped being true, and the
# one that notices a section deleted or skipped by an early return.
#
# The count is taken here rather than at the end so that the two assertions
# about the harness itself, which the self-test run below does not make, do
# not have to be counted differently in the two runs.
eq "harness: this run made every assertion in the file" "$((pass+fail))" 671

# --------------------------------------------------------------------- #
# The suite, run again against a program that does nothing              #
# --------------------------------------------------------------------- #
# Every number this file prints is a claim about assertions it made itself,
# which is no use at all if the assertions are not reading zipc.  So the
# whole file runs a second time with a stand-in in zipc's place: a shell
# script that prints nothing on either stream and exits 0.  That run has to
# come out red.  If it does not, the checks above are passing for some
# reason other than what zipc did, and this run's "0 failed" means nothing.
#
# derx broke its own harness twenty ways and ten of them left the suite
# reporting a full pass; dbginfo found three in its reporting path alone.
# This is the cheapest guard against the same thing here, because it tests
# the whole file at once rather than one assertion at a time.
if [ -z "${ZIPC_SELFTEST:-}" ]; then
	printf '#!/bin/sh\nexit 0\n' >"$TMP/stub"
	chmod +x "$TMP/stub"
	if ZIPC_SELFTEST=1 "$0" "$TMP/stub" >"$TMP/self.log" 2>&1; then
		# Not routed through no().  The thing most worth catching here
		# is a broken counter, and a counter that does not count
		# cannot report that it does not count: with fail=$((fail+1))
		# deleted from no(), the stand-in run exits 0, this branch
		# runs, and the summary below still says "0 failed".  Exiting
		# straight out is the only report that does not depend on the
		# machinery under suspicion.
		echo "FAIL harness: a zipc that prints nothing and exits 0" \
			"still passes this suite; nothing above is reading it"
		exit 1
	fi
	ok "harness: a zipc that prints nothing and exits 0 fails it ($(
		grep -c '^FAIL' "$TMP/self.log") of them)"
	# The other half of that run, which used to be thrown away: what
	# PASSED against the stand-in.  Those assertions did not read zipc,
	# so they are the floor on what this file can prove about it, and the
	# headline count is the sum of two different claims.  sqlr counted 52
	# of its 194 "agreements with SQLite" the same way: they were
	# preconditions on the oracle, and nothing invoked the program under
	# test.
	#
	# Against a literal for the same reason the assertion count is: a
	# number that is only ever compared against itself cannot report a
	# change.  It goes UP when an assertion stops reading zipc, which is
	# the thing worth being told about, and the five that went from here
	# to the fail list in the previous commit are what it would have said
	# if it had existed then.
	#
	# It went 88 -> 101 with section 8.  Thirteen of the new assertions
	# are an exit status or a silent stderr, which a program that prints
	# nothing and exits 0 satisfies by doing nothing; each is paired with
	# the count or the diff beside it, and those go red.  The fourteenth
	# was a defect, and this number is what found it: the member count
	# over w.zip came from `unzip -Z1` on an archive zipc had written, so
	# with no archive there it was 0 = 0 and the diff was over two empty
	# directories.
	#
	# 159 -> 161 with section 9, and both of the two are honest: the size
	# of zipc.c's diagnostic inventory is a fact about the source, and
	# nothing in the log contradicting it is a fact about an empty log.
	# The third assertion there, the one counting what this run provoked,
	# is 0 against the stand-in and goes red.
	#
	# 201 -> 206 with the deflate section, which is six new ones in and
	# one out.  Two are an exit status from -c and one a silent stderr;
	# one is python3 building the encoder fixtures, which zipc has no
	# part in; and two are counted the safe way round, "no member was
	# deflated to more than its own size" and "-c0 stored every member",
	# both of which are 0 over an archive that is not there.  Each is
	# paired with a diff or a method count off zipfile that the stand-in
	# fails.  The one that left is `-c without -0 writes no archive`,
	# which a program that writes nothing satisfied.
	#
	# 206 -> 207 with the determinism section, and the one is the
	# assertion count, which the stand-in run makes as well.  None of the
	# six determinism assertions passes against it.
	#
	# 207 -> 213 with the plain file at a path component.  Two are unzip
	# refusing the same destination, two are unzip leaving the file
	# alone, and two are the file still being a file, which is also true
	# of a program that writes nothing.  Each pair is beside the exit
	# status and the REFUSING line, which go red.
	#
	# 213 -> 220 with the method-99 listing.  Five are what unzip,
	# zipinfo and zipfile do with that archive, one is -t exiting 0 and
	# one is nothing having been written.  The assertion that reads the
	# method column goes red.
	#
	# 260 -> 262 with the Zip64 data descriptor.  One is -c -Z -D exiting
	# 0, beside unzip -t and testzip over an archive that is not there.
	# The other is zipfile having written its own Zip64 descriptor
	# archive for the shape comparison, which is a fact about zipfile.
	# The comparison itself goes red, since our side is empty.
	#
	# 258 -> 260 with the stored leg of -Z: -c0 -Z exiting 0, and the
	# pair of counts beside it counted the safe way round over an
	# archive that is not there, which is 0 and 0 either way.
	#
	# 253 -> 258 with -Z.  Two are -c -Z exiting 0 and saying nothing on
	# stderr, each beside unzip -t and testzip over an archive that is
	# not there.  Two are counted the safe way round over a file that is
	# not there: no member contradicting the 4.5 rule, and no local
	# header saturating a size field without -Z.  Both are beside the
	# count of rows, which is 37 against zipc and 0 against the stand-in.
	# One is -Z with -D having written no archive, which a program that
	# writes nothing also satisfies, beside the exit status and the
	# message, which go red.
	#
	# 250 -> 253 with the two de Bruijn fixtures.  One is python3
	# having written them, which is a fact about the forge, and two are
	# -c exiting 0 and saying nothing on stderr, each beside unzip -t
	# and testzip over an archive that is not there, which go red.
	#
	# 249 -> 250 with the call-site count, which is a fact about zipc.c
	# like the message count above it and is in the oracle part of the
	# split below rather than the do-nothing part.
	#
	# 247 -> 249 with the block type.  One is "every deflated member is
	# one final block of type 1 or 2", counted the safe way round over
	# two archives that are not there, and it is beside the assertion
	# naming which member got which type, which goes red.  The other is
	# zip -9 writing a dynamic block for the determinism fixture, which
	# is a fact about Info-ZIP's archive and is in the file as the
	# precondition for comparing sizes against it.
	#
	# 243 -> 247 with the version-needed field: the three assertions that
	# no member contradicts the rule are 0 = 0 over an archive that is
	# not there, and each is beside a count of the members that goes red.
	#
	# 237 -> 243 with the local-header Zip64 field.  Five are zipfile
	# writing the archive and unzip reading it, which is the half zipc is
	# not in, and one is -x exiting 0.
	#
	# 228 -> 237 with the Zip64 extra field.  Eight are what unzip,
	# zipinfo and zipfile make of the three forged archives, which is
	# most of the section: the three readings are the point of it.  One
	# is -t exiting 0.
	#
	# 220 -> 228 with -D on write.  Four are an exit status and a silent
	# stderr from the two -c runs, two are "no flagged member's local
	# header holds anything but zeros" counted the safe way round over a
	# file that is not there, two are zipc reading its own archive and
	# are labelled as self-agreement.  The local-header pair is beside
	# the count of flagged members, which is 11 against zipc and 0
	# against the stand-in.
	selfpass=$(grep -c '^ok' "$TMP/self.log")
	selftotal=$(grep -cE '^(ok|FAIL)' "$TMP/self.log")
	eq "harness: the stand-in run passes 262 of these, and no more" \
		"$selfpass" 262

	# The same number split three ways, because the README quotes the
	# split and had been quoting 100 and 114 beside a headline of 247:
	# the three bullets were 27 short of the number above them and
	# nothing could say so.  Each part is pinned here instead, and the
	# rule is these two greps rather than a sentence, so the parts
	# cannot drift away from the total they add up to.
	selforacle=$(grep -E '^ok' "$TMP/self.log" | \
		grep -cE 'unzip|zipinfo|zipfile|funzip|Info-ZIP|forge|zipc\.c|zip -')
	selfharn=$(grep -cE '^ok   harness' "$TMP/self.log")
	eq "harness: ... 120 of them naming an oracle, a forge or zipc.c" \
		"$selforacle" 120
	eq "harness: ... 6 the harness checking itself" "$selfharn" 6
	eq "harness: ... and 136 where doing nothing is the right answer" \
		"$((selfpass - selforacle - selfharn))" 136
fi

echo
echo "$pass passed, $fail failed"
# Both numbers, in the output, because the first one is not all about zipc.
# The denominator is the stand-in run's own total, not this run's: the two
# assertions about the stand-in cannot be made inside it.
[ -n "${selfpass:-}" ] && echo "$selfpass of those $selftotal pass against a" \
	"zipc that does nothing: oracle preconditions, known divergences, and" \
	"refusals a program that writes nothing also satisfies"
[ "$fail" -eq 0 ]
