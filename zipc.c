/* zipc -- a ZIP archive reader and writer in one C11 file.
 *
 * Creates, lists, tests and extracts ZIP archives: local file headers, the
 * central directory, the end-of-central-directory record, Zip64, methods 0
 * (STORE) and 8 (DEFLATE), CRC-32 verification and DOS date/time.
 *
 * The DEFLATE core in the middle of this file -- bit reader, canonical
 * Huffman, the RFC 1951 tables, inflate_raw, and the LZ77 + Huffman encoder
 * -- is lifted from the sibling project ../inflate, which implements RFC
 * 1951 from scratch against /usr/bin/gzip as its oracle. The same vendoring
 * was done once already in ../pngc; this is the second borrower, not a third
 * implementation. Only the gzip (RFC 1952) framing is left behind, because
 * ZIP does its own. See README.md.
 *
 * The authority on correctness is Info-ZIP unzip and Python's zipfile, not
 * this code or my reading of APPNOTE.TXT. See t/run.sh.
 */
#define _POSIX_C_SOURCE 200809L
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static const char *prog = "zipc";
static int failures;		/* something was refused or skipped: exit 1 */

#if defined(ZIPC_PLANT_OVERREAD) || defined(ZIPC_PLANT_HUFREAD) || \
    defined(ZIPC_PLANT_UBSHIFT)
static volatile uint8_t plant_sink;
#endif

/* $ZIPC_DIAGLOG names a file every diagnostic below is appended to, one per
 * line, so the suite can compare the messages a run provoked against the
 * messages this file is able to print.  What is logged is the format string
 * or the reason, not the rendered line, so the comparison against the
 * literals in this source is string equality and not a regex.  Unset in
 * ordinary use, where this returns at the first line.
 *
 * sqlr did the same thing by reading its own error formats out of its source
 * and found 28 of 68 reached: forty error paths compiled and never executed
 * by 11,982 invocations.  t/diag.py is the other half of this. */
static void dlog(const char *s)
{
	const char *f = getenv("ZIPC_DIAGLOG");
	if (!f)
		return;
	FILE *g = fopen(f, "a");
	if (!g)
		return;
	fprintf(g, "%s\n", s);
	fclose(g);
}

/* shortcut: die() exits without freeing, so LeakSanitizer flags it.  Only
 * out-of-memory, write-error and cap-exceeded paths reach it, none of which
 * has a useful recovery; wire the buffers to atexit if that ever matters. */
static void die(const char *m)
{
	dlog(m);
	fprintf(stderr, "%s: %s\n", prog, m);
	exit(1);
}

/* An unparseable archive is exit 2, distinct from exit 1 "refused a member",
 * so a harness can tell "this file is not a zip" from "this zip is hostile". */
static void bad(const char *fmt, ...)
{
	va_list ap;
	dlog(fmt);
	va_start(ap, fmt);
	fprintf(stderr, "%s: ", prog);
	vfprintf(stderr, fmt, ap);
	fputc('\n', stderr);
	va_end(ap);
	exit(2);
}

static void warn_(const char *fmt, ...)
{
	va_list ap;
	dlog(fmt);
	va_start(ap, fmt);
	fprintf(stderr, "%s: ", prog);
	vfprintf(stderr, fmt, ap);
	fputc('\n', stderr);
	va_end(ap);
}

static void refuse(const char *path, const char *why)
{
	dlog(why);		/* the reason, not this function's own wrapper */
	fprintf(stderr, "%s: REFUSING unsafe member %s: %s\n", prog, path, why);
	failures++;
}

static void *xmalloc(size_t n)
{
	void *p = malloc(n ? n : 1);
	if (!p)
		die("out of memory");
	return p;
}

/* ===================== vendored from ../inflate: buffer ================= */
/* Holds indices, never interior pointers: inflate copies from its own output
 * while that output is being realloc'd, so a cached pointer would dangle.
 *
 * `limit` is the one thing added here.  ../inflate decompresses a file you
 * chose; zipc decompresses a stream whose header told us how big it claims to
 * be, and a header that lies is the zip bomb.  Exceeding the limit is fatal
 * rather than recoverable, which is why it can live in bneed() instead of
 * being threaded as an error return through every bput() in inflate_raw. */
typedef struct { uint8_t *p; size_t n, cap, limit; } Buf;

static void bneed(Buf *b, size_t extra)
{
	if (extra > SIZE_MAX - b->n)
		die("out of memory");
	if (b->limit && b->n + extra > b->limit)
		die("REFUSING: decompressed output exceeds its declared size "
		    "(zip bomb?)");
	if (b->n + extra <= b->cap)
		return;
	size_t c = b->cap ? b->cap : 1u << 16;
	while (c < b->n + extra) {
		if (c > SIZE_MAX / 2) {
			c = b->n + extra;
			break;
		}
		c <<= 1;
	}
	uint8_t *q = realloc(b->p, c);
	if (!q)
		die("out of memory");
	b->p = q;
	b->cap = c;
}

/* Hands the buffer back sized to the bytes in it.  bneed() rounds the
 * capacity up to the next power of two from 64 KiB, so a member that
 * decompresses to 200 bytes sits in 64 KiB of allocation and a read past
 * o->n lands in memory the allocator owns, where ASan has nothing to report.
 * slurp() has had this realloc since the EOCD commit and its comment says
 * why; the inflate output buffer one function away still rounded up, and
 * nothing in the collection notices that shape without being told.  `make
 * overread` measures it: the same planted read of o.p[o.n] is invisible
 * without this call and a heap-buffer-overflow with it.
 *
 * An empty member frees the buffer rather than keeping one byte, because one
 * byte of slack is enough to hide exactly the one-past read this is for. */
static void btrim(Buf *b)
{
#ifdef ZIPC_OUTPUT_LOOSE
	/* The behaviour before the realloc above, so `make overread` has a
	 * blind build to compare against.  No other build defines this. */
	(void)b;
#else
	if (!b->n) {
		free(b->p);
		b->p = NULL;
		b->cap = 0;
		return;
	}
	uint8_t *q = realloc(b->p, b->n);
	if (!q)
		die("out of memory");
	b->p = q;
	b->cap = b->n;
#endif
}

static void bput(Buf *b, unsigned v)
{
	bneed(b, 1);
	b->p[b->n++] = (uint8_t)v;
}

static void bwrite(Buf *b, const void *s, size_t n)
{
	/* A zero-length append is not a no-op: bneed does not allocate for it,
	 * so b->p can still be NULL, and memcpy(NULL, s, 0) is undefined even
	 * though it copies nothing.  Empty members are a required test case. */
	if (!n)
		return;
	bneed(b, n);
	memcpy(b->p + b->n, s, n);
	b->n += n;
}

static void bu16(Buf *b, unsigned v)
{
	bput(b, v & 0xff);
	bput(b, (v >> 8) & 0xff);
}

static void bu32(Buf *b, uint32_t v)
{
	for (int i = 0; i < 4; i++)
		bput(b, (v >> (8 * i)) & 0xff);
}

static void bu64(Buf *b, uint64_t v)
{
	for (int i = 0; i < 8; i++)
		bput(b, (unsigned)(v >> (8 * i)) & 0xff);
}

/* ===================== vendored from ../inflate: crc32 ================== */
/* ZIP's CRC-32 is the same one gzip uses: reflected, polynomial 0xEDB88320,
 * preset and post-inverted.  Nothing to change. */
static uint32_t crctab[256];

static void crcinit(void)
{
	for (uint32_t i = 0; i < 256; i++) {
		uint32_t c = i;
		for (int k = 0; k < 8; k++)
			c = (c >> 1) ^ (0xEDB88320u & (uint32_t) - (int32_t) (c & 1));
		crctab[i] = c;
	}
}

static uint32_t crc32b(const uint8_t *p, size_t n)
{
	uint32_t c = 0xFFFFFFFFu;
	for (size_t i = 0; i < n; i++)
		c = crctab[(c ^ p[i]) & 0xff] ^ (c >> 8);
	return c ^ 0xFFFFFFFFu;
}

/* ============== vendored from ../inflate: RFC 1951 decoder ==============
 *
 * Everything from here to the end of inflate_raw() is ../inflate's decoder,
 * unchanged except for whitespace: the length/distance tables, the LSB-first
 * bit reader, canonical Huffman as counts-plus-sorted-symbols, and the block
 * loop.  ../inflate tests this code against /usr/bin/gzip at every
 * compression level over eleven fixtures, nine streams that each violate
 * exactly one RFC rule, and 300 mutated ones.  Writing a third copy here --
 * ../pngc already borrowed the same code -- would have duplicated that scope
 * and, worse, thrown away that oracle, because a fresh implementation in this
 * file would be checked only by ZIP members.
 *
 * The gzip (RFC 1952) framing does not travel: ZIP carries its own CRC-32 and
 * sizes in the central directory, so what is needed here is the raw DEFLATE
 * stream and nothing wrapped around it.  ../inflate's own README lists "no
 * raw-DEFLATE mode" as a limitation; this is that limitation worked around on
 * this side of the fence rather than by changing a project whose suite would
 * not notice.
 */

static const uint16_t lbase[29] = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17,
	19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
};
static const uint8_t lext[29] = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2,
	2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
};
static const uint16_t dbase[30] = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49,
	65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097,
	6145, 8193, 12289, 16385, 24577
};
static const uint8_t dext[30] = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6,
	6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
};

/* RFC 1951 3.2.7: the order the code-length code lengths travel in, arranged
 * so the ones most often nonzero come first and the tail can be dropped.  The
 * decoder reads it and the encoder writes it. */
static const uint8_t clord[19] =
    { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

typedef struct { const uint8_t *p; size_t n, i; uint32_t acc; int cnt; } Br;

/* DEFLATE packs bits LSB-first within each byte.  need <= 16, so acc never
 * holds more than 23 bits and cannot overflow. */
static int rbits(Br *b, int need, uint32_t *out)
{
	while (b->cnt < need) {
		if (b->i >= b->n)
			return -1;
		b->acc |= (uint32_t)b->p[b->i++] << b->cnt;
		b->cnt += 8;
	}
	*out = b->acc & ((1u << need) - 1);
	b->acc >>= need;
	b->cnt -= need;
	return 0;
}

/* Canonical Huffman as counts-plus-sorted-symbols.  Decoding walks one bit at
 * a time instead of using a lookup table: ~15 lines, no table build. */
/* A Huffman table.  sym is 288 entries because that is the largest a
 * literal/length table gets; a distance table has at most 32 and the code
 * length table 19, so for those two the array is eight to fifteen times
 * bigger than what goes in it.  That is the fifth buffer in this file of
 * the shape the Makefile's overread target is about, and the only one no
 * realloc reaches: a read one past the last symbol stays inside the same
 * object, which is why the sanitizer has nothing to say about it.  ASan
 * does not see an over-read that never leaves the allocation, whether the
 * allocation is a doubled heap buffer, a static table or a fixed member
 * like this.
 *
 * ZIPC_HUF_EXACT gives the table its own allocation of exactly the symbols
 * in it, which is jsonc's answer to the same problem, and `make overread`
 * runs the planted read both ways. */
typedef struct {
	uint16_t count[16];
#ifdef ZIPC_HUF_EXACT
	uint16_t *sym;
#else
	uint16_t sym[288];
#endif
} Huf;

/* Returns <0 on over-subscription, 0 complete, >0 slack (incomplete tree). */
static int hbuild(Huf *h, const uint8_t *len, int n)
{
	memset(h->count, 0, sizeof h->count);
	for (int i = 0; i < n; i++)
		h->count[len[i]]++;
	if (h->count[0] == n)
		return 0;	/* empty tree: legal while never used */
	int left = 1;
	for (int l = 1; l < 16; l++) {
		left <<= 1;
		left -= h->count[l];
		if (left < 0)
			return -1;
	}
	uint16_t off[16];
	off[1] = 0;
	for (int l = 1; l < 15; l++)
		off[l + 1] = off[l] + h->count[l];
	int nsym = 0;
	for (int l = 1; l < 16; l++)
		nsym += h->count[l];
#ifdef ZIPC_HUF_EXACT
	free(h->sym);
	h->sym = xmalloc((nsym ? (size_t)nsym : 1) * sizeof *h->sym);
#endif
	for (int i = 0; i < n; i++)
		if (len[i])
			h->sym[off[len[i]]++] = (uint16_t)i;
#ifdef ZIPC_PLANT_HUFREAD
	/* The third planted read.  hdec() is the consumer and indexes sym by
	 * what it decoded, so this sits where the table is finished rather
	 * than inside the bit loop.
	 *
	 * Only for a table that does not fill the array, which is the whole
	 * point and was measured the other way round first: a literal/length
	 * table has all 288 symbols, so sym[288] is one past the end of the
	 * object and ASan reports a global-buffer-overflow on fixlit with the
	 * fixed array still in place.  The blind spot is the distance table's
	 * 32 and the code length table's 19, where sym[nsym] is hundreds of
	 * bytes inside the same array.  `make overread` requires the read to
	 * be invisible there and a heap-buffer-overflow under
	 * ZIPC_HUF_EXACT. */
	if (nsym && nsym < 288)
		plant_sink = (uint8_t)h->sym[nsym];
#endif
	return left;
}

static int hdec(Br *b, const Huf *h)
{
	int code = 0, first = 0, index = 0;
	for (int l = 1; l < 16; l++) {
		uint32_t bit;
		if (rbits(b, 1, &bit))
			return -1;
		code |= (int)bit;
		int c = h->count[l];
		if (code - first < c)
			return h->sym[index + (code - first)];
		index += c;
		first = (first + c) << 1;
		code <<= 1;
	}
	return -1;		/* no code matched in 15 bits: corrupt */
}

static Huf fixlit, fixdist;

static void fixinit(void)
{
	uint8_t l[288];
	for (int i = 0; i < 144; i++)
		l[i] = 8;
	for (int i = 144; i < 256; i++)
		l[i] = 9;
	for (int i = 256; i < 280; i++)
		l[i] = 7;
	for (int i = 280; i < 288; i++)
		l[i] = 8;
	hbuild(&fixlit, l, 288);
	/* 32 codes, not 30: RFC 1951 3.2.6 defines the unused 30 and 31 so that
	 * the tree is complete.  Dropping them would make it incomplete and
	 * change which bit patterns decode. */
	for (int i = 0; i < 32; i++)
		l[i] = 5;
	hbuild(&fixdist, l, 32);
}

/* Appends one raw DEFLATE stream to o.  Returns NULL on success, else why. */
static const char *inflate_raw(Br *b, Buf *o)
{
	uint32_t v, final, type;

	for (;;) {
		if (rbits(b, 1, &final) || rbits(b, 2, &type))
			return "truncated: block header";

		if (type == 3)
			return "invalid block type 3";

		if (type == 0) {
			b->acc = 0;	/* stored blocks resume at a byte boundary */
			b->cnt = 0;
			if (b->n - b->i < 4)
				return "truncated: stored header";
			unsigned len = b->p[b->i] | (unsigned)b->p[b->i + 1] << 8;
			unsigned nlen =
			    b->p[b->i + 2] | (unsigned)b->p[b->i + 3] << 8;
			b->i += 4;
			if ((len ^ 0xffffu) != nlen)
				return "stored block LEN/NLEN mismatch";
			if (b->n - b->i < len)
				return "truncated: stored data";
			bwrite(o, b->p + b->i, len);
			b->i += len;
		} else {
			Huf dynl = { 0 }, dynd = { 0 };
			const Huf *lt = &fixlit, *dt = &fixdist;

			if (type == 2) {
				uint32_t hlit, hdist, hclen;
				if (rbits(b, 5, &hlit) || rbits(b, 5, &hdist) ||
				    rbits(b, 4, &hclen))
					return "truncated: dynamic header";
				hlit += 257;
				hdist += 1;
				hclen += 4;

				uint8_t cl[19];
				memset(cl, 0, sizeof cl);
				for (uint32_t i = 0; i < hclen; i++) {
					if (rbits(b, 3, &v))
						return "truncated: code lengths";
					cl[clord[i]] = (uint8_t)v;
				}
				Huf clh = { 0 };
				if (hbuild(&clh, cl, 19) < 0)
					return "over-subscribed code-length tree";

				uint8_t lens[288 + 32];
				memset(lens, 0, sizeof lens);
				uint32_t i = 0;
				while (i < hlit + hdist) {
					int s = hdec(b, &clh);
					if (s < 0)
						return "bad code-length symbol";
					if (s < 16) {
						lens[i++] = (uint8_t)s;
						continue;
					}
					uint8_t val = 0;
					uint32_t rep;
					if (s == 16) {
						if (i == 0)
							return "repeat with no "
							    "previous length";
						val = lens[i - 1];
						if (rbits(b, 2, &rep))
							return "truncated: repeat";
						rep += 3;
					} else if (s == 17) {
						if (rbits(b, 3, &rep))
							return "truncated: repeat";
						rep += 3;
					} else {
						if (rbits(b, 7, &rep))
							return "truncated: repeat";
						rep += 11;
					}
					if (rep > hlit + hdist - i)
						return "code-length repeat "
						    "overruns the alphabet";
					while (rep--)
						lens[i++] = val;
				}
				if (!lens[256])
					return "no end-of-block code";
				if (hbuild(&dynl, lens, (int)hlit) < 0)
					return "over-subscribed literal/length tree";
				if (hbuild(&dynd, lens + hlit, (int)hdist) < 0)
					return "over-subscribed distance tree";
				lt = &dynl;
				dt = &dynd;
			}

			for (;;) {
				int s = hdec(b, lt);
				if (s < 0)
					return "bad literal/length code";
				if (s < 256) {
					bput(o, (unsigned)s);
					continue;
				}
				if (s == 256)
					break;
				s -= 257;
				if (s >= 29)
					return "invalid length code (286/287)";
				if (rbits(b, lext[s], &v))
					return "truncated: length extra bits";
				unsigned length = lbase[s] + v;

				int d = hdec(b, dt);
				if (d < 0)
					return "bad distance code";
				if (d >= 30)
					return "invalid distance code (30/31)";
				if (rbits(b, dext[d], &v))
					return "truncated: distance extra bits";
				size_t dist = dbase[d] + v;
				if (dist > o->n)
					return "distance reaches before output start";

				bneed(o, length);
				size_t from = o->n - dist;
				/* Byte at a time, deliberately: dist < length is
				 * the RLE case DEFLATE relies on, where source
				 * and destination overlap and both memcpy and
				 * memmove give the wrong answer. */
				for (unsigned k = 0; k < length; k++)
					o->p[o->n + k] = o->p[from + k];
				o->n += length;
			}
		}
		if (final)
			return NULL;
	}
}

/* ==================== end of the vendored decoder ====================== */

/* ======================= little-endian field reads ====================== */
/* Every one of these takes the buffer length and the offset, because every
 * offset in a ZIP file came out of the file itself.  There is no path in this
 * program that reads a field without first proving the field is inside the
 * archive. */
static size_t alen;		/* archive length, for the bounds checks below */
static const uint8_t *abuf;

static int have(uint64_t off, uint64_t n)
{
	return off <= alen && n <= (uint64_t)alen - off;
}

static unsigned r16(uint64_t o)
{
	return (unsigned)abuf[o] | (unsigned)abuf[o + 1] << 8;
}

static uint32_t r32(uint64_t o)
{
	return (uint32_t)abuf[o] | (uint32_t)abuf[o + 1] << 8 |
	    (uint32_t)abuf[o + 2] << 16 | (uint32_t)abuf[o + 3] << 24;
}

static uint64_t r64(uint64_t o)
{
	return (uint64_t)r32(o) | (uint64_t)r32(o + 4) << 32;
}

/* ============================== signatures ============================== */

#define SIG_LOCAL  0x04034b50u
#define SIG_CENT   0x02014b50u
#define SIG_EOCD   0x06054b50u
#define SIG_Z64EOC 0x06064b50u
#define SIG_Z64LOC 0x07064b50u
#define SIG_DD     0x08074b50u

/* =========================== reading the archive ======================== */

/* The whole archive is read into memory.  That is a design decision, not an
 * oversight: ZIP puts its index at the end, so a reader either seeks or
 * buffers, and buffering means every offset check in this file is a
 * comparison against one length instead of an lseek that might lie.  PLAN.md
 * lists streaming as a non-goal.
 *
 * shortcut: the ceiling is the archive having to fit in RAM.  mmap() with
 * MAP_PRIVATE would lift it without changing a single bounds check, since
 * everything below works from (abuf, alen); do that when a user turns up with
 * a 40 GB zip. */
static void slurp(const char *name)
{
	int fd = 0;
	if (name && strcmp(name, "-") != 0) {
		fd = open(name, O_RDONLY);
		if (fd < 0)
			bad("%s: %s", name, strerror(errno));
	}
	Buf b = { 0 };
	for (;;) {
		bneed(&b, 1u << 16);
		ssize_t k = read(fd, b.p + b.n, 1u << 16);
		if (k < 0)
			bad("read: %s", strerror(errno));
		if (!k)
			break;
		b.n += (size_t)k;
	}
	if (fd)
		close(fd);
	/* Shrink to exactly the archive length.  bneed() rounds the capacity
	 * up to the next power of two from 64 KiB, so without this the buffer
	 * runs tens of kilobytes past the end of the file and a read a few
	 * bytes beyond `alen` lands in memory the allocator owns.  ASan cannot
	 * see that, and the whole reason this program is built under ASan is
	 * the read just past a length taken from the archive: an off-by-two
	 * planted in the backwards scan was invisible to the sanitiser until
	 * this realloc existed. */
	uint8_t *q = realloc(b.p, b.n ? b.n : 1);
	if (!q)
		die("out of memory");
	abuf = q;
	alen = b.n;
}

/* Where the central directory is, and how many entries it holds. */
typedef struct {
	uint64_t cdoff, cdsize, nent;
	uint64_t eocd;		/* offset of the 22-byte EOCD record */
	unsigned commentlen;
	int zip64;		/* a Zip64 EOCD record was used */
} End;

/* Does a candidate EOCD at `o` point at something that looks like a central
 * directory?  Used to disambiguate a real EOCD from the signature appearing
 * by chance -- or on purpose -- inside the archive comment. */
static int cd_plausible(uint64_t o)
{
	uint64_t nent = r16(o + 10), size = r32(o + 12), off = r32(o + 16);

	/* Zip64 spells these as 0xFFFF/0xFFFFFFFF and puts the truth in its own
	 * record, so a saturated field is not evidence either way. */
	if (nent == 0xFFFFu || size == 0xFFFFFFFFu || off == 0xFFFFFFFFu)
		return 1;
	if (!have(off, size) || off + size > o)
		return 0;
	if (!nent)
		return size == 0;
	return size >= 46 && r32(off) == SIG_CENT;
}

/* APPNOTE 4.3.16: the EOCD is the last thing in the file apart from a comment
 * of up to 65535 bytes, so it is found by scanning backwards for its
 * signature.  Those four bytes can also appear inside the comment itself,
 * which sits *after* the record -- so a naive backwards scan finds the decoy
 * first.  Two filters make that unambiguous in practice: the comment length
 * field has to account for exactly the bytes that follow the record, and the
 * offset it gives has to land on a central directory header.
 *
 * shortcut: "in practice".  An attacker who controls the whole comment can
 * build a decoy that satisfies both and embeds a second, complete central
 * directory, and then the file genuinely has two readings and every extractor
 * picks one.  We pick the last one in the file, which is Info-ZIP's choice;
 * the test suite pins that agreement rather than claiming the ambiguity away. */
static void find_end(End *e)
{
	if (alen < 22)
		bad("too short to be a zip archive (%zu bytes)", alen);

	uint64_t lo = alen > 65557 ? alen - 65557 : 0;
	uint64_t found = UINT64_MAX, loose = UINT64_MAX;

	for (uint64_t o = alen - 22 + 1; o-- > lo;) {
		if (r32(o) != SIG_EOCD)
			continue;
		if ((uint64_t)r16(o + 20) != alen - o - 22)
			continue;	/* comment length does not reach the end */
		if (loose == UINT64_MAX)
			loose = o;
		if (cd_plausible(o)) {
			found = o;
			break;
		}
	}
	if (found == UINT64_MAX)
		found = loose;
	if (found == UINT64_MAX)
		bad("no end-of-central-directory record found");

	memset(e, 0, sizeof *e);
	e->eocd = found;
	e->commentlen = r16(found + 20);
	if (r16(found + 4) || r16(found + 6))
		bad("multi-disk archives are not supported (disk %u of %u)",
		    r16(found + 4), r16(found + 6));
	e->nent = r16(found + 10);
	e->cdsize = r32(found + 12);
	e->cdoff = r32(found + 16);

	/* Zip64: a 20-byte locator sits immediately before the EOCD and points
	 * back at the Zip64 EOCD record, whose fields are the real ones. */
	if (found >= 20 && r32(found - 20) == SIG_Z64LOC) {
		if (r32(found - 20 + 4))
			bad("multi-disk Zip64 archive is not supported");
		uint64_t z = r64(found - 20 + 8);
		if (!have(z, 56) || r32(z) != SIG_Z64EOC)
			bad("Zip64 locator points at 0x%llx, which is not a "
			    "Zip64 end-of-central-directory record",
			    (unsigned long long)z);
		e->zip64 = 1;
		e->nent = r64(z + 32);
		e->cdsize = r64(z + 40);
		e->cdoff = r64(z + 48);
	}

	if (!have(e->cdoff, e->cdsize))
		bad("central directory at 0x%llx + %llu bytes runs past the "
		    "end of a %zu-byte archive",
		    (unsigned long long)e->cdoff,
		    (unsigned long long)e->cdsize, alen);
	if (e->cdoff + e->cdsize > e->eocd)
		bad("central directory overlaps the end-of-central-directory record");
	/* 46 bytes is the shortest a central directory header can be, so an
	 * entry count the directory cannot possibly hold is a lie and the
	 * allocation it implies must not happen. */
	if (e->nent > e->cdsize / 46)
		bad("%llu central directory entries declared but only %llu "
		    "bytes of directory",
		    (unsigned long long)e->nent, (unsigned long long)e->cdsize);
}

/* ========================== the central directory ======================= */

/* One member, as the central directory describes it.  Every number used to
 * extract comes from here and nowhere else; see invariant 1 in PLAN.md. */
typedef struct {
	char *name;
	uint64_t usize, csize, localoff;
	uint32_t crc, extattr;
	unsigned method, flags, dostime, dosdate, madeby;
	int zip64;		/* a Zip64 extra field supplied one of the above */
	int isdir;
} Ent;

#define F_ENCRYPTED 0x0001u
#define F_DATADESC  0x0008u

/* ZIP's name field is length-counted, so a name may contain a NUL -- at which
 * point every C string in this program, and in every other extractor, means
 * something different from what the archive says.  "good\0/../escape" is the
 * attack: a checker that stops at the NUL sees a clean name and an opener
 * that does not sees the traversal.  Refuse the ambiguity. */
static int name_ok(const uint8_t *p, unsigned n)
{
	return !memchr(p, 0, n);
}

/* Walk an extra-field block: a sequence of (id:u16, size:u16, data).  Only
 * 0x0001, the Zip64 record, is interpreted.  Its fields are present only for
 * the 32-bit fields that were saturated, in the order uncompressed size,
 * compressed size, local header offset, disk number -- so the amount of data
 * is not fixed and a short field is not an error, it is the normal case. */
static void read_extra(Ent *t, uint64_t off, unsigned n,
		       int sat_u, int sat_c, int sat_o)
{
	while (n >= 4) {
		unsigned id = r16(off), sz = r16(off + 2);
		if (sz > n - 4u)
			break;	/* a field claiming more than the block holds */
		if (id == 0x0001) {
			uint64_t q = off + 4;
			unsigned left = sz;
			t->zip64 = 1;
			/* Info-ZIP and Python both write all of usize+csize in
			 * the local header even when only one was saturated,
			 * so "saturated" is a hint and "is there room" is the
			 * rule.  Taking only the saturated ones would misread
			 * every archive zip -9 produces over 4 GB. */
			if (sat_u && left >= 8) {
				t->usize = r64(q);
				q += 8;
				left -= 8;
			}
			if (sat_c && left >= 8) {
				t->csize = r64(q);
				q += 8;
				left -= 8;
			}
			if (sat_o && left >= 8) {
				t->localoff = r64(q);
				q += 8;
				left -= 8;
			}
		}
		off += 4 + sz;
		n -= 4 + sz;
	}
}

/* Parses the whole central directory.  Returns a malloc'd array of e->nent. */
static Ent *read_cd(const End *e)
{
	Ent *v = xmalloc((e->nent ? (size_t)e->nent : 1) * sizeof *v);
	uint64_t p = e->cdoff, end = e->cdoff + e->cdsize;

	for (uint64_t i = 0; i < e->nent; i++) {
		if (p + 46 > end)
			bad("central directory entry %llu starts past the end "
			    "of the directory", (unsigned long long)i);
		if (r32(p) != SIG_CENT)
			bad("central directory entry %llu has signature "
			    "0x%08x, expected 0x02014b50",
			    (unsigned long long)i, r32(p));
		Ent *t = &v[i];
		memset(t, 0, sizeof *t);
		t->madeby = r16(p + 4);
		t->flags = r16(p + 8);
		t->method = r16(p + 10);
		t->dostime = r16(p + 12);
		t->dosdate = r16(p + 14);
		t->crc = r32(p + 16);
		t->csize = r32(p + 20);
		t->usize = r32(p + 24);
		unsigned nl = r16(p + 28), el = r16(p + 30), cl = r16(p + 32);
		if (r16(p + 34))
			bad("member %llu lives on disk %u: multi-disk archives "
			    "are not supported",
			    (unsigned long long)i, r16(p + 34));
		t->extattr = r32(p + 38);
		t->localoff = r32(p + 42);

		if ((uint64_t)nl + el + cl > end - (p + 46))
			bad("central directory entry %llu: name, extra and "
			    "comment (%u+%u+%u) run past the end of the "
			    "directory", (unsigned long long)i, nl, el, cl);
		if (!nl)
			bad("central directory entry %llu has an empty name",
			    (unsigned long long)i);
		if (!name_ok(abuf + p + 46, nl))
			bad("central directory entry %llu has a NUL in its "
			    "name", (unsigned long long)i);
		t->name = xmalloc(nl + 1);
		memcpy(t->name, abuf + p + 46, nl);
		t->name[nl] = '\0';
		t->isdir = t->name[nl - 1] == '/';

		read_extra(t, p + 46 + nl, el, t->usize == 0xFFFFFFFFu,
			   t->csize == 0xFFFFFFFFu,
			   t->localoff == 0xFFFFFFFFu);
		p += 46 + nl + el + cl;
	}
	return v;
}

/* Invariant 3 in PLAN.md, first half: a header that lies about how big a
 * member is must not be able to make us allocate what it says before anything
 * has been decompressed.  These are checked against the DECLARED sizes in the
 * central directory, over the whole directory, with the archive still only on
 * disk.  The output limit handed to the decompressor is the other half, and
 * it catches the opposite case, a small declared size and a large stream.
 *
 * Only on -T (and later -x): -t decompresses nothing, and refusing to LIST a
 * hostile archive helps nobody.
 *
 * The third cap is the expansion ratio, and it needs the size floor beside
 * it to be worth anything.  Measured over this suite's own fixtures: 64 MiB
 * of zeros deflates 1029:1 at level 6 but only 229:1 at level 1, while an
 * honest 162 KB of repeating text goes 376:1 and the corpus's honest 1 MB
 * one goes 287:1.  So the ratio alone cannot separate a bomb from real data
 * -- the bomb's worst case is below two honest files' -- and what does
 * separate them is that a bomb is big as well as compressible.  Below the
 * floor the ratio is not applied at all.
 *
 * Both numbers come from the central directory, which the attacker wrote.
 * Declaring a csize larger than the stream to dilute the ratio costs real
 * archive bytes and then fails as trailing bytes after the end of the
 * DEFLATE stream, which is the point of a ratio cap: it makes the lie
 * expensive rather than impossible.
 *
 * shortcut: the numbers are fixed, not a flag.  A tool that cannot be told
 * to extract a 2 GiB member is a worse tool, and an honest 10 MB file that
 * compresses 100:1 is refused here on no authority but ours; the upgrade is
 * -M/-L/-R options with these as defaults. */
#define MEMBER_CAP ((uint64_t)1 << 30)		/* 1 GiB in one member */
#define TOTAL_CAP  ((uint64_t)2 << 30)		/* 2 GiB over the archive */
#define RATIO_FLOOR ((uint64_t)8 << 20)		/* below this, no ratio check */
#define RATIO_CAP   50				/* usize:csize, over the floor */

static void check_caps(const End *e, const Ent *v)
{
	uint64_t total = 0;
	for (uint64_t k = 0; k < e->nent; k++) {
		if (v[k].usize > MEMBER_CAP) {
			warn_("REFUSING %s: declares %llu bytes, over the "
			      "%llu-byte per-member cap (zip bomb?)",
			      v[k].name, (unsigned long long)v[k].usize,
			      (unsigned long long)MEMBER_CAP);
			exit(1);
		}
		total += v[k].usize;
		if (total > TOTAL_CAP) {
			warn_("REFUSING: the archive declares at least %llu "
			      "bytes of members, over the %llu-byte cap "
			      "(zip bomb?)", (unsigned long long)total,
			      (unsigned long long)TOTAL_CAP);
			exit(1);
		}
	}
	/* The ratio is a second pass so that an archive which is over a
	 * declared-size cap is reported against that cap.  Twenty members
	 * declaring 200 MiB out of sixteen bytes each are over the whole-
	 * archive cap AND over the ratio, and the first is the more
	 * informative refusal: it is about what the archive claims, which was
	 * read before anything was decompressed. */
	for (uint64_t k = 0; k < e->nent; k++) {
		uint64_t cs = v[k].csize ? v[k].csize : 1;
		if (v[k].usize > RATIO_FLOOR && v[k].usize / cs > RATIO_CAP) {
			warn_("REFUSING %s: %llu bytes out of %llu expands "
			      "%llu:1, over the %d:1 cap for a member above "
			      "%llu bytes (zip bomb?)", v[k].name,
			      (unsigned long long)v[k].usize,
			      (unsigned long long)v[k].csize,
			      (unsigned long long)(v[k].usize / cs),
			      RATIO_CAP, (unsigned long long)RATIO_FLOOR);
			exit(1);
		}
	}
}

/* MS-DOS date and time, as used by every ZIP since 1989.  Two-second
 * granularity, no time zone -- the fields are local time, which is why unzip
 * and zipc have to agree on localtime() and not on gmtime(). */
static void dos_fmt(unsigned date, unsigned time_, char out[20])
{
	snprintf(out, 20, "%04u-%02u-%02u %02u:%02u:%02u",
		 1980 + ((date >> 9) & 0x7f), (date >> 5) & 0x0f, date & 0x1f,
		 (time_ >> 11) & 0x1f, (time_ >> 5) & 0x3f, (time_ & 0x1f) * 2);
}

static const char *method_name(unsigned m)
{
	switch (m) {
	case 0:
		return "stor";
	case 8:
		return "defl";
	default:
		return "????";
	}
}

static void list(const End *e, const Ent *v, int verbose)
{
	if (verbose >= 2) {
		/* Machine-readable, to be diffed against t/oracle.py's `info`
		 * and against zipinfo -v.  A human format that nobody compares
		 * against an oracle is decoration. */
		for (uint64_t i = 0; i < e->nent; i++)
			printf("%s\t%u\t%u\t%llu\t%llu\t%llu\n", v[i].name,
			       v[i].method, v[i].crc,
			       (unsigned long long)v[i].csize,
			       (unsigned long long)v[i].usize,
			       (unsigned long long)v[i].localoff);
		return;
	}
	if (!verbose) {
		for (uint64_t i = 0; i < e->nent; i++)
			printf("%s\n", v[i].name);
		return;
	}

	printf("end-of-central-directory at 0x%llx: %llu entries, directory at "
	       "0x%llx + %llu bytes, comment %u bytes%s\n",
	       (unsigned long long)e->eocd, (unsigned long long)e->nent,
	       (unsigned long long)e->cdoff, (unsigned long long)e->cdsize,
	       e->commentlen, e->zip64 ? ", Zip64" : "");
	printf("meth      csize      usize  ratio  crc32     "
	       "date       time      offset  name\n");
	uint64_t tc = 0, tu = 0;
	for (uint64_t i = 0; i < e->nent; i++) {
		char when[20];
		dos_fmt(v[i].dosdate, v[i].dostime, when);
		long ratio = v[i].usize ?
		    100 - (long)((v[i].csize * 100) / v[i].usize) : 0;
		printf("%s %10llu %10llu %5ld%%  %08x  %s  0x%-8llx %s%s\n",
		       method_name(v[i].method),
		       (unsigned long long)v[i].csize,
		       (unsigned long long)v[i].usize, ratio, v[i].crc, when,
		       (unsigned long long)v[i].localoff, v[i].name,
		       v[i].zip64 ? "  [zip64]" : "");
		tc += v[i].csize;
		tu += v[i].usize;
	}
	printf("%llu members, %llu bytes compressed, %llu uncompressed\n",
	       (unsigned long long)e->nent, (unsigned long long)tc,
	       (unsigned long long)tu);
}

/* =========================== local file headers ========================= */

/* Finds a member's compressed data and checks the local file header against
 * the central directory.
 *
 * The check is the whole point of reading the local header at all.  Nothing
 * in it is believed: the sizes, CRC and method used to extract all come from
 * the central directory.  An extractor that believes the local header can be
 * handed an archive whose listing shows one thing and whose extraction
 * produces another, which is how a scanner and a user end up disagreeing
 * about what is inside a file.
 *
 * Returns the offset of the compressed data, or UINT64_MAX if the member must
 * be skipped (failures has been incremented and a line printed).  A structural
 * impossibility -- a header outside the archive, a bad signature -- is exit 2
 * instead, because it means the file is not a readable archive rather than
 * that one member is bad.
 */
static uint64_t member_data(const Ent *t)
{
	if (!have(t->localoff, 30))
		bad("%s: local header at 0x%llx is outside the archive",
		    t->name, (unsigned long long)t->localoff);
	if (r32(t->localoff) != SIG_LOCAL)
		bad("%s: local header at 0x%llx has signature 0x%08x, expected "
		    "0x04034b50", t->name, (unsigned long long)t->localoff,
		    r32(t->localoff));

	unsigned lflags = r16(t->localoff + 6), lmethod = r16(t->localoff + 8);
	uint32_t lcrc = r32(t->localoff + 14);
	unsigned nl = r16(t->localoff + 26), el = r16(t->localoff + 28);
	if (!have(t->localoff + 30, (uint64_t)nl + el))
		bad("%s: local header name and extra field run past the end of "
		    "the archive", t->name);

	/* The name is stored twice.  They have to be the same name, or the
	 * listing and the extraction are describing different members. */
	if (nl != strlen(t->name) ||
	    memcmp(abuf + t->localoff + 30, t->name, nl) != 0) {
		refuse(t->name, "local header names a different member");
		return UINT64_MAX;
	}

	Ent loc = { 0 };
	loc.csize = r32(t->localoff + 18);
	loc.usize = r32(t->localoff + 22);
	read_extra(&loc, t->localoff + 30 + nl, el,
		   loc.usize == 0xFFFFFFFFu, loc.csize == 0xFFFFFFFFu, 0);

	if (lmethod != t->method) {
		refuse(t->name, "local header and central directory disagree "
		       "about the compression method");
		return UINT64_MAX;
	}
	if ((lflags & F_DATADESC) != (t->flags & F_DATADESC)) {
		refuse(t->name, "local header and central directory disagree "
		       "about the data-descriptor flag");
		return UINT64_MAX;
	}
	/* With bit 3 set the local sizes and CRC are legitimately zero: the
	 * real values follow the data.  Without it, they must agree. */
	if (!(t->flags & F_DATADESC) &&
	    (loc.csize != t->csize || loc.usize != t->usize || lcrc != t->crc)) {
		warn_("%s: local header says crc %08x csize %llu "
		      "usize %llu, central directory says crc %08x csize %llu "
		      "usize %llu -- using the central directory",
		      t->name, lcrc, (unsigned long long)loc.csize,
		      (unsigned long long)loc.usize, t->crc,
		      (unsigned long long)t->csize,
		      (unsigned long long)t->usize);
		failures++;
		return UINT64_MAX;
	}

	uint64_t off = t->localoff + 30 + nl + el;
	if (!have(off, t->csize))
		bad("%s: %llu compressed bytes at 0x%llx run past the end of a "
		    "%zu-byte archive", t->name, (unsigned long long)t->csize,
		    (unsigned long long)off, alen);
	return off;
}

/* ============================= decompression ============================ */

/* Produces a member's uncompressed bytes in *o.  Returns NULL on success,
 * else why not; the caller decides whether that is fatal.
 *
 * `o->limit` is set from the central directory's declared size before a
 * single byte is produced, so a stream that decompresses to more than its own
 * header claims stops immediately instead of filling memory.  A STORE member
 * cannot lie that way -- its two sizes have to be equal, which is checked --
 * so the limit matters only for DEFLATE. */
static const char *member_bytes(const Ent *t, uint64_t data, Buf *o)
{
	o->n = 0;
	o->limit = (size_t)t->usize;

	if (t->flags & F_ENCRYPTED)
		return "encrypted members are not supported";

	switch (t->method) {
	case 0:
		/* STORE: the two sizes are the same number written twice, and
		 * an archive where they differ is telling us something is
		 * wrong before we have copied anything. */
		if (t->csize != t->usize)
			return "stored member has different compressed and "
			    "uncompressed sizes";
		bwrite(o, abuf + data, (size_t)t->csize);
		break;
	case 8: {
		/* The DEFLATE stream is exactly csize bytes.  Handing
		 * inflate_raw a window that stops at the member's own end is
		 * what keeps a stream with no final block from reading into
		 * the next member -- or into the central directory. */
		Br b = { abuf + data, (size_t)t->csize, 0, 0, 0 };
		const char *why = inflate_raw(&b, o);
		if (why)
			return why;
		/* Trailing bytes inside the member's own compressed extent
		 * mean the sizes and the stream disagree.  Allowed up to the
		 * byte the bit reader was mid-way through, because DEFLATE
		 * ends on a bit boundary and the last byte is normally
		 * part-used. */
		if (b.i + (b.cnt / 8) < b.n)
			return "trailing bytes after the end of the DEFLATE "
			    "stream";
		break;
	}
	default:
		return "unsupported compression method";
	}
	/* Everything downstream of here reads o->n bytes out of o->p: the
	 * CRC-32 check, -Tv's length, and -x's write when it exists.  The
	 * buffer ends where the data does so that a read past o->n is a read
	 * past the allocation. */
	btrim(o);
	return NULL;
}

/* ============================= extraction =============================== */

/* The destination is held open as a directory fd and every component of a
 * member name is opened relative to it with O_NOFOLLOW, so a symlink already
 * sitting in the destination cannot be walked through.  That is the whole of
 * the resolver: there is no path string to canonicalise, and no window
 * between deciding a component is safe and opening it, because the kernel
 * refuses to traverse the link rather than zipc inspecting the component and
 * then naming it again in an open().  A lexical check plus an lstat per
 * component answers the same question about the tree as it was a moment ago.
 *
 * Every name that reaches here has been through unsafe_name, so none is
 * absolute, none has a ".." component and none carries a drive letter. What
 * is left is the half no name can decide, and the last open piece of
 * invariant 2. */
static int destfd = -1;

/* Create the component if it is missing, then open it without following a
 * link.  A component that exists as a symlink fails here: the mkdirat says
 * EEXIST and the openat refuses to traverse it.  Same for one that exists as
 * a file.
 *
 * Both of those arrive as ENOTDIR on Linux, and only ENOTDIR: O_DIRECTORY is
 * checked before O_NOFOLLOW, so a symlink does not come back as ELOOP here
 * even though POSIX specifies ELOOP for O_NOFOLLOW on a symlink and FreeBSD
 * and macOS return it.  Measured: with the ELOOP arm deleted the suite was
 * still green, 538 passed of 538 at that commit, and with ENOTDIR deleted 8
 * assertions go red.
 * The arm stays for the kernels that follow the standard; what is not true
 * is that anything here tests it. */
static int descend(int dfd, const char *comp, const char *name)
{
	if (mkdirat(dfd, comp, 0777) < 0 && errno != EEXIST) {
		warn_("%s: %s: %s", name, comp, strerror(errno));
		failures++;
		return -1;
	}
	int fd = openat(dfd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
	if (fd < 0) {
		if (errno == ELOOP || errno == ENOTDIR)
			refuse(name, "a symlink or a file is already in the "
			       "destination where a directory has to be");
		else {
			warn_("%s: %s: %s", name, comp, strerror(errno));
			failures++;
		}
	}
	return fd;
}

static int write_all(int fd, const uint8_t *p, size_t n)
{
	while (n) {
		ssize_t w = write(fd, p, n);
		if (w < 0) {
			if (errno == EINTR)
				continue;
			return 0;
		}
		p += w;
		n -= (size_t)w;
	}
	return 1;
}

/* Writes one member under the destination.  o holds its decompressed bytes,
 * already CRC-checked by the caller; a directory member has none. */
static void extract_one(const Ent *t, const Buf *o)
{
	char *buf = xmalloc(strlen(t->name) + 1);
	strcpy(buf, t->name);
	size_t n = strlen(buf);
	while (n && buf[n - 1] == '/')
		buf[--n] = '\0';
	if (!n) {		/* a name of nothing but slashes */
		refuse(t->name, "an absolute path");
		free(buf);
		return;
	}

	int dfd = dup(destfd);
	char *leaf = buf;
	for (;;) {
		char *sl = strchr(leaf, '/');
		if (!sl && !t->isdir)
			break;		/* leaf is the file to create */
		if (sl)
			*sl = '\0';
		int nfd = descend(dfd, leaf, t->name);
		close(dfd);
		dfd = nfd;
		if (nfd < 0)
			break;
		if (!sl) {
			leaf = NULL;	/* a directory member: done */
			break;
		}
		leaf = sl + 1;
	}

	/* A directory member carries its own mode, and that is applied here
	 * rather than at mkdirat time because the mode may be one that stops
	 * zipc writing inside it: 0500 is a legal directory mode and members
	 * under it have to be created first.  main() calls this for every
	 * directory member after every file has been written, which is also
	 * how unzip defers directory permissions.
	 *
	 * The rule itself was in extract_one for files only for one commit,
	 * and the assertion that checked it listed `find -type f`, so it
	 * agreed about every row it had. unzip restores 0700 on a directory
	 * member where zipc left 0755. Same shape as httpd asserting nine of
	 * fifteen MIME rows. */
	if (dfd >= 0 && !leaf && (t->madeby >> 8) == 3 &&
	    ((t->extattr >> 16) & 0777) &&
	    fchmod(dfd, (t->extattr >> 16) & 0777) < 0) {
		warn_("%s: %s", t->name, strerror(errno));
		failures++;
	}

	if (dfd >= 0 && leaf) {
		/* Non-goal: ownership, and any permission bit outside the
		 * 0777 set.  The mode is honoured only for a Unix-made entry,
		 * for the same reason ent_islink() is gated on the host byte:
		 * elsewhere those sixteen bits are DOS attributes and 0x20
		 * would become 0040. */
		unsigned perm = 0666;
		if ((t->madeby >> 8) == 3 && ((t->extattr >> 16) & 0777))
			perm = (t->extattr >> 16) & 0777;
		/* O_EXCL, not truncate: whatever is already there under this
		 * name is not something this archive said anything about, and
		 * it may be a symlink out of the destination.
		 *
		 * O_NOFOLLOW as well, which this comment used to say meant
		 * the refusal does not depend on O_EXCL alone.  Measured, it
		 * does: POSIX has O_CREAT|O_EXCL fail with EEXIST when the
		 * name is a symlink, so the ELOOP arm below cannot be reached
		 * and dropping O_NOFOLLOW left the suite green, 538 of 538 at
		 * that commit.
		 * Dropping EEXIST instead fails 3.  Two flags where one would
		 * do is worth keeping; a comment claiming a measurement
		 * nobody made is not. */
		int fd = openat(dfd, leaf,
				O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, perm);
		if (fd < 0 && (errno == EEXIST || errno == ELOOP))
			refuse(t->name, "something is already in the "
			       "destination under that name");
		else if (fd < 0) {
			warn_("%s: %s", t->name, strerror(errno));
			failures++;
		} else {
			if (!write_all(fd, o->p, o->n))
				die("write failed");
			if (close(fd) < 0)
				die("write failed");
		}
	}
	if (dfd >= 0)
		close(dfd);
	free(buf);
}

/* ============================== writing ================================= */

/* The write side builds the whole archive in memory and writes it once, for
 * the same reason the read side reads it all in: the central directory is at
 * the end, so the offsets in it are not known until the data is placed.  A
 * streaming writer would have to seek back, and PLAN.md lists streaming as a
 * non-goal rather than pretending.
 *
 * Both methods are written: STORE under `-0`, and otherwise one fixed-
 * Huffman DEFLATE block per member with a fallback to STORE when that came
 * out no smaller.
 */
static Buf arc;			/* local headers and member data, in order */
static Buf cdir;		/* central directory, same order */
static uint64_t nwrit;
static int storing;		/* -0: store every member, do not deflate */
/* -D: the sizes and the CRC go in a descriptor after the member's data and
 * the local header carries zeros, which is general-purpose bit 3.  That is
 * what a writer streaming to a pipe has to do, since it cannot know either
 * size until the data is behind it, and this writer buffers the whole
 * archive and so has no need of it.  It is here because the format allows
 * it and every reader has to cope: writing one is the only way to check
 * that an archive of ours in that shape is read back correctly by somebody
 * else.  zip 3.0 will not produce one for a file, so without -D the only
 * fixture is zipfile's non-seekable path. */
static int ddesc;

/* -Z: write every member and the end record in the Zip64 shape whatever the
 * sizes are.  The format allows it (APPNOTE 4.4.1.4 makes the 4.5 version
 * the condition, not the size), and it is the only way to reach the path
 * without a 4 GB file: the read side's Zip64 cases are all forged or come
 * from zipfile's force_zip64, and an archive of ours in that shape is what
 * lets somebody else's reader grade it. */
static int forcez;

/* A size or a count that genuinely needs Zip64 is still refused up front,
 * before a byte is written, since nothing leaves memory until the archive is
 * complete.  -Z does not lift this: it writes the 64-bit fields, so the
 * format could carry a 5 GB member or a 100,000-member archive, but nothing
 * here can hold a fixture that size and an untested path writing a 64-bit
 * length is worse than a refusal.  The alternative to refusing is a
 * truncated size field and an archive that silently decodes to the wrong
 * length. */
static void nozip64(int over, const char *what)
{
	if (!over)
		return;
	warn_("%s needs Zip64, and -Z writes the fields without lifting this "
	      "cap (PLAN item 14)", what);
	exit(3);
}

/* MS-DOS date and time: year counted from 1980 in 7 bits, seconds in 5 bits
 * so the resolution is two seconds.  Both ends of the range have to be
 * clamped rather than wrapped: a 1970 mtime would otherwise encode as 2060,
 * and the field has no way to say "out of range". */
static void dos_from(time_t when, unsigned *date, unsigned *time_)
{
	struct tm tm;
	if (!localtime_r(&when, &tm) || tm.tm_year < 80) {
		*date = (1u << 5) | 1u;	/* 1980-01-01 */
		*time_ = 0;
		return;
	}
	if (tm.tm_year > 207) {
		*date = (127u << 9) | (12u << 5) | 31u;	/* 2107-12-31 */
		*time_ = (23u << 11) | (59u << 5) | 29u;
		return;
	}
	*date = (unsigned)(tm.tm_year - 80) << 9 |
	    (unsigned)(tm.tm_mon + 1) << 5 | (unsigned)tm.tm_mday;
	*time_ = (unsigned)tm.tm_hour << 11 | (unsigned)tm.tm_min << 5 |
	    (unsigned)tm.tm_sec / 2;
}

/* General-purpose bit 11 says the name is UTF-8.  PLAN.md's non-goal is about
 * reading -- names come back as the bytes they were stored as -- but on the
 * write side the flag is not optional: without it Python's zipfile decodes
 * the name as cp437, so the two bytes of "n\xc3\xb6.txt" come back out as
 * two separate characters and the file lands under a different name,
 * so the round trip produces a different tree.  Info-ZIP's zip sets it the
 * same way.  A name that is not valid UTF-8 is left unflagged and stays a
 * byte string.
 *
 * shortcut: overlong forms and the 0xc0/0xc1/0xf5.. leads are rejected, but
 * surrogate halves (ED A0..BF) are not, so a name containing one would be
 * flagged UTF-8 and Python would refuse to decode it.  No filesystem this
 * runs on produces such a name; tighten it if one does. */
static int utf8_name(const char *s)
{
	const uint8_t *p = (const uint8_t *)s;
	int high = 0;

	while (*p) {
		unsigned c = *p++;
		if (c < 0x80)
			continue;
		high = 1;
		int cont = c >= 0xf0 ? 3 : c >= 0xe0 ? 2 : c >= 0xc2 ? 1 : -1;
		if (cont < 0 || c > 0xf4)
			return 0;
		while (cont--)
			if ((*p++ & 0xc0) != 0x80)
				return 0;
	}
	return high;
}

/* Invariant 2 in PLAN.md says no member can ever be written outside the
 * destination on extract.  Both sides use this: -c will not produce such an
 * archive, and -T will not test one.  Refusal, not silent stripping --
 * `zip` strips the leading slash and warns, and `unzip` extracts `../escape`
 * as `escape`, which leaves the caller with files whose names are not the
 * ones in the listing they were shown.
 *
 * Backslash and the drive letter are here because the rule is about every
 * extractor, not only this one.  `..\..\escape` is one legal filename on
 * Unix and three components climbing out of the destination on Windows, and
 * an archive is a file that gets carried between the two.  A backslash that
 * does not escape (`weird\name.txt`) is accepted, which is what stops the
 * rule degenerating into "refuse every backslash"; t/oracle.py's
 * craft_backslash_ok is that case.
 *
 * Not here: a symlink member, which is the other half of invariant 2 and
 * cannot be judged by a name at all.  -c refuses one by its st_mode.  On
 * read it belongs with -x, which does not exist yet, and PLAN.md says so
 * rather than this comment implying the set is complete. */
/* The other half of invariant 2, and the half no name rule can reach: a
 * symlink member.  Its target is the member's data, so `out -> ..` followed
 * by a member called `out/escape` writes outside the destination under two
 * names that are both perfectly safe.  PLAN.md's non-goals refuse a symlink
 * member outright rather than analyse its target, which removes the class
 * instead of the instance, and -c already refuses one by its st_mode.
 *
 * The host byte is what makes this a rule and not a guess.  The top 16 bits
 * of external_attr are a st_mode only when version_made_by says the archive
 * was made on Unix; under any other host they are that host's attribute
 * word, where 0xA1FF means nothing in particular.  Refusing on the bits
 * alone would refuse an archive for a coincidence, and unzip does not: it
 * honours the mode only for a Unix-made entry too.  t/oracle.py's
 * symlink-dos is that case and the suite requires it to be accepted.
 *
 * `unzip -t` accepts all three of these archives, because testing a member
 * never follows its target.  That divergence is asserted rather than
 * skipped: -T is what -x will be built on, and a symlink member that only
 * becomes a refusal once the resolver exists is a refusal nothing can test
 * today. */
static int ent_islink(const Ent *t)
{
	return (t->madeby >> 8) == 3 && ((t->extattr >> 16) & 0xF000u) == 0xA000u;
}

static const char *unsafe_name(const char *n)
{
	if (!*n)
		return "empty name";
	if (*n == '/' || *n == '\\')
		return "an absolute path";
	if (((*n >= 'A' && *n <= 'Z') || (*n >= 'a' && *n <= 'z')) &&
	    n[1] == ':')
		return "a drive letter";
	for (const char *p = n; p;) {
		if (p[0] == '.' && p[1] == '.' &&
		    (p[2] == '/' || p[2] == '\\' || !p[2]))
			return "a \"..\" component";
		size_t k = strcspn(p, "/\\");
		p = p[k] ? p + k + 1 : NULL;
	}
	return NULL;
}

/* Reads a whole file into b.  Returns 0 and leaves the caller to skip the
 * member if it cannot be read: one unreadable file in a tree is exit 1 with
 * the member missing, not a dead run. */
static int read_whole(const char *path, Buf *b)
{
	int fd = open(path, O_RDONLY);
	if (fd < 0) {
		warn_("%s: %s (skipped)", path, strerror(errno));
		failures++;
		return 0;
	}
	b->n = 0;
	for (;;) {
		bneed(b, 65536);
		ssize_t r = read(fd, b->p + b->n, 65536);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			warn_("%s: %s (skipped)", path, strerror(errno));
			failures++;
			close(fd);
			return 0;
		}
		if (!r)
			break;
		b->n += (size_t)r;
	}
	close(fd);
	/* Sized to the file, for the same reason slurp() and member_bytes()
	 * are: the caller CRCs b->p over b->n bytes and copies the same
	 * extent into the archive, and bneed() left this at 64 KiB for a
	 * thirteen-byte file.  `make overread` plants a read at data.p[data.n]
	 * in emit() and measures both builds. */
	btrim(b);
	return 1;
}

/* ============================== deflating =============================== */

/* One fixed-Huffman block over the whole member, with greedy matches found
 * through a hash chain.  Fixed codes rather than dynamic ones: the block
 * header is then three bits and there is no code-length alphabet to write,
 * which is the smallest encoder that still compresses.  Dynamic blocks are
 * the rest of PLAN item 12 and are what the ratios below are short of.
 *
 * Every byte of this has to be read back by Info-ZIP, which is a stronger
 * check than anything on the read side: there the oracle and zipc are
 * arguing about bytes a third program wrote, and here unzip has to accept
 * bytes zipc invented.
 *
 * Deterministic by construction rather than by a flag.  gitobj's packfile
 * writer had to deal with git's delta search being threaded, so its fixtures
 * needed --threads=1 and its own search had to be made reproducible; there
 * is one thread here, the chain is walked in one order, the first longest
 * match wins, and the only state that outlives a member is reset below.  A
 * deflater whose output is not a function of its input alone cannot have
 * anything asserted about it. */
#define DWIN	32768		/* the window DEFLATE distances can reach */
#define DHBITS	15
#define DHSIZE	(1u << DHBITS)
#define DCHAIN	128		/* chain positions tried per input position */
#define DMIN	3		/* shortest match a length code can express */
#define DMAX	258		/* longest */

/* Indexed by a hash and by a masked position, so every slot is addressable
 * and neither is a buffer larger than its data: the Makefile's overread
 * target is about reads past what was written, and a hash table has no such
 * end to walk off. */
static int32_t dhead[DHSIZE];
static int32_t dprev[DWIN];

static unsigned dhash(const uint8_t *p)
{
	return (((unsigned)p[0] << 10) ^ ((unsigned)p[1] << 5) ^ p[2]) &
	    (DHSIZE - 1);
}

/* The bit writer.  DEFLATE packs everything LSB-first inside a byte, and the
 * accumulator holds at most 7 left-over bits plus a 13-bit field. */
typedef struct { Buf *o; uint32_t acc; int cnt; } Bw;

static void wbits(Bw *w, unsigned v, int n)
{
	w->acc |= (uint32_t)v << w->cnt;
	w->cnt += n;
	while (w->cnt >= 8) {
		bput(w->o, w->acc & 0xff);
		w->acc >>= 8;
		w->cnt -= 8;
	}
}

static void wflush(Bw *w)
{
	if (w->cnt)
		bput(w->o, w->acc & 0xff);
	w->acc = 0;
	w->cnt = 0;
}

/* A Huffman code travels most significant bit first, which is the opposite
 * of every other field in the format (RFC 1951 3.1.1).  Getting this the
 * wrong way round produces a stream that is self-consistent and that no
 * other decoder will read, which is exactly why the oracle is the check. */
static void wcode(Bw *w, unsigned code, int n)
{
	unsigned r = 0;
	for (int i = 0; i < n; i++)
		r |= ((code >> i) & 1u) << (n - 1 - i);
	wbits(w, r, n);
}

/* RFC 1951 3.2.2: canonical codes from a list of code lengths.  The fixed
 * code of 3.2.6 is exactly what this produces for the fixed lengths, so one
 * emitter serves both block types: 256..279 at 7 bits take 0..23, then
 * 0..143 and 280..287 at 8 bits start at 0x30, then 144..255 at 9 bits start
 * at 0x190, which is the RFC's table value for value. */
static void hcodes(const uint8_t *len, int n, uint16_t *code)
{
	uint16_t bl[16], next[16];

	memset(bl, 0, sizeof bl);
	for (int i = 0; i < n; i++)
		bl[len[i]]++;
	bl[0] = 0;
	unsigned c = 0;
	for (int l = 1; l < 16; l++) {
		c = (c + bl[l - 1]) << 1;
		next[l] = (uint16_t)c;
	}
	for (int i = 0; i < n; i++)
		code[i] = len[i] ? next[len[i]]++ : 0;
}

/* The fixed lengths of RFC 1951 3.2.6, in the form hcodes() takes. */
static void fixlens(uint8_t ll[288], uint8_t dl[30])
{
	for (int i = 0; i < 288; i++)
		ll[i] = i < 144 ? 8 : i < 256 ? 9 : i < 280 ? 7 : 8;
	for (int i = 0; i < 30; i++)
		dl[i] = 5;
}

/* The extra bits that follow code-length symbols 16, 17 and 18 (RFC 1951
 * 3.2.7).  The decoder reads these widths inline; the encoder needs them as
 * a table because it costs the sequence before writing it. */
static const uint8_t clext[19] =
    { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 3, 7 };

/* Code lengths for freq[0..n), zero for a symbol that never occurs and
 * nothing longer than limit.  Two-queue Huffman: the leaves in increasing
 * frequency and the internal nodes in the order they are built, which is
 * also increasing, so each step takes the smaller of two queue heads and no
 * heap is needed. */
static void hlens(const uint32_t *freq, int n, int limit, uint8_t *len)
{
	uint32_t f[286], nf[2 * 286];
	int idx[286], par[2 * 286];

	for (int i = 0; i < n; i++) {
		f[i] = freq[i];
		len[i] = 0;
	}
	for (;;) {
		int m = 0;

		for (int i = 0; i < n; i++)
			if (f[i])
				idx[m++] = i;
		if (!m)
			return;	/* nothing used: every length stays zero */
		if (m == 1) {
			/* One symbol cannot fill a tree, and an incomplete
			 * table is something a decoder may accept, pad or
			 * reject.  A second code of the same length makes it
			 * complete, which is what zlib's deflate does, so no
			 * reader has to be trusted on that point. */
			len[idx[0]] = 1;
			len[idx[0] ? 0 : 1] = 1;
			return;
		}
		/* Ascending by frequency, and equal frequencies keep their
		 * symbol order, so the tree is a function of the counts. */
		for (int i = 1; i < m; i++) {
			int v = idx[i], j = i - 1;

			while (j >= 0 && f[idx[j]] > f[v]) {
				idx[j + 1] = idx[j];
				j--;
			}
			idx[j + 1] = v;
		}
		for (int i = 0; i < m; i++) {
			nf[i] = f[idx[i]];
			par[i] = -1;
		}
		int li = 0, ii = m, nx = m;
		while ((m - li) + (nx - ii) > 1) {
			int pick[2] = { 0, 0 };

			for (int k = 0; k < 2; k++) {
				if (li < m && (ii >= nx || nf[li] <= nf[ii]))
					pick[k] = li++;
				else
					pick[k] = ii++;
			}
			nf[nx] = nf[pick[0]] + nf[pick[1]];
			par[pick[0]] = par[pick[1]] = nx;
			par[nx] = -1;
			nx++;
		}
		int over = 0;
		for (int i = 0; i < m; i++) {
			int d = 0;

			for (int p = par[i]; p >= 0; p = par[p])
				d++;
			len[idx[i]] = (uint8_t)d;
			if (d > limit)
				over = 1;
		}
		if (!over)
			return;
		/* Deeper than the field that carries it.  Halving every
		 * nonzero count keeps their order and flattens the
		 * distribution, and every count reaches 1 eventually, where
		 * the tree is balanced and at most nine deep over 286
		 * symbols, so this terminates. */
		for (int i = 0; i < n; i++)
			if (f[i])
				f[i] = (f[i] + 1) / 2;
	}
}

/* RFC 1951 3.2.7's run-length coding of the code lengths themselves: 16
 * repeats the previous length 3 to 6 times, 17 writes 3 to 10 zeros and 18
 * writes 11 to 138.  Fills rs with the symbols and rx with their extra
 * values, and returns how many there are. */
static int clrle(const uint8_t *cl, int total, uint8_t *rs, uint8_t *rx)
{
	int nr = 0, i = 0;

	while (i < total) {
		int v = cl[i], run = 1;

		while (i + run < total && cl[i + run] == v)
			run++;
		if (!v) {
			while (run >= 11) {
				int k = run > 138 ? 138 : run;

				rs[nr] = 18;
				rx[nr++] = (uint8_t)(k - 11);
				i += k;
				run -= k;
			}
			while (run >= 3) {
				int k = run > 10 ? 10 : run;

				rs[nr] = 17;
				rx[nr++] = (uint8_t)(k - 3);
				i += k;
				run -= k;
			}
		} else {
			rs[nr] = (uint8_t)v;
			rx[nr++] = 0;
			i++;
			run--;
			while (run >= 3) {
				int k = run > 6 ? 6 : run;

				rs[nr] = 16;
				rx[nr++] = (uint8_t)(k - 3);
				i += k;
				run -= k;
			}
		}
		while (run-- > 0) {
			rs[nr] = (uint8_t)v;
			rx[nr++] = 0;
			i++;
		}
	}
	return nr;
}

/* The largest code whose base is not above the value.  lbase[28] is 258 and
 * lbase[27] is 227 with five extra bits, so a length of 258 takes code 28
 * and 257 takes 27 with an extra of 30; the two overlap and the longer match
 * has to pick the shorter encoding. */
static int lcode(unsigned len)
{
	int c = 28;
	while (c && lbase[c] > len)
		c--;
	return c;
}

static int dcode(unsigned dist)
{
	int c = 29;
	while (c && dbase[c] > dist)
		c--;
	return c;
}

/* One token: a literal, where len is 0 and val the byte, or a match, where
 * len is 3..258 and val the distance.  The match pass fills these and the
 * emit pass codes them, because the code lengths of a dynamic block are a
 * function of the whole member's symbol counts and so cannot be known until
 * the last token has been found. */
typedef struct { uint16_t len, val; } Tok;

static Tok *dtok;
static size_t dtokcap;

/* Greedy matching: at each position the longest match the chain offers, no
 * lazy evaluation.  Returns how many tokens were written to dtok, and counts
 * the symbols on the way, since the dynamic code lengths need them. */
static size_t dmatch(const uint8_t *s, size_t n, uint32_t *lfreq,
		     uint32_t *dfreq)
{
	size_t nt = 0, i = 0;

	/* Reset, so that a member's stream is a function of that member and
	 * not of what was compressed before it in the same run.  dprev is
	 * not reset and does not need to be: a chain starts at dhead, which
	 * is empty here, so nothing written by an earlier member can be
	 * reached from this one. */
	for (unsigned k = 0; k < DHSIZE; k++)
		dhead[k] = -1;
	memset(lfreq, 0, 286 * sizeof *lfreq);
	memset(dfreq, 0, 30 * sizeof *dfreq);

	while (i < n) {
		unsigned best = 0;
		size_t at = 0;

		if (n - i >= DMIN) {
			unsigned h = dhash(s + i);
			unsigned max = n - i > DMAX ? DMAX : (unsigned)(n - i);
			int32_t m = dhead[h];
			for (int k = 0; k < DCHAIN && m >= 0; k++) {
				size_t d = i - (size_t)m;
				if (!d || d > DWIN)
					break;
				unsigned len = 0;
				while (len < max && s[(size_t)m + len] == s[i + len])
					len++;
				if (len > best) {
					best = len;
					at = (size_t)m;
					if (len == max)
						break;
				}
				/* The chain lives in a window-sized array, so
				 * a link can have been overwritten by a
				 * position DWIN further on.  Requiring it to
				 * decrease both ends the walk and keeps the
				 * output a function of the input: a stale
				 * link is still only ever a candidate, since
				 * the bytes are compared before it is used. */
				int32_t p = dprev[(size_t)m & (DWIN - 1)];
				if (p >= m)
					break;
				m = p;
			}
			dprev[i & (DWIN - 1)] = dhead[h];
			dhead[h] = (int32_t)i;
		}

		if (best >= DMIN) {
			unsigned d = (unsigned)(i - at);

			dtok[nt].len = (uint16_t)best;
			dtok[nt].val = (uint16_t)d;
			nt++;
			lfreq[257 + lcode(best)]++;
			dfreq[dcode(d)]++;
			/* The positions inside the match are inserted too, or
			 * a match starting one byte in is never found and a
			 * file of one repeated line compresses badly. */
			for (unsigned k = 1; k < best; k++) {
				if (i + k + DMIN > n)
					break;
				unsigned hh = dhash(s + i + k);
				dprev[(i + k) & (DWIN - 1)] = dhead[hh];
				dhead[hh] = (int32_t)(i + k);
			}
			i += best;
		} else {
			dtok[nt].len = 0;
			dtok[nt].val = s[i];
			nt++;
			lfreq[s[i]]++;
			i++;
		}
	}
	lfreq[256]++;		/* end of block */
	return nt;
}

/* Codes the tokens with the tables given.  The header is the caller's, since
 * a fixed block's is three bits and a dynamic block's is the code lengths. */
static void demit(Bw *w, size_t nt, const uint8_t *ll, const uint16_t *lc,
		  const uint8_t *dl, const uint16_t *dc)
{
	for (size_t k = 0; k < nt; k++) {
		unsigned v = dtok[k].val;

		if (!dtok[k].len) {
			wcode(w, lc[v], ll[v]);
			continue;
		}
		int l = lcode(dtok[k].len), d = dcode(v);
		wcode(w, lc[257 + l], ll[257 + l]);
		wbits(w, dtok[k].len - lbase[l], lext[l]);
		wcode(w, dc[d], dl[d]);
		wbits(w, v - dbase[d], dext[d]);
	}
	wcode(w, lc[256], ll[256]);
}

/* Appends one raw DEFLATE stream for s[0..n) to o. */
static void deflate_one(const uint8_t *s, size_t n, Buf *o)
{
	Bw w = { o, 0, 0 };
	uint32_t lfreq[286], dfreq[30];
	uint8_t ll[288], dl[30];
	uint16_t lc[288], dc[30];

	/* At most one token per input byte, so the worst case is exact and no
	 * doubling is involved.
	 * shortcut: that is four bytes per input byte held at once, on top of
	 * the member itself and its output, which is the ceiling here. A
	 * member compressing well leaves most of it unused, so the array is
	 * handed back at its length below for the reason btrim() gives. */
	if (dtokcap < n) {
		free(dtok);
		dtok = xmalloc(n * sizeof *dtok);
		dtokcap = n;
	}
	size_t nt = dmatch(s, n, lfreq, dfreq);
	if (nt) {
		Tok *q = realloc(dtok, nt * sizeof *dtok);
		if (!q)
			die("out of memory");
		dtok = q;
		dtokcap = nt;
	}

	fixlens(ll, dl);
	hcodes(ll, 288, lc);
	hcodes(dl, 30, dc);

	/* The dynamic block: code lengths from this member's own counts, the
	 * two length lists trimmed to their last used symbol, run-length
	 * coded, and that sequence coded again by a third Huffman code. */
	uint8_t qll[286], qdl[30], cll[19], cl[286 + 30];
	uint8_t rs[286 + 30], rx[286 + 30];
	uint16_t qlc[286], qdc[30], clc[19];

	hlens(lfreq, 286, 15, qll);
	hlens(dfreq, 30, 15, qdl);
	int hlit = 286, hdist = 30;
	while (hlit > 257 && !qll[hlit - 1])
		hlit--;
	while (hdist > 1 && !qdl[hdist - 1])
		hdist--;
	memcpy(cl, qll, (size_t)hlit);
	memcpy(cl + hlit, qdl, (size_t)hdist);
	int nr = clrle(cl, hlit + hdist, rs, rx);
	uint32_t clf[19];
	memset(clf, 0, sizeof clf);
	for (int i = 0; i < nr; i++)
		clf[rs[i]]++;
	hlens(clf, 19, 7, cll);
	hcodes(cll, 19, clc);
	hcodes(qll, 286, qlc);
	hcodes(qdl, 30, qdc);
	int hclen = 19;
	while (hclen > 4 && !cll[clord[hclen - 1]])
		hclen--;

	/* Which block type, by counting the bits each would take.  The extra
	 * bits a length or a distance carries are the same under both codes,
	 * as are the three bits of block header, so neither side includes
	 * them; what is left is the symbols against their code lengths, plus
	 * the dynamic block's table.  The final flush to a byte boundary is
	 * not counted either, so a pair within seven bits of each other can
	 * go to the longer one, which is a size question and not a
	 * correctness one. */
	uint64_t fixbits = 0, dynbits = 5 + 5 + 4 + 3 * (uint64_t)hclen;
	for (int i = 0; i < nr; i++)
		dynbits += cll[rs[i]] + clext[rs[i]];
	for (int i = 0; i < 286; i++) {
		fixbits += (uint64_t)lfreq[i] * ll[i];
		dynbits += (uint64_t)lfreq[i] * qll[i];
	}
	for (int i = 0; i < 30; i++) {
		fixbits += (uint64_t)dfreq[i] * dl[i];
		dynbits += (uint64_t)dfreq[i] * qdl[i];
	}

	wbits(&w, 1, 1);	/* BFINAL: one block for the whole member */
	if (dynbits < fixbits) {
		wbits(&w, 2, 2);	/* BTYPE 10: dynamic Huffman codes */
		wbits(&w, (unsigned)hlit - 257, 5);
		wbits(&w, (unsigned)hdist - 1, 5);
		wbits(&w, (unsigned)hclen - 4, 4);
		for (int i = 0; i < hclen; i++)
			wbits(&w, cll[clord[i]], 3);
		for (int i = 0; i < nr; i++) {
			wcode(&w, clc[rs[i]], cll[rs[i]]);
			if (clext[rs[i]])
				wbits(&w, rx[i], clext[rs[i]]);
		}
		demit(&w, nt, qll, qlc, qdl, qdc);
	} else {
		wbits(&w, 1, 2);	/* BTYPE 01: fixed Huffman codes */
		demit(&w, nt, ll, lc, dl, dc);
	}
	wflush(&w);
}

/* One member: the local file header, the data, and the central directory
 * record that will be appended after all of them.  The two records repeat
 * most of their fields, and they are written from the same local variables
 * here precisely so they cannot drift: a local header that disagrees with
 * the directory is the thing member_data() exists to catch on the read
 * side. */
static void emit(const char *path, const char *name, int isdir,
		 const struct stat *st)
{
	static Buf data;	/* reused: one member's bytes at a time */
	static Buf comp;	/* reused: that member's deflate stream */
	uint32_t crc = 0;

	data.n = 0;
	if (!isdir && !read_whole(path, &data))
		return;

	size_t nl = strlen(name);
	nozip64(data.n > 0xFFFFFFFFu, name);
	nozip64(arc.n > 0xFFFFFFFFu, "the archive");
	nozip64(nwrit >= 0xFFFFu, "this many members");
	if (nl > 0xFFFF)
		die("member name longer than 65535 bytes");
#ifdef ZIPC_PLANT_OVERREAD
	/* The write-side half of `make overread`: a read one byte past the
	 * file's bytes, where the CRC below and the copy into the archive
	 * read from. */
	if (data.n)
		plant_sink = data.p[data.n];
#endif
	if (!isdir)
		crc = crc32b(data.p, data.n);

	/* The per-member fallback the contract asks for.  A file that does
	 * not compress comes out of a deflater slightly larger than it went
	 * in, and storing it is then both smaller and faster to read; the
	 * decision is per member because an archive holds both kinds.  An
	 * empty member has nothing to deflate and the block header alone
	 * would be three bytes of nothing. */
	unsigned method = 0;
	const uint8_t *body = data.p;
	size_t blen = data.n;
	if (!isdir && !storing && data.n) {
		comp.n = 0;
		deflate_one(data.p, data.n, &comp);
		/* Sized to the stream, like the other buffers in this file:
		 * bneed() rounds the capacity up to 64 KiB and a read past
		 * the end of a 13-byte stream would be invisible. */
		btrim(&comp);
		if (comp.n < data.n) {
			method = 8;
			body = comp.p;
			blen = comp.n;
		}
	}

	unsigned dosdate, dostime;
	dos_from(st->st_mtime, &dosdate, &dostime);
	unsigned flags = utf8_name(name) ? 0x0800u : 0u;
	/* 2.0 is the version that introduced DEFLATE, and the field is per
	 * member rather than per archive.  Measured against zip -9 over the
	 * same tree: 10 on all 33 of its stored members and 20 on the 4 it
	 * deflated, and zip -0 writes 10 on everything.  The suite asserts
	 * that on zip's archives as well as on ours, since "every deflated
	 * member says 20" is also true of an archive holding none. */
	unsigned need = method == 8 ? 20 : 10;
	uint32_t sz = (uint32_t)data.n, csz = (uint32_t)blen;
	uint64_t off = arc.n;
	/* 4.5 is the version that introduced Zip64, and it replaces the 2.0
	 * or 1.0 above rather than sitting beside it: the field says the
	 * highest feature needed, and unzip reports 4.5 for every member of
	 * a Zip64 archive zip writes.  The saturated values below are what
	 * tell a reader to look in the extra field (APPNOTE 4.5.3). */
	if (forcez)
		need = 45;

	/* With bit 3 set the three fields below are zero in the local header
	 * and the real values follow the data.  A directory member has no
	 * data, so it gets no descriptor and no bit.  That is a choice rather
	 * than a requirement, and it was measured rather than assumed: with
	 * this line changed to flag directories too, unzip -t exits 0, unzip
	 * extracts the tree identically and zipfile's testzip() returns None,
	 * so an empty descriptor is read by both.  zip does not write one and
	 * there is nothing to stream, so neither does this. */
	int dd = ddesc && !isdir;
	bu32(&arc, SIG_LOCAL);
	bu16(&arc, need);
	bu16(&arc, dd ? flags | F_DATADESC : flags);
	bu16(&arc, method);
	bu16(&arc, dostime);
	bu16(&arc, dosdate);
	bu32(&arc, dd ? 0 : crc);
	bu32(&arc, dd ? 0 : forcez ? 0xFFFFFFFFu : csz);  /* csz == sz, STORE */
	bu32(&arc, dd ? 0 : forcez ? 0xFFFFFFFFu : sz);
	bu16(&arc, (unsigned)nl);
	/* The local header's copy of the 0x0001 field carries both sizes and
	 * neither the offset nor the disk: those two exist only in the
	 * directory entry, which is the one record that has an offset to
	 * saturate.  Both are present even when only one is saturated, which
	 * is what read_extra's "is there room" rule is written against. */
	bu16(&arc, forcez ? 20 : 0);
	bwrite(&arc, name, nl);
	if (forcez) {
		bu16(&arc, 0x0001);
		bu16(&arc, 16);
		/* Zeros with bit 3 set, matching the three zeros the 32-bit
		 * fields carry: the real sizes are behind the data, and a
		 * field claiming them here would be a second place for the
		 * local header to disagree with the directory. */
		bu64(&arc, dd ? 0 : data.n);
		bu64(&arc, dd ? 0 : blen);
	}
	bwrite(&arc, body, blen);
	if (dd) {
		/* The signature is optional in APPNOTE 4.3.9.3 and written
		 * here, because a reader looking for the descriptor in a
		 * stream has nothing else to find it by.
		 *
		 * Under -Z the two sizes are eight bytes each rather than
		 * four (APPNOTE 4.3.9.2), so the record is 24 bytes and not
		 * 16.  Nothing in the record says which form it is in: a
		 * reader has to have decided that from the entry being
		 * Zip64, which is why the local header's 0x0001 field above
		 * is written even though both its sizes are zero here. */
		bu32(&arc, SIG_DD);
		bu32(&arc, crc);
		if (forcez) {
			bu64(&arc, blen);
			bu64(&arc, data.n);
		} else {
			bu32(&arc, csz);
			bu32(&arc, sz);
		}
	}

	bu32(&cdir, SIG_CENT);
	/* Made by Unix (3) version 3.0, which is what tells unzip that the
	 * high 16 bits of the external attributes are a st_mode. */
	bu16(&cdir, 3 << 8 | 30);
	bu16(&cdir, need);
	/* The directory carries the real values and the flag, which is what
	 * invariant 1 then extracts from. */
	bu16(&cdir, dd ? flags | F_DATADESC : flags);
	bu16(&cdir, method);
	bu16(&cdir, dostime);
	bu16(&cdir, dosdate);
	bu32(&cdir, crc);
	bu32(&cdir, forcez ? 0xFFFFFFFFu : csz);
	bu32(&cdir, forcez ? 0xFFFFFFFFu : sz);
	bu16(&cdir, (unsigned)nl);
	bu16(&cdir, forcez ? 28 : 0);	/* extra */
	bu16(&cdir, 0);		/* comment */
	bu16(&cdir, 0);		/* disk number */
	bu16(&cdir, 0);		/* internal attributes */
	bu32(&cdir, (uint32_t)(st->st_mode & 0xFFFFu) << 16 |
	     (isdir ? 0x10u : 0u));
	bu32(&cdir, forcez ? 0xFFFFFFFFu : (uint32_t)off);
	bwrite(&cdir, name, nl);
	if (forcez) {
		/* Order is fixed by APPNOTE 4.5.3: uncompressed size,
		 * compressed size, local header offset, disk start.  The
		 * last is left out, which is what the field's own length is
		 * for, and the read side's third forge is the case where a
		 * field is one value short of what was saturated. */
		bu16(&cdir, 0x0001);
		bu16(&cdir, 24);
		bu64(&cdir, data.n);
		bu64(&cdir, blen);
		bu64(&cdir, off);
	}
	nwrit++;
}

static int byname(const void *a, const void *b)
{
	return strcmp(*(const char *const *)a, *(const char *const *)b);
}

/* Adds one path, recursing into directories in sorted order.  Sorted because
 * readdir order is the filesystem's business and an archive that comes out
 * different on two machines holding the same tree cannot be compared against
 * anything. */
static void add_path(const char *path, const char *name)
{
	const char *why = unsafe_name(name);
	if (why) {
		refuse(name, why);
		return;
	}

	struct stat st;
	if (lstat(path, &st) < 0) {
		warn_("%s: %s (skipped)", path, strerror(errno));
		failures++;
		return;
	}
	if (S_ISLNK(st.st_mode)) {
		/* PLAN.md refuses symlink members on extract.  Writing one
		 * and refusing to read it back would be a round trip this
		 * tool fails on its own output. */
		refuse(name, "a symbolic link");
		return;
	}
	if (!S_ISDIR(st.st_mode) && !S_ISREG(st.st_mode)) {
		refuse(name, "not a regular file or directory");
		return;
	}
	if (!S_ISDIR(st.st_mode)) {
		emit(path, name, 0, &st);
		return;
	}

	size_t nl = strlen(name);
	char *dname = xmalloc(nl + 2);
	memcpy(dname, name, nl);
	dname[nl] = '/';	/* the trailing slash *is* the directory bit */
	dname[nl + 1] = '\0';
	emit(path, dname, 1, &st);
	free(dname);

	DIR *d = opendir(path);
	if (!d) {
		warn_("%s: %s (contents skipped)", path, strerror(errno));
		failures++;
		return;
	}
	char **kid = NULL;
	size_t nk = 0, cap = 0;
	for (struct dirent *de; (de = readdir(d));) {
		if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, ".."))
			continue;
		if (nk == cap) {
			cap = cap ? cap * 2 : 16;
			char **q = realloc(kid, cap * sizeof *q);
			if (!q)
				die("out of memory");
			kid = q;
		}
		kid[nk] = xmalloc(strlen(de->d_name) + 1);
		strcpy(kid[nk++], de->d_name);
	}
	closedir(d);
	/* An empty directory leaves kid NULL, and qsort(NULL, 0, ...) is
	 * undefined even though it sorts nothing -- the same trap bwrite()
	 * documents for memcpy.  UBSan caught this one, on the empty
	 * directory in oracle.py's round-trip tree; the -O2 build sorted it
	 * without complaint. */
	if (nk)
		qsort(kid, nk, sizeof *kid, byname);
	for (size_t i = 0; i < nk; i++) {
		size_t pl = strlen(path), kl = strlen(kid[i]);
		char *p2 = xmalloc(pl + kl + 2), *n2 = xmalloc(nl + kl + 2);
		sprintf(p2, "%s/%s", path, kid[i]);
		sprintf(n2, "%s/%s", name, kid[i]);
		add_path(p2, n2);
		free(p2);
		free(n2);
		free(kid[i]);
	}
	free(kid);
}

/* The end of the archive: the central directory, then the EOCD record. */
static void finish(const char *name)
{
	uint64_t cdoff = arc.n, cdsize = cdir.n;

	nozip64(cdoff > 0xFFFFFFFFu, "the archive");
	bwrite(&arc, cdir.p, cdir.n);

	/* With -Z the 32-bit end record is still written, saturated, and the
	 * real numbers go in the Zip64 record ahead of it with a locator
	 * between them.  A reader that knows nothing of Zip64 then sees an
	 * archive it will refuse rather than one it misreads, and a reader
	 * that does has to use the locator to find the record: the read side
	 * asserts that against 65536 empty members, where a reader ignoring
	 * the locator lists 65535 and exits 0. */
	uint64_t z64off = arc.n;
	if (forcez) {
		bu32(&arc, SIG_Z64EOC);
		/* The size of the record after this field, which is 56 bytes
		 * long in total: 12 for the signature and this count, 44
		 * for the rest.  Variable in the format, so it is written
		 * rather than implied. */
		bu64(&arc, 44);
		bu16(&arc, 3 << 8 | 45);	/* made by Unix, 4.5 */
		bu16(&arc, 45);			/* needed */
		bu32(&arc, 0);			/* this disk */
		bu32(&arc, 0);			/* disk with the directory */
		bu64(&arc, nwrit);		/* entries on this disk */
		bu64(&arc, nwrit);		/* entries in total */
		bu64(&arc, cdsize);
		bu64(&arc, cdoff);

		bu32(&arc, SIG_Z64LOC);
		bu32(&arc, 0);		/* disk holding the Zip64 record */
		bu64(&arc, z64off);
		bu32(&arc, 1);		/* disks in total */
	}

	bu32(&arc, SIG_EOCD);
	bu16(&arc, 0);		/* this disk */
	bu16(&arc, 0);		/* disk with the central directory */
	bu16(&arc, forcez ? 0xFFFFu : (unsigned)nwrit);	/* entries here */
	bu16(&arc, forcez ? 0xFFFFu : (unsigned)nwrit);	/* entries in total */
	bu32(&arc, forcez ? 0xFFFFFFFFu : (uint32_t)cdsize);
	bu32(&arc, forcez ? 0xFFFFFFFFu : (uint32_t)cdoff);
	bu16(&arc, 0);		/* no archive comment */

	/* Sized to the archive before it is written.  These two hold bytes
	 * zipc produced rather than bytes somebody else chose, so they are
	 * the least likely of the four to hide anything, and no planted read
	 * has been run against them: trimmed on the same reasoning as the
	 * other three, not on a measurement. */
	btrim(&cdir);
	btrim(&arc);

	FILE *f = stdout;
	if (name && strcmp(name, "-") != 0) {
		f = fopen(name, "wb");
		if (!f)
			bad("%s: %s", name, strerror(errno));
	}
	if (arc.n && fwrite(arc.p, 1, arc.n, f) != arc.n)
		die("write failed");
	if (f == stdout ? fflush(f) != 0 : fclose(f) != 0)
		die("write failed");
}

/* The name a path is stored under: "./s/a" and "s/a/" both become "s/a", so
 * that `zipc -c0 ./s` and `zipc -c0 s/` produce the same archive.  Anything
 * else about the path is kept, including a leading slash, which unsafe_name
 * then refuses. */
static char *top_name(const char *path)
{
	while (path[0] == '.' && path[1] == '/')
		path += 2;
	size_t n = strlen(path);
	while (n > 1 && path[n - 1] == '/')
		n--;
	char *r = xmalloc(n + 1);
	memcpy(r, path, n);
	r[n] = '\0';
	return r;
}

/* ================================== main ================================ */

/* The usage text lists what is built, and lists the rest under "not yet".
 * It used to advertise the finished interface -- -c, -x, -C, -0, -D and -Z --
 * of which the option parser handles none, so six documented flags either
 * printed this very text back at the caller or, for -c and -x, were accepted
 * and did nothing. A usage message is a promise about the binary it ships
 * with, not about the plan. */
static const char USAGE[] =
    "usage: zipc -c [-0] [-D] [-Z] [-f ARCHIVE] PATH... |\n"
    "       zipc -t|-T|-x [-v] [-f ARCHIVE] [-C DIR]\n"
    "  -c  create an archive of PATH..., directories recursed in sorted order\n"
    "  -0  store, do not deflate; without it each member is deflated and\n"
    "      falls back to stored when deflating made it bigger\n"
    "  -t  list the central directory; -tv long-form\n"
    "  -T  test: decompress every member and check its CRC-32, write nothing\n"
    "  -x  extract into -C DIR, or the current directory\n"
    "  -C  where -x writes; created if it is missing\n"
    "  -f  archive file; '-' or omitted means stdin for -t/-T, stdout for -c\n"
    "  -D  write the sizes and CRC in a descriptor after each member's\n"
    "      data, not in its local header; read support is unconditional\n"
    "  -Z  force Zip64 on every member and on the end record, whatever\n"
    "      the sizes are; with -D the descriptor's sizes are 8 bytes\n"
    "exit 0 on success, 1 if a member was refused or skipped, 2 if the\n"
    "archive is not parseable, 3 if a size or a member count would need\n"
    "Zip64, which -Z does not lift: nothing is written rather than a\n"
    "length field truncated.\n";

int main(int argc, char **argv)
{
	int mode = 0, verbose = 0, store = 0;
	const char *arcname = NULL, *destdir = NULL;

	crcinit();
	fixinit();

#ifdef ZIPC_PLANT_UBSHIFT
	/* A shift by a negative amount, which is undefined behaviour and
	 * which UBSan reports and then CONTINUES from unless it is told to
	 * halt.  `make ubsan` builds this and requires exit 86 with
	 * halt_on_error=1 and exit 0 with the message on stderr without it,
	 * which is the measurement that the flag in SANOPT is load-bearing.
	 * tarx's sanitiser build printed "shift exponent is negative" while
	 * reporting 283 passed and 0 failed, because the flag was unset.
	 * volatile so the shift cannot be folded at compile time. */
	{
		volatile int sh = -1;
		plant_sink = (uint8_t)(1u << sh);
	}
#endif

	int i = 1;
	for (; i < argc && argv[i][0] == '-' && argv[i][1]; i++) {
		for (const char *s = argv[i] + 1; *s; s++) {
			switch (*s) {
			case 'c': case 't': case 'T': case 'x':
				if (mode && mode != *s)
					bad("pick one of -c, -t, -T, -x");
				mode = *s;
				break;
			case 'v':
				verbose++;
				break;
			case '0':
				store = 1;
				break;
			case 'D':
				ddesc = 1;
				break;
			case 'Z':
				forcez = 1;
				break;
			case 'f':
				if (s[1])
					arcname = s + 1;
				else if (++i < argc)
					arcname = argv[i];
				else
					bad("-f needs an argument");
				s = "";
				break;
			case 'C':
				if (s[1])
					destdir = s + 1;
				else if (++i < argc)
					destdir = argv[i];
				else
					bad("-C needs an argument");
				s = "";
				break;
			default:
				fputs(USAGE, stderr);
				return 2;
			}
			if (!*s)
				break;
		}
	}

	if (!mode) {
		fputs(USAGE, stderr);
		return 2;
	}

	/* -C names where -x writes and has nothing to say about listing one or
	 * about -c's input paths, so it is an error on the other three modes
	 * rather than a no-op, the same as -0 on a read mode. */
	if (destdir && mode != 'x')
		bad("-C only means anything with -x");
	if (mode == 'c') {
		storing = store;
		if (i >= argc)
			bad("-c needs at least one path to put in the archive");
		for (; i < argc; i++) {
			char *nm = top_name(argv[i]);
			add_path(argv[i], nm);
			free(nm);
		}
		finish(arcname);
		return failures ? 1 : 0;
	}
	/* -0 and -D change how members are written and have nothing to say
	 * about reading one, so each is an error rather than a no-op on
	 * -t/-T.  Read support for a data descriptor is unconditional. */
	if (store)
		bad("-0 only means anything with -c");
	if (ddesc)
		bad("-D only means anything with -c");
	if (forcez)
		bad("-Z only means anything with -c");

	slurp(arcname);
	End e;
	find_end(&e);
	Ent *v = read_cd(&e);
	if (mode == 't') {
		list(&e, v, verbose);
	} else if (mode == 'T' || mode == 'x') {
		if (mode == 'x') {
			/* unzip -d creates the destination, so this does too.
			 * Opened once and held: every member is written
			 * relative to this fd and never by a path from the
			 * root, so the destination cannot be swapped under
			 * us between members either. */
			const char *d = destdir ? destdir : ".";
			if (destdir && mkdir(destdir, 0777) < 0 &&
			    errno != EEXIST)
				bad("%s: %s", destdir, strerror(errno));
			destfd = open(d, O_RDONLY | O_DIRECTORY);
			if (destfd < 0)
				bad("%s: %s", d, strerror(errno));
		}
		check_caps(&e, v);
		Buf o = { 0 };
		for (uint64_t k = 0; k < e.nent; k++) {
			/* Before the local header is even looked at, and
			 * before the isdir skip: a hostile directory name is
			 * a hostile name.  -t still lists these, because
			 * refusing to LIST an archive helps nobody.
			 *
			 * -T and -x share this loop so the name rule, the
			 * symlink refusal and the caps cannot hold for one
			 * mode and not the other.  Four of the defects
			 * PLAN.md records are a fix that did not travel one
			 * function; two modes each with a copy of this is
			 * the same shape waiting to happen.  */
			const char *bad_nm = unsafe_name(v[k].name);
			if (bad_nm) {
				refuse(v[k].name, bad_nm);
				continue;
			}
			if (ent_islink(&v[k])) {
				refuse(v[k].name, "a symbolic link");
				continue;
			}
			uint64_t off = member_data(&v[k]);
			if (off == UINT64_MAX)
				continue;
			if (v[k].isdir)
				continue;	/* -x: the loop below */
			const char *why = member_bytes(&v[k], off, &o);
			if (why) {
				/* The reason as well as the format: it is one
				 * of thirty literals the decoder can return
				 * and warn_ only sees "%s: %s". */
				dlog(why);
				warn_("%s: %s", v[k].name, why);
				failures++;
				continue;
			}
#ifdef ZIPC_PLANT_OVERREAD
			/* A read one byte past the member's decompressed
			 * bytes, in the place the real consumers read from.
			 * volatile so -O1 cannot drop the load.  `make
			 * overread` builds this with and without
			 * ZIPC_OUTPUT_LOOSE and requires the sanitizer to
			 * report the second and not the first. */
			plant_sink = o.p[o.n];
#endif
			uint32_t got = crc32b(o.p, o.n);
			if (got != v[k].crc) {
				warn_("%s: CRC-32 is %08x, the central "
				      "directory says %08x", v[k].name, got,
				      v[k].crc);
				failures++;
				continue;
			}
			/* The write happens after the CRC check, so a member
			 * whose bytes do not match its own directory entry
			 * leaves nothing on disk.  unzip writes the file and
			 * then reports the bad CRC, which the harness asserts
			 * as a divergence. */
			if (mode == 'x')
				extract_one(&v[k], &o);
			if (verbose)
				printf("%s\t%08x\t%zu\n", v[k].name, got, o.n);
		}
		/* Directory members last, so that a mode with no write bit
		 * in it cannot stop the members inside from being created.
		 * The walk in extract_one has already made every directory a
		 * file member needed; what is left for these is the empty
		 * ones and all of their modes. */
		if (mode == 'x')
			for (uint64_t k = 0; k < e.nent; k++)
				if (v[k].isdir && !unsafe_name(v[k].name) &&
				    !ent_islink(&v[k]))
					extract_one(&v[k], NULL);
		free(o.p);
	}
	return failures ? 1 : 0;
}
