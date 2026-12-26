#!/usr/bin/env bash
# environment-test.sh: tests that the scripts of gate/ mean the same on every
# machine.
#
# gate/environment.sh has two checks that read the text of a script. They find a
# grep pattern that POSIX leaves undefined, and a file that is loaded and is not
# in git. The last rows look at the shell that each script asks for and at its
# options. Each check reads every script of gate/ and has to find nothing. Then
# it reads lines written for the purpose, and has to find what was put in them.
#
# Usage: ./gate/environment-test.sh    (from any folder)
# Exit:  0 every row holds
#        1 a row does not, or the run stopped before its total
set -euo pipefail
export LC_ALL=C

# The first line names the bench, which tells a saved run from a text that
# quotes its rows.
echo "BENCH: environment-test"

. "$(dirname "$0")/environment.sh"

GATE="$(cd "$(dirname "$0")" && pwd)"
BOX="$(mktemp -d "${TMPDIR:-/tmp}/environment-test.XXXXXX")"

# In bash 3.2 a script that stops under set -e exits through an EXIT trap with
# status 0. Only a run that reached its total may end well.
FINISHED=0
leave() {
	rm -rf -- "${BOX}"
	if [ "${FINISHED}" -ne 1 ]; then
		echo "environment-test: stopped before its total, so the rows above are not a result" >&2
		exit 1
	fi
}
trap leave EXIT
trap 'exit 1' HUP INT TERM

ROWS=0
FAILING=0
# row <name> <what it shows> <expected> <found>
row() {
	ROWS=$((ROWS + 1))
	if [ "$3" = "$4" ]; then
		echo "$1: OK, $2"
		return
	fi
	FAILING=$((FAILING + 1))
	{
		echo "$1: FAILING, not shown: $2"
		echo "  expected [$3]"
		printf '%s\n' "$4" | sed 's/^/  | /'
	} >&2
}

# ---- the patterns of grep ----
#
# \t in a pattern is a tab for the grep of macOS and the letter t for the one of
# Linux, and a $ in the middle of an extended pattern also differs. A row that
# asks with one of them could pass on one machine and fail on the other.
row grep-1 'no script of gate/ has a pattern that POSIX leaves undefined' \
	"" "$(undefined_patterns "${GATE}"/*.sh)"

# A set of lines with a known answer. The ones of `catch` have to be found, the
# ones of `boundary` must not, and the one of `blind` cannot be seen, because
# its pattern has no quotes. Every rule of the check has a line here that fails
# when the rule is removed.
#
# The word grep is written in two pieces, because the check above reads this
# file too.
python3 - "${BOX}/lines" > "${BOX}/lines.txt" <<'PYTHON'
import os, sys

D = sys.argv[1]
G = "gr" + "ep"

# (kind, name, the line, how many times it must be counted)
LINES = [
 ("catch", "escape-t.sh", G + " '^\\tx$' /tmp/f", 1),
 ("catch", "escape-d.sh", G + " -E '\\d' /tmp/f", 1),
 ("catch", "dollar-middle.sh", G + " -E 'a$b' /tmp/f", 1),
 ("catch", "caret-middle.sh", G + " -qE 'a^b' /tmp/f", 1),
 ("catch", "sticky-flag.sh", G + " -m1 '^\\tx$' /tmp/f", 1),
 ("catch", "split-flag.sh", G + " -A 3 '^\\tx$' /tmp/f", 1),
 ("catch", "double-dash.sh", G + " -q -- '^\\tx$' /tmp/f", 1),
 ("catch", "long-option.sh", G + " --extended-regexp 'a$b' /tmp/f", 1),
 ("catch", "numeric-flag.sh", G + " -3 '\\w' /tmp/f", 1),
 ("catch", "ere-sticky-flag.sh", G + " -E -A2 'a$b' /tmp/f", 1),
 ("catch", "ere-split-flag.sh", G + " -E -A 3 'a$b' /tmp/f", 1),
 ("catch", "ere-last-flag.sh", G + " -A 3 -E 'a$b' /tmp/f", 1),
 ("catch", "ere-double-dash.sh", G + " -qE -- 'a$b' /tmp/f", 1),
 ("boundary", "bre-literal.sh", G + " 'a$b' /tmp/f", 0),
 ("boundary", "ere-anchor-end.sh", G + " -E 'a$' /tmp/f", 0),
 ("boundary", "ere-paren.sh", G + " -E '(a$|b)' /tmp/f", 0),
 ("boundary", "ere-open-paren.sh", G + " -E '(^| )x' /tmp/f", 0),
 ("boundary", "bracket.sh", G + " -E '[^ ]x' /tmp/f", 0),
 ("boundary", "expansion.sh", G + " -E 'a${p}b' /tmp/f", 0),
 ("boundary", "expansion-double-quote.sh", G + ' -E "a$x-b" /tmp/f', 0),
 ("boundary", "bash-dollar.sh", G + " $" + "'\\t' /tmp/f", 0),
 ("boundary", "long-option-bre.sh", G + " --extended-regexp --basic-regexp 'a$b' /tmp/f", 0),
 ("boundary", "comment.sh", "# " + G + " -E 'a$b' /tmp/f", 0),
 ("boundary", "marker.sh", "n=$(" + G + " -qE 'a$b' /tmp/f)  # ENVIRONMENT-PROBE", 0),
 ("blind", "no-quotes.sh", G + " -E a$b /tmp/f", 0),
]

for kind, name, line, times in LINES:
    os.makedirs(os.path.join(D, kind), exist_ok=True)
    with open(os.path.join(D, kind, name), "w") as f:
        f.write(line + "\n")
    print(os.path.join(D, kind, name), times)
PYTHON
found="$(undefined_patterns "${BOX}"/lines/*/*.sh)"
wrong=""
total=0
while read -r file times; do
	total=$((total + 1))
	n="$(printf '%s\n' "${found}" | grep -cF "${file}:" || true)"
	[ "${n}" = "${times}" ] || wrong="${wrong} $(basename "${file}")"
done < "${BOX}/lines.txt"
row grep-2 'the check finds the lines that it should and no other' \
	"25, wrong:" "${total}, wrong:${wrong}"

# ---- the files that a script loads ----
#
# A script that loads a file git does not track runs here and fails in a clone.
# A file that a script writes in its own work folder does not count.
row load-1 'no script of gate/ loads a file that git does not track' \
	"" "$(untracked_loads "${GATE}"/*.sh)"

# The check takes the repository from the first file it is given, so a script of
# gate/ goes before the one that was made here.
printf '%s\n' '#!/bin/sh' '. "${GATE_DIR}/not-in-git.sh"' > "${BOX}/load.sh"
( cd "${GATE}" && untracked_loads environment.sh "${BOX}/load.sh" ) > "${BOX}/load.txt"
row load-2 'a load of a file that is not in git is found' \
	"1" "$(grep -cF 'load.sh:2: ' "${BOX}/load.txt" || true)"

# ---- the shell and its options ----
#
# Every script asks for bash and begins with the same options. Without pipefail,
# a command that fails inside a pipe is not seen when the last one of the pipe
# ends well. Without LC_ALL=C, the order in which ls and sort give their lines is
# the one of the language of the machine. A file that others load takes the
# options of the one that loads it.

# begins <script>: the line with its options, and the one after it.
begins() { awk '/^set / { print; getline; print; exit }' "$1"; }

# other_options <script>...: the ones that ask for another shell, and the ones
# that run by themselves and do not begin with -u, pipefail and LC_ALL=C.
other_options() {
	local f name
	for f in "$@"; do
		name="$(basename "${f}")"
		if [ "$(sed -n 1p "${f}")" != '#!/usr/bin/env bash' ]; then
			echo "${name} asks for another shell"
		elif ! grep -qE "^[[:space:]]*(source|[.])[[:space:]].*/${name}\"" "${GATE}"/*.sh \
			&& ! [[ "$(begins "${f}" | tr '\n' ' ')" =~ ^set\ -e?uo\ pipefail\ export\ LC_ALL=C\ $ ]]; then
			echo "${name} begins with other options"
		fi
	done
}
row options-1 'every script asks for bash, stops at an unset variable and at a failure inside a pipe, and has the same language' \
	"" "$(other_options "${GATE}"/*.sh "${GATE}"/../.github/*.sh)"
printf '%s\n' '#!/bin/sh' 'set -euo pipefail' 'export LC_ALL=C' > "${BOX}/shell.sh"
printf '%s\n' '#!/usr/bin/env bash' 'set -eu' 'export LC_ALL=C' > "${BOX}/pipes.sh"
printf '%s\n' '#!/usr/bin/env bash' 'set -uo pipefail' 'date' > "${BOX}/language.sh"
printf '%s\n' '#!/usr/bin/env bash' 'set -uo pipefail' 'export LC_ALL=C' > "${BOX}/good.sh"
row options-2 'one with another shell, one without pipefail and one in the language of the machine are found' \
	"shell.sh asks for another shell, pipes.sh begins with other options, language.sh begins with other options, " \
	"$(other_options "${BOX}/shell.sh" "${BOX}/pipes.sh" "${BOX}/language.sh" "${BOX}/good.sh" | tr '\n' ',' | sed 's/,/, /g')"

FINISHED=1
echo "RESULT: ${ROWS} rows, ${FAILING} failing"
[ "${FAILING}" -eq 0 ] || exit 1
echo "environment-test: the scripts of gate/ read the same everywhere, and the checks find what they should"
