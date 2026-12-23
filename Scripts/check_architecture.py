"""Architecture checker for Domain/ and Application/.

Usage:
    env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --no-project python -I \
        Scripts/check_architecture.py [--root <dir>] [--allowlist <file>]

Checks, for every *.swift file under <root>/Domain and <root>/Application:
  (a) no `import` of AppKit/CoreGraphics/AVFoundation/Carbon/ApplicationServices/WhisperKit/FoundationModels
  (b) no reference to a denylisted symbol (word-boundary match, after comment stripping)

Known violations are listed in an allowlist, one entry per line:
    <path relative to --root>:<Symbol or imported module>:<count>:<phase-note>
Lines starting with '#' and blank lines are ignored. A violation is allowed when an
entry exists with count >= occurrences. More occurrences than count fails, and an entry
that matches nothing (stale) fails.

Comment stripping skips string literals. Contents of plain single-line string literals
are not code and are not reported (interpolations `\\( ... )` are code). Multi-line
(\"\"\"...\"\"\") and raw (#"..."#) strings are kept verbatim and scanned as code.

Exit status: 0 clean, 1 violations / stale allowlist entries, 2 configuration error.
"""
import argparse
import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LAYERS = ("Domain", "Application")

FORBIDDEN_IMPORTS = (
    "AppKit", "CoreGraphics", "AVFoundation", "Carbon",
    "ApplicationServices", "WhisperKit", "FoundationModels",
)

FORBIDDEN_SYMBOLS = (
    # concrete adapters
    "WhisperKitTranscriber", "LocalCleaner", "RuleCleaner", "Recorder", "PasteInserter",
    "SecureInputGuard", "HotkeyMonitor", "PermissionManager", "Metrics", "UserDictionary",
    # persistence / I/O living inside Foundation
    "UserDefaults", "FileManager",
    # AppKit types (defence in depth; the import ban is the primary guard).
    # NSLock / NSError / NSRange are Foundation and intentionally allowed.
    "NSApplication", "NSApp", "NSApplicationDelegate", "NSMenu", "NSMenuDelegate",
    "NSMenuItem", "NSStatusItem", "NSStatusBar", "NSAlert", "NSPasteboard",
    "NSPasteboardItem", "NSWorkspace", "NSTextField", "NSImage", "NSColor", "NSEvent",
    "NSWindow", "NSView", "NSButton", "NSFont", "NSRunningApplication",
)

IMPORT_RE = re.compile(
    r"^[ \t]*(?:@\w+(?:\([^)]*\))?[ \t]+)*"
    r"(?:(?:public|internal|package|private|fileprivate)[ \t]+)?"
    r"import[ \t]+(?:(?:typealias|struct|class|enum|protocol|let|var|func)[ \t]+)?"
    r"(" + "|".join(FORBIDDEN_IMPORTS) + r")\b"
)
SYMBOL_RE = re.compile(r"\b(?:" + "|".join(FORBIDDEN_SYMBOLS) + r")\b")
BLANK_RE = re.compile(r"[^\n]")


def strip_comments(src):
    """Return src with comments and plain-string contents blanked, newlines preserved."""
    out = []
    n = len(src)

    def blank(s):
        return BLANK_RE.sub(" ", s)

    def skip_block_comment(i):
        depth = 0
        j = i
        while j < n:
            if src.startswith("/*", j):
                depth += 1
                j += 2
            elif src.startswith("*/", j):
                depth -= 1
                j += 2
                if depth == 0:
                    break
            else:
                j += 1
        out.append(blank(src[i:j]))
        return j

    def string_start(i):
        """Return (hashes, quotes) if a string literal opens at i, else None."""
        h = 0
        while i + h < n and src[i + h] == "#":
            h += 1
        if i + h < n and src[i + h] == '"':
            return h, (3 if src.startswith('"""', i + h) else 1)
        return None

    def scan_verbatim_string(i, h, quotes):
        # Multi-line and raw strings are kept as code (conservative).
        if h == 0:
            j = i + 3
            while j < n:
                if src[j] == "\\":
                    j += 2
                elif src.startswith('"""', j):
                    j += 3
                    break
                else:
                    j += 1
            j = min(j, n)
        else:
            close = '"' * quotes + "#" * h
            k = src.find(close, i + h + quotes)
            j = n if k < 0 else k + len(close)
        out.append(src[i:j])
        return j

    def scan_plain_string(i):
        out.append('"')
        j = i + 1
        while j < n:
            ch = src[j]
            if ch == "\\":
                if src.startswith("\\(", j):
                    out.append("  ")
                    j = scan_code(j + 2, True)
                    out.append(" ")
                else:
                    out.append(blank(src[j:j + 2]))
                    j += 2
            elif ch == '"':
                out.append('"')
                return j + 1
            elif ch == "\n":
                return j  # unterminated: let code resume at the newline
            else:
                out.append(" ")
                j += 1
        return j

    def scan_code(i, interpolation):
        depth = 0
        while i < n:
            c = src[i]
            if src.startswith("//", i):
                j = src.find("\n", i)
                if j < 0:
                    j = n
                out.append(" " * (j - i))
                i = j
            elif src.startswith("/*", i):
                i = skip_block_comment(i)
            elif c == '"' or c == "#":
                st = string_start(i)
                if st is None:
                    out.append(c)
                    i += 1
                elif st == (0, 1):
                    i = scan_plain_string(i)
                else:
                    i = scan_verbatim_string(i, st[0], st[1])
            else:
                if c == "(":
                    depth += 1
                elif c == ")":
                    if interpolation and depth == 0:
                        return i + 1
                    depth = max(depth - 1, 0)
                out.append(c)
                i += 1
        return i

    scan_code(0, False)
    return "".join(out)


def find_violations(text):
    """Return a list of (line_number, symbol) for one file's source text."""
    found = []
    for ln, line in enumerate(strip_comments(text).split("\n"), 1):
        m = IMPORT_RE.match(line)
        if m:
            found.append((ln, m.group(1)))
        for m in SYMBOL_RE.finditer(line):
            found.append((ln, m.group(0)))
    return found


def load_allowlist(path):
    """Return ({(file, symbol): (count, note, lineno)}, [errors])."""
    entries = {}
    errors = []
    with open(path, encoding="utf-8") as f:
        for lineno, raw in enumerate(f, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split(":", 3)
            if len(parts) != 4 or not all(p.strip() for p in parts):
                errors.append("%s:%d: malformed entry (want path:Symbol:count:phase-note)" % (path, lineno))
                continue
            file_, symbol, count, note = (p.strip() for p in parts)
            if not count.isdigit() or int(count) < 1:
                errors.append("%s:%d: count must be a positive integer: %r" % (path, lineno, count))
                continue
            key = (file_, symbol)
            if key in entries:
                errors.append("%s:%d: duplicate entry for %s:%s" % (path, lineno, file_, symbol))
                continue
            entries[key] = (int(count), note, lineno)
    return entries, errors


def collect(root):
    """Return {(relpath, symbol): [line, ...]} for all files under Domain/ and Application/."""
    hits = {}
    for layer in LAYERS:
        for dirpath, dirnames, filenames in os.walk(os.path.join(root, layer)):
            dirnames.sort()
            for name in sorted(filenames):
                if not name.endswith(".swift"):
                    continue
                full = os.path.join(dirpath, name)
                rel = os.path.relpath(full, root).replace(os.sep, "/")
                with open(full, encoding="utf-8", errors="replace") as f:
                    text = f.read()
                for ln, symbol in find_violations(text):
                    hits.setdefault((rel, symbol), []).append(ln)
    return hits


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", default=os.path.join(REPO, "Sources", "DictationCore"),
                    help="directory containing Domain/ and Application/")
    ap.add_argument("--allowlist", default=os.path.join(REPO, "Scripts", "architecture-allowlist.txt"),
                    help="known-violation allowlist")
    args = ap.parse_args(argv)

    config_errors = []
    for layer in LAYERS:
        if not os.path.isdir(os.path.join(args.root, layer)):
            config_errors.append("required directory missing: %s" % os.path.join(args.root, layer))
    if not os.path.isfile(args.allowlist):
        config_errors.append("allowlist not found: %s" % args.allowlist)
    allowlist = {}
    if not config_errors:
        allowlist, errs = load_allowlist(args.allowlist)
        config_errors.extend(errs)
    if config_errors:
        for e in config_errors:
            print("ERROR: " + e)
        return 2

    hits = collect(args.root)
    problems = []
    allowed = 0
    for (rel, symbol), lines in sorted(hits.items()):
        entry = allowlist.get((rel, symbol))
        if entry is None:
            for ln in lines:
                problems.append("%s:%d:%s: forbidden (not in allowlist)" % (rel, ln, symbol))
        elif len(lines) > entry[0]:
            for ln in lines:
                problems.append("%s:%d:%s: %d occurrence(s) exceed allowlisted count %d"
                                % (rel, ln, symbol, len(lines), entry[0]))
        else:
            allowed += len(lines)
    for (rel, symbol), (count, note, lineno) in sorted(allowlist.items(), key=lambda kv: kv[1][2]):
        if (rel, symbol) not in hits:
            problems.append("%s:%d: stale allowlist entry %s:%s:%d (no such occurrence; remove it)"
                            % (args.allowlist, lineno, rel, symbol, count))

    if problems:
        print("Architecture check FAILED (%d problem(s)):" % len(problems))
        for p in problems:
            print("  " + p)
        return 1
    print("Architecture check passed (%d allowlisted occurrence(s))." % allowed)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
