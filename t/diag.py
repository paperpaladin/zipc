#!/usr/bin/env python3
"""Every diagnostic zipc.c can print, against the ones a run provoked.

usage: diag.py zipc.c [diag.log]

With one argument it lists the inventory.  With two it reads the log zipc
appends to when $ZIPC_DIAGLOG is set -- one line per diagnostic, the format
string or the refusal reason rather than the rendered line -- and reports
which of the messages in the source that run reached.  The last line is
`diag REACHED TOTAL`, which t/run.sh asserts against literals.

Why it is a separate file and not a grep in run.sh: sqlr read every error
format string out of its own source and found 28 of 68 reached, so forty
error paths had been compiled and never executed by 11,982 invocations.  Five
of its bounds checks had no file aimed at them and two guards could not fire
at any input.  A suite's pass count says nothing about that, because an error
path nothing provokes is not a failing assertion -- it is an absent one.

The unit is a distinct message text, not a call site.  Three sites share
`warn_("%s: %s", ...)` and nothing in the log can tell them apart; those are
reported separately rather than counted as reached, since a pattern that is
all conversions matches any line at all.

A message text that several sites share hides all but one of them: the text
is reached as soon as any one site prints it, and the others are then
indistinguishable from provoked.  cc found twelve call sites that had never
fired that way, 26 of its 125 sharing text with a twin.  So the summary line
carries a third number, the call sites behind those messages, and the groups
that share a text are printed.  A site added beside a provoked twin moves
that number and nothing else here would notice it.

Keying the inventory on line numbers instead is the obvious repair and the
wrong one, which is cc's note rather than mine: the key then changes on every
edit above it, so the reached set is thrown away whenever the file moves, and
two sites on one line still collide.
"""
import re
import sys

# Diagnostics go through exactly four reporters in zipc.c, and the argument
# holding the text is the first for three of them and the second for refuse().
REPORTERS = {"die": 0, "bad": 0, "warn_": 0, "refuse": 1}

# `return "..."` literals that are not diagnostics.  Listed by their exact
# text, and each one must still be in the source or this script exits 2: a
# deny-list that silently stops matching is how a denominator goes stale.
# These three are method_name()'s output, which -tv prints on stdout as part
# of a listing.
NOT_DIAGNOSTICS = ["stor", "defl", "????"]

# The usage text is not in the inventory.  It is one block printed by two
# sites for any unknown flag and for no mode at all, so it says nothing about
# which condition was met, and -D and -Z reach it rather than a message of
# their own.
USAGE_MARKER = "usage: zipc -c0"


def unescape(lit):
    out = []
    i = 0
    while i < len(lit):
        if lit[i] == "\\" and i + 1 < len(lit):
            out.append({"n": "\n", "t": "\t", '"': '"', "\\": "\\"}
                       .get(lit[i + 1], lit[i + 1]))
            i += 2
        else:
            out.append(lit[i])
            i += 1
    return "".join(out)


LIT = re.compile(r'"((?:[^"\\]|\\.)*)"')


def decomment(src):
    """Comments blanked, newlines kept so line numbers still hold.  Without
    this the comment above die() reads as a call to it with its text in a
    variable, which is one line of a report describing nothing."""
    out = []
    i = 0
    while i < len(src):
        two = src[i:i + 2]
        if two == "/*":
            end = src.find("*/", i + 2)
            end = len(src) if end < 0 else end + 2
            out.append("".join(c if c == "\n" else " "
                               for c in src[i:end]))
            i = end
        elif two == "//":
            end = src.find("\n", i)
            end = len(src) if end < 0 else end
            out.append(" " * (end - i))
            i = end
        elif src[i] == '"':
            m = LIT.match(src, i)
            if m:
                out.append(m.group(0))
                i = m.end()
            else:
                out.append(src[i])
                i += 1
        else:
            out.append(src[i])
            i += 1
    return "".join(out)


def literal_at(src, pos):
    """The concatenated C string literal starting at or after pos, or None if
    what comes first is anything else (a variable, a cast, a call)."""
    m = LIT.match(src, pos)
    if not m:
        # Only whitespace may sit between pos and the literal.
        rest = src[pos:]
        lead = len(rest) - len(rest.lstrip())
        m = LIT.match(src, pos + lead)
        if not m:
            return None
    text = unescape(m.group(1))
    end = m.end()
    while True:
        rest = src[end:]
        lead = len(rest) - len(rest.lstrip())
        m2 = LIT.match(src, end + lead)
        if not m2:
            return text
        text += unescape(m2.group(1))
        end = m2.end()


def split_args(src, open_paren):
    """Top-level argument positions of the call whose '(' is at open_paren."""
    depth = 0
    starts = [open_paren + 1]
    i = open_paren
    while i < len(src):
        c = src[i]
        if c == '"':
            m = LIT.match(src, i)
            i = m.end() if m else i + 1
            continue
        if c == "'":
            i += 2 if src[i + 1] != "\\" else 3
            i += 1
            continue
        if c in "([":
            depth += 1
        elif c in ")]":
            depth -= 1
            if depth == 0:
                return starts
        elif c == "," and depth == 1:
            starts.append(i + 1)
        i += 1
    return starts


def inventory(path):
    raw = open(path, encoding="utf-8").read()
    src = decomment(raw)
    msgs = {}                   # text -> list of line numbers
    skipped = []                # call sites whose text is a variable

    def line_of(pos):
        return src.count("\n", 0, pos) + 1

    for name, argno in REPORTERS.items():
        for m in re.finditer(r"\b" + re.escape(name) + r"\s*\(", src):
            # The definition rather than a call.
            head = src.rfind("\n", 0, m.start())
            if "static void " + name in src[head:m.start() + len(name) + 2]:
                continue
            starts = split_args(src, m.end() - 1)
            if argno >= len(starts):
                skipped.append((line_of(m.start()), name))
                continue
            text = literal_at(src, starts[argno])
            if text is None:
                skipped.append((line_of(m.start()), name))
                continue
            msgs.setdefault(text, []).append(line_of(m.start()))

    # Reasons: a function returning why-not, reported by the caller.  The
    # decoder alone has twenty-six of these and they are the error paths most
    # likely never to have been run.
    for m in re.finditer(r"\breturn\s+(?=\")", src):
        text = literal_at(src, m.end())
        if text is None or USAGE_MARKER in text:
            continue
        if text in NOT_DIAGNOSTICS:
            continue
        msgs.setdefault(text, []).append(line_of(m.start()))

    for e in NOT_DIAGNOSTICS:
        if '"%s"' % e not in src:
            sys.exit("diag.py: %r is excluded as not a diagnostic and is no "
                     "longer in %s: re-read the list" % (e, path))
    return msgs, skipped


def sites(msgs):
    """Call sites, not distinct texts.  The difference is what a shared
    message text hides."""
    return sum(len(v) for v in msgs.values())


def main(argv):
    if len(argv) < 2:
        sys.exit(__doc__)
    msgs, skipped = inventory(argv[1])
    # A message that is nothing but conversions cannot be told from another
    # one in the log.  Counted apart rather than as reached.
    generic = sorted(t for t in msgs
                     if not re.search(r"\w{3}", re.sub(
                         r"%[-#0-9.lhz]*[a-zA-Z]", "", t)))
    if len(argv) < 3:
        for t in sorted(msgs):
            print("%-5s %s" % (",".join(str(n) for n in msgs[t]), t))
        print("diag - %d %d" % (len(msgs), sites(msgs)))
        return 0

    seen = set()
    for line in open(argv[2], encoding="utf-8", errors="replace"):
        seen.add(line.rstrip("\n"))
    stray = sorted(seen - set(msgs))
    reached = sorted(t for t in msgs if t in seen and t not in generic)
    unreached = sorted(t for t in msgs if t not in seen and t not in generic)

    for t in unreached:
        print("not provoked: %-5s %s" %
              (",".join(str(n) for n in msgs[t]), t))
    for t in generic:
        print("indistinguishable: %-5s %s" %
              (",".join(str(n) for n in msgs[t]), t))
    for t in stray:
        # A line in the log that is in no inventory entry means the
        # extraction above missed a site, so the denominator is wrong.
        print("EXTRACTION MISSED: %s" % t)
    for ln, name in skipped:
        print("note: %s() at line %d names its text in a variable" %
              (name, ln))
    for t in sorted(msgs, key=lambda t: msgs[t]):
        if len(msgs[t]) > 1:
            print("shared by %d sites: %-5s %s" %
                  (len(msgs[t]), ",".join(str(n) for n in msgs[t]), t))
    print("diag %d %d %d" %
          (len(reached), len(msgs) - len(generic), sites(msgs)))
    return 1 if stray else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
