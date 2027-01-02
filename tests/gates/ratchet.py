"""A pull request may shrink what the gates allow, never grow it, unless it says why.

    python3 -I ratchet.py <base commit>

CI runs the base commit's copy of this file, so a pull request cannot loosen
the ratchet itself. It compares the base commit's baseline, file classes and
configurations with the files git tracks in the working tree. These fail:

* a baseline row that is new, or allows more than the base's row did, unless
  it is a row whose line was edited or reformatted: the base row's count fell by
  as much, and its text became the new row's text (see successors);
* a classified.tsv row whose class changed, unless it went from a class no gate
  reads to one a gate reads, and a new row with a class no gate reads, except
  a C or C++ test source (cpp-test), which ships nothing;
* any change to a file under CONFIGS: the linter configurations, the hardening
  flags, the gates themselves with their pinned tools, and the workflows and
  CODEOWNERS that run and guard them.

They pass when a commit since the base, or the text in GATE_CHANGE_REASONS (CI
passes the pull request body), has a line that starts with "Gate-change:" and
gives a reason. The lines that would fail are printed either way, so the review
sees each one beside its reason, and on GitHub they are also warnings on the
run and lines in its summary.
"""

import collections
import difflib
import functools
import os
import re
import subprocess
import sys

BASELINE = "tests/gates/baseline.tsv"
MANIFEST = "tests/gates/classified.tsv"
# a path that ends in / covers every file under it
CONFIGS = (".shellcheckrc", "ruff.toml", ".luacheckrc", "plugins/.clang-tidy", "plugins/cmake/", "tests/gates/", ".github/")
UNREAD = {"data", "blob", "make", "cpp-test", "cpp-fixture"}
REASON = re.compile(r"^Gate-change:[ \t]*\S.*$", re.MULTILINE)
# the same threshold as gate.py's SAME_LINE, so a row the gate lets follow its line passes here too
SAME_LINE = 0.6


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, text=True, errors="surrogateescape", check=False)


def at_base(base, path):
    shown = git("show", f"{base}:{path}")
    return shown.stdout if shown.returncode == 0 else None


def in_tree(path):
    try:
        with open(path, encoding="utf-8", errors="surrogateescape") as f:
            return f.read()
    except FileNotFoundError:
        return None


def config_files(base):
    prefixes = [p for p in CONFIGS if p.endswith("/")]
    listed = set(git("ls-tree", "-r", "--name-only", base, "--", *prefixes).stdout.splitlines())
    listed |= set(git("ls-files", "--", *prefixes).stdout.splitlines())
    return sorted({p for p in listed if p not in (BASELINE, MANIFEST)} | {p for p in CONFIGS if not p.endswith("/")})


def rows(text, width):
    """Tab-separated rows of the given width, keyed by their first field or fields."""
    fields = (line.split("\t") for line in (text or "").splitlines())
    return {tuple(f[: width - 2]) if width == 6 else f[0]: f for f in fields if len(f) >= width}


def normalised(text):
    return " ".join(text.replace("\\\n", "").split())


@functools.cache
def spans(lines):
    """Each run of one to four lines, as a finding's text is joined, and where in the file it runs."""
    found = collections.defaultdict(list)
    for n in range(1, 5):
        for i in range(len(lines) - n + 1):
            found[normalised("\n".join(lines[i : i + n]))].append(range(i, i + n))
    return found


def squeezed(text):
    """The text without what a formatter adds, drops or moves: whitespace and so line breaks, line continuations, and the
    semicolons shfmt drops when it writes a one-line block out over several lines."""
    return re.sub(r"\\(?=\n|$)|[\s;]", "", text)


class Source:
    """A file's lines, and where a text runs in them once both are squeezed."""

    def __init__(self, lines):
        self.lines = tuple(lines)
        self.whole, self.firsts, self.lasts, self.framed, self.found = "", {}, {}, ["\n"], {}
        for line in self.lines:
            part = squeezed(line)
            if part:
                self.firsts[len(self.whole)] = len(self.framed)
                self.whole += part
                self.lasts[len(self.whole)] = len(self.framed)
                self.framed.append(line)
        self.framed.append("\n\n")

    def places(self, text):
        """Where the squeezed text runs in the squeezed file, as ranges of its characters."""
        if text not in self.found:
            sought, found = squeezed(text), []
            at = self.whole.find(sought) if sought else -1
            while at >= 0:
                found.append(range(at, at + len(sought)))
                at = self.whole.find(sought, at + 1)
            self.found[text] = found
        return self.found[text]

    def copies(self, text):
        """The first and last line of each run of whole lines that holds the text alone, squeezed, as indexes into framed."""
        return [(self.firsts[p.start], self.lasts[p.stop]) for p in self.places(text) if p.start in self.firsts and p.stop in self.lasts]


@functools.cache
def kept_lines(before, now):
    """Which line of the file now each unchanged line of the file before is, blank lines aside."""
    blocks = difflib.SequenceMatcher(None, before.framed, now.framed, autojunk=False).get_matching_blocks()
    return {a + i: b + i for a, b, size in blocks for i in range(size)}


def likeness(text, other):
    return difflib.SequenceMatcher(None, other, text, autojunk=False).ratio()


def edited(text, before, now):
    """What the statement with this text became when it was edited inside, or None. Each text stands once in its file, they are
    alike, and the first and last line and the lines around them are unchanged. So a statement elsewhere never is it."""
    places = before.copies(text)
    if len(places) != 1:
        return None
    first, last = places[0]
    start, *others = [kept_lines(before, now).get(n) for n in (first - 1, first, last, last + 1)]
    if start is None or None in others or (others[0], others[2]) != (start + 1, others[1] + 1):
        return None
    became = normalised("\n".join(now.framed[others[0] : others[1] + 1]))
    return became if len(now.copies(became)) == 1 and likeness(text, became) >= SAME_LINE else None


@functools.cache
def landed(row, revision, now):
    """The row's text as --update would have left it had every first-parent commit up to the revision run it, and the newest of
    those versions of the file that has it. They start at the commit before the row was written and end before the version that
    is the file now. No version when the text was ever in it more than once, since then the place of its findings is not known."""
    path, key, text = row.split("\t")[1], row.rsplit("\t", 2)[0] + "\t", row.rsplit("\t", 1)[1]
    log = ("log", "--first-parent", "--format=%H")
    written = git(*log, "-1", f"-S{row}", revision, "--", BASELINE).stdout.strip()
    later = git(*log, "--reverse", f"{written}..{revision}", "--", path).stdout.split() if written else []
    newest = Source([])
    for commit in (f"{written}^", written, *later) if written else ():
        source = Source(git("show", f"{commit}:{path}").stdout.splitlines())
        if newest.lines and source.lines == now.lines:
            break
        copies = len(source.copies(text))
        if copies > 1:
            return text, Source([])
        became = text if copies else edited(text, newest, source)
        if became and any(line.startswith(key) for line in git("show", f"{commit}:{BASELINE}").stdout.splitlines()):
            text, newest = became, source
        elif newest.lines:
            break
    return text, newest


def heirs(text, candidates, source):
    """The candidates that hold the finding of a line with this text. When the text is still in the file, squeezed, those are
    the candidates that share some of its characters, so a statement a formatter wrapped, joined or wrote out over any number
    of lines keeps its finding. Otherwise they are those on the lines of the file most like the text now, so an edited line
    keeps its finding."""
    old = source.places(text)
    held = [c for c in candidates if any(a.start < b.stop and b.start < a.stop for a in old for b in source.places(c))]
    if held:
        return held
    matcher = difflib.SequenceMatcher(None, autojunk=False)
    matcher.set_seq2(text)
    runs = spans(source.lines)
    best, score = (text, 1.0) if text in runs else (None, 0.0)
    for other in [] if best else sorted(runs):
        matcher.set_seq1(other)
        # the cheap upper bounds first, so a long file costs little once a close run is found
        if matcher.real_quick_ratio() > score and matcher.quick_ratio() > score and matcher.ratio() > score:
            best, score = other, matcher.ratio()
    if best is None or score < SAME_LINE:
        return []
    return [c for c in candidates if any(set(a) & set(b) for a in runs[best] for b in runs.get(c, ()))]


def successors(text, candidates, source, before):
    """The candidates an edit made of a line with this text, most alike first: its heirs, or else those of the text that landed
    edits made of it (see landed), or else the statement of any length that was edited where it stands (see edited)."""
    held = heirs(text, candidates, source)
    if not held and not source.copies(text):
        now, version = before(source)
        held = heirs(now, candidates, source) if now != text else []
        if not held and not source.copies(now):
            became = edited(now, version, source)
            held = [c for c in candidates if became and squeezed(c) == squeezed(became)]
    return sorted(held, key=lambda c: (-likeness(text, c), c))


def count(table, key):
    return int(table[key][4]) if key in table else 0


def grown_rows(base):
    before, after = rows(at_base(base, BASELINE), 6), rows(in_tree(BASELINE), 6)
    grown = {key: count(after, key) - count(before, key) for key in after}
    for old in sorted(key for key in before if count(before, key) > count(after, key)):
        spare = count(before, old) - count(after, old)
        new = {after[key][5]: key for key in grown if key[:3] == old[:3] and grown[key] > 0}
        text = in_tree(old[1]) if new else None
        for moved in successors(before[old][5], new, Source(text.splitlines()), functools.partial(landed, "\t".join(before[old]), base)) if text else []:
            shift = min(spare, grown[new[moved]])
            grown[new[moved]] -= shift
            spare -= shift
    return [f"baseline {' '.join(key[:3])}: {count(before, key)} -> {after[key][4]}: {after[key][5]}" for key, more in sorted(grown.items()) if more > 0]


def loosened(base):
    found = grown_rows(base)
    before, after = rows(at_base(base, MANIFEST), 2), rows(in_tree(MANIFEST), 2)
    for path, row in sorted(after.items()):
        old = before[path][1] if path in before else None
        if old is None and row[1] in UNREAD - {"cpp-test"}:
            found.append(f"classified {path}: new as {row[1]}, which no gate reads")
        elif old is not None and old != row[1] and not (old in UNREAD and row[1] not in UNREAD):
            found.append(f"classified {path}: {old} -> {row[1]}")
    for path in config_files(base):
        if at_base(base, path) != in_tree(path):
            found.append(f"config {path}: changed")
    return found


def annotate(found, reasons):
    """On GitHub, each loosening is a warning on the run and a line in its summary, not only a line in the log."""
    for line in found:
        print(f"::{'warning' if reasons else 'error'} title=Gate loosened::{line.replace('%', '%25')}")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as f:
            f.write("### What this pull request loosens in the gates\n\n")
            f.writelines(f"* `{line}`\n" for line in found)
            if reasons:
                f.write("\nReasons given:\n\n" + "".join(f"* {reason.strip()}\n" for reason in reasons))
            else:
                f.write("\nNo Gate-change: reason was given, so this fails.\n")


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    base = sys.argv[1]
    if git("cat-file", "-e", f"{base}^{{commit}}").returncode:
        sys.exit(f"ratchet: {base} is not a commit here; fetch the base branch's history")
    log = git("log", "--format=%B", f"{base}..HEAD").stdout
    reasons = REASON.findall(os.environ.get("GATE_CHANGE_REASONS", "") + "\n" + log)
    found = loosened(base)
    for line in found:
        print(f"{'note' if reasons else 'FAIL'} ratchet: {line}")
    for reason in reasons if found else []:
        print(f"     {reason.strip()}")
    if found and os.environ.get("GITHUB_ACTIONS"):
        annotate(found, reasons)
    if found and not reasons:
        print("Each line above loosens a gate. Fix it, or add a line that starts with Gate-change: and says why, to a commit or the pull request body.")
        sys.exit(1)
    if not found:
        print("ok   ratchet: nothing the gates allow has grown")


main()
