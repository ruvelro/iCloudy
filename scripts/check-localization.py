#!/usr/bin/env python3
"""Checks Resources/en.lproj/Localizable.strings against the string literals of Sources/, three ways.

The English table is written by hand and nothing compiles it, so it drifts from the code without anybody noticing:

- Orphans: keys no literal can produce any more. A sentence that is reworded or deleted in the code leaves its
  translation behind, where it reads as if it were in use. A key is reachable when some literal in the sources, with
  each interpolation `\\(...)` standing for one format specifier, spells it exactly. Keys built at run time from a
  literal elsewhere (an enum's raw value, a preset's title) are literals too, so they are found the same way.
- Untranslated: literals the code hands to the localization (`L("…")`, `Text("…")`, `Button("…")`, `.help("…")` and
  the other views that take a LocalizedStringKey), interpolated ones included, that no English key or plural entry
  matches, so they show in Spanish in English.
- Mismatched: a key and its translation that disagree on the format specifiers. A `%lld` translated as `%@` is not a
  wording slip but a crash, or garbage, when the string is formatted.

    python3 scripts/check-localization.py                 # prints all three and exits 1 if there are any
    python3 scripts/check-localization.py --baseline FILE [--missing-baseline FILE]   # fails only on new ones (CI)
    python3 scripts/check-localization.py --write-baseline FILE
    python3 scripts/check-localization.py --write-missing-baseline FILE

scripts/localization-orphans.txt and scripts/localization-missing.txt list, one repr() per line, the orphans and the
untranslated keys there were when each check was added, so that CI catches new ones without deleting translations
nobody has reviewed or translating in a hurry. Remove a line once it no longer applies; the script says which ones. A
mismatch has no baseline: there was none when the check was added, and there must not be one.
"""
import pathlib, plistlib, re, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
TABLE = ROOT / "Resources" / "en.lproj" / "Localizable.strings"
PLURALS = ROOT / "Resources" / "en.lproj" / "Localizable.stringsdict"
SOURCES = ROOT / "Sources"
HOLE = "\u0000"  # what an interpolation and a format specifier both become

SPECIFIER = re.compile(r"%(?:(\d+)\$)?(lld|ld|llu|lu|d|i|u|@|lf|f|\.\d+lf|\.\d+f|s)")
# The argument each specifier reads, which is what has to agree between a key and its translation: an object, a
# 64-bit integer, a 32-bit one, a double or a C string. `%ld` is 64 bits on every Mac iCloudy runs on.
KIND = {"@": "@", "lld": "q", "ld": "q", "llu": "q", "lu": "q", "d": "i", "i": "i", "u": "i", "f": "f", "lf": "f",
        "s": "s"}
# Where a literal is a localization key: L(…), the views and modifiers that take a LocalizedStringKey as their first
# argument, and LocalizedStringKey(…) itself. `Text(verbatim:)` and `keyboardShortcut("x")` do not match.
KEYED = re.compile(r"(?:(?<![\w.])(?:L|Text|Button|Label|Toggle|Picker|TextField|SecureField|Section|Menu|Link|Stepper"
                   r"|LabeledContent|GroupBox|DisclosureGroup|ContentUnavailableView|ProgressView|DatePicker|Window"
                   r"|CommandMenu|LocalizedStringKey)"
                   r"|\.(?:help|navigationTitle|accessibilityLabel|accessibilityHint|accessibilityValue"
                   r"|confirmationDialog|alert))\(\s*$")


def kind(match):
    form = match.group(2)
    return KIND.get(form) or ("f" if form.endswith("f") else form)


def literal_spans(text):
    """Every string literal of a Swift file as (value, start, end), interpolations replaced by HOLE, escapes resolved;
    start is the offset of the opening quote and end the offset just past the closing one."""
    found, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i); i = n if j < 0 else j; continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2); i = n if j < 0 else j + 2; continue
        if text.startswith('"""', i):
            j = text.find('"""', i + 3)
            if j < 0: break
            found.append((_unescape(text[i + 3:j]), i, j + 3)); i = j + 3; continue
        if c == '"':
            start, out, i = i, [], i + 1
            while i < n and text[i] != '"' and text[i] != "\n":
                if text[i] == "\\" and i + 1 < n:
                    if text[i + 1] == "(":
                        depth, i = 1, i + 2
                        while i < n and depth:
                            if text[i] == "(": depth += 1
                            elif text[i] == ")": depth -= 1
                            elif text[i] == '"':  # a literal inside the interpolation
                                i += 1
                                while i < n and text[i] != '"':
                                    i += 2 if text[i] == "\\" else 1
                            i += 1
                        out.append(HOLE); continue
                    out.append(text[i:i + 2]); i += 2; continue
                out.append(text[i]); i += 1
            found.append((_unescape("".join(out)), start, i + 1)); i += 1; continue
        i += 1
    return found


def literals(text):
    """Every string literal of a Swift file, interpolations replaced by HOLE, escapes resolved."""
    return [value for value, _, _ in literal_spans(text)]


def keyed_literals(text):
    """The literals of a Swift file that are looked up in the table, each as (value, line)."""
    found = []
    for value, start, end in literal_spans(text):
        if not KEYED.search(text[max(0, start - 60):start]):
            continue
        # `Text("a" + b)` concatenates first and shows the result verbatim: not a key.
        if text[end:end + 40].lstrip().startswith("+"):
            continue
        # Only letters make a sentence; "\(count)" or " · " alone are not translated.
        if not any(ch.isalpha() for ch in value):
            continue
        found.append((value, text.count("\n", 0, start) + 1))
    return found


def _unescape(s):
    return (s.replace('\\"', '"').replace("\\n", "\n").replace("\\t", "\t").replace("\\r", "\r")
             .replace("\\\\", "\\"))


def normalise(key, typed=False):
    """The key as a literal spells it: every specifier a HOLE. With `typed`, each HOLE is followed by the kind of
    argument it reads (KIND), so `%@` and `%lld` no longer look alike."""
    return SPECIFIER.sub(lambda m: HOLE + kind(m) if typed else HOLE, key.replace("%%", "%"))


def arguments(text):
    """The kinds of argument a format string reads, in argument order: positional ones (`%2$@`) by their number."""
    found = [(int(m.group(1)) if m.group(1) else None, kind(m)) for m in SPECIFIER.finditer(text.replace("%%", ""))]
    if any(position is not None for position, _ in found):
        return [k for _, k in sorted(found, key=lambda item: item[0] or 0)]
    return [k for _, k in found]


def read_baseline(path):
    import ast
    return {ast.literal_eval(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()}


def compare(found, path, what):
    """Prints the entries of `found` the baseline at `path` does not list, and the ones it lists that are gone."""
    accepted = read_baseline(path)
    new = [key for key in found if key not in accepted]
    for key in sorted(accepted - set(found)):
        print(f"No longer {what}, remove from {path.name}: {key!r}")
    for key in new:
        print(f"New {what} key: {key!r}")
    print(f"{len(found)} {what} keys, {len(accepted)} accepted in {path.name}, {len(new)} new.")
    return new


def main(argv):
    def option(name):
        return pathlib.Path(argv[argv.index(name) + 1]) if name in argv else None

    table = plistlib.loads(TABLE.read_bytes()) if TABLE.read_bytes().lstrip().startswith(b"<") else _strings(TABLE)
    known, used = set(), {}
    for path in sorted(SOURCES.rglob("*.swift")):
        text = path.read_text(encoding="utf-8")
        known.update(literals(text))
        for value, line in keyed_literals(text):
            used.setdefault(value, f"{path.relative_to(ROOT)}:{line}")
    plural_keys = set(plistlib.loads(PLURALS.read_bytes())) if PLURALS.exists() else set()
    orphans = sorted(key for key in table if key not in known and normalise(key) not in known and key not in plural_keys)
    reachable = set(table) | {normalise(key) for key in table} | {normalise(key) for key in plural_keys}
    # An untranslated key is shown as the code spells it, %@ for each interpolation: its type is not known here.
    where = {value.replace(HOLE, "%@"): place for value, place in used.items() if value not in reachable}
    missing = sorted(where)
    mismatched = sorted(key for key, value in table.items() if arguments(key) != arguments(value))

    for name, keys in (("--write-baseline", orphans), ("--write-missing-baseline", missing)):
        if path := option(name):
            path.write_text("".join(repr(key) + "\n" for key in keys), encoding="utf-8")
            print(f"Wrote {len(keys)} keys to {path}.")
    if option("--write-baseline") or option("--write-missing-baseline"):
        return 0

    for key in mismatched:
        print(f"Format specifiers differ: {key!r} ({''.join(arguments(key)) or '-'}) = {table[key]!r} "
              f"({''.join(arguments(table[key])) or '-'})")
    if option("--baseline"):
        failed = bool(compare(orphans, option("--baseline"), "orphaned"))
        if option("--missing-baseline"):
            new = compare(missing, option("--missing-baseline"), "untranslated")
            for key in new:
                print(f"  used at {where[key]}")
            failed = failed or bool(new)
        return 1 if failed or mismatched else 0
    for key in orphans:
        print(f"Orphan: {key!r}")
    for key in missing:
        print(f"Untranslated: {key!r} ({where[key]})")
    print(f"{len(orphans)} of {len(table)} English keys match no literal in Sources/; {len(missing)} keys used in "
          f"Sources/ have no English entry; {len(mismatched)} translations disagree with their key's specifiers.",
          file=sys.stderr)
    return 1 if orphans or missing or mismatched else 0


def _strings(path):
    """A .strings file in the old-style plist syntax, which plistlib does not read."""
    import subprocess, json
    out = subprocess.run(["plutil", "-convert", "json", "-o", "-", str(path)], check=True, capture_output=True).stdout
    return json.loads(out)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
