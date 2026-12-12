CC      = gcc
# -ffile-prefix-map keeps the build directory out of DWARF, so the binary is
# bit-identical wherever it is built.  Checked by ../unrepro.
CFLAGS  = -std=c11 -O2 -Wall -Wextra -Wpedantic -ffile-prefix-map=$(CURDIR)=.
# Without this, off_t is 32 bits on a 32-bit host and every Zip64 test breaks
# in a way that looks like a format bug.
CPPFLAGS = -D_FILE_OFFSET_BITS=64

zipc: zipc.c
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ $<

test: zipc
	@t/run.sh ./zipc
	@$(MAKE) --no-print-directory overread
	@$(MAKE) --no-print-directory ubsan
	@$(MAKE) --no-print-directory oom

# zipc parses attacker-chosen offsets and lengths out of a byte buffer, so the
# sanitiser build is the one that matters.  exitcode=86 is load-bearing: a
# sanitiser abort exits 1 by default and the harness reads "exit 1" as "cleanly
# refused", so without it test-asan could not fail.  UBSan only prints unless
# told to halt.
# detect_leaks=0 because zipc deliberately never frees: it reads one archive
# and exits, so the central directory it allocates is still live at exit and
# LeakSanitizer reports it on every successful run.  Without this the gate was
# red from the first commit, 30 of its 69 assertions failing on exit 86, which
# is why nothing had ever read its output.  What the sanitiser is here for is
# the out-of-bounds read on an attacker-chosen offset, and that still halts.
SANOPT = ASAN_OPTIONS=exitcode=86:detect_leaks=0 \
	 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1:exitcode=86

# SANCC is shared with the overread target below, so the build that measures
# the sanitizer's blind spot is the build the gate runs.
SANCC = $(CC) -std=c11 -g -O1 -fsanitize=address,undefined \
	-fno-omit-frame-pointer -Wall -Wextra -Wpedantic \
	-ffile-prefix-map=$(CURDIR)=. $(CPPFLAGS)

test-asan: zipc.c
	$(SANCC) -o zipc-asan zipc.c
	@$(SANOPT) t/run.sh ./zipc-asan

# A buffer larger than its data turns the sanitizer off.  slurp() reallocs the
# archive down to its length and says why; the other three buffers in this
# file did not, and bneed() rounds the capacity up to the next power of two
# from 64 KiB.  So a read past the data sat tens of kilobytes inside a live
# allocation and ASan had nothing to say about it -- in the one program here
# whose whole reason for being built under ASan is a read just past a length
# taken from an untrusted file.  Twenty-four of these have been found in
# seventeen sibling repositories and not one was found by a sanitizer, which
# is the point.  The fix did not travel from slurp() on its own, and the
# sweep of this file is what found the other two.
#
# This measures it instead of reasoning about it.  One source, three builds,
# two runs each:
#
#   ZIPC_OUTPUT_LOOSE   buffers rounded up to 64 KiB     no diagnostic
#   (default)           buffers sized to the data        heap-buffer-overflow
#   no plant            buffers sized to the data        exits 0, right answer
#
# read:  -T over a deflated archive, planted at o.p[o.n], the buffer every
#        member is decompressed into.
# write: -c0 over a small tree, planted at data.p[data.n] in emit(), the
#        buffer a file being archived is read into.
#
# The third build is not ceremony: if the exact sizing broke decoding or
# writing, the exit 86 from the second would be reporting that bug instead of
# the plant.  Neither fixture holds an empty file, because btrim() frees an
# empty buffer to NULL and the read there is a null dereference rather than
# the overread being measured.
#
# arc and cdir are trimmed too and are not measured here: they hold bytes
# zipc produced rather than bytes somebody else chose.
OVERREAD_D = t/tmp.overread

overread: zipc.c
	@rm -rf $(OVERREAD_D) && mkdir -p $(OVERREAD_D)/tree/sub
	@command -v zip >/dev/null 2>&1 || { \
		echo 'FAIL [overread] no Info-ZIP zip: nothing to deflate the'; \
		echo '     read fixture with, so half this target would check nothing'; \
		exit 1; }
	@head -c 4000 zipc.c > $(OVERREAD_D)/m
	@(cd $(OVERREAD_D) && zip -q -9 over.zip m)
	@head -c 3000 Makefile > $(OVERREAD_D)/tree/a
	@head -c 70000 zipc.c > $(OVERREAD_D)/tree/sub/b
	@$(SANCC) -DZIPC_PLANT_OVERREAD -DZIPC_OUTPUT_LOOSE \
		-o $(OVERREAD_D)/blind zipc.c
	@$(SANCC) -DZIPC_PLANT_OVERREAD -o $(OVERREAD_D)/seen zipc.c
	@$(SANCC) -o $(OVERREAD_D)/clean zipc.c
	@set -e; rc=0; for case in \
		'read:-Tf $(OVERREAD_D)/over.zip:the member being decompressed' \
		'write:-c0 -f $(OVERREAD_D)/w.zip $(OVERREAD_D)/tree:the file being archived'; \
	do \
		n=$${case%%:*}; rest=$${case#*:}; a=$${rest%%:*}; what=$${rest#*:}; \
		$(SANOPT) $(OVERREAD_D)/blind $$a \
			>/dev/null 2>$(OVERREAD_D)/$$n-blind.err && b=0 || b=$$?; \
		$(SANOPT) $(OVERREAD_D)/seen $$a \
			>/dev/null 2>$(OVERREAD_D)/$$n-seen.err && s=0 || s=$$?; \
		$(SANOPT) $(OVERREAD_D)/clean $$a \
			>/dev/null 2>$(OVERREAD_D)/$$n-clean.err && c=0 || c=$$?; \
		if [ $$c -ne 0 ]; then \
			echo "FAIL [overread] $$n: the sized build does not do its job"; \
			echo "     cleanly (exit $$c), so the exit below says nothing about"; \
			echo "     the planted read:"; \
			sed -n 1,4p $(OVERREAD_D)/$$n-clean.err; rc=1; continue; \
		fi; \
		if [ $$b -eq 86 ]; then \
			echo "FAIL [overread] $$n: the sanitizer saw the read in the 64 KiB"; \
			echo "     buffer too (exit $$b). Either the plant has moved somewhere"; \
			echo "     both builds can see, or ASan has started reporting reads"; \
			echo "     that stay inside an allocation, which would be news."; \
			rc=1; continue; \
		fi; \
		if [ $$s -ne 86 ]; then \
			echo "FAIL [overread] $$n: the read one byte past the data is invisible"; \
			echo "     with the buffer sized to it as well (exit $$s). Every ASan"; \
			echo "     result about $$what is then worth less than it looks."; \
			echo "     Expected a heap-buffer-overflow; got:"; \
			sed -n 1,4p $(OVERREAD_D)/$$n-seen.err; rc=1; continue; \
		fi; \
		echo "[overread] $$n: invisible at 64 KiB (exit $$b), heap-buffer-overflow when sized (exit $$s)"; \
	done; exit $$rc

# The fourth and fifth buffer of the same shape, and the one no realloc
# reaches: Huf.sym is 288 entries because that is the largest a
# literal/length table gets, while a distance table has 32 and the code
# length table 19.  A read one past the last symbol of either stays inside
# the same object, and ASan says nothing about a read that never leaves an
# allocation -- the same rule as the three above, applied to a fixed member
# rather than to a rounded-up buffer.  httpd found the identical case in a
# char in[8192] inside a struct conn.
#
# ZIPC_HUF_EXACT gives the table its own allocation of exactly the symbols
# in it, which is jsonc's answer, and these three runs are the measurement:
#
#   -DZIPC_PLANT_HUFREAD                     no diagnostic
#   -DZIPC_PLANT_HUFREAD -DZIPC_HUF_EXACT    heap-buffer-overflow
#   -DZIPC_HUF_EXACT                         exits 0, same output as ./zipc
#
# The plant fires only for a table that does not fill the array, which was
# measured the other way round first: with nsym 288 the read is one past
# the end of the object and ASan reports a global-buffer-overflow on fixlit
# even with the fixed array in place.  That is the blind spot stated
# exactly -- it is about the array being bigger than its contents, not
# about where the array lives.
	@$(SANCC) -DZIPC_PLANT_HUFREAD -o $(OVERREAD_D)/hblind zipc.c
	@$(SANCC) -DZIPC_PLANT_HUFREAD -DZIPC_HUF_EXACT -o $(OVERREAD_D)/hseen zipc.c
	@$(SANCC) -DZIPC_HUF_EXACT -o $(OVERREAD_D)/hclean zipc.c
	@set -e; rc=0; a='-Tvf $(OVERREAD_D)/over.zip'; \
	$(SANOPT) $(OVERREAD_D)/hblind $$a \
		>/dev/null 2>$(OVERREAD_D)/huf-blind.err && b=0 || b=$$?; \
	$(SANOPT) $(OVERREAD_D)/hseen $$a \
		>/dev/null 2>$(OVERREAD_D)/huf-seen.err && s=0 || s=$$?; \
	$(SANOPT) $(OVERREAD_D)/hclean $$a \
		>$(OVERREAD_D)/huf-clean.out 2>$(OVERREAD_D)/huf-clean.err && c=0 || c=$$?; \
	./zipc $$a >$(OVERREAD_D)/huf-ref.out 2>/dev/null; \
	if [ $$c -ne 0 ]; then \
		echo "FAIL [overread] huf: the exactly sized table does not decode"; \
		echo "     cleanly (exit $$c), so the exit below says nothing about"; \
		echo "     the planted read:"; \
		sed -n 1,4p $(OVERREAD_D)/huf-clean.err; rc=1; \
	elif ! cmp -s $(OVERREAD_D)/huf-clean.out $(OVERREAD_D)/huf-ref.out; then \
		echo "FAIL [overread] huf: the exactly sized table decodes to"; \
		echo "     something else than the fixed array does, so one of the"; \
		echo "     two builds is wrong and the exits below grade a bug:"; \
		diff -u $(OVERREAD_D)/huf-ref.out $(OVERREAD_D)/huf-clean.out | sed -n 1,6p; \
		rc=1; \
	elif [ $$b -eq 86 ]; then \
		echo "FAIL [overread] huf: the sanitizer saw the read in the"; \
		echo "     288-entry array too (exit $$b). Either the plant has moved"; \
		echo "     to a table that fills it, or ASan has started reporting"; \
		echo "     reads that stay inside an object, which would be news."; \
		rc=1; \
	elif [ $$s -ne 86 ]; then \
		echo "FAIL [overread] huf: the read one past the last symbol is"; \
		echo "     invisible with the table sized to it as well (exit $$s)."; \
		echo "     Every ASan result about the Huffman tables is then worth"; \
		echo "     less than it looks. Expected a heap-buffer-overflow; got:"; \
		sed -n 1,4p $(OVERREAD_D)/huf-seen.err; rc=1; \
	else \
		echo "[overread] huf: invisible in the 288-entry array (exit $$b), heap-buffer-overflow when sized (exit $$s)"; \
	fi; exit $$rc

# UBSan reports and CONTINUES by default, so a finding can reach stderr while
# the program exits with the status it was going to exit with anyway, and a
# harness comparing stdout and exit status stays green.  tarx's sanitiser
# build printed "shift exponent is negative" while reporting 283 passed and 0
# failed, for exactly that reason.  exitcode=86 ALONE does nothing: the code
# is only used if UBSan halts, and it does not.
#
# SANOPT above sets halt_on_error=1.  This measures that it is load-bearing
# rather than asserting it, with one plant and three runs.  No fixture: the
# shift is in main before the archive is opened, so /dev/null does, and the
# exit status zipc would have produced is 2 either way -- which is the point,
# since the only difference the flag makes is 86 instead of that 2.
#
#   plant, halt_on_error=1       exit 86
#   plant, flag unset            exit 2, the finding on stderr and unheard
#   no plant, halt_on_error=1    exit 2, nothing on stderr
UBSAN_D = t/tmp.ubsan

ubsan: zipc.c
	@rm -rf $(UBSAN_D) && mkdir -p $(UBSAN_D)
	@$(SANCC) -DZIPC_PLANT_UBSHIFT -o $(UBSAN_D)/plant zipc.c
	@$(SANCC) -o $(UBSAN_D)/clean zipc.c
	@set -e; rc=0; \
	$(SANOPT) $(UBSAN_D)/plant -tf /dev/null \
		>/dev/null 2>$(UBSAN_D)/halt.err && h=0 || h=$$?; \
	ASAN_OPTIONS=exitcode=86:detect_leaks=0 UBSAN_OPTIONS=exitcode=86 \
		$(UBSAN_D)/plant -tf /dev/null \
		>/dev/null 2>$(UBSAN_D)/nohalt.err && n=0 || n=$$?; \
	$(SANOPT) $(UBSAN_D)/clean -tf /dev/null \
		>/dev/null 2>$(UBSAN_D)/clean.err && c=0 || c=$$?; \
	if [ $$h -ne 86 ]; then \
		echo "FAIL [ubsan] the planted negative shift did not halt the"; \
		echo "     program (exit $$h). halt_on_error is not reaching it, so"; \
		echo "     a real UBSan finding would print to stderr and leave"; \
		echo "     test-asan green. Got:"; \
		sed -n 1,3p $(UBSAN_D)/halt.err; rc=1; \
	fi; \
	if [ $$n -eq 86 ]; then \
		echo "FAIL [ubsan] the plant halted with the flag unset too (exit"; \
		echo "     $$n), so this target is not measuring the flag. Either"; \
		echo "     the build has -fno-sanitize-recover in it or UBSan has"; \
		echo "     changed its default, which would be news."; \
		rc=1; \
	elif ! grep -q 'shift exponent' $(UBSAN_D)/nohalt.err; then \
		echo "FAIL [ubsan] with the flag unset the plant printed no UBSan"; \
		echo "     finding at all (exit $$n), so the pair above compares"; \
		echo "     nothing. Is the shift being folded at compile time?"; \
		rc=1; \
	fi; \
	if [ $$c -ne 2 ] || grep -q 'runtime error' $(UBSAN_D)/clean.err; then \
		echo "FAIL [ubsan] the unplanted build does not refuse /dev/null"; \
		echo "     cleanly (exit $$c), so the 86 above says nothing about"; \
		echo "     the plant:"; \
		sed -n 1,3p $(UBSAN_D)/clean.err; rc=1; \
	fi; \
	[ $$rc -ne 0 ] || echo "[ubsan] halts at 86 with halt_on_error, exits $$n and reports to stderr without it"; \
	exit $$rc

# One of the three diagnostics t/run.sh cannot provoke, provoked here.
# Section 9 reports "out of memory" as unreached, from seven call sites, and
# the README said it needed an allocator that says no.  ulimit -v is one:
# 4 MiB of address space against a 2 MiB archive and malloc returns NULL
# where it is checked.
#
# It is a separate target rather than a case in the suite because of the
# sanitiser build.  ASan reserves about 15 TB of shadow address space before
# main, so any RLIMIT_AS or RLIMIT_DATA small enough to make malloc fail
# stops the program loading at all: measured, "failed to map segment from
# shared object" and exit 127 under -v, and a ReserveShadowMemoryRange abort
# at 134 under a larger one.  A case inside t/run.sh would therefore provoke
# the message under `make test` and not under `make test-asan`, and the
# census literal cannot be right in both.  So the suite still says 73 of 76
# and this says the seventy-fourth is reachable.
#
# Both directions, because a limit that kills the process for another reason
# would look the same: the same archive without the limit has to exit 0 and
# say nothing.  The archive is zeros and stored, so it is the same 2 MiB on
# any machine.
OOM_D = t/tmp.oom

oom: zipc
	@rm -rf $(OOM_D) && mkdir -p $(OOM_D)/t
	@head -c 2000000 /dev/zero > $(OOM_D)/t/big.bin
	@cd $(OOM_D) && ../../zipc -c0 -f a.zip t
	@set -e; rc=0; 	( ulimit -v 4000; ZIPC_DIAGLOG=$(OOM_D)/diag.log ./zipc 		-Tf $(OOM_D)/a.zip >/dev/null 2>$(OOM_D)/lim.err ) 		&& l=0 || l=$$?; 	./zipc -Tf $(OOM_D)/a.zip >/dev/null 2>$(OOM_D)/free.err && f=0 || f=$$?; 	if [ $$l -ne 1 ] || ! grep -q 'out of memory' $(OOM_D)/lim.err; then 		echo "FAIL [oom] under a 4 MiB address-space limit zipc did not"; 		echo "     refuse with 'out of memory' (exit $$l). Either an"; 		echo "     allocation this archive needs is no longer checked, or"; 		echo "     the process died before reaching one:"; 		sed -n 1,3p $(OOM_D)/lim.err; rc=1; 	fi; 	if ! grep -q '^out of memory$$' $(OOM_D)/diag.log 2>/dev/null; then 		echo "FAIL [oom] the refusal reached stderr and not the diagnostic"; 		echo "     log, so die() is not routing through dlog() and section"; 		echo "     9 could never count this message at all."; rc=1; 	fi; 	if [ $$f -ne 0 ] || [ -s $(OOM_D)/free.err ]; then 		echo "FAIL [oom] the same archive without the limit does not read"; 		echo "     cleanly (exit $$f), so the refusal above says nothing"; 		echo "     about the limit:"; 		sed -n 1,3p $(OOM_D)/free.err; rc=1; 	fi; 	[ $$rc -ne 0 ] || echo "[oom] refused at 1 under ulimit -v 4000, exits 0 and silent without it"; 	exit $$rc

clean:
	rm -f zipc zipc-asan
	rm -rf t/tmp* .scratch

.PHONY: test test-asan overread ubsan oom clean
