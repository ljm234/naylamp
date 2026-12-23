#!/bin/sh
# msg-shas.sh: every commit id that a commit message cites has to be on the
# branch the message is about to join. The commit-msg hook calls it, and it can
# be run by hand over a message file.
#
# An amend gives the commit a new id. A later message, written before the amend,
# would still cite the old one. That object stays on the machine that made it
# until git removes it, so asking whether it exists says yes, and no clone can
# find it. So the question is whether the commit is an ancestor of HEAD:
#
#   git merge-base --is-ancestor <id> HEAD
#
# What it does not see:
#
#   - an id that is not an object of this repository, such as one of another
#     repository or a typing mistake. It is skipped
#   - the same mistake in a new clone, which does not have the old object. It
#     has to run where the commit is made
#
# A message can hold other things that look like an id: a fingerprint of a
# file, the number of a CI run. A token counts only if this repository resolves
# it to a commit.
#
# HEAD is the parent of the new commit, except in an amend, where it is the
# commit that is being replaced, and citing it is then a mistake as well. Only
# the hook can know which one it is, because its parent process is git and its
# arguments say so. It passes that in NAYLAMP_MSG_PUNTA:
#
#   intacta      the tip stays, so it can be cited
#   reemplazada  this is an amend, and citing the tip is refused
#   desconocida  the arguments could not be read, and citing the tip is refused
#
# Without the variable it is `intacta`, because a run outside a commit
# replaces nothing.
#
# Usage:
#   gate/msg-shas.sh <message file> [repo dir]
#
# Exit: 0 every cited id is on the branch, or none is cited
#       1 at least one is not, and each is named
#       2 the check could not run, which is not a pass

set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
	echo "msg-shas: usage: $0 <message file> [repo dir]" >&2
	COMPLETO=1; exit 2
fi

MENSAJE="$1"
REPO="${2:-.}"

if [ ! -r "${MENSAJE}" ]; then
	echo "msg-shas: cannot read the message at ${MENSAJE}" >&2
	echo "msg-shas: that is not a pass, it is the check failing to run" >&2
	COMPLETO=1; exit 2
fi

if ! git -C "${REPO}" rev-parse --git-dir >/dev/null 2>&1; then
	echo "msg-shas: ${REPO} is not a git repository, so no sha can be judged" >&2
	echo "msg-shas: that is not a pass, it is the check failing to run" >&2
	COMPLETO=1; exit 2
fi

# The comment character is read from git, because core.commentChar can be
# another one.
MARCA="$(git -C "${REPO}" config --get core.commentChar 2>/dev/null || true)"
# `auto` is a valid value, and git config returns that word and not the
# character that git will choose. git uses `#` unless the message has lines that
# begin with it, so `#` is used here.
case "${MARCA}" in ''|auto) MARCA='#' ;; esac

# In a repository with no commits there is no HEAD, and no cited id can be
# on the branch.
PUNTA="$(git -C "${REPO}" rev-parse --verify --quiet HEAD 2>/dev/null || true)"

# The part of the message that git keeps. Comment lines go, and so does
# everything after the scissors line, which is where `git commit -v`
# puts the diff.
CUERPO="$(mktemp "${TMPDIR:-/tmp}/msg-shas.XXXXXX")"
# COMPLETO becomes 1 before every normal exit. In some shells an exit trap hides
# the status of a script that ended under set -e, and a check that died half way
# would read as a pass.
COMPLETO=0
limpia_y_cierra() {
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "$(basename "$0"): ABORTED before deciding; this is NOT a pass" >&2
		rm -f -- "${CUERPO}" 2>/dev/null || true
		COMPLETO=1; exit 2
	fi
	rm -f -- "${CUERPO}" 2>/dev/null || true
}
trap limpia_y_cierra EXIT
awk -v m="${MARCA}" '
	index($0, m " ------------------------ >8 ------------------------") == 1 { exit }
	index($0, m) == 1 { next }
	# The line that `git cherry-pick -x` adds names a commit of another branch,
	# and git wrote it. It is not judged.
	/^[[:space:]]*\(cherry picked from commit [0-9a-fA-F]+\)[[:space:]]*$/ { next }
	{ print }
' "${MENSAJE}" > "${CUERPO}"

# The tokens: the whole run of letters and digits, from 7 to 40 characters,
# which are the lengths a commit id can be cited with. A hex text that is part
# of a longer word does not count. Capitals do, because git accepts them.
TOKENS="$(tr -c '0-9a-zA-Z' '\n' < "${CUERPO}" | grep -xE '[0-9a-fA-F]{7,40}' | sort -u || true)"

if [ -z "${TOKENS}" ]; then
	echo "msg-shas: OK, the message cites no sha"
	COMPLETO=1; exit 0
fi

fuera=0
juzgados=0
saltados=0

for t in ${TOKENS}; do
	# How many objects the text names. None means that it is not an id of this
	# repository. More than one does not name a single commit, and is refused.
	#
	# The status is the one of git. If git itself fails, the token is refused
	# and not skipped.
	lista="$(git -C "${REPO}" rev-parse --disambiguate="${t}" 2>/dev/null)" && rc_git=0 || rc_git=$?
	if [ "${rc_git}" -ne 0 ] && [ -n "${lista}" ]; then
		echo "msg-shas: REFUSED, git could not be asked about ${t} (rc ${rc_git}), so it cannot be cleared" >&2
		fuera=$((fuera + 1))
		continue
	fi
	if [ "${rc_git}" -ne 0 ] && [ -z "${lista}" ]; then
		# git failed and said nothing, which cannot be told from a token that
		# names no object, so it is refused.
		echo "msg-shas: REFUSED, git failed (rc ${rc_git}) while resolving ${t}, so it cannot be cleared" >&2
		fuera=$((fuera + 1))
		continue
	fi
	cuantos="$(printf '%s' "${lista}" | grep -c . || true)"
	case "${cuantos}" in ''|*[!0-9]*) cuantos=0 ;; esac

	if [ "${cuantos}" -eq 0 ]; then
		saltados=$((saltados + 1))
		continue
	fi

	if [ "${cuantos}" -gt 1 ]; then
		echo "msg-shas: REFUSED, ${t} names ${cuantos} objects in this repository and identifies no single commit" >&2
		fuera=$((fuera + 1))
		continue
	fi

	oid="${lista}"
	tipo="$(git -C "${REPO}" cat-file -t "${oid}" 2>/dev/null || true)"

	# The type of the object. A tree or a file whose id appears in the message
	# is not a cited commit. A type that cannot be read is refused.
	if [ -z "${tipo}" ]; then
		echo "msg-shas: REFUSED, the type of ${t} could not be read, so it cannot be cleared" >&2
		fuera=$((fuera + 1))
		continue
	fi
	if [ "${tipo}" != commit ]; then
		saltados=$((saltados + 1))
		continue
	fi

	juzgados=$((juzgados + 1))

	if [ -z "${PUNTA}" ]; then
		echo "msg-shas: REFUSED, the message cites commit ${t} (${oid}) and this branch has no commits yet" >&2
		fuera=$((fuera + 1))
		continue
	fi

	# A commit is an ancestor of itself, so citing the tip passes the test
	# below. In an amend that commit is about to be replaced.
	if [ "${oid}" = "${PUNTA}" ]; then
		case "${NAYLAMP_MSG_PUNTA:-intacta}" in
			intacta)
				continue
				;;
			reemplazada)
				echo "msg-shas: REFUSED, the message cites the tip ${t} (${oid}) and this commit REPLACES the tip" >&2
				echo "msg-shas:   an amend gives the tip a new sha, so that citation is orphaned the moment it lands" >&2
				echo "msg-shas:   cite the parent, or say what the commit does without naming the sha" >&2
				fuera=$((fuera + 1))
				continue
				;;
			*)
				echo "msg-shas: REFUSED, the message cites the tip ${t} (${oid}) and whether this commit replaces the tip could not be read" >&2
				echo "msg-shas:   unreadable is not a pass: if this is an amend the citation is orphaned" >&2
				fuera=$((fuera + 1))
				continue
				;;
		esac
	fi

	if git -C "${REPO}" merge-base --is-ancestor "${oid}" "${PUNTA}" 2>/dev/null; then
		continue
	fi

	echo "msg-shas: REFUSED, the message cites commit ${t} (${oid}) and it is NOT on this branch" >&2
	echo "msg-shas:   HEAD is ${PUNTA}" >&2
	echo "msg-shas:   an amended or rewritten commit stays readable HERE and is on no branch" >&2
	fuera=$((fuera + 1))
done

if [ "${fuera}" -gt 0 ]; then
	echo "msg-shas: ${fuera} cited sha(s) are not on this branch; fix the message, not the check" >&2
	COMPLETO=1; exit 1
fi

echo "msg-shas: OK, ${juzgados} cited commit sha(s) on this branch, ${saltados} token(s) that name no commit here"
COMPLETO=1; exit 0
