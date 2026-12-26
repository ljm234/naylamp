#!/usr/bin/env bash
# english.sh: the comments, the messages and the names of this repository are in
# English. This looks for what is still in Spanish, in every file that git tracks
# and in the names of the files.
#
# A line counts when it has a letter with an accent, or one of the words below. A
# line in Spanish hardly does without them, and English does not use them. A word
# is what stands between two characters that are not letters, so the parts of a
# name like read_file count one by one.
#
# First it reads some lines that are written here, because a search that finds
# nothing says nothing if it cannot find.
#
# Usage: .github/english.sh
# Exit:  0 when nothing is left
#        1 when something is. The lines are printed
#        2 when the search does not work
set -euo pipefail
export LC_ALL=C

WORDS='
ahora algo alguna algunas alguno algunos anterior antes aqui arbol archivo
archivos arnes artefacto aunque banco cada carpeta cerrojo cierre cifra cifras
codigo comando completa corrida corridas cual cuales cualquier cuando cuatro
cuenta datos debe deben deja dejar dentro desde despues detras dia dias
directorio donde durante ejemplo enlace ensayo ensayos entera entero entonces
entorno entrada escribe escribir esa esas ese eso esos espera esta estaba estan
estas este esto estos etiqueta existe falla fallo fallos falta faltan fecha
fichero ficheros fierro fila filas fuera guarda hace hacen hacer hacia hasta hay
hecho huella incierto las lectura leer lider limpia limpio lineas llave
los luego maquina marcador mayoria menos mensaje mensajes mientras misma mismas
mismo mismos mitad mucho muchos muerto mutante mutantes muy nada ningun ninguna
ninguno nodo nodos nombre nombres nueva nuevas nuevo nuevos numero nunca otra
otras otro otros palabra palabras para paquete parte pero por porque primera
primero proceso propia propio prueba pruebas puede pueden que queda quedan quien
quita raiz razon rojo salida salir segundos seguro sello semilla semillas
siembra siempre siguiente sigue sobre sus tambien tarda tener tenia testigo
texto tiempo tiene tienen todas todos toda tres ultima ultimas ultimo ultimos
una unas unico uno unos vacia vacio veces verdad verde veredicto vez vieja
viejas viejo viejos vuelo vuelta vuelve
'
WORD="(^|[^[:alpha:]])($(tr -s '\n ' '|' <<< "${WORDS}" | sed 's/^|//; s/|$//'))([^[:alpha:]]|\$)"
ACCENT=$'[^\t -~]'

# spanish <file>...: the lines that count, with their file and number. It
# returns 1 when there are none.
spanish() { LC_ALL=C grep -nHIiE -e "${WORD}" -e "${ACCENT}" -- "$@"; }

cd "$(dirname "$0")/.."
WORK="$(mktemp -d "${TMPDIR:-/tmp}/english.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT

# ---- lines with a known answer ----

# known <what it is> <how many lines count>: the lines come on stdin.
known() {
	local n
	cat > "${WORK}/lines"
	n="$({ spanish "${WORK}/lines" || true; } | grep -c . || true)"
	if [ "${n}" != "$2" ]; then
		echo "english: $1: ${n} count, and $2 should" >&2
		exit 2
	fi
	echo "english: $1: ${n} count, as they should"
}
known "three lines in Spanish" 3 <<'LINES'
# el nodo que no responde se retira
echo "gate: la red no contesta; se intenta otra vez"
leer_fila() { read -r x; }
LINES
known "a line whose only sign is an accent" 1 <<< $'return errors.New("la conexi\303\263n cae")'
known "four lines in English" 0 <<'LINES'
# the last node that answered is the one that leads
for id in "${ids[@]}"; do printf '%s\n' "${id}"; done
ip link set lo up; test "${n}" -le 3; su nobody -s /bin/sh
// a delete of an id that was never written is not an error
LINES
{ cat gate/cluster.sh; echo '# si la copia no llega, se deja para la siguiente'; } > "${WORK}/copy"
known "gate/cluster.sh with one line in Spanish added to it" 1 < "${WORK}/copy"

# ---- the tree ----

files=()
while IFS= read -r -d '' f; do
	# This one has the words.
	[ "${f}" = .github/english.sh ] || files+=("${f}")
done < <(git ls-files -z)
printf '%s\n' "${files[@]}" > "${WORK}/names of the files"

rc=0
spanish "${files[@]}" "${WORK}/names of the files" || rc=$?
case "${rc}" in
	0) echo "english: the lines above are in Spanish, or have a character that is not ASCII" >&2; exit 1 ;;
	1) echo "english: nothing is left in Spanish in ${#files[@]} files" ;;
	*) echo "english: the search ended with ${rc}, so it says nothing" >&2; exit 2 ;;
esac
