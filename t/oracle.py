#!/usr/bin/env python3
"""The third implementation, and the archive forge.

Python's zipfile is an independent reader and writer, so it is used here as an
oracle in both directions.  It is also the only convenient way to build the
archives this suite needs that no sane archiver will produce: a member called
"../escape", a declared uncompressed size of eight gigabytes, a comment
containing the end-of-central-directory signature.  zipfile lets a member name
and a size be written verbatim, which is exactly what makes it a forge.

Everything is a subcommand so t/run.sh stays readable; run with no arguments
for the list.  Standard library only.
"""
import hashlib
import io
import os
import random
import struct
import sys
import zipfile
import zlib

SIG_EOCD = b'PK\x05\x06'


def out(*a):
    print(*a)


# ------------------------------------------------------------------ reading

def cmd_names(path):
    """One member name per line, in central-directory order."""
    with zipfile.ZipFile(path) as z:
        for n in z.namelist():
            out(n)


def cmd_cdoff(path):
    """The offset the central directory starts at.  For splicing a truncated
    member region back onto an intact directory."""
    with zipfile.ZipFile(path) as z:
        out(z.start_dir)


def cmd_bounds(path):
    """Every structural offset in the archive, one per line, ascending.

    For the truncation sweep over a large archive, where cutting at every
    byte would take minutes and the cuts that matter are the ones that land
    inside a length field or just before a record.  Each local header's
    start, the end of its fixed part, the end of its name, the start and end
    of its data, the central directory's start and the end of each entry's
    fixed part, the end-of-central-directory record, and one byte short of
    the file.

    The local extra field's length is read out of the local header itself
    rather than taken from the central directory's copy, because the two are
    allowed to differ and the data does not start where the central
    directory's extra would put it.
    """
    data = open(path, 'rb').read()
    offs = {0, len(data) - 1}
    with zipfile.ZipFile(path) as z:
        for i in z.infolist():
            o = i.header_offset
            nl, el = struct.unpack_from('<HH', data, o + 26)
            offs |= {o, o + 30, o + 30 + nl, o + 30 + nl + el,
                     o + 30 + nl + el + i.compress_size}
        cd = z.start_dir
        offs.add(cd)
        p = cd
        while p + 46 <= len(data) and data[p:p + 4] == b'PK\x01\x02':
            nl, el, cl = struct.unpack_from('<HHH', data, p + 28)
            offs |= {p, p + 46}
            p += 46 + nl + el + cl
        offs.add(p)			# the EOCD record
        offs.add(p + 10)
    for o in sorted(x for x in offs if 0 <= x < len(data)):
        out(o)


def cmd_headeroffs(path):
    """Each member's local header offset, then the central directory's.

    The boundary sweep used to prove it was worth running with a floor on
    how many offsets came back, 100 of 161, which leaves 61 free to vanish
    without a word.  These are the offsets that have to be in the list for
    it to be a sweep over every member, so the sweep is checked on what its
    items are instead.
    """
    with zipfile.ZipFile(path) as z:
        offs = sorted([i.header_offset for i in z.infolist()] + [z.start_dir])
    for o in offs:
        out(o)


def cmd_info(path):
    """name<TAB>method<TAB>crc<TAB>csize<TAB>usize<TAB>header_offset.

    The fields zipinfo -v also reports, in a form that diffs cleanly against
    `zipc -tv --raw`.
    """
    with zipfile.ZipFile(path) as z:
        for i in sorted(z.infolist(), key=lambda i: i.filename):
            out('%s\t%d\t%u\t%d\t%d\t%d' % (i.filename, i.compress_type,
                                            i.CRC & 0xffffffff,
                                            i.compress_size, i.file_size,
                                            i.header_offset))


def cmd_rawsha(path, name):
    """sha256 of one member's COMPRESSED bytes, located by zipfile's reading
    of the local header rather than by any assumption about the layout.

    A digest of the generated material, not of a report about it.  derx's
    determinism check compared two fuzzer logs, and the logs differ on the
    line that echoes the seed, so it passed while --seed was unwired.
    """
    with zipfile.ZipFile(path) as z:
        i = z.getinfo(name)
    with open(path, 'rb') as f:
        f.seek(i.header_offset)
        nl, el = struct.unpack('<HH', f.read(30)[26:30])
        f.seek(i.header_offset + 30 + nl + el)
        raw = f.read(i.compress_size)
    if len(raw) != i.compress_size:
        sys.exit('short read: %d of %d' % (len(raw), i.compress_size))
    out(hashlib.sha256(raw).hexdigest())


def cmd_btype(path):
    """name, BFINAL and BTYPE of each deflated member's first block.

    DEFLATE packs bits LSB-first, so the first byte of a stream carries
    BFINAL in bit 0 and BTYPE in bits 1 and 2: 1 is fixed Huffman codes and
    2 is dynamic ones.  Read here rather than asserted by zipc, because an
    encoder that chose dynamic codes and never wrote the block type, or
    wrote the type and emitted fixed-code symbols, is exactly what a reader
    accepting both cannot tell apart.
    """
    with zipfile.ZipFile(path) as z:
        info = z.infolist()
    with open(path, 'rb') as f:
        for i in info:
            if i.compress_type != 8 or not i.compress_size:
                continue
            f.seek(i.header_offset)
            nl, el = struct.unpack('<HH', f.read(30)[26:30])
            f.seek(i.header_offset + 30 + nl + el)
            b = f.read(1)[0]
            out('%s\t%d\t%d' % (i.filename, b & 1, (b >> 1) & 3))


def cmd_ddform(path):
    """The shape of each data descriptor, without the member's name.

    One line per member with general-purpose bit 3 set: the flag bits, the
    local extra field's length, the version needed to extract, the bytes
    between the end of the member's data and whatever follows, and the
    signature found there.  No name, so two archives written by two
    implementations over different trees reduce to the same line when they
    agree about the shape, which is the comparison the Zip64 descriptor
    needs: nothing in the record says whether its sizes are four bytes or
    eight, so a reader has to decide that from the entry being Zip64 and
    the two writers have to mean the same thing by it.
    """
    data = open(path, 'rb').read()
    with zipfile.ZipFile(path) as z:
        infos = sorted(z.infolist(), key=lambda i: i.header_offset)
        after = z.start_dir
    for n, i in enumerate(infos):
        h = data[i.header_offset:i.header_offset + 30]
        fl, = struct.unpack('<H', h[6:8])
        nl, el = struct.unpack('<HH', h[26:30])
        if not fl & 8:
            continue
        end = i.header_offset + 30 + nl + el + i.compress_size
        nxt = (infos[n + 1].header_offset if n + 1 < len(infos) else after)
        ex = data[i.header_offset + 30 + nl:i.header_offset + 30 + nl + el]
        # The local 0x0001 field's two sizes, which nothing extracting the
        # archive reads: all three readers take the sizes from the central
        # directory.  Here so the comparison against zipfile covers them,
        # since zipfile cannot know either size when it writes this field
        # either and so also writes zeros.
        z64 = 'none'
        if el >= 20 and ex[:2] == b'\x01\x00':
            z64 = '%d/%d' % struct.unpack('<QQ', ex[4:20])
        out('0x%04x %d %d %d %s %s' % (fl, el, i.extract_version, nxt - end,
                                       data[end:end + 4].hex(), z64))


def cmd_endrec(path):
    """The 32-bit end record's counts and sizes, then the Zip64 record's.

    Two lines: "eocd entries-here entries-total cdsize cdoff" and either
    "zip64 entries-here entries-total cdsize cdoff" or "zip64 none".  The
    point is to read the saturated values rather than infer them from a
    reader that coped: a reader using the Zip64 record is proof the record
    is right, not proof the 32-bit one says 0xFFFF where it should.
    """
    data = open(path, 'rb').read()
    i = data.rfind(b'PK\x05\x06')
    if i < 0:
        sys.exit('no end-of-central-directory record')
    here, total, size, off = struct.unpack('<HHII', data[i + 8:i + 20])
    out('eocd %d %d %d %d' % (here, total, size, off))
    if i < 20 or data[i - 20:i - 16] != b'PK\x06\x07':
        out('zip64 none')
        return
    zoff = struct.unpack('<Q', data[i - 20 + 8:i - 20 + 16])[0]
    if data[zoff:zoff + 4] != b'PK\x06\x06':
        sys.exit('the locator points at %d, which is not a Zip64 record' % zoff)
    zhere, ztotal, zsize, zoff2 = struct.unpack('<QQQQ', data[zoff + 24:
                                                              zoff + 56])
    out('zip64 %d %d %d %d' % (zhere, ztotal, zsize, zoff2))


def cmd_dynhdr(path, name):
    """HLIT, HDIST, HCLEN and the number of nonzero distance code lengths of
    one member's dynamic block, decoded here rather than reported by zipc.

    The last field is the point: a member in which the matcher found nothing
    has no distance code at all, and HDIST still has to say 1 because the
    field counts codes minus one and cannot say zero.  Writing the real zero
    there underflows into 31 and every reader refuses the stream.
    """
    with zipfile.ZipFile(path) as z:
        i = z.getinfo(name)
    with open(path, 'rb') as f:
        f.seek(i.header_offset)
        nl, el = struct.unpack('<HH', f.read(30)[26:30])
        f.seek(i.header_offset + 30 + nl + el)
        raw = f.read(i.compress_size)

    pos = 0

    def rb(n):
        nonlocal pos
        v = 0
        for k in range(n):
            v |= ((raw[pos // 8] >> (pos % 8)) & 1) << k
            pos += 1
        return v

    bfinal, btype = rb(1), rb(2)
    if btype != 2:
        sys.exit('%s: BTYPE %d, not a dynamic block' % (name, btype))
    hlit, hdist, hclen = rb(5) + 257, rb(5) + 1, rb(4) + 4
    order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
    cl = [0] * 19
    for k in range(hclen):
        cl[order[k]] = rb(3)

    # Canonical codes for the code-length alphabet, then the RLE.
    codes = {}
    c = 0
    for ln in range(1, 8):
        for sym in range(19):
            if cl[sym] == ln:
                codes[(ln, c)] = sym
                c += 1
        c <<= 1

    def sym():
        ln, c = 0, 0
        while ln < 7:
            c = (c << 1) | rb(1)
            ln += 1
            if (ln, c) in codes:
                return codes[(ln, c)]
        sys.exit('%s: no code-length symbol in 7 bits' % name)

    lens = []
    while len(lens) < hlit + hdist:
        s = sym()
        if s < 16:
            lens.append(s)
        elif s == 16:
            lens += [lens[-1]] * (rb(2) + 3)
        elif s == 17:
            lens += [0] * (rb(3) + 3)
        else:
            lens += [0] * (rb(7) + 11)
    out('%d %d %d %d %d' % (bfinal, hlit, hdist, hclen,
                            sum(1 for v in lens[hlit:hlit + hdist] if v)))


def cmd_testzip(path):
    """zipfile's own CRC check over every member.  Prints OK or the member."""
    with zipfile.ZipFile(path) as z:
        r = z.testzip()
    out('OK' if r is None else 'BAD ' + r)


def cmd_verify(path, tree):
    """Every member zipfile reads must equal the file of the same name in
    `tree`.  This is the check that zipc and zipfile agree on *content*, not
    merely that both think the archive is well formed."""
    bad = []
    with zipfile.ZipFile(path) as z:
        names = [n for n in z.namelist() if not n.endswith('/')]
        for n in names:
            disk = os.path.join(tree, n)
            if not os.path.isfile(disk):
                bad.append('missing on disk: ' + n)
                continue
            if z.read(n) != open(disk, 'rb').read():
                bad.append('content differs: ' + n)
        for root, _dirs, files in os.walk(tree):
            for f in files:
                rel = os.path.relpath(os.path.join(root, f), tree)
                if rel not in names:
                    bad.append('missing from archive: ' + rel)
    if bad:
        for b in bad:
            out('BAD ' + b)
        sys.exit(1)
    out('OK %d members' % len(names))


def cmd_flags(path):
    """name<TAB>general-purpose flag bits.  Bit 11 (0x0800) says the name is
    UTF-8, and zipfile decodes the name as cp437 when it is clear, so this is
    how the suite checks the flag is set on exactly the members that need
    it."""
    with zipfile.ZipFile(path) as z:
        for i in z.infolist():
            out('%s\t0x%04x' % (i.filename, i.flag_bits))


def cmd_versions(path):
    """name<TAB>method<TAB>version needed to extract.

    Not folded into `info`, whose six fields are diffed against zipinfo's
    and against zipc -tvv: a seventh column there would have to be parsed
    out of zipinfo -v as well, and this field is wanted on its own.
    """
    with zipfile.ZipFile(path) as z:
        for i in sorted(z.infolist(), key=lambda i: i.filename):
            out('%s\t%d\t%d' % (i.filename, i.compress_type,
                                 i.extract_version))


def cmd_localhdr(path):
    """name<TAB>local flag bits<TAB>local crc<TAB>local csize<TAB>local usize.

    The LOCAL header's copy of the fields, which zipfile's ZipInfo does not
    carry: every number in a ZipInfo comes from the central directory.  With
    general-purpose bit 3 set these four must be the flag and three zeros,
    and the real values follow the member's data.
    """
    with zipfile.ZipFile(path) as z:
        infos = z.infolist()
    with open(path, 'rb') as f:
        for i in infos:
            f.seek(i.header_offset)
            h = f.read(30)
            fl, _, _, _, crc, cs, us = struct.unpack('<HHHHIII', h[6:26])
            out('%s\t0x%04x\t%u\t%d\t%d' % (i.filename, fl, crc, cs, us))


def cmd_descriptors(path):
    """How many 0x08074b50 data-descriptor signatures the file holds, and how
    many members have general-purpose bit 3 set, as two numbers on one line.

    The signature is optional in the format, so a count of it is a claim
    about what this writer chose rather than about what the format requires.
    """
    with zipfile.ZipFile(path) as z:
        flagged = sum(1 for i in z.infolist() if i.flag_bits & 0x08)
    blob = open(path, 'rb').read()
    out('%d %d' % (blob.count(b'PK\x07\x08'), flagged))


def cmd_rawnames(path):
    """Member names as the bytes they are stored as, with no decoding, one
    per line in repr form.  zipfile has already decoded by the time namelist()
    is called, so this reads the central directory by hand -- it is the only
    way to ask what is actually in the file rather than what Python made of
    it."""
    data = open(path, 'rb').read()
    i = 0
    while True:
        i = data.find(b'PK\x01\x02', i)
        if i < 0:
            break
        nl = struct.unpack('<H', data[i + 28:i + 30])[0]
        out(repr(data[i + 46:i + 46 + nl]))
        i += 46


def cmd_extract(path, dest):
    """zipfile extracts into dest.  Note that zipfile *sanitises* hostile
    names rather than refusing them, so this is only ever pointed at archives
    we wrote; it is not a security oracle."""
    os.makedirs(dest, exist_ok=True)
    with zipfile.ZipFile(path) as z:
        z.extractall(dest)
    out('OK')


def cmd_parse_zipinfo():
    """Turn `zipinfo -v` on stdin into the same tab-separated form cmd_info
    prints, so Info-ZIP's view of every member can be diffed against both
    zipc's and zipfile's.  Parsing is not shelling out: the oracle stays
    Info-ZIP, this only reshapes what it said.
    """
    methods = {'none (stored)': 0, 'deflated': 8}
    cur, rows, want_name, started = None, [], False, False
    for line in sys.stdin:
        line = line.rstrip('\n')
        if line.startswith('Central directory entry #'):
            if cur:
                rows.append(cur)
            cur, want_name, started = {}, False, True
            continue
        if not started:
            continue        # the EOCD section has a '---' rule of its own
        if line.startswith('---') and cur == {}:
            want_name = True
            continue
        s = line.strip()
        # zipinfo puts a note before the name of any member that is not
        # where it expected it, and every member after a data descriptor is
        # 16 bytes further on than zipinfo counted.  Taking that sentence as
        # the member's name is what the first version of this did, and
        # nothing in the corpus had a data descriptor in it to say so.
        if want_name and s.startswith('There are an extra '):
            continue
        if want_name and s:
            cur['name'] = s
            want_name = False
            continue
        if ':' not in s:
            continue
        k, _, val = s.partition(':')
        val = val.strip()
        if k == 'offset of local header from start of archive':
            cur['off'] = int(val)
        elif k == 'compression method':
            cur['method'] = methods.get(val, methods.get(val.split(' (')[0], -1))
        elif k == '32-bit CRC value (hex)':
            cur['crc'] = int(val, 16)
        elif k == 'compressed size':
            cur['csize'] = int(val.split()[0])
        elif k == 'uncompressed size':
            cur['usize'] = int(val.split()[0])
    if cur:
        rows.append(cur)
    for r in sorted(rows, key=lambda r: r['name']):
        out('%s\t%d\t%u\t%d\t%d\t%d' % (r['name'], r['method'], r['crc'],
                                        r['csize'], r['usize'], r['off']))


# ------------------------------------------------------------------ writing

def _members(tree):
    for root, dirs, files in os.walk(tree):
        dirs.sort()
        for f in sorted(files):
            full = os.path.join(root, f)
            yield full, os.path.relpath(full, tree)


def cmd_write(path, tree, how='deflate'):
    """zipfile writes an archive of `tree` for zipc to read back.

    how: store | deflate | zip64 | stream | zip64dd.  `stream` writes to a
    pipe-like object so zipfile is forced to emit data descriptors, which
    `zip` itself will not do; `zip64` forces the Zip64 extra field on every
    member regardless of size; `zip64dd` does both, which is the one shape
    no archiver on this machine will produce and the only third
    implementation of the Zip64 data descriptor available to compare
    against.
    """
    comp = zipfile.ZIP_STORED if how == 'store' else zipfile.ZIP_DEFLATED

    class Sink:
        """Unseekable, so ZipFile falls back to data descriptors."""

        def __init__(self, f):
            self.f = f

        def write(self, b):
            return self.f.write(b)

        def flush(self):
            self.f.flush()

        def tell(self):
            return self.f.tell()

    class Pipe(Sink):
        """Unseekable in the stronger sense: ZipFile checks seekable()."""

        def seekable(self):
            return False

    with open(path, 'wb') as raw:
        target = (Sink(raw) if how == 'stream' else
                  Pipe(raw) if how == 'zip64dd' else raw)
        with zipfile.ZipFile(target, 'w', comp, allowZip64=True) as z:
            for full, rel in _members(tree):
                size = os.path.getsize(full)
                if how in ('zip64', 'zip64dd'):
                    with z.open(zipfile.ZipInfo(rel), 'w',
                                force_zip64=True) as w:
                        w.write(open(full, 'rb').read())
                elif how == 'stream':
                    zi = zipfile.ZipInfo(rel)
                    zi.compress_type = comp
                    with z.open(zi, 'w') as w:
                        w.write(open(full, 'rb').read())
                else:
                    z.write(full, rel)
                del size
    out('OK')


# ------------------------------------------------------------------- forging

def _raw(path, members, comment=b''):
    """Write an archive member by member with the names and flags given,
    bypassing every check zipfile would otherwise apply to a name.

    members: list of (name, data, method) with method 0 or 8, or
    (name, data, method, external_attr) to mark a symlink.
    """
    with zipfile.ZipFile(path, 'w', allowZip64=True) as z:
        for m in members:
            name, data, method = m[0], m[1], m[2]
            zi = zipfile.ZipInfo(filename='x')
            zi.filename = name		# assigned after construction: no cleanup
            zi.compress_type = method
            zi.date_time = (2024, 1, 1, 0, 0, 0)
            if len(m) > 3:
                zi.create_system = 3	# Unix, so external_attr is st_mode<<16
                zi.external_attr = m[3]
            z.writestr(zi, data)
        z.comment = comment


def craft_escape(path):
    _raw(path, [('../escape', b'OWNED\n', 0)])


def craft_escape_deep(path):
    _raw(path, [('a/b/../../../escape', b'OWNED\n', 0)])


def craft_absolute(path):
    _raw(path, [('/escape', b'OWNED\n', 0)])


def craft_abs_canary(path):
    """An absolute path naming a specific file, so the canary assertion is
    about that exact path and not merely about "nothing appeared"."""
    _raw(path, [(os.environ.get('ZIPC_CANARY', '/canary'), b'OWNED\n', 0)])


def craft_backslash(path):
    _raw(path, [('..\\..\\escape', b'OWNED\n', 0)])


def craft_backslash_mixed(path):
    _raw(path, [('a/..\\../escape', b'OWNED\n', 0)])


def craft_drive(path):
    _raw(path, [('C:\\escape', b'OWNED\n', 0)])


def craft_drive_bare(path):
    """A drive letter with no backslash after it.  `a:b.txt` is one legal
    filename on Unix and "b.txt on drive A, wherever that drive is sitting"
    on Windows, which is outside the destination as surely as `..` is.
    unzip on Unix extracts it verbatim, so this is a deliberate
    over-refusal and the suite says which way each side goes."""
    _raw(path, [('a:b.txt', b'OWNED\n', 0)])


COLONS_OK = ['12:30.log', 'ab:cd.txt']


def craft_colon_ok(path):
    """Colons that are not in drive position.  Without these the drive rule
    could be "refuse every colon", which is safe and wrong: a colon is an
    ordinary character in a Unix filename, and a timestamp in a name is the
    obvious way to meet one."""
    _raw(path, [(n, b'fine\n', 0) for n in COLONS_OK])


def craft_backslash_ok(path):
    """A backslash that does NOT escape.  Refusing this one too would be
    safe but wrong, and without it the backslash rule could be "reject every
    backslash" and the suite would not notice."""
    _raw(path, [('weird\\name.txt', b'fine\n', 0)])


DOTS_OK = ['a..b', '..x', 'x..', '...', '..a/b', 'a/..b/c']


def craft_dots_ok(path):
    """Six names that contain ".." and escape nothing.  The rule is about a
    component that IS "..", and the loose version of it, a component that
    merely contains "..", refuses every one of these while the suite stays
    green: tarx had exactly that and refused `a..b`, `..x`, `x..` and `...`.
    Info-ZIP extracts all six under their own names."""
    _raw(path, [(n, b'fine\n', 0) for n in DOTS_OK])


def craft_nul(path):
    _raw(path, [('good\x00/../escape', b'OWNED\n', 0)])


def craft_dotdot_only(path):
    _raw(path, [('..', b'OWNED\n', 0)])


def craft_symlink(path):
    """A symlink member: Unix mode S_IFLNK|0777 in the top 16 bits of
    external_attr, with the target as the member's content."""
    _raw(path, [('link', b'/etc/passwd', 0, (0o120777 << 16))])


def craft_symlink_dir(path):
    """The two-member attack: a symlink out of the destination, then a
    regular member written through it."""
    _raw(path, [('out', b'..', 0, (0o120777 << 16)),
                ('out/escape', b'OWNED\n', 0)])


def craft_symlink_dos(path):
    """The same S_IFLNK|0777 bits, with version_made_by saying DOS.

    The top 16 bits of external_attr are a st_mode only for a Unix-made
    entry; under any other host they are that host's attribute word and
    0xA1FF means nothing.  Refusing on the bits alone would refuse an
    archive for a coincidence, and unzip does not: it extracts this one as
    an ordinary file.  So this is the accept direction for the symlink
    rule, graded by Info-ZIP rather than by our reading of it.
    """
    with zipfile.ZipFile(path, 'w') as z:
        zi = zipfile.ZipInfo(filename='link')
        zi.create_system = 0		# DOS, not Unix
        zi.external_attr = 0o120777 << 16
        zi.date_time = (2024, 1, 1, 0, 0, 0)
        z.writestr(zi, b'/etc/passwd')


MODES_OK = [('nomode', 0), ('regular', 0o100644), ('fifo', 0o010777),
            ('socket', 0o140777)]


def craft_modes_ok(path):
    """Four Unix-made members whose modes are not a symlink's.

    `nomode` is the common case: zipfile leaves external_attr at 0 for a
    bare ZipInfo, so most of the forges in this suite carry no mode at all
    and a rule reading S_IFMT out of them sees 0.  The fifo and the socket
    are the edge the symlink rule must not grow into: -c refuses to archive
    either, by st_mode, and the read side deliberately does not, because a
    member's mode cannot make a file appear anywhere -- it only decides
    permission bits.  unzip extracts all four as ordinary files.
    """
    _raw(path, [(n, b'data\n', 0, m << 16) for n, m in MODES_OK])


def craft_empty_name(path):
    _raw(path, [('', b'OWNED\n', 0)])


class _Unseekable(io.RawIOBase):
    """A write-only stream with no tell() and no seek(), which is what makes
    zipfile fall back to a data descriptor: it cannot go back and fill in the
    sizes it did not know when it wrote the local header."""

    def __init__(self, f):
        self.f = f

    def writable(self):
        return True

    def write(self, b):
        return self.f.write(b)


def craft_datadesc(path):
    """Members carrying their sizes AFTER the data, in a data descriptor,
    with general-purpose bit 3 set and three zeros in the local header.

    Info-ZIP's zip will not write one of these to a file, so zipfile's
    non-seekable path is the only forge for it.  Stored, not deflated, so
    that neither PK\x03\x04 nor PK\x01\x02 can turn up inside a member's
    data where craft_datadesc_unflagged's scan would find it."""
    with open(path, 'wb') as f:
        with zipfile.ZipFile(_Unseekable(f), 'w', zipfile.ZIP_STORED) as z:
            z.writestr('dd/a.txt', b'hello data descriptor\n')
            z.writestr('dd/zeros.bin', b'0' * 5000)
            z.writestr('dd/empty', b'')


def craft_datadesc_unflagged(path):
    """The same archive with bit 3 cleared everywhere.  The zero sizes in the
    local headers are then not a promise that the real ones follow the data,
    they are a flat disagreement with the central directory, and the reader
    has to say so rather than believing either."""
    craft_datadesc(path)
    data = bytearray(open(path, 'rb').read())
    seen = 0
    for sig, off in ((b'PK\x03\x04', 6), (b'PK\x01\x02', 8)):
        i = data.find(sig)
        while i >= 0:
            flags = struct.unpack_from('<H', data, i + off)[0]
            struct.pack_into('<H', data, i + off, flags & ~0x0008)
            seen += 1
            i = data.find(sig, i + 1)
    assert seen == 6, 'found %d headers, wanted 6' % seen
    open(path, 'wb').write(bytes(data))


def craft_zip64_eocd(path):
    """65536 empty members, which is one more than the 32-bit
    end-of-central-directory record can count.

    Not a forgery: zipfile writes the Zip64 EOCD record and its locator here
    because the format leaves it no choice, and the 32-bit record it writes
    alongside says 0xFFFF entries.  A reader that ignores the Zip64 record
    finds 65535 of them and reports no error at all.  Reaching the same code
    path with a 4 GB archive would mean writing 4 GB.
    """
    with zipfile.ZipFile(path, 'w', zipfile.ZIP_STORED, allowZip64=True) as z:
        for i in range(65536):
            z.writestr('m/%05d' % i, b'')


def craft_multidisk(path):
    """The EOCD's "number of this disk" set to 1.  No archiver will write a
    single-part archive saying that, and a split archive is the one thing
    that cannot be forged by hand in one file."""
    with zipfile.ZipFile(path, 'w') as z:
        z.writestr('a.txt', b'hi\n')
    b = bytearray(open(path, 'rb').read())
    i = b.rfind(SIG_EOCD)
    struct.pack_into('<H', b, i + 4, 1)
    open(path, 'wb').write(bytes(b))


def _eocd_at(b):
    return b.rfind(SIG_EOCD)


def craft_cd_overlaps(path):
    """A directory size that reaches past the start of the EOCD record.

    The archive carries a comment, so the bytes the oversized directory
    claims are inside the file and the "runs past the end of the archive"
    check lets it through; what it crosses is the EOCD record itself.  Two
    structural checks in a row, and only the second one can see this."""
    with zipfile.ZipFile(path, 'w') as z:
        z.writestr('a.txt', b'hi\n')
        z.comment = b'x' * 100
    b = bytearray(open(path, 'rb').read())
    i = _eocd_at(b)
    cdoff = struct.unpack_from('<I', b, i + 16)[0]
    struct.pack_into('<I', b, i + 12, i - cdoff + 30)
    open(path, 'wb').write(bytes(b))


def craft_cd_entries_lie(path):
    """An entry count the directory cannot hold.  46 bytes is the shortest a
    central directory header can be, so 1000 entries in 80 bytes of
    directory is a lie, and the allocation it asks for must not happen."""
    with zipfile.ZipFile(path, 'w') as z:
        z.writestr('a.txt', b'hi\n')
    b = bytearray(open(path, 'rb').read())
    i = _eocd_at(b)
    struct.pack_into('<H', b, i + 10, 1000)
    open(path, 'wb').write(bytes(b))


def _with_locator(path, zoff, disk=0):
    """Insert a Zip64 EOCD locator in the gap between the directory and the
    EOCD, where a reader has to look for it.  The directory's offset and
    size are untouched and stay correct, so what is being tested is the
    locator and nothing else."""
    with zipfile.ZipFile(path, 'w') as z:
        z.writestr('a.txt', b'hi\n')
    b = bytearray(open(path, 'rb').read())
    i = _eocd_at(b)
    loc = struct.pack('<IIQI', 0x07064b50, disk, zoff, 1)
    open(path, 'wb').write(bytes(b[:i]) + loc + bytes(b[i:]))


def craft_zip64_loc_bad(path):
    """A locator pointing at something that is not a Zip64 EOCD record.

    Offset 0 is the local file header, so the signature there is wrong and
    the bytes are present, which is the half of that check a short archive
    cannot reach."""
    _with_locator(path, 0)


def craft_zip64_loc_disk(path):
    """A locator whose "disk with the Zip64 EOCD" is not this one.  Split
    Zip64 is the one archive shape that cannot exist in a single file."""
    _with_locator(path, 0, disk=1)


def _one_entry(path, pad=0):
    """A one-member archive, optionally with junk between the directory and
    the EOCD so that the declared directory size can be stretched over it
    without reaching the EOCD record.  Returns the bytes and the offsets of
    the central entry and the EOCD."""
    with zipfile.ZipFile(path, 'w') as z:
        z.writestr('a.txt', b'hi\n')
    b = bytearray(open(path, 'rb').read())
    i = _eocd_at(b)
    if pad:
        b = b[:i] + bytearray(b'J' * pad) + b[i:]
        i += pad
        struct.pack_into('<I', b, i + 12,
                         struct.unpack_from('<I', b, i + 12)[0] + pad)
    return b, b.find(b'PK\x01\x02'), i


def craft_cd_entry_past_end(path):
    """Two entries declared over a directory with room for one and a half.

    The count is not a lie the previous check can catch: 93 bytes of
    directory could hold two 46-byte headers, so the arithmetic is only
    wrong once the first entry's name has been counted, which read_cd finds
    out one entry in."""
    b, _, i = _one_entry(path, pad=42)
    struct.pack_into('<H', b, i + 10, 2)
    open(path, 'wb').write(bytes(b))


def craft_cd_fields_past_end(path):
    """A name length in a central directory entry that runs off the end of
    the directory.  The name is 5 bytes and the field says 500."""
    b, cen, _ = _one_entry(path)
    struct.pack_into('<H', b, cen + 28, 500)
    open(path, 'wb').write(bytes(b))


def craft_cd_member_disk(path):
    """A member whose central directory entry says it lives on another disk.
    Distinct from craft_multidisk, which says it about the archive: this one
    is a sound EOCD with one member somewhere else entirely."""
    b, cen, _ = _one_entry(path)
    struct.pack_into('<H', b, cen + 34, 1)
    open(path, 'wb').write(bytes(b))


def craft_method_disagrees(path):
    """The local header says DEFLATE and the directory says STORE, over data
    that is stored.  Which header a reader believes decides whether it
    inflates the bytes or copies them, so this is invariant 1 at its
    sharpest: the two readings produce different files, not different
    error messages."""
    b, _, _ = _one_entry(path)
    loc = b.find(b'PK\x03\x04')
    struct.pack_into('<H', b, loc + 8, 8)
    open(path, 'wb').write(bytes(b))


def craft_datadesc_half(path):
    """Bit 3 cleared in the local headers and left set in the directory.

    craft_datadesc_unflagged clears it in both, where the three zero sizes
    in the local header are then a flat disagreement about the numbers.
    Here the flag itself is what disagrees, and the reader has to say so
    before it reaches the sizes: with bit 3 set the zeros are legitimate, so
    believing the local header's flag means believing there is a data
    descriptor after a member the directory says has none."""
    craft_datadesc(path)
    b = bytearray(open(path, 'rb').read())
    i, seen = b.find(b'PK\x03\x04'), 0
    while i >= 0:
        flags = struct.unpack_from('<H', b, i + 6)[0]
        struct.pack_into('<H', b, i + 6, flags & ~0x0008)
        seen += 1
        i = b.find(b'PK\x03\x04', i + 1)
    assert seen == 3, 'found %d local headers, wanted 3' % seen
    open(path, 'wb').write(bytes(b))


def craft_local_fields_past_end(path):
    """A local header whose name length runs off the end of the archive.

    65535 is the largest the field can hold, so this is the bound being
    checked at its widest rather than at an arbitrary value, and the two
    bytes are the only thing wrong with the file."""
    b, _, _ = _one_entry(path)
    loc = b.find(b'PK\x03\x04')
    struct.pack_into('<H', b, loc + 26, 65535)
    open(path, 'wb').write(bytes(b))


def craft_csize_past_end(path):
    """A compressed size that runs past the end of the archive, declared in
    both headers so that it is not the local-against-central disagreement
    being tested.  100000 bytes of member in a 160-byte file, which is also
    well under the per-member cap, so the caps do not catch it first."""
    b, cen, _ = _one_entry(path)
    loc = b.find(b'PK\x03\x04')
    struct.pack_into('<I', b, loc + 18, 100000)
    struct.pack_into('<I', b, cen + 20, 100000)
    open(path, 'wb').write(bytes(b))


def craft_eocd_in_comment(path):
    """A comment holding the EOCD signature, with a comment-length field of
    its own that is consistent with the end of the file, so only the "does
    this point at a central directory" filter rejects it.

    The easier version of this, where the signature sits in the middle of a
    comment and the length filter alone settles it, needs no forge at all:
    t/run.sh builds it with `zip -z`, which is a stronger statement than
    this file can make.

    Layout, 22 bytes exactly: signature, then disk numbers and counts chosen
    to look plausible, then a zero comment length -- which is correct for a
    decoy sitting 22 bytes from the end of the file.
    """
    _raw(path, [('real.txt', b'the real member\n', 8)])
    decoy = SIG_EOCD + struct.pack('<HHHHIIH',
                                   0, 0,	# disk, cd start disk
                                   1, 1,	# entries here, total
                                   46,		# cd size
                                   0,		# cd offset: points at a local
						# header, not a central one
                                   0)		# comment length
    assert len(decoy) == 22, len(decoy)
    with zipfile.ZipFile(path, 'a') as z:
        z.comment = decoy
    data = open(path, 'rb').read()
    assert data.endswith(decoy), 'decoy is not the last 22 bytes'
    assert data.count(SIG_EOCD) >= 2, 'decoy signature is not in the file'


def craft_eocd_in_comment_saturated(path):
    """A decoy as the final 22 bytes again, but with every count saturated
    the way Zip64 spells them, and a comment length that is a lie.

    This is the one the "does it point at a central directory" filter cannot
    catch: 0xFFFF entries and 0xFFFFFFFF offsets mean "look in the Zip64
    record", so no reader can judge the offset from this record alone.  What
    gives the decoy away is its comment length, which claims five bytes
    follow it when nothing does.  That filter is otherwise redundant with the
    plausibility one, and deleting it survived the whole suite until this
    archive existed.
    """
    _raw(path, [('real.txt', b'the real member\n', 8)])
    decoy = SIG_EOCD + struct.pack('<HHHHIIH',
                                   0, 0,	# disk, cd start disk
                                   0xFFFF, 0xFFFF,	# entries here, total
                                   0xFFFFFFFF,		# cd size
                                   0xFFFFFFFF,		# cd offset
                                   5)		# comment length: a lie,
						# nothing follows the record
    assert len(decoy) == 22, len(decoy)
    with zipfile.ZipFile(path, 'a') as z:
        z.comment = decoy
    data = open(path, 'rb').read()
    assert data.endswith(decoy), 'decoy is not the last 22 bytes'


def craft_bomb_declared(path):
    """A member declaring three gigabytes of output from sixteen bytes of
    deflate.  Nothing is decompressed: the declared size alone must stop it.

    Three and not eight: the size field is 32 bits, and this forge asked for
    8 << 30 for as long as nothing called it, so every run of it died in
    struct.pack_into rather than writing an archive.  Eight gigabytes needs
    the Zip64 extra field, which is a different test."""
    _raw(path, [('bomb', b'x' * 16, 8)])
    _patch_sizes(path, 'bomb', usize=3 << 30)


def craft_bomb_ratio(path, mib=64):
    """A real, honest, highly compressible member: mib MiB of zeros.  The
    declared size is true and under the per-member cap, so only the expansion
    ratio can refuse it.

    mib is a parameter because the ratio cap only applies above a size floor,
    and a cap with a floor needs an archive on each side of it: 64 MiB of
    zeros deflates about 1029:1 and is refused, 4 MiB of zeros deflates by
    about as much and is accepted.  Without the second one the rule could be
    "refuse any high ratio", which would refuse honest text as well."""
    _raw(path, [('zeros', b'\0' * (mib << 20), 8)])


def craft_ratio_edge(path, ratio=45, mib=16):
    """One honest member above the ratio floor whose expansion ratio is near
    the cap, so that the cap's VALUE is checked and not only its direction.

    The suite's other ratio fixtures are 1029:1 and the floor, which leaves
    every setting from 2:1 to 1028:1 indistinguishable: measured, with the
    cap at 2:1, the whole suite still passed.  A 2:1 cap refuses any member
    over 8 MiB that does not halve, which is most real data.

    deflate takes urandom to about 1:1 and zeros to about 1000:1, so a
    mixture can be aimed at a target ratio.  Aiming is not measuring: the
    achieved sizes are printed and the suite asserts which side of the cap
    they fall on."""
    n = mib << 20
    rnd = int((n / float(ratio) - n / 1000.0) / (1 - 1 / 1000.0))
    _raw(path, [('edge', os.urandom(rnd) + b'\0' * (n - rnd), 8)])
    with zipfile.ZipFile(path) as z:
        i = z.infolist()[0]
        out('%d %d %d' % (i.file_size, i.compress_size,
                          i.file_size // i.compress_size))


def craft_bomb_lying(path):
    """A member whose declared size is small and whose actual output is
    large.  The caps let this one through; the inflate output limit is what
    has to stop it, mid-stream."""
    _raw(path, [('liar', b'\0' * (4 << 20), 8)])
    _patch_sizes(path, 'liar', usize=1024, crc=0)


def craft_bomb_total(path):
    """Twenty members, each declaring 200 MiB.  No single one exceeds the
    per-member cap; together they exceed the whole-archive cap."""
    _raw(path, [('m%02d' % i, b'x' * 16, 8) for i in range(20)])
    for i in range(20):
        _patch_sizes(path, 'm%02d' % i, usize=200 << 20)


def _patch_sizes(path, member, usize=None, csize=None, crc=None):
    """Rewrite a member's sizes in BOTH the central directory and the local
    header, in place.

    Both, deliberately: patching only one would be testing the
    local-vs-central disagreement check instead of the size caps, and the
    first would mask the second.
    """
    data = bytearray(open(path, 'rb').read())
    name = member.encode()
    with zipfile.ZipFile(path) as z:
        zi = z.getinfo(member)
    cent = data.find(b'PK\x01\x02')
    while cent >= 0:
        nlen = struct.unpack_from('<H', data, cent + 28)[0]
        if data[cent + 46:cent + 46 + nlen] == name:
            break
        cent = data.find(b'PK\x01\x02', cent + 1)
    assert cent >= 0, 'central header for %r not found' % member
    loc = zi.header_offset
    assert data[loc:loc + 4] == b'PK\x03\x04'
    for base, off_crc, off_c, off_u in ((loc, 14, 18, 22), (cent, 16, 20, 24)):
        if crc is not None:
            struct.pack_into('<I', data, base + off_crc, crc)
        if csize is not None:
            struct.pack_into('<I', data, base + off_c, csize)
        if usize is not None:
            struct.pack_into('<I', data, base + off_u, usize)
    open(path, 'wb').write(bytes(data))


def cmd_corrupt_cd_sig(src, dst):
    """Break the first central directory entry's signature."""
    b = bytearray(open(src, 'rb').read())
    i = b.find(b'PK\x01\x02')
    assert i >= 0
    b[i + 1] = 0x5a
    open(dst, 'wb').write(bytes(b))
    out('OK')


def cmd_corrupt_local_off(src, dst):
    """Point the first central entry's local-header offset past the end."""
    b = bytearray(open(src, 'rb').read())
    i = b.find(b'PK\x01\x02')
    struct.pack_into('<I', b, i + 42, 0xfffffff0)
    open(dst, 'wb').write(bytes(b))
    out('OK')


def cmd_corrupt_local_sig(src, dst):
    b = bytearray(open(src, 'rb').read())
    with zipfile.ZipFile(src) as z:
        off = z.infolist()[0].header_offset
    assert b[off:off + 4] == b'PK\x03\x04'
    b[off + 1] = 0x5a
    open(dst, 'wb').write(bytes(b))
    out('OK')


def craft_store_size_mismatch(path):
    """A stored member claiming different compressed and uncompressed sizes.
    For method 0 those are one number written twice, so this cannot be
    anything but corruption or an attack."""
    _raw(path, [('s.txt', b'hello world\n', 0)])
    _patch_sizes(path, 's.txt', usize=999)


def _biggest_deflated(src):
    with zipfile.ZipFile(src) as z:
        return max((i for i in z.infolist() if i.compress_type == 8),
                   key=lambda i: i.compress_size)


def cmd_flip_deflate(src, dst):
    """Flip one byte in the middle of the largest deflated member's data."""
    b = bytearray(open(src, 'rb').read())
    zi = _biggest_deflated(src)
    nl, el = struct.unpack_from('<HH', b, zi.header_offset + 26)
    b[zi.header_offset + 30 + nl + el + zi.compress_size // 2] ^= 0xff
    open(dst, 'wb').write(bytes(b))
    out('OK')


def cmd_cut_deflate(src, dst):
    """Halve the declared compressed size of the largest deflated member, in
    both headers, so its stream genuinely ends mid-block."""
    import shutil
    shutil.copyfile(src, dst)
    zi = _biggest_deflated(dst)
    _patch_sizes(dst, zi.filename, csize=zi.compress_size // 2)
    out('OK')


def _one_deflated(path, raw, usize, crc, name=b'm.bin'):
    """One archive, one member, method 8, with the compressed bytes given
    verbatim and the compressed size taken from them.

    Hand-packed rather than written through zipfile because the point is a
    stream zlib would not produce: cut short, flipped, or holding a symbol
    only the fixed Huffman table defines."""
    loc = (struct.pack('<IHHHHHIIIHH', 0x04034b50, 20, 0, 8, 0, 0,
                       crc, len(raw), usize, len(name), 0) + name + raw)
    cen = (struct.pack('<IHHHHHHIIIHHHHHII', 0x02014b50, 20, 20, 0, 8, 0, 0,
                       crc, len(raw), usize, len(name), 0, 0, 0, 0, 0, 0)
           + name)
    eocd = struct.pack('<IHHHHIIH', 0x06054b50, 0, 0, 1, 1,
                       len(cen), len(loc), 0)
    open(path, 'wb').write(loc + cen + eocd)


class _Bits:
    """A DEFLATE bit writer: header fields LSB first, Huffman codes MSB
    first, which is the one asymmetry in RFC 1951's bit packing."""

    def __init__(self):
        self.b, self.n, self.acc = bytearray(), 0, 0

    def bit(self, v):
        self.acc |= (v & 1) << self.n
        self.n += 1
        if self.n == 8:
            self.b.append(self.acc)
            self.acc, self.n = 0, 0

    def field(self, v, n):
        for i in range(n):
            self.bit((v >> i) & 1)

    def code(self, v, n):
        for i in range(n - 1, -1, -1):
            self.bit((v >> i) & 1)

    def done(self):
        if self.n:
            self.b.append(self.acc)
        return bytes(self.b)


def cmd_deflate_corpus(d):
    """Every single-byte cut and every single-byte flip of three DEFLATE
    streams, one archive each, plus one hand-built stream.

    The three streams are chosen for the three block types RFC 1951 has:
    repetitive text at level 9 for a dynamic Huffman block, three bytes for
    the smallest stream zlib will emit, and seeded pseudo-random bytes at
    level 0 for stored blocks.  A cut at zero bytes is in the range on
    purpose: that is a member declaring output and carrying no stream at
    all.

    The last archive is packed by hand because no encoder will write it.
    The fixed Huffman table defines codes for length symbols 286 and 287
    and RFC 1951 says they are invalid, so the only way to a decoder's
    refusal of one is to emit the 8-bit code 11000110 yourself; a dynamic
    tree simply does not assign them and the decoder says "bad
    literal/length code" instead."""
    os.makedirs(d, exist_ok=True)
    text = (b"the quick brown fox jumps over the lazy dog, and then the dog "
            b"jumps over the quick brown fox, repeatedly and at length, so "
            b"that the encoder has something to build a dynamic tree out "
            b"of.\n") * 4
    rnd = random.Random(20261202).randbytes(300)
    n = 0
    for tag, data, level in (('dyn', text, 9), ('fix', b'ab\n', 9),
                             ('sto', rnd, 0)):
        c = zlib.compressobj(level, zlib.DEFLATED, -15)
        raw = c.compress(data) + c.flush()
        crc = zlib.crc32(data) & 0xffffffff
        for k in range(len(raw) + 1):
            _one_deflated('%s/%s-cut-%04d.zip' % (d, tag, k), raw[:k],
                          len(data), crc)
            n += 1
        for k in range(len(raw)):
            b = bytearray(raw)
            b[k] ^= 0xff
            _one_deflated('%s/%s-flip-%04d.zip' % (d, tag, k), bytes(b),
                          len(data), crc)
            n += 1
    w = _Bits()
    w.bit(1)			# BFINAL
    w.field(1, 2)		# BTYPE 01, fixed Huffman
    w.code(0b11000110, 8)	# length symbol 286
    _one_deflated('%s/fixed-286.zip' % d, w.done(), 10,
                  zlib.crc32(b'0123456789') & 0xffffffff)
    n += 1
    out(n)


def craft_crc_bad(path):
    _raw(path, [('good.txt', b'hello world\n', 8)])
    _patch_sizes(path, 'good.txt', crc=0xdeadbeef)


def craft_dupname(path):
    """Two members with the same name, both with safe names and intact data.

    Nothing refuses this: the format has no rule against it, `zip` will
    produce one with -g and an update, and a spliced archive produces it by
    accident.  Which of the two bytes end up on disk is then a property of
    the extractor rather than of the archive, so zipc refuses the second
    rather than deciding."""
    _raw(path, [('dup.txt', b'first\n', 0), ('dup.txt', b'second\n', 0)])


def craft_local_disagrees(path):
    """The central directory says one size, the local header another.  The
    central directory is authoritative, so extraction must use its numbers
    and report the disagreement rather than quietly believing either."""
    _raw(path, [('d.txt', b'hello world\n', 0)])
    data = bytearray(open(path, 'rb').read())
    loc = data.find(b'PK\x03\x04')
    struct.pack_into('<I', data, loc + 22, 999999)	# local usize only
    open(path, 'wb').write(bytes(data))


def craft_local_name_differs(path):
    _raw(path, [('abcd.txt', b'hello\n', 0)])
    data = bytearray(open(path, 'rb').read())
    loc = data.find(b'PK\x03\x04')
    data[loc + 30:loc + 34] = b'ZZZZ'
    open(path, 'wb').write(bytes(data))


def craft_encrypted(path):
    _raw(path, [('e.txt', b'hello\n', 0)])
    data = bytearray(open(path, 'rb').read())
    for sig, off in ((b'PK\x03\x04', 6), (b'PK\x01\x02', 8)):
        i = data.find(sig)
        struct.pack_into('<H', data, i + off,
                         struct.unpack_from('<H', data, i + off)[0] | 1)
    open(path, 'wb').write(bytes(data))


def _cd_entries(path):
    """The central directory, split into (fixed 46 bytes, name, extra,
    comment) per entry, plus everything before it and the EOCD record."""
    blob = open(path, 'rb').read()
    with zipfile.ZipFile(path) as z:
        start, n = z.start_dir, len(z.infolist())
    p, ents = start, []
    for _ in range(n):
        nl, el, cl = struct.unpack_from('<HHH', blob, p + 28)
        ents.append([bytearray(blob[p:p + 46]), blob[p + 46:p + 46 + nl],
                     blob[p + 46 + nl:p + 46 + nl + el],
                     blob[p + 46 + nl + el:p + 46 + nl + el + cl]])
        p += 46 + nl + el + cl
    return blob[:start], ents, blob[p:], start


def _rewrite_cd(path, before, ents, eocd, cdoff):
    cd = b''.join(bytes(f) + n + x + c for f, n, x, c in ents)
    e = bytearray(eocd)
    struct.pack_into('<II', e, 12, len(cd), cdoff)
    open(path, 'wb').write(before + cd + bytes(e))


def craft_zip64_extra(path, fields='uco'):
    """A central directory entry whose 32-bit size and offset fields are
    saturated, with a 0x0001 Zip64 extra field holding the real 64-bit
    values.  No archiver writes one without 4 GB of data behind it, so the
    only way to reach the central directory's half of read_extra is to
    forge it.  `fields` picks which of uncompressed size, compressed size
    and local header offset are saturated, since the extra field holds only
    the ones that are and a short field is the normal case rather than an
    error.
    """
    _raw(path, [('a.txt', b'hi\n', 0), ('b.txt', b'there\n', 0)])
    before, ents, eocd, cdoff = _cd_entries(path)
    fixed = ents[0][0]
    csize, usize = struct.unpack_from('<II', fixed, 20)
    off, = struct.unpack_from('<I', fixed, 42)
    vals = b''
    if 'u' in fields:
        vals += struct.pack('<Q', usize)
        struct.pack_into('<I', fixed, 24, 0xFFFFFFFF)
    if 'c' in fields:
        vals += struct.pack('<Q', csize)
        struct.pack_into('<I', fixed, 20, 0xFFFFFFFF)
    if 'o' in fields:
        vals += struct.pack('<Q', off)
        struct.pack_into('<I', fixed, 42, 0xFFFFFFFF)
    ents[0][2] = struct.pack('<HH', 0x0001, len(vals)) + vals
    struct.pack_into('<H', fixed, 30, len(ents[0][2]))
    _rewrite_cd(path, before, ents, eocd, cdoff)


def craft_zip64_missing(path):
    """The same saturation with no extra field at all, which is an entry
    saying a 3-byte member is 4,294,967,295 bytes long and offering nothing
    to correct it with."""
    _raw(path, [('a.txt', b'hi\n', 0), ('b.txt', b'there\n', 0)])
    before, ents, eocd, cdoff = _cd_entries(path)
    struct.pack_into('<II', ents[0][0], 20, 0xFFFFFFFF, 0xFFFFFFFF)
    ents[0][2] = b''
    struct.pack_into('<H', ents[0][0], 30, 0)
    _rewrite_cd(path, before, ents, eocd, cdoff)


def craft_zip64_short(path):
    """A 0x0001 field claiming to be there with room for one of the two
    saturated sizes.  read_extra's rule is "is there room", not "was the
    field saturated", so the uncompressed size is corrected and the
    compressed size is left saying 0xFFFFFFFF."""
    _raw(path, [('a.txt', b'hi\n', 0), ('b.txt', b'there\n', 0)])
    before, ents, eocd, cdoff = _cd_entries(path)
    fixed = ents[0][0]
    csize, usize = struct.unpack_from('<II', fixed, 20)
    struct.pack_into('<II', fixed, 20, 0xFFFFFFFF, 0xFFFFFFFF)
    ents[0][2] = struct.pack('<HH', 0x0001, 8) + struct.pack('<Q', usize)
    struct.pack_into('<H', fixed, 30, len(ents[0][2]))
    _rewrite_cd(path, before, ents, eocd, cdoff)


def craft_method99(path):
    _raw(path, [('m.txt', b'hello\n', 0)])
    data = bytearray(open(path, 'rb').read())
    for sig, off in ((b'PK\x03\x04', 8), (b'PK\x01\x02', 10)):
        struct.pack_into('<H', data, data.find(sig) + off, 99)
    open(path, 'wb').write(bytes(data))


def cmd_craft(which, path, *rest):
    fn = globals().get('craft_' + which.replace('-', '_'))
    if not fn:
        sys.exit('no such archive: ' + which)
    # Trailing arguments go to the forge, as ints where they look like ints:
    # bomb-ratio takes a size in MiB, and the suite needs one archive above
    # the expansion-ratio cap's size floor and one below it.
    fn(path, *[int(a) if a.isdigit() else a for a in rest])
    out('OK')


def cmd_crafts():
    for k in sorted(globals()):
        if k.startswith('craft_'):
            out(k[6:].replace('_', '-'))


# -------------------------------------------------------------- the tree

def cmd_tree(d):
    """The round-trip tree: every case the format or the security model has
    an opinion about."""
    os.makedirs(d, exist_ok=True)
    mk = lambda p: os.makedirs(os.path.join(d, p), exist_ok=True)
    wr = lambda p, b: open(os.path.join(d, p), 'wb').write(b)

    mk('a/b/c')
    mk('emptydir')			# an empty directory
    wr('a/hello.txt', b'hello, world\n')
    wr('a/b/c/deep.txt', b'nested\n')
    wr('empty', b'')			# an empty file
    wr('binary.dat', bytes(range(256)) * 40 + b'\0\0\0')
    wr('sp ace.txt', b'spaces in the name\n')
    # A directory and a file whose names contain ".." and escape nothing.
    # unsafe_name is shared between -T and -c, so a loosening of the ".."
    # rule is a loosening of the writer too, and without this the write
    # corpus held no such name and could not see it.  Both extractors diff
    # the round trip, so the name has to survive as itself.
    mk('a..b')
    wr('a..b/..x', b'two dots that climb nowhere\n')
    # A name that is not ASCII.  Written as UTF-8 bytes, which is what the
    # filesystem holds; the writer has to set general-purpose bit 11 or
    # zipfile decodes the name as cp437 and extracts a different file name
    # than the one that went in.
    wr('n\u00f6n-ascii.txt', b'a diaeresis in the member name\n')

    # A 200-character member path.  Nothing in ZIP limits a name to 255, but
    # every path component must still be a legal filename, so it is built out
    # of many short components rather than one long one.
    long = '/'.join(['dir%02d' % i for i in range(20)]) + '/' + 'n' * 80
    assert len(long) == 200, len(long)
    mk(os.path.dirname(long))
    wr(long, b'two hundred characters of path\n')

    # Compresses badly: urandom, so DEFLATE must give up and the writer must
    # fall back to STORE.
    wr('random.bin', os.urandom(300000))
    # Compresses extremely well, but honestly: a repeating pattern rather
    # than a run of zeros, so it stays under the expansion-ratio cap that
    # exists to stop bombs.  A file that only passes because the cap is
    # loose would not be testing the cap.
    wr('squishy.txt', b'the quick brown fox jumps over the lazy dog, '
       b'and the dog did not care at all about it.\n' * 12000)
    # 5 MB, mixed enough not to compress to nothing.
    blob = bytearray()
    x = 0x12345678
    while len(blob) < 5 * 1000 * 1000:
        x = (x * 1103515245 + 12345) & 0xffffffff
        blob += struct.pack('<I', x) + b'padding padding '
    wr('big5mb.bin', bytes(blob[:5 * 1000 * 1000]))
    out('OK')


# ------------------------------------------------------------------ dispatch

def main(argv):
    cmds = {k[4:].replace('_', '-'): v
            for k, v in globals().items() if k.startswith('cmd_')}
    if len(argv) < 2 or argv[1] not in cmds:
        sys.exit('usage: oracle.py {%s} [args...]' % '|'.join(sorted(cmds)))
    cmds[argv[1]](*argv[2:])


if __name__ == '__main__':
    main(sys.argv)
