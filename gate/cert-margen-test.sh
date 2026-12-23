#!/bin/sh
# cert-margen-test.sh: tests that every script agrees on how long the TLS
# certificates have to be valid.
#
# gate/build.sh makes new certificates only when the ones it has fail the
# margin, and gate/p2-preflight.sh refuses to open a session when they fail
# it. If each had a number of its own, the check could refuse certificates
# that a new build would keep. The margin lives in gate/cert-margen.sh and the
# scripts load it from there.
#
# It can run in CI because it reads files of the tree and mints throwaway
# certificates with `openssl`, and needs nothing else. It powers nothing on,
# touches no cloud and writes nothing outside its own directory.
#
# Usage: ./gate/cert-margen-test.sh    (from any folder)
# Exit:  0 if every row holds

set -eu

# The first line names the bench, which tells a saved run from a
# text that quotes its rows.
echo "BANCO: cert-margen-test"

. "$(dirname "$0")/entorno.sh"

AQUI=$(cd "$(dirname "$0")" && pwd)
RAIZ_REPO=$(cd "${AQUI}/.." && pwd)

# The rows run from the root of the repository, wherever the
# script was called from.
cd "${RAIZ_REPO}" || {
	echo "test: no se pudo entrar en ${RAIZ_REPO}" >&2
	exit 1
}

MARGEN_FICH="${AQUI}/cert-margen.sh"
if [ ! -r "${MARGEN_FICH}" ]; then
	echo "test: NO HAY ${MARGEN_FICH}" >&2
	echo "test: sin el, los tres guiones que lo sourcean se niegan a correr" >&2
	echo "test: eso no es un fallo de esta prueba, es su resultado" >&2
	exit 1
fi
. "${MARGEN_FICH}"

CAJON=$(mktemp -d "${TMPDIR:-/tmp}/cert-margen-test.XXXXXX")
# In bash 3.2 a script that stops under set -e or set -u exits through an EXIT
# trap with status 0. COMPLETO says whether the run reached its total.
COMPLETO=0
limpia_y_cierra() {
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "test: ABORTADO antes del resumen; lo impreso arriba NO es un resultado" >&2
		rm -rf -- "$CAJON" 2>/dev/null || true
		exit 1
	fi
	rm -rf -- "$CAJON" 2>/dev/null || true
}
trap limpia_y_cierra EXIT

fallos=0
ROW_LOG="${CAJON}/bench-rows"
: > "${ROW_LOG}"
ok()  { echo "$1"; printf 'OK\n' >> "${ROW_LOG}"; }
mal() { echo "$1" >&2; printf 'FAILING\n' >> "${ROW_LOG}"; fallos=$((fallos + 1)); }

# The scripts that have to agree. The rows below go through this list, so a new
# script is added in one place.
USUARIOS="build.sh p2-preflight.sh p2.sh"

# ---- the margin is there, and it is a number ----
case "${CERT_MARGEN_SEG:-}" in
	''|*[!0-9]*)
		mal "valor:  FALLA, CERT_MARGEN_SEG no es un numero de segundos: '${CERT_MARGEN_SEG:-}'"
		;;
	*)
		ok "valor:  OK, CERT_MARGEN_SEG=${CERT_MARGEN_SEG} segundos, $((CERT_MARGEN_SEG / 3600)) horas"
		;;
esac

# ---- no script has the number written in it ----
literales=0
sueltos=""
for g in ${USUARIOS}; do
	# The number can also come back in quotes, as in `-checkend "7200"`, or as a
	# default, as in `-checkend ${CERT_MARGEN_SEG:-7200}`. Only lines with
	# `checkend` are read, because a default of another variable is not this.
	n=$(grep -cE 'checkend[[:space:]]*"?[0-9]|checkend.*:-[0-9]' "${RAIZ_REPO}/gate/${g}" 2>/dev/null || true)
	case "${n}" in ''|*[!0-9]*) n=0 ;; esac
	if [ "${n}" -gt 0 ]; then literales=$((literales + n)); sueltos="${sueltos} ${g}(${n})"; fi
done
if [ "${literales}" -eq 0 ]; then
	ok "literal: OK, ninguno de los guiones lleva el margen escrito a mano; el numero vive en un solo sitio"
else
	mal "literal: FALLA, ${literales} literal(es) de checkend sueltos:${sueltos}; con dos numeros hay ventana muerta"
fi

# ---- all of them load gate/cert-margen.sh ----
faltan=""
for g in ${USUARIOS}; do
	# The command that loads it is what counts. The name of the file
	# in a comment does not.
	grep -qE '^[[:space:]]*(\.|source)[[:space:]]+"\$\{GATE_DIR\}/cert-margen\.sh"' "${RAIZ_REPO}/gate/${g}" \
		|| faltan="${faltan} ${g}"
done
if [ -z "${faltan}" ]; then
	ok "source: OK, los tres guiones que miran el material sourcean el mismo fichero"
else
	mal "source: FALLA, no lo sourcean:${faltan}; ese guion decide con otro margen o con ninguno"
fi

# ---- no message says the duration by hand ----
# A number in an `echo` does not follow the margin when the margin changes.
prosa=""
for g in ${USUARIOS}; do
	c=$(grep -cEi '(valid for at least|expir(es|ing) within|caduca|quedan menos de)[^"]*[0-9]+[[:space:]]*(hours?|horas|h\b)' "${RAIZ_REPO}/gate/${g}" 2>/dev/null || true)
	case "${c}" in ''|*[!0-9]*) c=0 ;; esac
	[ "${c}" -gt 0 ] && prosa="${prosa} ${g}(${c})"
done
if [ -z "${prosa}" ]; then
	ok "prosa:  OK, ningun texto de los tres guiones cita la duracion a mano; los mensajes se derivan del numero"
else
	mal "prosa:  FALLA, textos con la duracion escrita:${prosa}; un mensaje que miente sobre el margen es peor que ninguno"
fi

# ---- no script changes the value after it loads it ----
pisan=""
for g in ${USUARIOS}; do
	a=$(grep -cE '^[[:space:]]*(export[[:space:]]+)?CERT_MARGEN_SEG=' "${RAIZ_REPO}/gate/${g}" 2>/dev/null || true)
	case "${a}" in ''|*[!0-9]*) a=0 ;; esac
	[ "${a}" -gt 0 ] && pisan="${pisan} ${g}(${a})"
done
if [ -z "${pisan}" ]; then
	ok "pisa:   OK, ningun guion asigna CERT_MARGEN_SEG por su cuenta; el valor con que deciden es el del fichero"
else
	mal "pisa:   FALLA, asignan el margen despues de sourcearlo:${pisan}; sourcear y pisar reabre la ventana muerta"
fi

# ---- the list was not empty ----
# If a script changed its name, the rows above would go through nothing and
# pass.
vistos=0
for g in ${USUARIOS}; do
	[ -f "${RAIZ_REPO}/gate/${g}" ] && vistos=$((vistos + 1))
done
if [ "${vistos}" -eq 3 ]; then
	ok "censo:  OK, los tres guiones existen y se visitaron los tres"
else
	mal "censo:  FALLA, de los tres guiones solo existen ${vistos}; las filas de arriba certifican sobre un conjunto que no recorrieron"
fi

# ---- the check itself, from both sides ----
# One certificate of one day is read with two margins. It has to pass with the
# margin of the scripts and fail with that margin plus a day.
#
# `-days` is the option that every version of openssl has. Its unit is a day, so
# this cannot make a certificate that is shorter than the margin.
MARGEN_LARGO=$(( CERT_MARGEN_SEG + 86400 ))
openssl req -x509 -newkey rsa:2048 -keyout "${CAJON}/k.pem" -out "${CAJON}/un-dia.pem" \
	-nodes -subj "/CN=margen" -days 1 >/dev/null 2>&1 || true
if [ ! -s "${CAJON}/un-dia.pem" ]; then
	echo "test: VACIO. No se pudo acunar el certificado de prueba con openssl req -x509 -days 1" >&2
	echo "test: sin fixture, la fila del limite no mediria nada y saldria verde por vacuidad" >&2
	exit 1
fi
corto_rc=0; openssl x509 -in "${CAJON}/un-dia.pem" -noout -checkend "${MARGEN_LARGO}" >/dev/null 2>&1 || corto_rc=$?
largo_rc=0; openssl x509 -in "${CAJON}/un-dia.pem" -noout -checkend "${CERT_MARGEN_SEG}" >/dev/null 2>&1 || largo_rc=$?
if [ "${corto_rc}" -ne 0 ] && [ "${largo_rc}" -eq 0 ]; then
	ok "limite: OK, un certificado de un dia PASA el margen de ${CERT_MARGEN_SEG}s y NO pasa el de ${MARGEN_LARGO}s: el predicado discrimina"
else
	mal "limite: FALLA, con margen ${MARGEN_LARGO}s rc=${corto_rc} y con ${CERT_MARGEN_SEG}s rc=${largo_rc}; el margen no separa los dos lados"
fi

# ---- without gate/cert-margen.sh, each of the three refuses to run ----
# Each script is run by its own first line. They are bash scripts, and under
# another shell they would stop for another reason with the same status.
faltan_cerrados=""
for g in ${USUARIOS}; do
	COPIA="${CAJON}/repo-${g}"
	mkdir -p "${COPIA}/gate"
	cp "${RAIZ_REPO}/gate/${g}" "${COPIA}/gate/${g}"
	chmod +x "${COPIA}/gate/${g}"
	sin_rc=0
	"${COPIA}/gate/${g}" > "${CAJON}/sin-${g}.out" 2>&1 || sin_rc=$?
	if [ "${sin_rc}" -ne 2 ] || ! grep -q 'cert-margen.sh' "${CAJON}/sin-${g}.out"; then
		faltan_cerrados="${faltan_cerrados} ${g}(rc=${sin_rc})"
	fi
done
if [ -z "${faltan_cerrados}" ]; then
	ok "ausente: OK, sin el fichero del margen los TRES guiones salen con 2 nombrandolo, en vez de seguir con un valor supuesto"
else
	mal "ausente: FALLA, no se niegan bien:${faltan_cerrados}; sin margen no hay comprobacion y suponer uno seria inventarlo"
fi

n_filas=$(grep -c . "${ROW_LOG}" || true)
n_falla=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
COMPLETO=1
echo "RESULTADO: ${n_filas} rows, ${n_falla} failing"
if [ "${n_filas}" -eq 0 ]; then
	echo "test: VACIO. El registro de filas salio a cero, asi que este banco no ha probado nada" >&2
	exit 1
fi
if [ "${n_falla}" -ne "${fallos}" ]; then
	echo "test: el registro cuenta ${n_falla} fallas y el acumulador ${fallos}; las dos cuentas tienen que casar" >&2
	exit 1
fi
[ "${fallos}" -eq 0 ] || { echo "test: ${fallos} fallo(s)" >&2; exit 1; }
echo "test: el margen vive en un solo sitio, los tres guiones que lo miran lo sourcean, discrimina por los dos lados, y sin el fichero se niegan en vez de suponerlo"
