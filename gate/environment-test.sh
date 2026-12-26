#!/usr/bin/env bash
# environment-test.sh: tests that the scripts of gate/ mean the same on every
# machine.
#
# gate/environment.sh has three checks that read the text of a script. They find
# a grep pattern that POSIX leaves undefined, a file that is loaded and is not
# in git, and BASH_SOURCE in a script for sh. Here each check reads every script
# of gate/ and has to find nothing. Then it reads lines written for the purpose,
# and has to find what was put in them.
#
# The last rows run the benches that ask for sh under dash and under bash. This
# script asks for bash, so it is not one of the benches that it runs.
#
# Usage: ./gate/environment-test.sh    (from any folder)
# Exit:  0 every row holds
#        1 a row does not, or the run stopped before its total
set -euo pipefail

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
	"" "$(entorno_escapes_sin_definir "${GATE}"/*.sh)"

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
found="$(entorno_escapes_sin_definir "${BOX}"/lines/*/*.sh)"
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
	"" "$(entorno_cargas_sin_trackear "${GATE}"/*.sh)"

# The check takes the repository from the first file it is given, so a script of
# gate/ goes before the one that was made here.
printf '%s\n' '#!/bin/sh' '. "${GATE_DIR}/not-in-git.sh"' > "${BOX}/load.sh"
( cd "${GATE}" && entorno_cargas_sin_trackear environment.sh "${BOX}/load.sh" ) > "${BOX}/load.txt"
row load-2 'a load of a file that is not in git is found' \
	"1" "$(grep -cF 'load.sh:2: ' "${BOX}/load.txt" || true)"

# ---- the scripts that ask for sh ----
#
# On Linux sh is often dash, and some things that bash accepts end a script
# there.
row sh-1 'no script for sh uses BASH_SOURCE' \
	"" "$(entorno_resolucion_no_portable "${GATE}"/*.sh)"
printf '%s\n' '#!/bin/sh' '. "$(dirname "${BASH_SOURCE[0]}")/environment.sh"' > "${BOX}/source.sh"
row sh-2 'one that uses it is found' \
	"1" "$(entorno_resolucion_no_portable "${BOX}/source.sh" | grep -c . || true)"

# The benches with #!/bin/sh in a folder that load gate/environment.sh, with `.`
# or with `source`, one name per line. A line that only names the file, in a
# comment for example, does not count. A load written after another command on
# the same line, or through a variable, is not seen.
benches_for_sh() {
	local b
	for b in "$1"/*.sh; do
		[ -f "${b}" ] || continue
		case "$(sed -n 1p "${b}")" in *bash*) continue ;; esac
		grep -qE '^[[:space:]]*(source|[.])[[:space:]].*environment[.]sh' "${b}" || continue
		basename "${b}"
	done
}
mkdir -p "${BOX}/family"
printf '%s\n' '#!/bin/sh' '# it names environment.sh and does not load it' > "${BOX}/family/names.sh"
printf '%s\n' '#!/bin/sh' '. "$(dirname "$0")/environment.sh"' > "${BOX}/family/dot.sh"
printf '%s\n' '#!/bin/sh' 'source "$(dirname "$0")/environment.sh"' > "${BOX}/family/source.sh"
printf '%s\n' '#!/usr/bin/env bash' '. "$(dirname "$0")/environment.sh"' > "${BOX}/family/bash.sh"
row sh-3 'the benches for sh are the ones that load gate/environment.sh, in either form' \
	"dot.sh source.sh " "$(benches_for_sh "${BOX}/family" | tr '\n' ' ')"

# fails_under <script>: runs it under the two shells and prints which of them it
# fails under: dash, bash, both or neither. One that fails under dash alone is
# not portable, and one that fails under both is broken. What the last one that
# failed said stays in ${BOX}/said.
fails_under() {
	local d=0 b=0
	/bin/dash "$1" > "${BOX}/out" 2>&1 || { d=1; cp "${BOX}/out" "${BOX}/said"; }
	bash "$1" > "${BOX}/out" 2>&1 || { b=1; cp "${BOX}/out" "${BOX}/said"; }
	case "${d}${b}" in
		10) echo dash ;;
		01) echo bash ;;
		11) echo both ;;
		*) echo neither ;;
	esac
}
printf '%s\n' '#!/bin/sh' 'here="${BASH_SOURCE[0]}"' 'exit 0' > "${BOX}/not-portable.sh"
printf '%s\n' '#!/bin/sh' 'exit 7' > "${BOX}/broken.sh"
printf '%s\n' '#!/bin/sh' '[ -z "${BASH_VERSION:-}" ] || exit 9' > "${BOX}/not-bash.sh"
row sh-4 'a script that fails under dash alone, under both or under bash alone is told apart' \
	"dash both bash" \
	"$(fails_under "${BOX}/not-portable.sh") $(fails_under "${BOX}/broken.sh") $(fails_under "${BOX}/not-bash.sh")"

# These four are also steps of CI. The run under dash repeats those, and the one
# under bash is new.
benches="$(benches_for_sh "${GATE}")"
row sh-5 'four benches of gate/ ask for sh' \
	"cert-margin-test.sh clean-guard-test.sh order-guard-test.sh seal-test.sh " \
	"$(printf '%s\n' "${benches}" | tr '\n' ' ')"
wrong=""
for b in ${benches}; do
	under="$(fails_under "${GATE}/${b}")"
	[ "${under}" = neither ] || wrong="${wrong}${b} fails under ${under} and says [$(tail -n 1 "${BOX}/said")]; "
done
row sh-6 'each of them passes under dash and under bash' "" "${wrong}"

FINISHED=1
echo "RESULT: ${ROWS} rows, ${FAILING} failing"
[ "${FAILING}" -eq 0 ] || exit 1
echo "environment-test: the scripts of gate/ read the same everywhere, and the three checks find what they should"
