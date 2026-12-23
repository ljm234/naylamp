#!/bin/sh
# msg-cifras.sh: the totals that a commit message gives are the ones of the runs
# it stands on. It is run by hand before signing. A hook could not do it,
# because only the author knows which run a message quotes.
#
# What it checks is one thing: when a run is named, its own total has to be in
# the message. The other figures of the message are not compared with it,
# because a message can also speak of a part of the rows or of an earlier stage.
#
# The figures are read as digits and as words, in English and in Spanish, up to
# ninety nine.
#
# Usage:
#   gate/msg-cifras.sh <message file> <run> [run...]
#
# Exit: 0 nothing to compare, or the total of every named run is in the message
#       1 the total of a named run is not in the message; both are printed
#       2 the step was skipped or could not run, which is not a pass

set -eu

if [ "$#" -lt 1 ]; then
	echo "msg-cifras: usage: $0 <message file> <raw> [raw...]" >&2
	COMPLETO=1; exit 2
fi

MENSAJE="$1"
shift

if [ ! -r "${MENSAJE}" ]; then
	echo "msg-cifras: cannot read the message at ${MENSAJE}" >&2
	echo "msg-cifras: that is not a pass, it is the step failing to run" >&2
	COMPLETO=1; exit 2
fi

# The reader of figures, the same for the message and for the runs. It takes
# both orders, "53 filas" and "filas: 24".
LECTOR='
function valor(t,   a, b, p) {
	t = tolower(t)
	if (t ~ /^[0-9]+$/) return t + 0
	if (t in PAL) return PAL[t]
	p = index(t, "-")
	if (p > 0) {
		a = substr(t, 1, p - 1); b = substr(t, p + 1)
		if ((a in PAL) && (b in PAL) && PAL[a] >= 20) return PAL[a] + PAL[b]
	}
	return -1
}
BEGIN {
	split("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen", E, " ")
	for (i = 1; i <= 20; i++) PAL[E[i]] = i - 1
	split("twenty thirty forty fifty sixty seventy eighty ninety", D, " ")
	for (i = 1; i <= 8; i++) PAL[D[i]] = (i + 1) * 10
	split("cero uno una dos tres cuatro cinco seis siete ocho nueve diez once doce trece catorce quince dieciseis diecisiete dieciocho diecinueve veinte", S, " ")
	V["cero"]=0; V["uno"]=1; V["una"]=1; V["dos"]=2; V["tres"]=3; V["cuatro"]=4
	V["cinco"]=5; V["seis"]=6; V["siete"]=7; V["ocho"]=8; V["nueve"]=9; V["diez"]=10
	V["once"]=11; V["doce"]=12; V["trece"]=13; V["catorce"]=14; V["quince"]=15
	V["dieciseis"]=16; V["diecisiete"]=17; V["dieciocho"]=18; V["diecinueve"]=19
	V["veinte"]=20; V["veintiun"]=21; V["veintiuno"]=21; V["veintiuna"]=21
	V["veintidos"]=22; V["veintitres"]=23; V["veinticuatro"]=24; V["veinticinco"]=25
	V["veintiseis"]=26; V["veintisiete"]=27; V["veintiocho"]=28; V["veintinueve"]=29
	V["treinta"]=30; V["cuarenta"]=40; V["cincuenta"]=50; V["sesenta"]=60
	V["setenta"]=70; V["ochenta"]=80; V["noventa"]=90
	for (k in V) PAL[k] = V[k]
	NOM["rows"]="filas"; NOM["row"]="filas"; NOM["filas"]="filas"; NOM["fila"]="filas"
	NOM["red"]="rojas"; NOM["rojas"]="rojas"; NOM["rojos"]="rojas"
	NOM["failing"]="falla"; NOM["falla"]="falla"; NOM["failures"]="falla"
	NOM["verdicts"]="veredictos"; NOM["veredictos"]="veredictos"
	NOM["findings"]="hallazgos"; NOM["hallazgos"]="hallazgos"
}
{
	# A dot and an underscore are part of a word, so that phase_red and
	# P2.red.barrier are not read as the word red. A dot at the end of a
	# sentence is cut off with the other signs at the edges.
	#
	# A comma or a semicolon ends a count. A total such as `filas: 24,
	# veredictos rojos obtenidos: 15` is read field by field, or the 24 would be
	# joined to the word that comes after the comma.
	n_campos = split($0, CAMPOS, /[,;]/)
	for (ci = 1; ci <= n_campos; ci++) {
	linea = CAMPOS[ci]
	gsub(/[^A-Za-z0-9._-]+/, " ", linea)
	n = split(linea, T, " ")
	for (i = 1; i <= n; i++) {
		t = T[i]
		gsub(/^[._-]+|[._-]+$/, "", t)
		T[i] = t
	}
	for (i = 1; i <= n; i++) {
		v = valor(T[i])
		salto = 0
		# Tens and units: twenty two, and cincuenta y tres, with or without
		# `and` or `y` between them. Hundreds are not read, in either language.
		if (v >= 20 && v % 10 == 0) {
			u = -1
			if (i + 1 <= n) u = valor(T[i+1])
			if (u >= 1 && u <= 9) { v = v + u; salto = 1 }
			else if (i + 2 <= n && (tolower(T[i+1]) == "y" || tolower(T[i+1]) == "and")) {
				u = valor(T[i+2])
				if (u >= 1 && u <= 9) { v = v + u; salto = 2 }
			}
		}
		if (v >= 0) {
			# The number first and the name after it, within three words of
			# the end of the number.
			for (j = i + salto + 1; j <= i + salto + 3 && j <= n; j++)
				if (tolower(T[j]) in NOM) { print NOM[tolower(T[j])] "=" v; break }
		}
	}
	}
	# The name first only with a colon after it, `filas: 24`, which is how the
	# benches of this tree write a total. Without the colon, `red rows appeared
	# 3 times` would be a count that nobody gave. The line is read as it came,
	# because the step above removes the colon.
	cruda = $0
	while (match(cruda, /[A-Za-z]+[ \t]*:[ \t]*[A-Za-z0-9-]+/)) {
		trozo = substr(cruda, RSTART, RLENGTH)
		cruda = substr(cruda, RSTART + RLENGTH)
		p = index(trozo, ":")
		nom = tolower(substr(trozo, 1, p - 1))
		gsub(/[ \t]+/, "", nom)
		val = substr(trozo, p + 1)
		gsub(/[ \t]+/, "", val)
		if ((nom in NOM)) {
			v = valor(val)
			if (v >= 0) print NOM[nom] "=" v
		}
	}
}'

CAJA="$(mktemp -d "${TMPDIR:-/tmp}/msg-cifras.XXXXXX")"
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

# Only the part of the message that git keeps, as in msg-shas.sh.
MARCA="$(git config --get core.commentChar 2>/dev/null || true)"
case "${MARCA}" in ''|auto) MARCA='#' ;; esac
awk -v m="${MARCA}" '
	index($0, m " ------------------------ >8 ------------------------") == 1 { exit }
	index($0, m) == 1 { next }
	{ print }
' "${MENSAJE}" > "${CAJA}/cuerpo"

awk "${LECTOR}" "${CAJA}/cuerpo" | sort -u > "${CAJA}/del-mensaje"

# No figure was found. With no run named, there is nothing to compare. With one
# named, the message should quote its total, so this means that the reader did
# not understand it, and it is refused.
if [ ! -s "${CAJA}/del-mensaje" ]; then
	if [ "$#" -eq 0 ]; then
		echo "msg-cifras: OK, the message states no counted figure and no raw was named, so there is nothing to re-derive"
		COMPLETO=1; exit 0
	fi
	echo "msg-cifras: REFUSED, a raw was named and this step read NO counted figure in the message" >&2
	echo "msg-cifras:   either the message does not quote that raw, or its figures are written in a form this step cannot read" >&2
	echo "msg-cifras:   hundreds are not read in either language; that limit is known and declared" >&2
	COMPLETO=1; exit 1
fi

# A message with figures and no run named is refused.
if [ "$#" -eq 0 ]; then
	echo "msg-cifras: REFUSED, the message states counted figures and no raw was named" >&2
	echo "msg-cifras: what the message claims:" >&2
	sed 's/^/msg-cifras:   /' "${CAJA}/del-mensaje" >&2
	echo "msg-cifras: name the raw that sustains them: $0 ${MENSAJE} <raw>" >&2
	COMPLETO=1; exit 2
fi

# The three forms in which the scripts of this tree print their total. A run
# that has none of them is refused.
ANCLA='^[[:space:]]*(RESULTADO|RESUMEN|resumen|filas)[[:space:]]*:'

fuera=0
: > "${CAJA}/todos-los-totales"

for crudo in "$@"; do
	# A run that was withdrawn does not count. Its file has the word RETIRADA
	# in the name.
	case "${crudo}" in
		*RETIRADA*|*retirada*|*Retirada*)
			echo "msg-cifras: REFUSED, ${crudo} is a RETIRED run and a retired run is not evidence" >&2
			echo "msg-cifras:   clause 27 puts RETIRADA in the name; name the run that stands" >&2
			fuera=$((fuera + 1))
			continue
			;;
	esac
	if [ ! -r "${crudo}" ]; then
		echo "msg-cifras: REFUSED, cannot read the raw at ${crudo}" >&2
		fuera=$((fuera + 1))
		continue
	fi
	grep -E "${ANCLA}" "${crudo}" > "${CAJA}/lineas" 2>/dev/null || true
	if [ ! -s "${CAJA}/lineas" ]; then
		echo "msg-cifras: REFUSED, ${crudo} carries no total line this step knows how to read" >&2
		echo "msg-cifras:   expected a line starting with RESULTADO:, RESUMEN:, resumen: or filas:" >&2
		fuera=$((fuera + 1))
		continue
	fi
	awk "${LECTOR}" "${CAJA}/lineas" | sort -u > "${CAJA}/del-crudo"
	if [ ! -s "${CAJA}/del-crudo" ]; then
		echo "msg-cifras: REFUSED, the total line of ${crudo} yielded no counted figure" >&2
		fuera=$((fuera + 1))
		continue
	fi
	cat "${CAJA}/del-crudo" >> "${CAJA}/todos-los-totales"
	while IFS= read -r par; do
		if grep -qxF "${par}" "${CAJA}/del-mensaje"; then
			continue
		fi
		nombre="${par%%=*}"
		valor="${par#*=}"
		echo "msg-cifras: REFUSED, ${crudo} totals ${nombre}=${valor} and the message never says it" >&2
		dice="$(grep "^${nombre}=" "${CAJA}/del-mensaje" | sed "s/^${nombre}=//" | tr '\n' ' ' || true)"
		if [ -n "${dice}" ]; then
			echo "msg-cifras:   the message says ${nombre}: ${dice}" >&2
		else
			echo "msg-cifras:   the message states no ${nombre} at all" >&2
		fi
		fuera=$((fuera + 1))
	done < "${CAJA}/del-crudo"
done

if [ "${fuera}" -gt 0 ]; then
	echo "msg-cifras: ${fuera} total(s) of the named raws are not in the message; re-derive before signing" >&2
	COMPLETO=1; exit 1
fi

n_tot="$(sort -u "${CAJA}/todos-los-totales" | grep -c . || true)"
echo "msg-cifras: OK, the ${n_tot} total(s) of the named raw(s) all appear in the message"
COMPLETO=1; exit 0
