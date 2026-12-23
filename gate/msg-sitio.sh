#!/bin/sh
# msg-sitio.sh: the file of a commit message is where it should be, and the
# argument given resolves to one file.
#
# Messages are kept outside the repository, in
# <workspace>/mensajes/NN-name-commit-msg.txt, and `git commit -F` takes them
# through a pattern. If the file is somewhere else the pattern matches nothing,
# and the shell hands an empty argument to git.
#
# A folder named mensajes inside the repository is refused too. `git add -A`
# would commit it. .gitignore covers it, and this says that it is there.
#
# Usage:
#   gate/msg-sitio.sh '<path or pattern>'    quoted, so that it is expanded here
#
# It prints the path on stdout when all is well, and nothing otherwise, so a
# command that takes it from here gets an empty argument and fails.
#
# Exit: 0 one file, in the right folder, and none inside the repository
#       1 the argument gives none or several, or the repository holds a folder
#         named mensajes
#       2 the check could not run, which is not a pass

set -eu

if [ "$#" -eq 0 ]; then
	echo "msg-sitio: usage: $0 '<path or glob>'" >&2
	COMPLETO=1; exit 2
fi
if [ "$#" -gt 1 ]; then
	# More than one argument means that the pattern was not quoted and the shell
	# expanded it. That is the case of several files, and it is refused as such.
	echo "msg-sitio: REFUSED, the pattern was expanded by the caller into $# files and the signing takes one" >&2
	for a in "$@"; do echo "msg-sitio:     ${a}" >&2; done
	echo "msg-sitio:   quote the pattern so the expansion is counted here" >&2
	COMPLETO=1; exit 1
fi

GATE_DIR="$(cd "$(dirname "$0")" && pwd)"
RAIZ="$(cd "${GATE_DIR}/.." && pwd)"
CONVENCION="$(cd "${RAIZ}/.." && pwd)/mensajes"

# The folder inside the repository goes first, at any depth.
TRAMPA="$(find "${RAIZ}" -name mensajes -not -path '*/.git/*' 2>/dev/null | head -n 1)"
if [ -n "${TRAMPA}" ]; then
	echo "msg-sitio: REFUSED, ${TRAMPA} exists INSIDE the repository" >&2
	echo "msg-sitio:   the convention is ${CONVENCION}/NN-name-commit-msg.txt, OUTSIDE" >&2
	echo "msg-sitio:   a mensajes/ in here is a trap: .gitignore keeps it out of a commit," >&2
	echo "msg-sitio:   but the signing glob still looks outside and finds nothing" >&2
	COMPLETO=1; exit 1
fi

if [ ! -d "${CONVENCION}" ]; then
	echo "msg-sitio: REFUSED, the convention directory ${CONVENCION} does not exist" >&2
	echo "msg-sitio:   mkdir it, and write the message inside" >&2
	COMPLETO=1; exit 1
fi

# The pattern is expanded here and the files are counted.
PATRON="$1"
CAJA="$(mktemp -d "${TMPDIR:-/tmp}/msg-sitio.XXXXXX")"
# COMPLETO becomes 1 before every normal exit. In some shells an exit trap hides
# the status of a script that ended under set -e, and a check that died half way
# would read as a pass.
COMPLETO=0
limpia_y_cierra() {
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "$(basename "$0"): ABORTED before deciding; this is NOT a pass" >&2
		rm -rf -- "${CAJA}" 2>/dev/null || true
		COMPLETO=1; exit 2
	fi
	rm -rf -- "${CAJA}" 2>/dev/null || true
}
trap limpia_y_cierra EXIT

# Only files that exist count, because a pattern that matches nothing stays
# as its own text. IFS is empty, so that a name with a space is one name,
# and nothing goes through a file, so that a line feed in a name does not
# count as two.
IFS_ANTES="${IFS-}"
IFS=""
n=0
UNICO=""
VARIOS=""
for c in ${PATRON}; do
	[ -f "${c}" ] || continue
	n=$((n + 1))
	UNICO="${c}"
	VARIOS="${VARIOS}${c}
"
done
IFS="${IFS_ANTES}"

if [ "${n}" -eq 0 ]; then
	echo "msg-sitio: REFUSED, '${PATRON}' matches no file" >&2
	echo "msg-sitio:   this is exactly what broke the signing: the -F is left empty" >&2
	echo "msg-sitio:   what ${CONVENCION} holds:" >&2
	ls -1 "${CONVENCION}" 2>/dev/null | sed 's/^/msg-sitio:     /' >&2 || true
	[ -z "$(ls -A "${CONVENCION}" 2>/dev/null || true)" ] && echo "msg-sitio:     (empty)" >&2
	COMPLETO=1; exit 1
fi

if [ "${n}" -gt 1 ]; then
	echo "msg-sitio: REFUSED, '${PATRON}' matches ${n} files and the signing takes one" >&2
	printf '%s' "${VARIOS}" | sed 's/^/msg-sitio:     /' >&2
	COMPLETO=1; exit 1
fi

# A symbolic link is refused. What is checked here is its path, and git would
# read what it points to.
if [ -h "${UNICO}" ]; then
	echo "msg-sitio: REFUSED, ${UNICO} is a symbolic link, pointing at $(readlink "${UNICO}" 2>/dev/null || echo '?')" >&2
	echo "msg-sitio:   the checks here judge the path and the signing reads the target; put the file itself here" >&2
	COMPLETO=1; exit 1
fi

# The file has to be readable, and not only to exist.
if [ ! -r "${UNICO}" ]; then
	echo "msg-sitio: REFUSED, ${UNICO} exists but cannot be read" >&2
	COMPLETO=1; exit 1
fi

ABS="$(cd "$(dirname "${UNICO}")" && pwd)/$(basename "${UNICO}")"

# And it has to be in the folder of the messages.
case "${ABS}" in
	"${CONVENCION}"/*) ;;
	*)
		echo "msg-sitio: REFUSED, ${ABS} is not in ${CONVENCION}" >&2
		echo "msg-sitio:   the convention puts the message OUTSIDE the repository, which is where the glob looks" >&2
		COMPLETO=1; exit 1
		;;
esac

# There is no check here for a path inside the repository, because the one above
# already rules it out.

# The name: NN-<something>-commit-msg.txt. Another name only gives a warning.
case "$(basename "${ABS}")" in
	[0-9][0-9]-*-commit-msg.txt) ;;
	*)
		echo "msg-sitio: warning, the name does not follow NN-name-commit-msg.txt: $(basename "${ABS}")" >&2
		;;
esac

printf '%s\n' "${ABS}"
COMPLETO=1; exit 0
