#!/usr/bin/env bash
# gate/environment.sh: a bench says which machine it runs on, and checks that
# its own text means the same on every machine.
#
# It prints one line with the system, the version of bash, the grep in use and
# how that grep reads \t, so that a saved run says where it was made. Then it
# reads the script that loads it and refuses to start if a grep pattern in it has
# an escape or an anchor that POSIX does not define. grep '^\t' is the plain
# example. The grep of macOS takes \t for a tab and the one of Linux takes it for
# the letter t, so the same row passes on one and fails on the other.
#
# A bench loads it right after the line with its name:
#     . "$(dirname "$0")/environment.sh"
# It is loaded and not run, so that the exit in here ends the whole bench.
#
# It has two more checks: a script that loads a file that is not in git, and
# BASH_SOURCE in a script for sh. gate/environment-test.sh runs the three on
# every script of gate/.

environment_tab() {
	local n
	n="$(printf 'x\ty\n' | grep -c '^x\ty$' 2>/dev/null || echo 0)"  # ENVIRONMENT-PROBE
	[ "${n}" = "1" ] && echo 'a tab' || echo 'the letter t'
}

undefined_patterns() {
	python3 - "$@" <<'PATTERNS'
import re, sys

# Escapes that POSIX defines neither in basic nor in extended expressions.
ESC = re.compile(r"\\[tsdwSDW]")
# A dollar before the quote, as in $'\t', is the form that works everywhere,
# because bash turns the escape into a tab before grep sees it. It is left out.
#
# What this does not see: a pattern without quotes, since there is no telling
# where it ends, and patterns given with `grep -e` or `grep -f`, which this
# tree does not use. Long options are read. `--extended-regexp` matters because
# it changes the language.
GREP = re.compile(r"\b(e?grep)\b((?:[ \t]+(?:--?[^ \t'\"]*|[0-9]+))*)[ \t]*(\$?)(['\"])(.*?)\4")

# A `$` or a `^` in the middle of an extended expression. POSIX does not say
# what it means there: the grep of macOS reads an anchor, and the one of
# Linux a literal. In a basic expression both read a literal, so only
# extended ones are looked at.
#
# What is not counted:
#   - the places where both read an anchor: a `$` before `)` or `|`, and a `^`
#     after `(` or `|`;
#   - what is inside brackets, where both read a literal;
#   - a `$` followed by `{` or `(`. In double quotes the shell expands it and
#     grep never sees it. In single quotes this tree uses it only in basic
#     expressions.
ANCHOR = re.compile(r"(?<!\\)[$^]")
# In single quotes every `$` belongs to the pattern. In double quotes
# some belong to the shell, and those are taken out before the
# anchors are looked for.
EXPANSION = re.compile(r"\$[({?@*#\-$!0-9A-Za-z_]")
# Inside brackets both are literals.
BRACKET = re.compile(r"\[\[:[a-z]+:\]\]|\[[^\]]*\]")
# A `grep` right after a letter, as in the text `\ngrep` inside a string, is not
# seen. If that text is written to a file, the file has to be read by name.


def without_expansions(p):
    return EXPANSION.sub("  ", p)


def undefined_anchor(p, quote, flags):
    # --extended-regexp and --basic-regexp say which language it is.
    extended = "E" in flags or "egrep" in flags or "--extended-regexp" in flags
    if "--basic-regexp" in flags:
        extended = False
    if not extended:
        return False
    clean = BRACKET.sub("  ", p if quote == "'" else without_expansions(p))
    for m in ANCHOR.finditer(clean):
        i = m.start()
        if clean[i] == "$":
            if i == len(clean) - 1 or clean[i + 1:i + 2] in (")", "|", "{", "("):
                continue
        else:
            if i == 0 or (i > 0 and clean[i - 1] in "(|"):
                continue
        return True
    return False


for f in sys.argv[1:]:
    try:
        text = open(f, errors="ignore").read()
    except OSError:
        continue
    for number, line in enumerate(text.splitlines(), 1):
        if "ENVIRONMENT-PROBE" in line:
            continue
        # A comment is not run.
        if line.lstrip().startswith("#"):
            continue
        for m in GREP.finditer(line):
            if m.group(3) == "$":
                continue
            flags = m.group(2) + (" egrep" if m.group(1) == "egrep" else "")
            if ESC.search(m.group(5)) or undefined_anchor(m.group(5), m.group(4), flags):
                print("%s:%d: %s" % (f, number, line.strip()[:100]))
PATTERNS
}

# The second check: a script that loads a file git does not track works here
# and fails in a clone. A file that the script itself writes, in a temporary
# folder, is not one of those.
untracked_loads() {
	python3 - "$@" <<'LOADS'
import os, re, subprocess, sys

LOAD = re.compile(r"^\s*(?:\.|source)\s+(.+?)\s*$")

ROOT = subprocess.run(["git", "rev-parse", "--show-toplevel"],
                      capture_output=True, text=True,
                      cwd=os.path.dirname(os.path.abspath(sys.argv[1])) if len(sys.argv) > 1 else ".").stdout.strip()
if not ROOT:
    print("the root of the repository was not found, so no path can be looked up in git")
    sys.exit(0)
REDIR = re.compile(r"\s*(?:[0-9]?>>?|[0-9]?<|2>&1|>&2)\s*\S+.*$")

def resolve(a, file):
    a = REDIR.sub("", a.strip())
    if a.startswith('"') and a.endswith('"'):
        a = a[1:-1]
    for old, new in (
        ('$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)', "gate"),
        ('$(dirname "${BASH_SOURCE[0]}")', "gate"),
        ('$(cd "$(dirname "$0")" && pwd)', "gate"),
        ('$(dirname "$0")', "gate"),
        ("${GATE_DIR}", "gate"), ("$GATE_DIR", "gate"),
        ("${HERE}", "gate"), ("$HERE", "gate"),
        ("${REPO_DIR}/gate", "gate"), ("${ROOT}/gate", "gate"),
    ):
        a = a.replace(old, new)
    return a

for f in sys.argv[1:]:
    try:
        lines = open(f, errors="ignore").read().splitlines()
    except OSError:
        continue
    # The variables that the script points at a temporary folder, by their
    # assignment.
    temporary = set()
    assigned = {}
    for l in lines:
        m = re.match(r"^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$", l)
        if not m:
            continue
        value = m.group(2).strip().strip('"')
        assigned.setdefault(m.group(1), value)
        if re.search(r"mktemp|\$\{TMPDIR|/tmp|\$\{BENCH\}|\$\{WORK\}|out/", m.group(2)):
            temporary.add(m.group(1))
    for number, l in enumerate(lines, 1):
        if l.lstrip().startswith("#"):
            continue
        m = LOAD.match(l)
        if not m:
            continue
        path = resolve(m.group(1), f)
        # A variable that is set in the same file is replaced by its value once,
        # so that a path of the tree is judged and not left as unknown.
        if "$" in path:
            v = re.search(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", path)
            if v and v.group(1) in assigned:
                candidate = resolve(path.replace("${%s}" % v.group(1), assigned[v.group(1)])
                                    .replace("$%s" % v.group(1), assigned[v.group(1)]), f)
                if "$" not in candidate:
                    path = candidate
        if "$" in path:
            v = re.search(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", path)
            if v and v.group(1) in temporary:
                continue
            print("%s:%d: loads a path with a variable of unknown value: %s" % (f, number, path))
            continue
        # The paths are relative to the root of the repository, and a bench
        # changes folder while it runs, so git is told where the root is.
        r = subprocess.run(["git", "-C", ROOT, "ls-files", "--error-unmatch", path],
                           capture_output=True, text=True)
        if r.returncode != 0:
            print("%s:%d: loads %s, which is not in git" % (f, number, path))
LOADS
}

# The third check: BASH_SOURCE in a script that asks for sh. On Linux sh is
# often dash, which does not know it: the path comes out empty and the load
# fails. `$0` works in every shell.
#
# This finds that one case and not every piece of bash in a script for sh.
# gate/environment-test.sh runs those scripts under dash.
bash_source_in_sh() {
	python3 - "$@" <<'PORTABLE'
import re, sys

for f in sys.argv[1:]:
	try:
		lines = open(f, errors="ignore").read().splitlines()
	except OSError:
		continue
	if not lines:
		continue
	# A script that asks for bash may use what bash has.
	if "bash" in lines[0]:
		continue
	for number, l in enumerate(lines, 1):
		# A comment is not run.
		if l.lstrip().startswith("#"):
			continue
		if "BASH_SOURCE" in l:
			print("%s:%d: %s" % (f, number, l.strip()[:100]))
PORTABLE
}

# The checks need python3. Without it they would find nothing and the bench
# would go on as if all were well, so its absence stops the bench.
if ! command -v python3 >/dev/null 2>&1; then
	echo "environment: python3 is not here, and the checks of gate/environment.sh need it" >&2
	exit 2
fi

printf 'environment: %s | %s | %s | in a pattern, grep reads \\t as %s\n' \
	"$(uname -s -r -m)" "${BASH_VERSION:+bash }${BASH_VERSION:-sh, not bash}" \
	"$(grep --version 2>/dev/null | sed -n 1p)" "$(environment_tab)"

SUSPECTS="$(undefined_patterns "$0")"
if [ -n "${SUSPECTS}" ]; then
	echo "environment: this script has a grep pattern that POSIX leaves undefined:" >&2
	echo "${SUSPECTS}" >&2
	echo "environment: \$'\\t' works everywhere, because bash turns it into a tab before grep reads it" >&2
	exit 2
fi
