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
# archive down to its length and says why; the inflate output buffer that -T
# decompresses every member into did not, and bneed() rounds the capacity up
# to the next power of two from 64 KiB.  So a read past the member's data sat
# tens of kilobytes inside a live allocation and ASan had nothing to say about
# it -- in the one program here whose whole reason for being built under ASan
# is a read just past a length taken from an untrusted file.  Twenty-four of
# these have been found in seventeen sibling repositories and not one was
# found by a sanitizer, which is the point.
#
# This measures it instead of reasoning about it.  One source, three builds,
# one archive, the same planted read of o.p[o.n]:
#
#   ZIPC_OUTPUT_LOOSE   buffer rounded up to 64 KiB      no diagnostic
#   (default)           buffer sized to the member       heap-buffer-overflow
#   no plant            buffer sized to the member       exits 0, reads right
#
# The third build is not ceremony: if the exact sizing broke decoding, the
# exit 86 from the second would be reporting that bug instead of the plant.
# The archive is deflated (zip -9) and holds one non-empty member, so the
# plant lands on a buffer that bneed grew rather than on an empty member,
# which btrim frees to NULL and where the read is a null dereference instead.
OVERREAD_D = t/tmp.overread

overread: zipc.c
	@rm -rf $(OVERREAD_D) && mkdir -p $(OVERREAD_D)
	@command -v zip >/dev/null 2>&1 || { \
		echo 'FAIL [overread] no Info-ZIP zip: nothing to deflate the'; \
		echo '     fixture with, so this target would check nothing'; \
		exit 1; }
	@head -c 4000 zipc.c > $(OVERREAD_D)/m
	@(cd $(OVERREAD_D) && zip -q -9 over.zip m)
	@$(SANCC) -DZIPC_PLANT_OVERREAD -DZIPC_OUTPUT_LOOSE \
		-o $(OVERREAD_D)/blind zipc.c
	@$(SANCC) -DZIPC_PLANT_OVERREAD -o $(OVERREAD_D)/seen zipc.c
	@$(SANCC) -o $(OVERREAD_D)/clean zipc.c
	@set -e; \
	$(SANOPT) $(OVERREAD_D)/blind -Tf $(OVERREAD_D)/over.zip \
		>/dev/null 2>$(OVERREAD_D)/blind.err && b=0 || b=$$?; \
	$(SANOPT) $(OVERREAD_D)/seen -Tf $(OVERREAD_D)/over.zip \
		>/dev/null 2>$(OVERREAD_D)/seen.err && s=0 || s=$$?; \
	$(SANOPT) $(OVERREAD_D)/clean -Tf $(OVERREAD_D)/over.zip \
		>/dev/null 2>$(OVERREAD_D)/clean.err && c=0 || c=$$?; \
	if [ $$c -ne 0 ]; then \
		echo "FAIL [overread] the exactly sized buffer does not test the"; \
		echo "     archive cleanly (exit $$c), so the exit below says nothing"; \
		echo "     about the planted read:"; sed -n 1,4p $(OVERREAD_D)/clean.err; \
		exit 1; \
	fi; \
	if [ $$b -eq 86 ]; then \
		echo "FAIL [overread] the sanitizer saw the read past o.n in the"; \
		echo "     64 KiB buffer too (exit $$b). Either the plant has moved"; \
		echo "     somewhere both builds can see, or ASan has started"; \
		echo "     reporting reads that stay inside an allocation, which"; \
		echo "     would be news worth having."; \
		exit 1; \
	fi; \
	echo "[overread] buffer rounded up to 64 KiB: the read past o.n is invisible (exit $$b)"; \
	if [ $$s -ne 86 ]; then \
		echo "FAIL [overread] the read one byte past o.n is invisible with the"; \
		echo "     buffer sized to the member as well (exit $$s). Every ASan"; \
		echo "     result about decompressed member data is then worth less"; \
		echo "     than it looks. Expected a heap-buffer-overflow; got:"; \
		sed -n 1,4p $(OVERREAD_D)/seen.err; \
		exit 1; \
	fi; \
	echo "[overread] buffer sized to the member: heap-buffer-overflow, exit $$s"

clean:
	rm -f zipc zipc-asan
	rm -rf t/tmp* .scratch

.PHONY: test test-asan overread clean
