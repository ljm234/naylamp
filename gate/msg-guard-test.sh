#!/bin/sh
# msg-guard-test.sh: tests the three checks a commit message goes through before
# it is signed.
#
#   gate/msg-shas.sh    every commit the message cites is on the branch
#   gate/msg-sitio.sh   the message is one file, in the folder of the messages
#   gate/msg-cifras.sh  the message states the totals of the records it quotes
#
# Every row runs one check on repositories, folders and texts that this script
# makes in a temporary folder and removes when it ends. It reads nothing of the
# tree but the three checks, so it runs in any clone.
#
# Each check has rows it must accept and rows it must refuse. A row holds only
# with the exit status and the words it names, because a refusal for another
# reason is not the refusal it asks for. It also holds the check to its output:
# one line on stdout when it accepts, and nothing there when it refuses.
#
# Usage: gate/msg-guard-test.sh
# Exit:  0 every row holds
#        1 a row does not, or the run stopped before its total

set -eu

# The first line names the bench, which tells a saved run from a text that
# quotes one.
echo "BENCH: msg-guard-test"

GATE=$(cd "$(dirname "$0")" && pwd)
BOX=$(mktemp -d "${TMPDIR:-/tmp}/msg-guard-test.XXXXXX")
BOX=$(cd "${BOX}" && pwd)

# In bash 3.2 a script that stops under set -e exits through an EXIT trap with
# status 0. Only a run that reached its total may end well.
FINISHED=0
leave() {
	rm -rf -- "${BOX}"
	if [ "${FINISHED}" -ne 1 ]; then
		echo "msg-guard-test: stopped before its total, so the rows above are not a result" >&2
		exit 1
	fi
}
trap leave EXIT
trap 'exit 1' HUP INT TERM

# git sees neither the settings of whoever runs this nor what a hook exports.
# With fixed names and dates, the commits made below have the same ids each time.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY NAYLAMP_MSG_PUNTA || :
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES="${BOX}"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@localhost GIT_AUTHOR_DATE='1700000000 +0000'
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@localhost GIT_COMMITTER_DATE='1700000000 +0000'

cd "${BOX}"

ROWS=0
FAILING=0

# row <name> <what it shows> <exit status> <words> <command...>
# Runs the command. Each line of <words> has to be in what it prints.
row() {
	name=$1
	shows=$2
	status=$3
	words=$4
	shift 4
	got=0
	"$@" >out 2>err || got=$?
	cat out err >both
	lines=0
	[ "${status}" -ne 0 ] || lines=1
	ROWS=$((ROWS + 1))
	if [ "${got}" -eq "${status}" ] && [ "$(wc -l <out)" -eq "${lines}" ] && holds "${words}"; then
		echo "${name}: OK, ${shows}"
		return
	fi
	FAILING=$((FAILING + 1))
	{
		echo "${name}: FAILING, not shown: ${shows}"
		echo "  exit ${got}; expected exit ${status}, ${lines} line(s) on stdout and these words:"
		printf '%s\n' "${words}" | sed 's/^/  > /'
		echo "  what it printed, stdout first:"
		sed 's/^/  | /' both
	} >&2
}

holds() {
	printf '%s\n' "$1" | (
		while IFS= read -r line; do
			grep -qF -- "${line}" both || exit 1
		done
	)
}

# text <file> <line...>: writes a file, one argument a line.
text() {
	file=$1
	shift
	printf '%s\n' "$@" >"${file}"
}

SCISSORS='# ------------------------ >8 ------------------------'

# ---- gate/msg-shas.sh ----
#
# main holds two commits, and the branch side a third one that is not on main.

shas() {
	sh "${GATE}/msg-shas.sh" "$1" repo
}

add() {
	echo "$1" >"repo/$1"
	git -C repo add -- "$1"
	git -C repo commit -q -m "add $1"
	git -C repo rev-parse HEAD
}

short() {
	printf '%.7s' "$1"
}

git init -q -b main repo
FIRST=$(add first)
TIP=$(add second)
git -C repo checkout -q -b side
SIDE=$(add third)
git -C repo checkout -q main

text plain 'a title' '' 'a body that cites nothing.'
row shas-1 'a message that cites no commit passes' \
	0 'cites no sha' shas plain

text numbers 'a title' '' 'files 4117c791b71fa90c and d0efc53004b185c9, run 34178238183, 2000000 vectors.'
row shas-2 'file hashes, a run id and a plain number are not taken for commits' \
	0 '0 cited commit sha(s) on this branch, 4 token(s) that name no commit here' shas numbers

text glued 'a title' '' 'sha256 5df6e0e2761359d30a8275058e299fcc0381534545f55cf43e41983f5d4c9456, machine x1234567.'
row shas-3 'nor are longer hashes, or digits joined to another letter' \
	0 'cites no sha' shas glued

text branch 'a title' '' "it began in $(short "${FIRST}") and went on in $(short "${TIP}")."
row shas-4 'two commits of the branch pass' \
	0 '2 cited commit sha(s) on this branch, 0 token(s)' shas branch

text other 'a title' '' "this closes what $(short "${SIDE}") left open."
row shas-5 'a commit of another branch is refused, and named' \
	1 "cites commit $(short "${SIDE}") (${SIDE}), which is not on this branch" shas other

row shas-6 'git has that commit, so the check asks for the branch and not for the object' \
	0 'commit' git -C repo cat-file -t "${SIDE}"

UPPER=$(short "${SIDE}" | tr 'a-f' 'A-F')
text upper 'a title' '' "this closes what ${UPPER} left open."
row shas-7 'the same commit in capitals is refused too' \
	1 "cites commit ${UPPER} (${SIDE}), which is not on this branch" shas upper

text cut 'a title' '' 'a body.' "# a comment that cites ${SIDE}" "${SCISSORS}" 'diff --git a/x b/x' "+${SIDE}"
row shas-8 'what git drops is not read: comments, and the diff under the scissors' \
	0 'cites no sha' shas cut

git -C repo config core.commentChar ';'
text semicolon 'a title' '' 'a body.' "; a comment that cites ${SIDE}"
row shas-9 'the comment character is the one git is set to' \
	0 'cites no sha' shas semicolon
row shas-10 'and only that one: a line with # is part of the message then' \
	1 'which is not on this branch' shas cut
git -C repo config core.commentChar auto
row shas-11 'with the character left to git, # begins a comment' \
	0 'cites no sha' shas cut
git -C repo config --unset core.commentChar

text picked 'a title' '' 'a body.' '' "(cherry picked from commit ${SIDE})"
row shas-12 'the line git cherry-pick -x writes is not a citation' \
	0 'cites no sha' shas picked

text file 'a title' '' "the content is $(git -C repo rev-parse main:first)."
row shas-13 'the id of a file is not a commit' \
	0 '0 cited commit sha(s) on this branch, 1 token(s)' shas file

text tip 'a title' '' "this replaces $(short "${TIP}")."
row shas-14 'the tip is refused when the commit replaces it' \
	1 'the commit that this one replaces' env NAYLAMP_MSG_PUNTA=reemplazada sh "${GATE}/msg-shas.sh" tip repo
row shas-15 'and passes when it stays' \
	0 '1 cited commit sha(s) on this branch' env NAYLAMP_MSG_PUNTA=intacta sh "${GATE}/msg-shas.sh" tip repo
row shas-16 'and is refused when that could not be read' \
	1 'could not be read' env NAYLAMP_MSG_PUNTA=desconocida sh "${GATE}/msg-shas.sh" tip repo

# A branch with no commit yet that borrows the objects of repo, so that the id
# does name a commit there.
git init -q -b main empty
echo "${BOX}/repo/.git/objects" >empty/.git/objects/info/alternates
row shas-17 'on a branch with no commits, every cited commit is refused' \
	1 'this branch has no commits yet' sh "${GATE}/msg-shas.sh" other empty

# Two objects whose ids begin with the same seven digits cannot be made to order,
# and a git that fails cannot be asked for. This git gives one wrong answer, the
# one WRONG names, and passes everything else to the real one.
mkdir bin
cat >bin/git <<EOF
#!/bin/sh
case "\${WRONG} \$*" in
two*--disambiguate=aaaaaaa) printf 'aaaaaaa%s\n' 1 2; exit 0 ;;
fail*--disambiguate=*) exit 3 ;;
type*' cat-file -t '*) exit 1 ;;
esac
exec "$(command -v git)" "\$@"
EOF
chmod +x bin/git
wrong() {
	env WRONG="$1" PATH="${BOX}/bin:${PATH}" sh "${GATE}/msg-shas.sh" "$2" repo
}

text twice 'a title' '' 'this comes from aaaaaaa.'
row shas-18 'seven digits that name two objects are refused' \
	1 'aaaaaaa names 2 objects' wrong two twice
row shas-19 'and the same git lets a good message pass' \
	0 '2 cited commit sha(s) on this branch' wrong two branch
row shas-20 'a git that fails is not taken for one that finds nothing' \
	1 "git failed with status 3 and said nothing of $(short "${SIDE}")" wrong fail other
row shas-21 'an object whose type cannot be read is refused' \
	1 "the type of $(short "${FIRST}") could not be read" wrong type branch

row shas-22 'a message that cannot be read is not a pass' \
	2 'cannot read the message' shas missing
row shas-23 'nor is a folder that is no repository' \
	2 'is not a git repository' sh "${GATE}/msg-shas.sh" plain bin
row shas-24 'nor a call with no message' \
	2 'usage:' sh "${GATE}/msg-shas.sh"

# ---- gate/msg-sitio.sh ----
#
# The check finds the folder from its own place, <workspace>/<repo>/gate, so a
# copy of it runs in a workspace made here.

W="${BOX}/workspace"
mkdir -p "${W}/repo/gate" "${W}/mensajes"
cp "${GATE}/msg-sitio.sh" "${W}/repo/gate/"
ALL="${W}/mensajes/*-commit-msg.txt"

sitio() {
	sh "${W}/repo/gate/msg-sitio.sh" "$@"
}

row sitio-1 'a pattern that matches nothing is refused' \
	1 'matches no file' sitio "${ALL}"

text "${W}/mensajes/01-one-commit-msg.txt" 'a title'
row sitio-2 'one file in its folder passes, and its path is what comes out' \
	0 "${W}/mensajes/01-one-commit-msg.txt" sitio "${ALL}"

text "${W}/mensajes/02-two-commit-msg.txt" 'a title'
row sitio-3 'two files are refused' \
	1 'matches 2 files' sitio "${ALL}"
row sitio-4 'and refused as two when the shell expanded the pattern' \
	1 'the shell expanded the pattern into 2 files' sitio "${W}/mensajes/01-one-commit-msg.txt" "${W}/mensajes/02-two-commit-msg.txt"
rm "${W}/mensajes/02-two-commit-msg.txt"

mkdir "${W}/repo/mensajes"
row sitio-5 'a folder of messages inside the repository is refused' \
	1 "${W}/repo/mensajes is inside the repository" sitio "${ALL}"
rmdir "${W}/repo/mensajes"
mkdir "${W}/repo/gate/mensajes"
row sitio-6 'at any depth' \
	1 "${W}/repo/gate/mensajes is inside the repository" sitio "${ALL}"
rmdir "${W}/repo/gate/mensajes"

text "${W}/03-loose-commit-msg.txt" 'a title'
row sitio-7 'a message outside its folder is refused' \
	1 "${W}/03-loose-commit-msg.txt is not in ${W}/mensajes" sitio "${W}/03-loose-commit-msg.txt"

ln -s "${W}/03-loose-commit-msg.txt" "${W}/mensajes/04-link-commit-msg.txt"
row sitio-8 'a link in the folder is refused, and its target named' \
	1 "is a symbolic link, pointing at ${W}/03-loose-commit-msg.txt" sitio "${W}/mensajes/04-link-commit-msg.txt"
rm "${W}/mensajes/04-link-commit-msg.txt"

if [ "$(id -u)" -eq 0 ]; then
	echo "sitio-9: NOT RUN, root can read every file"
else
	text "${W}/mensajes/05-closed-commit-msg.txt" 'a title'
	chmod 000 "${W}/mensajes/05-closed-commit-msg.txt"
	row sitio-9 'a file that cannot be read is refused' \
		1 'cannot be read' sitio "${W}/mensajes/05-closed-commit-msg.txt"
	rm -f "${W}/mensajes/05-closed-commit-msg.txt"
fi

rm "${W}/mensajes/01-one-commit-msg.txt"
text "${W}/mensajes/06-with a space-commit-msg.txt" 'a title'
row sitio-10 'a name with a space is one file by its path' \
	0 "${W}/mensajes/06-with a space-commit-msg.txt" sitio "${W}/mensajes/06-with a space-commit-msg.txt"
row sitio-11 'and by the pattern' \
	0 "${W}/mensajes/06-with a space-commit-msg.txt" sitio "${ALL}"

text "${W}/mensajes/note.txt" 'a title'
row sitio-12 'a name of another form passes with a warning, because only the place decides' \
	0 "${W}/mensajes/note.txt
warning, the name does not follow NN-name-commit-msg.txt" sitio "${W}/mensajes/note.txt"

rm -r "${W}/mensajes"
row sitio-13 'without the folder it says that the folder is missing' \
	1 "there is no folder ${W}/mensajes" sitio "${ALL}"
row sitio-14 'a call with no path is not a pass' \
	2 'usage:' sitio

# ---- gate/msg-cifras.sh ----
#
# The records have the forms in which the tests of this tree print their totals,
# now and in older runs.

cifras() {
	sh "${GATE}/msg-cifras.sh" "$@"
}

text record-53 'BENCH: a bench' 'RESULT: 53 rows, 22 of them red, 0 failing'
text record-25 'an older bench' '  filas:  25'
text record-22 'an older bench' 'filas: 22'
text old 'a title' '' 'Forty-one rows, fifteen of them red, zero failing.'
text words 'a title' '' 'Fifty-three rows, twenty-two of them red, zero failing.'

row cifras-1 'a message with no figure needs no record' \
	0 'nothing to compare' cifras plain
row cifras-2 'the totals of an older run are refused, with those of the record' \
	1 'record-53 has rows=53 and the message does not say it
the message says rows: 41
record-53 has red=22 and the message does not say it
the message says red: 15' cifras old record-53
row cifras-3 'the totals of the record pass, written in words' \
	0 'the 3 total(s)' cifras words record-53
row cifras-4 'figures with no record behind them are not a pass' \
	2 'no run was named' cifras words

text stages 'a title' '' 'The bench goes to 23 rows and then to 25 rows, zero failing.'
row cifras-5 'a total written name first is read, and the figure of an earlier stage does no harm' \
	0 'the 1 total(s)' cifras stages record-25

text names 'a title' '' 'P2.red.barrier and phase_red launch three mutant daemons.' 'Three phase_red daemons more, and 7 P2.red.barrier probes.' 'The red rows appeared 3 times.'
row cifras-6 'a name that holds the word red is not a count, nor is a number that comes later' \
	0 'nothing to compare' cifras names

text mute 'a file with no total'
row cifras-7 'a record with no total line is refused' \
	1 'mute has no line with a total' cifras old mute
text empty-total 'RESULT: none'
row cifras-8 'and so is one whose total line gives no figure' \
	1 'the line with the total of empty-total has no counted figure' cifras old empty-total
row cifras-9 'and one that is not there' \
	1 'cannot read the run at missing' cifras old missing

text fields 'filas: 24, veredictos rojos obtenidos: 15, filas que no cuadran: 0'
text one-field 'a title' '' '24 rows, zero failing.'
row cifras-10 'a comma ends a count, so a line of several fields gives only what it says' \
	0 'the 1 total(s)' cifras one-field fields

text run-RETIRADA 'RESULT: 41 rows, 15 of them red, 0 failing'
row cifras-11 'a run that was withdrawn is refused even when its totals are in the message' \
	1 'run-RETIRADA is a run that was withdrawn' cifras old run-RETIRADA

text english 'a title' '' 'Twenty two rows, zero failing.'
text spanish 'a title' '' 'Cincuenta y tres filas, veintidos de ellas rojas, cero en FALLA.'
text record-es 'BANCO: an older bench' 'RESULTADO: 53 filas, 22 de ellas rojas, 0 en FALLA'
row cifras-12 'tens and units written apart are read in English' \
	0 'the 1 total(s)' cifras english record-22
row cifras-13 'and in Spanish, in the message and in the record' \
	0 'the 3 total(s)' cifras spanish record-es
row cifras-14 'and the same words are refused against another record' \
	1 'has rows=53 and the message does not say it' cifras english record-53

row cifras-15 'a record behind a message with no figure is refused' \
	1 'no counted figure was found' cifras plain record-53
text hidden 'a title' '' 'a body.' '# 41 rows' "${SCISSORS}" '+41 rows'
row cifras-16 'a figure in what git drops is not a claim' \
	0 'nothing to compare' cifras hidden
row cifras-17 'a message that cannot be read is not a pass' \
	2 'cannot read the message' cifras missing record-53
row cifras-18 'nor is a call with no message' \
	2 'usage:' cifras

FINISHED=1
echo "RESULT: ${ROWS} rows, ${FAILING} failing"
[ "${FAILING}" -eq 0 ] || exit 1
echo "msg-guard-test: the three checks accept and refuse what they should"
