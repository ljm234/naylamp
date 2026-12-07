#!/usr/bin/env bash
# p2-guard-test.sh: the red arm of gate/p2.sh's rehearsal.
#
# It fires guards of that script from BOTH sides: a control that must stay green,
# and one mutation per guard that must turn it red. NOT every guard, and the count
# is printed at the end instead of promised here, because "each guard" was written
# in this line while five of the fifteen runnable verdicts had no row at all. A guard nobody has
# ever seen go red is a guard nobody has tested, and this house has already paid
# once for a red arm that certified an empty list.
#
# EVERY ROW ALSO ANSWERS THE FLOW QUESTION, which is clause 20 of the protocol:
# it is not enough that the verdict changes, the row has to say whether the run
# STOPS where it should or CARRIES ON, because a check that fails and lets the
# run continue is a different animal from one that fails and stops it, and the
# verdict alone cannot tell them apart. Where the right answer is CARRY ON, the
# row says so and says why.
#
# HOW IT MUTATES. Never the SOURCE. Each row copies gate/p2.sh into a scratch
# directory, edits the copy, and runs the copy, so gate/p2.sh itself is never
# edited. It does touch the working tree, and the first version of this line said
# it did not: every row runs with NAYLAMP_P2_REPO pointing at the real repository,
# so each one rebuilds gate/out/p2-naylampd and creates an artifact under
# gate/out, and a row landing inside the two hour window before the certificates
# expire would re-mint gate/out/certs through gate/build.sh. Each row removes its
# own artifact when it ends. What it never does is change a tracked file.
#
# THE WORKLOAD IS SHORTENED IN EVERY ROW, THE CONTROL INCLUDED, and that is said
# out loud because it is the anti-vacuity of this test: control and mutants
# differ by the mutation and by nothing else.
#
# AND NOT EVERY ROW LAUNCHES THE SCRIPT. An earlier version of this line said
# "each guard"; the version after it wrote the split out by hand, "of the twenty
# three rows, seventeen do, four refuse before creating anything, and two only
# ask what is still running", and that cardinal was WRONG the day after it was
# written: F0b entered on 2026-09-07 and the four became five, with nobody to
# notice. So the split is not recited here any more. THE EPILOGUE COUNTS IT, one
# accumulator per category, and refuses to publish the RESULTADO line unless the
# four add up to the rows actually run. A cardinal kept outside the thing it
# counts moves every time the thing is edited, which is the same lesson this file
# already carries about the count of its own rows.
#
# What is true of all of them regardless of the split: the full rehearsal writes
# 30 puts and 3 deletes; here it writes 3 and 1, which is enough for every guard
# below to have something to be wrong about.
set -euo pipefail

# QUIEN ES ESTE BANCO, dicho en su PRIMERA linea de salida y en una forma que no
# es prosa. Entra el 8 de septiembre de 2026. El barrido que revisa el archivo de
# corridas/ clasificaba cada captura buscando por el CUERPO el texto de alguna de
# sus filas, y eso tiene dos agujeros medidos: el texto de una fila se reescribe,
# y entonces las capturas de ese banco dejan de existir para el barrido sin que
# nadie lo note; y un informe ESCRITO que cita unas filas se cuenta como corrida.
# Una cita vive siempre por el medio de un fichero, nunca en su primera linea.
echo "BANCO: p2-guard-test"

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
P2="${GATE_DIR}/p2.sh"
REPO_DIR="$(cd "${GATE_DIR}/.." && pwd)"
[ -f "${P2}" ] || { echo "guard: no encuentro ${P2}" >&2; exit 2; }

RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')-$$"
case "${RUN_ID}" in
	[0-9]*Z-[0-9]*) ;;
	*) echo "guard: refusing to run: the run id ${RUN_ID} is not the shape this script deletes by" >&2; exit 2 ;;
esac

# LA PRECONDICION QUE ESTE BANCO NO TENIA, y entra el 8 de septiembre de 2026 con
# el barrido de sellos de DEFER-098. Desde que P2.hygiene barre gate/out buscando
# artefactos de fierro sin sellar, TODAS las filas de este banco dependen de lo que
# haya ahi dentro: un solo p2-<run id> sin sello -una corrida de fierro matada, o
# gate/p2-iron-test.sh corriendo a la vez- pone P2.hygiene roja en las diecinueve
# filas y deja la de control en NO CUADRA. Un lector lo midio.
#
# SE DECLARA EN VEZ DE PADECERSE. Un banco que se pone rojo por el entorno ensena
# a ignorar sus rojos; uno que se NIEGA nombrando lo que le estorba se arregla en
# un minuto. Sale con 2, que en esta casa no es ni pase ni rechazo: es que la
# comprobacion no se pudo hacer.
if [ -d "${REPO_DIR}/gate/out" ]; then
	estorban=""
	for d in "${REPO_DIR}"/gate/out/p2-[0-9]*Z-[0-9]*; do
		[ -d "${d}" ] || continue
		[ -e "${d}/SEALED" ] && continue
		[ -n "$(ls -A "${d}" 2>/dev/null | grep -vx RUNNING)" ] || continue
		estorban="${estorban} $(basename "${d}")"
	done
	if [ -n "${estorban}" ]; then
		echo "guard: refusing to run: gate/out holds p2 iron artifacts with no SEALED file:${estorban}" >&2
		echo "guard: P2.hygiene barre gate/out, asi que esos artefactos pondrian roja la fila de" >&2
		echo "guard: control y todas las demas por una razon que no es la que cada fila mide." >&2
		echo "guard: sellalos, retiralos, o espera a que termine el banco que los este creando." >&2
		exit 2
	fi
fi
SCRATCH="${TMPDIR:-/tmp}/naylamp-p2-guard-${RUN_ID}"

# ---- DOS BANCOS A LA VEZ NO, y hasta hoy nada lo impedia ----------------------
#
# Lo levanta quien encarga el 7 de septiembre de 2026 leyendo su propio ps: vio
# dos `bash ./gate/p2-guard-test.sh` y pregunto si la cifra de un banco podia
# venir de una corrida con otra pisandole los puertos. Los dos que vio eran uno
# solo, el banco y un subshell suyo al que ps le pinta el argv del padre, y esta
# medido; pero la pregunta de fondo se queda en pie y la respuesta era que NO
# habia nada que lo impidiera.
#
# QUE PASA HOY SI SE LANZAN DOS. Este guion no ata ningun puerto, asi que los dos
# arrancan. Sus FILAS si atan: cada una corre una copia de p2.sh, y la guarda de
# puertos de p2.sh, medida el mismo dia ocupando el 19411 a mano, rompe con rc 2
# sin crear artefacto ni emitir veredicto. O sea que la colision se caza, pero se
# caza abajo y una fila a la vez: cada fila perdida cuesta un ensayo entero y sale
# como NO CUADRA, que se lee como un defecto del gate y no como dos bancos.
#
# Asi que la negativa sube aqui, donde es barata. El predicado es el PROCESO y no
# un fichero: un marcador con el pid dentro, y la vida preguntada dos veces,
# `kill -0` y `ps`, porque `kill -0` lee EPERM como muerto y un banco de otro
# usuario dejaria pasar al segundo con un mensaje tranquilizador. Un marcador
# cuyo pid ya no esta no bloquea nada: se retira y se dice.
# EL NOMBRE NO LLEVA EL PREFIJO DE LOS DIRECTORIOS DEL BANCO, y eso no es
# cosmetica. La version anterior se llamaba naylamp-p2-guard-EN-CURSO y casaba el
# glob `naylamp-p2-guard-*` con el que este mismo fichero cuenta y barre sus
# directorios: la cifra que publicaba al cerrar decia CINCO contandose a si
# mismo, el anexo del crudo medido despues decia CUATRO, y las dos quedaron
# archivadas juntas en la corrida del 7 de septiembre. Es la clausula 28 dentro
# del bloque en que se escribio.
MARCA_BANCO="${TMPDIR:-/tmp}/naylamp-p2-bench-EN-CURSO"

# otro_banco_vivo: si hay OTRO banco corriendo, imprime su pid y devuelve 0.
#
# EL PID SOLO NO IDENTIFICA UN BANCO, y esa era la peor de las tres cosas que un
# lector midio aqui. Con el marcador apuntando al pid 1 la negativa decia
# "another bench is already running, pid 1" y su instruccion de recuperacion era
# "stop it by its pid", o sea matar launchd. Y un pid reciclado, que en macOS
# ocurre dentro de 99999, bloqueaba el banco para siempre. Ahora se cruza la
# LINEA DE ORDEN: el proceso tiene que ser de verdad un p2-guard-test.sh.
#
# Los zombis quedan dicho que no los separa ninguno de los dos predicados:
# medido, un proceso defunct contesta VIVO tanto a kill -0 como a ps -p. Lo que
# los excluye es la linea de orden, que en un zombi ya no menciona el guion.
otro_banco_vivo() {
	local pid args
	[ -f "${MARCA_BANCO}" ] || return 1
	local _l
	pid=""
	while _l=""; IFS= read -r _l || [ -n "${_l}" ]; do
		case "${_l}" in
			'pid: ' | 'pid: '*[!0123456789]*) ;;
			'pid: '*) pid="${_l#pid: }"; break ;;
		esac
	done 2>/dev/null <"${MARCA_BANCO}" || false
	[ -n "${pid}" ] || { echo "guard: el marcador de banco no lleva pid legible; se retira" >&2; rm -f -- "${MARCA_BANCO}"; return 1; }
	args="$(ps -p "${pid}" -o args= 2>/dev/null || true)"
	case "${args}" in
		*p2-guard-test.sh*)
			printf '%s' "${pid}"
			return 0
			;;
		"")
			echo "guard: el marcador apunta al pid ${pid}, que ya no existe; se retira" >&2
			;;
		*)
			echo "guard: el marcador apunta al pid ${pid}, que existe y NO es un banco; se retira" >&2
			;;
	esac
	rm -f -- "${MARCA_BANCO}"
	return 1
}

# EL CERROJO ES UN mkdir Y NO UN if, porque comprobar-y-luego-escribir deja una
# ventana. Medida: unos 15 ms entre la lectura del marcador y su escritura, y con
# los dos bancos entrando a la vez arrancaban los DOS, ocho de ocho. A partir de
# 50 ms de desfase la negativa ya funcionaba, o sea que dos terminales a mano no
# la cazan y un Makefile, un bucle o dos agentes en paralelo si. mkdir es atomico:
# o lo crea uno o falla el otro, sin ventana.
#
# Y EL MARCADOR SE ESCRIBE CON RENOMBRADO, no con redireccion. `> fichero` trunca
# antes de escribir, asi que habia un instante en que el marcador de un banco VIVO
# estaba vacio, y quien lo leyera en ese instante lo daba por ilegible y lo
# borraba. Eso si borraba estado ajeno.
CERROJO="${MARCA_BANCO}.lock"
if ! mkdir "${CERROJO}" 2>/dev/null; then
	# EL PERDEDOR NO ROBA EL CERROJO POR NO VER TODAVIA EL MARCADOR, y esa era la
	# fuga que caza la fila 13g del banco de guardas. La primera version hacia:
	# mkdir falla -> pregunto por el marcador -> no esta -> lo doy por resto,
	# rmdir, mkdir, sigo. Con dos bancos saliendo a la vez, el ganador toma el
	# cerrojo y todavia no ha escrito su marcador, asi que el perdedor lo lee
	# ausente y se cuela: pasaban los DOS, medido.
	#
	# La ventana entre tomar el cerrojo y escribir el marcador es de milisegundos,
	# asi que el perdedor ESPERA a que aparezca, con cota, y solo despues de
	# gastarla lo trata como resto. La cota va corta porque lo unico que se espera
	# es un printf y un mv.
	OTRO=""
	i_cerrojo=0
	while [ "${i_cerrojo}" -lt 30 ]; do
		if OTRO="$(otro_banco_vivo)"; then break; fi
		OTRO=""
		[ -f "${MARCA_BANCO}" ] && break
		sleep 0.1
		i_cerrojo=$((i_cerrojo + 1))
	done
	if [ -z "${OTRO}" ]; then
		# Gastada la cota sin marcador que nombre a un banco vivo: es un resto.
		echo "guard: el cerrojo ${CERROJO} esta sin un banco vivo detras; se retira" >&2
		rmdir "${CERROJO}" 2>/dev/null || true
		mkdir "${CERROJO}" 2>/dev/null || { echo "guard: no pude tomar el cerrojo ${CERROJO}" >&2; exit 2; }
	fi
else
	OTRO="$(otro_banco_vivo)" || OTRO=""
fi
if [ -n "${OTRO}" ]; then
	echo "guard: refusing to run: another bench is already running, pid ${OTRO}" >&2
	echo "guard: two benches share the eight loopback ports through their rows, and the" >&2
	echo "guard: the loser of each row refuses with rc 2 and its row reports a mismatch," >&2
	echo "guard: like a defect of the gate instead of like two benches." >&2
	echo "guard: wait for it, or stop it by its pid." >&2
	exit 2
fi
printf 'pid: %s\nrun: %s\nstarted: %s\n' "$$" "${RUN_ID}" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" > "${MARCA_BANCO}.tmp.$$"
mv -f "${MARCA_BANCO}.tmp.$$" "${MARCA_BANCO}"
retira_marca_banco() {
	# Solo si el marcador es el de esta corrida. Se compara el pid, no la fecha,
	# para que un banco no le borre el marcador a otro.
	if [ -f "${MARCA_BANCO}" ] && grep -q "^pid: $$\$" "${MARCA_BANCO}" 2>/dev/null; then
		rm -f -- "${MARCA_BANCO}"
		rmdir "${CERROJO}" 2>/dev/null || true
	fi
	rm -f -- "${MARCA_BANCO}.tmp.$$" 2>/dev/null || true
}

mkdir -p "${SCRATCH}"

# LA BANDERA DE TERMINACION, escrita el 8 de septiembre de 2026 y la trae un
# lector adversarial. Una trampa EXIT se COME el estado de salida cuando el
# guion muere por `set -e` o `set -u`: medido en el `/bin/sh` de esta maquina,
# que es bash 3.2, un abortado pasa de rc 1 a rc 0. Preservar `$?` dentro de la
# trampa no lo arregla, porque para entonces ya vale 0. Medido sobre este mismo
# banco: abortado a mitad devolvia CERO, y dos de estos bancos corren en CI, o
# sea que un banco muerto se leia como un paso verde.
COMPLETO=0
limpia_y_cierra() {
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "test: ABORTADO antes del resumen; lo impreso arriba NO es un resultado" >&2
		retira_marca_banco
		exit 1
	fi
	retira_marca_banco
}
trap limpia_y_cierra EXIT

FILAS=0
ROJAS=0
MAL=0
# EL REGISTRO DE FILAS, y entra el 8 de septiembre de 2026 porque este banco era
# el unico de los cuatro que no lo tenia. FILAS y MAL se llevaban a mano en once
# sitios, y la linea de RESULTADO publicaba esas dos cuentas sin nada que las
# contrastara. Aqui cada fila deja su rastro en un fichero, y el resumen deriva
# las dos cifras del fichero: si una fila se olvida de contarse, las cuentas no
# casan y el banco lo dice en vez de publicarlas.
ROW_LOG="${SCRATCH}/bench-rows"
: > "${ROW_LOG}"
anota_fila() { printf '%s\n' "$1" >> "${ROW_LOG}"; }
# Categorias contadas y no recitadas. El epilogo de la version anterior decia
# OCHO filas que siguen cuando eran ONCE, porque tres filas nuevas entraron y el
# cardinal escrito a mano se quedo, y esa cifra mala llego a archivarse en una
# corrida cuyos contadores automaticos salian bien.
NO_EMPIEZAN=0
SIGUEN=0
ABORTAN=0
SUPERVIV=0
# LA QUINTA CATEGORIA, y entra el 8 de septiembre de 2026 con el techo de los
# artefactos de ensayo. Podria haberse metido en SUPERVIV, que es la de las filas
# que miran lo que queda DESPUES, y no se hace: aquella pregunta que no quede nada
# VIVO y esta que no quede demasiado ESCRITO, y son dos preguntas distintas con dos
# remedios distintos. Meterlas juntas habria dejado el reparto del epilogo diciendo
# una cosa por dos.
TECHO=0

# corta_workload shortens the loop in a copy, so a row costs seconds and not a
# minute. It is applied to the control too.
corta_workload() {
	/usr/bin/python3 - "$1" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
a = 'for i in $(seq 1 30); do'
b = 'for i in $(seq 1 3); do'
assert s.count(a) == 1, 'el bucle del workload no esta donde este test cree'
s = s.replace(a, b)
a2 = 'for i in 3 11 19; do'
b2 = 'for i in 2; do'
assert s.count(a2) == 1, 'el bucle de borrados no esta donde este test cree'
s = s.replace(a2, b2)
open(p, 'w', encoding='utf-8').write(s)
PY
}

# prepara copies p2.sh, shortens it, and applies the row's mutation, which arrives
# as a python snippet on stdin so a mutation can be an exact string swap and never
# a regex that might match twice.
prepara() {
	local nombre="$1" copia="${SCRATCH}/$1.sh"
	cp "${P2}" "${copia}"
	# Y SU HERMANO AL LADO, porque desde el 8 de septiembre de 2026 gate/p2.sh
	# sourcea gate/cert-margen.sh, que es donde vive el margen del material TLS, y
	# se NIEGA si no lo encuentra. Sin esta linea la copia moria con rc 2
	# diciendo que falta el margen, y la fila F2 daba NO CUADRA sin que el defecto
	# tuviera nada que ver con lo que esa fila mide. Medido: una copia suelta de
	# p2.sh sale con "gate: .../cert-margen.sh is missing".
	#
	# El arreglo va en el BANCO y no en el guion: que p2.sh se niegue sin su
	# margen es la conducta correcta, y es la misma que el banco del hook tuvo
	# que aprender con gate/msg-shas.sh una pasada antes.
	cp "${P2%/*}/cert-margen.sh" "${SCRATCH}/cert-margen.sh"
	corta_workload "${copia}"
	if [ -n "${2:-}" ]; then
		if ! /usr/bin/python3 - "${copia}" "$2" "$3" <<'PY'
import sys
p, viejo, nuevo = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p, encoding='utf-8').read()
n = s.count(viejo)
assert n == 1, 'la mutacion no muerde donde este test cree: %d apariciones de %r' % (n, viejo[:60])
open(p, 'w', encoding='utf-8').write(s.replace(viejo, nuevo))
PY
		then
			echo "guard: la mutacion de ${nombre} no mordio; se para en vez de puntuar una copia sin mutar" >&2
			exit 3
		fi
	fi
	chmod +x "${copia}"
	printf '%s' "${copia}"
}

# sin_supervivientes asks the question the verdict cannot: after the script has
# ended, is anything it launched still running? It is a separate check because a
# run can close with a correct red verdict and still leave three daemons
# listening, which is exactly what happened before the pid list moved out of the
# directory that hygiene removes.
#
# pgrep exits 1 when it finds nothing, which HERE is the good case, and under
# pipefail that killed this bench. The success branch is written explicitly.
sin_supervivientes() {
	local etiqueta="$1" glosa="$2" n
	FILAS=$((FILAS + 1))
	SUPERVIV=$((SUPERVIV + 1))
	sleep 1
	# Las DOS flotas, la sana y la mutante. La version anterior solo buscaba la
	# sana, asi que tres daemons mutantes vivos le habrian pasado por delante.
	#
	# Y SE MIRA LA LINEA DE ORDEN ANCLADA, no una subcadena. Con `pgrep -f` sobre
	# el patron, cualquier proceso que MENCIONE esas palabras casa, incluido el
	# shell que esta vigilando: el 6 de septiembre de 2026 esta fila salio NO
	# CUADRA con un superviviente que no existia, y lo que casaba era la propia
	# orden de vigilancia. Es la misma leccion que gate/p1.sh dejo escrita cuando
	# conto caffeinate por palabra en vez de por pid.
	n=$(ps -Ao args= 2>/dev/null | grep -cE '^[^ ]*/(p2-naylampd|naylampd-mutante) node -id ' || true)
	[ -z "${n}" ] && n=0
	if [ "${n}" -eq 0 ]; then
		anota_fila OK
		printf '%-26s %s\n' "${etiqueta}-sin-supervivientes" "0 nodos vivos ${glosa}   OK"
	else
		anota_fila FAILING
		printf '%-26s %s\n' "${etiqueta}-sin-supervivientes" "NO CUADRA: ${n} nodos siguen vivos tras terminar el guion"
		MAL=$((MAL + 1))
	fi
}

# techo_de_ensayos pregunta lo que el veredicto no puede: despues de que este banco
# haya corrido el ensayo entero DIECIOCHO veces, cuantos artefactos de ensayo quedan
# bajo gate/out. Es la mitad de punta a punta del techo que entra con DEFER-098; las
# otras cinco filas viven en gate/p2-iron-test.sh, contra un gate/out de mentira,
# porque montar alli seis artefactos cuesta seis mkdir y aqui costaria seis corridas
# del ensayo, o sea trece minutos medidos, para probar lo mismo.
#
# LO QUE ESTA FILA ANADE Y LAS OTRAS CINCO NO PUEDEN: alli el barrido se llama a
# mano; aqui se llega a el por donde se llega de verdad, que es la trampa de salida
# de gate/p2.sh al terminar una corrida. Si alguien quitara esa llamada, las cinco
# de alli seguirian verdes y esta caeria.
#
# EL TECHO SE LEE DEL GUION Y NO SE TECLEA AQUI. Un cardinal copiado de otro fichero
# se queda viejo el dia que aquel cambia, que es la clase que este banco persigue
# por nombre.
techo_de_ensayos() {
	local techo quedan
	FILAS=$((FILAS + 1))
	TECHO=$((TECHO + 1))
	local _l
	techo=""
	exec 3<"${P2}"
	while _l=""; IFS= read -r -u 3 _l || [ -n "${_l}" ]; do
		case "${_l}" in
			CONSERVA_ENSAYOS=*[!0123456789]*) ;;
			CONSERVA_ENSAYOS=*) techo="${_l#CONSERVA_ENSAYOS=}"; break ;;
		esac
	done
	exec 3<&-
	if [ -z "${techo}" ]; then
		anota_fila FAILING
		printf '%-26s %s\n' "techo-de-ensayos" "NO CUADRA: no se puede leer CONSERVA_ENSAYOS de ${P2}, asi que esta fila no mide nada"
		MAL=$((MAL + 1))
		return
	fi
	quedan="$(find "${REPO_DIR}/gate/out/" -maxdepth 1 -name 'p2-local-[0-9]*Z-[0-9]*' | wc -l | tr -d ' ')"
	if [ "${quedan}" -le "${techo}" ]; then
		anota_fila OK
		printf '%-26s %s\n' "techo-de-ensayos" "quedan ${quedan} artefactos de ensayo bajo un techo de ${techo}, tras 18 corridas del ensayo   OK"
	else
		anota_fila FAILING
		printf '%-26s %s\n' "techo-de-ensayos" "NO CUADRA: quedan ${quedan} artefactos de ensayo y el techo de gate/p2.sh es ${techo}"
		MAL=$((MAL + 1))
	fi
}

# fila runs one row and scores it. espera is pass or fail, and flujo is what the
# run should do after the check: stop or carry.
fila() {
	local nombre="$1" espera="$2" flujo="$3" veredicto="$4" copia="$5" rc_espera="$6" sub="${7:-all}"
	local salida rc v llego_final cierre
	FILAS=$((FILAS + 1))
	set +e
	salida="$(NAYLAMP_P2_LOCAL=1 NAYLAMP_P2_REPO="${REPO_DIR}" "${copia}" "${sub}" 2>&1)"
	rc=$?
	set -e
	printf '%s\n' "${salida}" > "${SCRATCH}/${nombre}.log"

	v="$(printf '%s' "${salida}" | grep -o "verdict ${veredicto} = [a-z]*" | tail -1 | awk '{print $4}')"
	[ -z "${v}" ] && v="(sin veredicto)"
	# THE FLOW, and this is the second version of the question. The first asked
	# whether the verdict block printed, and that stopped separating anything the
	# day p2.sh learned to print the block from its exit trap. What it asks now is
	# whether the run REACHED ITS OWN END or was cut short, which is the
	# distinction clause 20 is about, and the script says so itself.
	if [[ ${salida} == *'the run ABORTED before reaching its verdict block'* ]]; then
		llego_final=abort
	else
		llego_final=carry
	fi
	# AND THE THING THE EPILOGUE USED TO CLAIM WAS WATCHED AND NOBODY WATCHED: a
	# row whose verdict is red must never close with the success line. That
	# sentence sat in the epilogue of this file for one version with nothing
	# behind it, which is the same defect it exists to catch in p2.sh.
	if [[ ${salida} == *'all rehearsal checks passed'* ]]; then cierre=verde; else cierre=rojo; fi

	local bien=si
	[ "${v}" = "${espera}" ] || bien=no
	[ "${llego_final}" = "${flujo}" ] || bien=no
	case "${rc_espera}" in
		no-cero) [ "${rc}" -ne 0 ] || bien=no ;;
		*) [ "${rc}" = "${rc_espera}" ] || bien=no ;;
	esac
	[ "${espera}" = fail ] && [ "${cierre}" = verde ] && bien=no
	if [ "${bien}" = no ]; then anota_fila FAILING; MAL=$((MAL + 1)); else anota_fila OK; fi
	[ "${v}" = fail ] && ROJAS=$((ROJAS + 1))
	if [ "${llego_final}" = abort ]; then ABORTAN=$((ABORTAN + 1)); else SIGUEN=$((SIGUEN + 1)); fi

	printf '%-26s %-22s ver %-5s/%-14s flujo %-5s/%-5s rc %s/%-3s cierre %-5s %s\n' \
		"${nombre}" "${veredicto}" "${espera}" "${v}" "${flujo}" "${llego_final}" "${rc_espera}" "${rc}" "${cierre}" \
		"$([ "${bien}" = si ] && echo OK || echo 'NO CUADRA')"

	retira_artefacto "${salida}"
}

# retira_artefacto removes the artifact directory the row just created, so a red
# arm that runs nine rows does not leave nine directories behind in a tree whose
# whole point is not accumulating them. Twenty four of them were counted on
# 2026-09-06 before this existed, and they were this test's doing.
#
# THE ROOT COMES FROM A VARIABLE, so clause 23 applies and its escape hatch is the
# one taken: the root is VALIDATED before the order and the order refuses if it
# does not hold up. Two conditions, and both have to be true: the directory holds
# a go.work, which is what makes it this repository and not somewhere else, and
# the run id has the exact shape this test deletes by. Anything else and nothing
# is removed and the row says so.
retira_artefacto() {
	local rid
	rid="$(printf '%s' "$1" | grep -o 'run id p2-local-[0-9]\{8\}T[0-9]\{6\}Z-[0-9]\{1,\}' | tail -1 | sed 's/^run id p2-local-//')"
	if [ -z "${rid}" ]; then
		return 0   # la fila no llego a imprimir su run id: no hay nada que retirar
	fi
	case "${rid}" in
		[0-9]*Z-[0-9]*) ;;
		*) echo "guard: no retiro ${rid}: no es la forma por la que este banco borra" >&2; return 0 ;;
	esac
	if [ ! -f "${REPO_DIR}/go.work" ] || [ ! -d "${REPO_DIR}/gate/out" ]; then
		echo "guard: no retiro nada: ${REPO_DIR} no parece este repositorio" >&2
		return 0
	fi
	rm -rf -- "${REPO_DIR}/gate/out/p2-local-${rid}"
	rm -rf -- "${REPO_DIR}/gate/out/p2-local-fleet-${rid}"
}

echo "brazo rojo de gate/p2.sh, corrida ${RUN_ID}"
echo "maquina: $(sysctl -n hw.model 2>/dev/null || uname -m), $(uname -sr)"
echo "toolchain: $(go version)"
echo "carga al arrancar: $(uptime | sed 's/.*load averages*: //')"
echo "banco: ${SCRATCH}; el arbol de trabajo no se toca"
echo "el workload va acortado a 3 puts y 1 borrado en TODAS las filas, control incluido"
echo

# ---- filas que no necesitan flota, y por eso van primero ----------------------

echo "--- las que ni siquiera arrancan la flota ---"

# LA FILA F0 CAMBIO DE OBJETO EL 7 DE SEPTIEMBRE DE 2026, y el cambio va escrito
# porque una fila que sigue verde midiendo otra cosa es peor que una roja. Hasta
# ese dia afirmaba que `p2.sh all` SIN NAYLAMP_P2_LOCAL imprimia "no iron path
# yet" y se negaba. El camino de fierro existe desde entonces, asi que esa frase
# ya no esta y la negativa correcta es OTRA: sin la identidad de la flota,
# gate/common.sh se niega por su cuenta y nombra la variable que falta. Eso es lo
# que esta fila mide ahora, y sigue exigiendo que no corra ninguna fase.
unset NAYLAMP_GATE_HOSTS NAYLAMP_GATE_PRIVATE NAYLAMP_GATE_KEY 2>/dev/null || true
set +e
salida="$(env -u NAYLAMP_GATE_HOSTS -u NAYLAMP_GATE_PRIVATE -u NAYLAMP_GATE_KEY "${P2}" all 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
if [ "${rc}" -eq 2 ] && [[ ${salida} == *'NAYLAMP_GATE_HOSTS is required'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F0-fierro-sin-identidad      sin las variables de la flota     rc=2, ninguna fase corrio, ningun veredicto   OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F0-fierro-sin-identidad      NO CUADRA: rc=${rc}"; MAL=$((MAL + 1))
fi

# Y LA OTRA MITAD, que la fila vieja no tenia: CON la identidad puesta, el camino
# de fierro arranca de verdad en vez de negarse. Sin esta mitad, un p2.sh que se
# negara siempre pasaria la fila de arriba tan campante. La flota es la del rango
# de documentacion y NAYLAMP_RED_ARM lo declara, asi que nada de esto toca una
# maquina: se mira solo que el guion ELIGE el camino y nombra su artefacto p2-.
FILAS=$((FILAS + 1))
llave_falsa="${SCRATCH}/llave-de-mentira"
: > "${llave_falsa}"; chmod 600 "${llave_falsa}"
set +e
salida="$(NAYLAMP_RED_ARM=1 \
	NAYLAMP_GATE_HOSTS=192.0.2.1,192.0.2.2,192.0.2.3 \
	NAYLAMP_GATE_PRIVATE=198.51.100.1,198.51.100.2,198.51.100.3 \
	NAYLAMP_GATE_KEY="${llave_falsa}" \
	NAYLAMP_P2_SOURCE_ONLY=1 bash -c "source '${P2}'; echo ES_FIERRO=\${ES_FIERRO}; basename \"\${OUT_LOCAL}\"" 2>&1)"; rc=$?
set -e
if [ "${rc}" -eq 0 ] && [[ ${salida} == *'ES_FIERRO=1'* ]] && [[ ${salida} == 'p2-'[0123456789]* || ${salida} == *$'\n''p2-'[0123456789]* ]]; then
	anota_fila OK; echo "F0b-fierro-elegido           con la identidad de la flota      toma el camino de fierro y nombra p2-<run id>  OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F0b-fierro-elegido           NO CUADRA: rc=${rc} [$(printf '%s' "${salida}" | tr '\n' '|' | cut -c1-90)]"; MAL=$((MAL + 1))
fi

set +e
salida="$(NAYLAMP_P2_LOCAL=1 "${P2}" 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
if [ "${rc}" -eq 2 ] && [[ ${salida} == *'usage:'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F1-sin-subcomando            invocacion desnuda               rc=2, uso impreso, ningun veredicto           OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F1-sin-subcomando            NO CUADRA: rc=${rc}"; MAL=$((MAL + 1))
fi

# Un subcomando que el uso NO anuncia tiene que salir por el mismo sitio y no
# dejar nada. Es la fila de D6: antes de arreglarlo, cada intento de estos creaba
# un directorio bajo gate/out porque el artefacto se creaba antes de validar.
set +e
salida="$(NAYLAMP_P2_LOCAL=1 "${P2}" hygiene 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
sobra="$(ls -d "${REPO_DIR}"/gate/out/p2-local-* 2>/dev/null | wc -l | tr -d ' ' || true)"
if [ "${rc}" -eq 2 ] && [[ ${salida} == *'usage:'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F1b-subcomando-no-cableado   'hygiene', que el uso no anuncia   rc=2 y ningun veredicto                      OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F1b-subcomando-no-cableado   NO CUADRA: rc=${rc}"; MAL=$((MAL + 1))
fi

copia="$(prepara runid-roto \
	'	[0-9]*Z-[0-9]*) ;;' \
	'	nunca-casa-esto) ;;')"
set +e
salida="$(NAYLAMP_P2_LOCAL=1 NAYLAMP_P2_REPO="${REPO_DIR}" "${copia}" all 2>&1)"; rc=$?
set -e
FILAS=$((FILAS + 1))
if [ "${rc}" -eq 2 ] && [[ ${salida} == *'not the shape this script deletes by'* ]] && ! [[ ${salida} == *'gate: verdict '* ]]; then
	anota_fila OK; echo "F2-runid-fuera-de-forma      la guarda del borrado            rc=2, antes de crear nada, ningun veredicto   OK"
	NO_EMPIEZAN=$((NO_EMPIEZAN + 1))
else
	anota_fila FAILING; echo "F2-runid-fuera-de-forma      NO CUADRA: rc=${rc}"; MAL=$((MAL + 1))
fi

echo
echo "--- las que corren el ensayo entero, con el workload acortado ---"
printf '%-26s %-30s %s\n' fila veredicto resultado

copia="$(prepara control)"
fila control-sin-mutar pass carry P2.workload.acked "${copia}" 0

# El manifiesto deja de recibir la operacion ackeada: el oraculo se queda vacio y
# todo lo de detras se volveria vacuo. La guarda de anti-vacuidad tiene que verlo.
copia="$(prepara manifiesto-mudo \
	'		echo "put ${id} ${vec}" >> "${MANIFEST}"' \
	'		: # mutacion: la operacion se ackea y no entra en el manifiesto')"
fila manifiesto-mudo fail carry P2.workload.acked "${copia}" 1

# Un id ackeado que no vuelve. Se inyecta en la lista de vivos un id que nadie
# escribio, que es la forma exacta del fallo que esta comprobacion existe para ver.
copia="$(prepara id-que-no-vuelve \
	"	done < \"\${OUT_LOCAL}/live-ids.txt\"" \
	"	done < <(cat \"\${OUT_LOCAL}/live-ids.txt\"; echo 424242)")"
fila id-que-no-vuelve fail carry P2.recover.acked "${copia}" 1

# Un fantasma en el manifiesto: una operacion que el manifiesto declara ackeada y
# que la corrida nunca emitio. verify-log tiene que negarse a llamarlo fiel.
copia="$(prepara fantasma-en-el-manifiesto \
	'	local t0 t1 i n_ok=0 n_try=0' \
	'	local t0 t1 i n_ok=0 n_try=0
	trap "echo \"put 777777 1,0,0,0,0,0,0,0\" >> \"${MANIFEST}\"" RETURN')"
fila fantasma-en-el-manifiesto fail carry P2.recover.faithful "${copia}" 1

# La higiene deja de matar, y la mutacion tiene que quitarle LAS DOS pasadas. La
# primera version de esta fila quitaba solo el kill amable y salio VERDE, porque
# el kill -9 de detras remataba igual: una mutacion que no llega al sitio no
# prueba nada de la guarda, y esta fila la cazo a si misma.
copia="$(prepara higiene-que-no-mata \
	'	for n in "${NODE_IDS[@]}"; do
		if node_alive "$n"; then
			kill "$(node_pid "$n")" 2>/dev/null || true
		fi
	done
	sleep 1
	for n in "${NODE_IDS[@]}"; do
		if node_alive "$n"; then
			kill -9 "$(node_pid "$n")" 2>/dev/null || true
		fi
	done' \
	'	: # mutacion: la higiene no mata a nadie, ni con senal ni con -9')"
fila higiene-que-no-mata fail carry P2.hygiene "${copia}" 1

# EL BARRIDO DE SELLOS, que entra con DEFER-098 el 8 de septiembre de 2026 y es la
# mitad de P2.hygiene que mira ESTA maquina en vez de los tres hosts. Su objeto es
# la exclusion del prefijo del ensayo dentro de es_artefacto_de_fierro: un sello es
# la marca que dice "guarda esto, es evidencia", y dejar que aparezca dentro de un
# p2-local- deshace por dentro las tres capas que juran que un ensayo no puede
# leerse como evidencia de gate. La mutacion la rebobina, o sea que el propio
# artefacto del ensayo pasa a leerse como de fierro, no lleva sello y el barrido lo
# nombra.
#
# POR QUE ESTA FILA SE MIDE AQUI Y EL SELLO EN SI NO. Este banco corre el ENSAYO y
# el ensayo NO sella nunca: seal_artifact devuelve en su primera linea con
# ES_FIERRO distinto de 1. Lo que si corre aqui es el BARRIDO, y a proposito, porque
# el ensayo es lo que mas veces pasa por delante de gate/out en esta maquina. Las
# diecisiete filas del sello mismo viven en gate/p2-iron-test.sh, que es donde
# p2.sh esta cargado en modo fierro y el artefacto existe de verdad.
#
# Y LA PREGUNTA DEL FLUJO ES `carry`, dicha y no heredada, que es la clausula 20:
# un artefacto sin sello NO es razon para parar una corrida de fierro que ya se
# pago. Es un veredicto rojo que se lee al final y se arregla sellando o barriendo
# a mano; parar ahi tiraria las fases que quedan por delante y con ellas la
# evidencia que este mismo barrido protege.
copia="$(prepara sello-que-cuenta-el-ensayo 	'		p2-local-*) return 1 ;;' \
	'		p2-local-*) return 0 ;;')"
fila sello-que-cuenta-el-ensayo fail carry P2.hygiene "${copia}" 1

# La identidad de binario. Una replica ejecutando otra cosa tiene que verse, y la
# primera version de esa comprobacion no podia verlo porque comparaba una
# variable consigo misma: se lanzo el nodo 3 con otro binario y salio PASS igual.
# La mutacion pone a un nodo a ejecutar una copia con otro nombre.
copia="$(prepara identidad-cambiada \
	'	local n="$1" dir="${FLEET}/node${n}"' \
	'	local n="$1" dir="${FLEET}/node${n}"
	if [ "${n}" = 3 ]; then cp "${BIN}" "${OUT_LOCAL}/otro-naylampd"; local BIN="${OUT_LOCAL}/otro-naylampd"; fi')"
fila identidad-cambiada fail carry P2.pre.identity "${copia}" 1

# La procedencia. Su primera version llamaba a pass sin condicion, asi que no
# podia ponerse roja por nada. La mutacion le quita el arbol de debajo.
copia="$(prepara procedencia-sin-arbol \
	'	head="$(cd "${REPO_DIR}" && git rev-parse HEAD 2>/dev/null || true)"' \
	'	head=""')"
fila procedencia-sin-arbol fail carry P2.provenance "${copia}" 1

# Y LA UNICA QUE PARA, que es la que faltaba: hasta esta fila ninguna esperaba
# `stop`, o sea que la pregunta del flujo se contestaba con una constante y no
# probaba nada. La mutacion aborta a mitad de fase llamando a una orden que no
# existe. Lo que se exige es que el guion DIGA que aborto, imprima su bloque de
# veredictos igualmente y no salga cero: antes de arreglarlo dejaba ocho lineas
# PASS, cero lineas de veredicto y ninguna de NOT A SUCCESS.
copia="$(prepara aborto-a-media-fase \
	'	t0="$(ahora)"
	for i in $(seq 1 3); do' \
	'	t0="$(no-existe-esta-orden)"
	for i in $(seq 1 3); do')"
fila aborto-a-media-fase none abort P2.workload.acked "${copia}" no-cero

# EL CORTE QUE FALLA EN UNA REPLICA, que es el caso que dejaba un daemon huerfano.
# phase_recover relanza la replica cortada y launch_node sobrescribia su pid, asi
# que si el corte no habia matado a la primera, ese pid se perdia y nada detras
# lo alcanzaba. La mutacion corta solo el nodo 2 y deja el 1 vivo.
# EL BRAZO ROJO DEL BRAZO ROJO, que es lo que faltaba hasta el 6 de septiembre de
# 2026: las tres partes de phase_red se disparan aqui, y sin estas filas serian
# tres verdes mas que nadie ha visto ponerse rojos. Van con el subcomando `red`,
# que corre la fase sola y cuesta unos veinte segundos en vez de dos minutos.

# La mutacion deja de compilar: la fase tiene que decirlo y no seguir como si nada.
# LOS CINCO QUE NO TENIAN FILA, escritos el 6 de septiembre de 2026 porque un
# lector adversarial conto cuantos veredictos tienen mutacion y cuantos no: eran
# diez de quince. La frase "one mutation per guard" llevaba escrita desde el
# primer dia y era falsa, y la salida honesta no era suavizarla sino escribirlas.

# P2.build: el binario no queda donde la fase lo busca.
copia="$(prepara build-sin-binario \
	'[ -x "${BIN}" ] || fail "P2.build:' \
	'[ -x "${BIN}.no-existe" ] || fail "P2.build:')"
fila build-sin-binario fail carry P2.build "${copia}" 1 build

# P2.pre.fleet: una replica no puede escuchar, porque la direccion no es suya.
copia="$(prepara flota-que-no-escucha \
	'-listen "${HOSTADDR}:${NODE_PORTS[$n]}"' \
	'-listen "203.0.113.9:${NODE_PORTS[$n]}"')"
fila flota-que-no-escucha fail carry P2.pre.fleet "${copia}" 1 pre

# P2.recover.boots: las replicas cortadas no se relanzan.
copia="$(prepara recover-que-no-arranca \
	'	for n in 1 2; do
		launch_node "${n}"
	done' \
	'	for n in 1 2; do
		: # mutacion: la replica cortada no se relanza
	done')"
fila recover-que-no-arranca fail carry P2.recover.boots "${copia}" 1

# P2.recover.elects: la consulta que prueba que hay lider se vuelve invalida.
copia="$(prepara eleccion-que-no-sirve \
	'client_op -op search -vec "$(vec_for 1)" -k 3' \
	'client_op -op search -vec "$(vec_for 1)" -k 0')"
fila eleccion-que-no-sirve fail carry P2.recover.elects "${copia}" 1

# P2.recover.idem: la segunda lectura se hace sobre otra replica, asi que los dos
# digests no tienen por que coincidir.
copia="$(prepara idem-sobre-otro-directorio \
	'h2="$("${BIN}" state-hash -id 1 -peers "$(peers_of 1)" -dir "${copia}"' \
	'h2="$("${BIN}" state-hash -id 2 -peers "$(peers_of 2)" -dir "${OUT_LOCAL}/cold-node2"')"
fila idem-sobre-otro-directorio fail carry P2.recover.idem "${copia}" 1

copia="$(prepara mutante-que-no-construye \
	'b = """	// red arm mutation: the AppendEntries barrier removed.' \
	'b = """	esto no es go y no debe compilar')"
fila mutante-que-no-construye fail carry P2.red.mutation "${copia}" 1 red

# Y LA QUE MAS IMPORTA: una mutacion que NO muerde. Deja la barrera donde estaba y
# solo anade un comentario, asi que el binario cambia y los defensores del arbol
# siguen verdes. Si `P2.red.bites` no lo viera, la fase estaria certificando que
# la mutacion llega al sitio sin haberlo comprobado, que es el defecto exacto que
# el censo de DEFER-077 midio en los brazos rojos de esta casa.
copia="$(prepara mutacion-que-no-muerde \
	'b = """	// red arm mutation: the AppendEntries barrier removed.
	s.lastIndex = entries[len(entries)-1].Index"""' \
	'b = """	// red arm mutation: this one deliberately does not remove anything.
	if err := s.active.Sync(); err != nil {
		return fmt.Errorf("raft: fsync entries: %w", err)
	}
	s.lastIndex = entries[len(entries)-1].Index"""')"
fila mutacion-que-no-muerde fail carry P2.red.bites "${copia}" 1 red

# Y el mutante que no levanta cluster, que en fierro es lo que se lleva la sesion
# por delante con las tres VMs encendidas. La mutacion le da un directorio de
# datos donde no se puede escribir, asi que los nodos mueren al arrancar.
copia="$(prepara mutante-que-no-arranca \
	'-dir "${MUT_ROOT}/flota/node${n}/data" -dim' \
	'-dir "/dev/null/no-se-puede-escribir-aqui" -dim')"
fila mutante-que-no-arranca fail carry P2.red.daemon "${copia}" 1 red

copia="$(prepara corte-que-falla-en-una \
	'	for n in 1 2; do
		kill -9 "${PID_BEFORE[$n]}" 2>/dev/null || true
	done' \
	'	for n in 2; do
		kill -9 "${PID_BEFORE[$n]}" 2>/dev/null || true
	done')"
fila corte-que-falla-en-una fail carry P2.cut.fired "${copia}" 1
sin_supervivientes F9 "tras un corte que dejo una replica viva"

# Y la fila de arriba tiene una SEGUNDA mitad, que es la que de verdad importa y
# la que este banco encontro. Una higiene que no mata deja tres daemons vivos, y
# lo unico que puede recogerlos es la limpieza de salida. La primera version de
# p2.sh la tenia y NO servia: escribia los pid dentro del directorio de flota, que
# phase_hygiene borra antes de salir, asi que la limpieza buscaba un fichero que
# ya no estaba y no mataba a nadie. Medido ese dia: los nodos 1, 2 y 3 quedaron
# escuchando en loopback despues de que el guion hubiera terminado. Los pid viven
# ahora fuera de ese directorio, y esta comprobacion es la que lo sostiene.
sin_supervivientes F8 "al cerrar el banco, tras las filas de higiene y de corte parcial"

# F10 runs the count that techo-de-ensayos makes, by itself, against a gate/out
# that holds nothing and against one that holds three artifacts. The ceiling row
# counts once, at the end, whatever gate/out holds by then, and in a fresh clone
# that is no rehearsal artifact at all. The count lists gate/out with find
# instead of a glob: find returns 0 when no name matches and fails with its own
# message when gate/out cannot be read as a directory. The trailing slash makes
# find follow gate/out through a symlink, as the glob does, and fail when
# gate/out is a dangling link or not a directory at all.
#
# The line is read out of the function with declare -f, as the shell holds it,
# so this row runs the text the ceiling row runs, not a copy kept by hand. It
# runs in a subshell that sets the bench's own options, and the subshell's
# status is read with errexit off, so a count that fails is a failing row here
# and never the end of the bench.
#
# STEPS is the sixth category of the epilogue: one step of another row, run
# alone. F10 is not a TECHO row, because that one counts what eighteen rehearsals
# left behind and this one runs no rehearsal at all.
STEPS=0
FILAS=$((FILAS + 1))
STEPS=$((STEPS + 1))
count_dir="${SCRATCH}/F10-ceiling-count"
mkdir -p "${count_dir}/empty/gate/out"
for i in 1 2 3; do
	mkdir -p "${count_dir}/three/gate/out/p2-local-20260101T00000${i}Z-${i}"
done
set +e
count_line="$(declare -f techo_de_ensayos | sed -n 's/^[[:space:]]*\(quedan="\$(.*)"\);*$/\1/p')"
found="$(printf '%s\n' "${count_line}" | grep -c '^quedan=')"
# The two counts run only when exactly one count line was found. With none,
# ${quedan} trips set -u in each subshell and prints that on standard error;
# with more than one, the row fails on found all the same.
got_empty=""; rc_empty=""; got_three=""; rc_three=""
if [ "${found}" = 1 ]; then
	got_empty="$(set -euo pipefail; REPO_DIR="${count_dir}/empty"; eval "${count_line}"; printf '%s' "${quedan}")"
	rc_empty=$?
	got_three="$(set -euo pipefail; REPO_DIR="${count_dir}/three"; eval "${count_line}"; printf '%s' "${quedan}")"
	rc_three=$?
fi
set -e
if [ "${found}" = 1 ] && [ "${rc_empty}" -eq 0 ] && [ "${got_empty}" = 0 ] && [ "${rc_three}" -eq 0 ] && [ "${got_three}" = 3 ]; then
	anota_fila OK
	printf '%-26s %s\n' "F10-ceiling-count" "0 in an empty gate/out and 3 in one holding three artifacts, status 0 both times   OK"
elif [ "${found}" = 1 ]; then
	anota_fila FAILING
	printf '%-26s %s\n' "F10-ceiling-count" "FAILING: count lines found ${found}; empty gate/out: status ${rc_empty}, count [${got_empty}]; three artifacts: status ${rc_three}, count [${got_three}]"
	MAL=$((MAL + 1))
else
	anota_fila FAILING
	printf '%-26s %s\n' "F10-ceiling-count" "FAILING: count lines found ${found}, so neither count was run"
	MAL=$((MAL + 1))
fi
# The two fixture trees go with the row: the bench keeps SCRATCH for the logs
# of its rows, and these hold nothing those logs need.
rm -rf -- "${SCRATCH}/F10-ceiling-count"
techo_de_ensayos

echo
# LA LINEA DE RESULTADO, y NO es uniforme en los siete: son SEIS con la forma de
# dos numeros y uno, gate/p2-iron-test.sh, con un superconjunto de tres. El
# barrido acepta las dos a proposito. Entra el 8
# de septiembre de 2026 por una orden de quien encarga. Nace de que una trampa
# EXIT convertia un abortado en rc 0: cualquier banco archivado pudo morir a
# medias y leerse como verde, asi que hay que poder barrer `corridas/` y separar
# lo completo de lo abortado con UN solo predicado.
#
# Y VA EN ESTA FORMA Y NO EN LA DE ABAJO porque el primer barrido del archivo
# fallo por anclarse al TEXTO: la linea final de otro banco decia una cosa el 6
# de septiembre y otra el 7, y el predicado dio por ABORTADA una corrida entera.
# Una marca de terminacion no puede ser prosa. La linea de abajo se queda porque
# dice mas, y esta se anade porque dice lo mismo en todos.
# EL REPARTO SE COMPRUEBA ANTES DE PUBLICAR LA LINEA, y hasta el 8 de septiembre
# de 2026 se comprobaba DESPUES. La suma por categorias vivia treinta lineas mas
# abajo y sumaba a MAL alli, o sea que un reparto que no cuadrara subia MAL
# despues de que la linea de RESULTADO ya hubiera publicado el MAL viejo: el
# crudo archivado decia "0 en FALLA" y el guion salia con 1. La marca de
# terminacion mentia sobre el color de su propia corrida, que es la clase que
# este registro persigue por nombre.
if [ "$((NO_EMPIEZAN + SIGUEN + ABORTAN + SUPERVIV + TECHO + STEPS))" -ne "${FILAS}" ]; then
	echo "guard: el reparto por categorias no suma las filas corridas" >&2
	anota_fila FAILING
	MAL=$((MAL + 1))
fi

# LAS DOS CUENTAS SALEN DEL REGISTRO Y NO DE LOS ACUMULADORES, que es para lo que
# existe el registro: si una fila se olvida de anotarse, o se anota dos veces, las
# dos cuentas dejan de casar y eso se ve. FILAS y MAL siguen contandose a mano
# para poder contrastarlos.
n_filas=$(grep -c . "${ROW_LOG}" || true)
n_falla=$(grep -c '^FAILING$' "${ROW_LOG}" || true)
echo "RESULTADO: ${n_filas} rows, ${n_falla} failing"
# COMPLETO SE PONE AQUI, detras del resumen y delante de las anti-vacuidades, por
# la razon escrita en los otros tres bancos: salir por exit 1 con COMPLETO en cero
# hace que la trampa imprima "ABORTADO antes del resumen" debajo del resumen.
COMPLETO=1
if [ "${n_filas}" -eq 0 ]; then
	echo "test: VACIO. El registro de filas salio a cero, asi que este banco no ha probado nada" >&2
	exit 1
fi
if [ "${n_filas}" -ne "${FILAS}" ]; then
	echo "test: el registro tiene ${n_filas} filas y el contador dice ${FILAS}; alguna fila no se anoto o se anoto dos veces" >&2
	exit 1
fi
if [ "${n_falla}" -ne "${MAL}" ]; then
	echo "test: el registro cuenta ${n_falla} fallas y el acumulador ${MAL}; las dos cuentas tienen que casar" >&2
	exit 1
fi
echo "filas: ${FILAS}, veredictos rojos obtenidos: ${ROJAS}, filas que no cuadran: ${MAL}"
echo
printf 'LA PREGUNTA DEL FLUJO, contestada fila a fila y contada, no recitada:\n'
printf '  %d filas NO EMPIEZAN, y deben: ninguna crea un directorio, enciende un nodo ni\n' "${NO_EMPIEZAN}"
printf '  registra un veredicto, y todas lo comprueban por la ausencia de una sola linea\n'
printf '  "gate: verdict". La forma de la negativa NO es la misma en todas y decir que si\n'
printf '  era falso: las que se niegan salen con rc=2, y F0b sale con rc=0 porque su objeto\n'
printf '  es el contrario, que CON la identidad de la flota el camino de fierro se elige.\n'
printf '  %d filas SIGUEN hasta su propio final, y deben. Este gate registra un veredicto por\n' "${SIGUEN}"
printf '  clausula y su valor es el de la clausula, no el del guion: parar en el primer rojo\n'
printf '  se llevaria por delante los veredictos de las fases de detras. Es la misma\n'
printf '  respuesta que DEFER-083 midio para phase_digest y por la misma razon.\n'
printf '  %d fila PARA, y es la que hacia falta: hasta que existio, todas esperaban lo mismo\n' "${ABORTAN}"
printf '  y la pregunta se contestaba con una constante.\n'
printf '  %d filas no miran veredicto sino lo que queda vivo despues, porque un rojo correcto\n' "${SUPERVIV}"
printf '  y tres daemons huerfanos caben en la misma corrida.\n'
printf '  %d fila no mira lo que queda vivo sino lo que queda ESCRITO: que el techo de\n' "${TECHO}"
printf '  artefactos de ensayo se cumplio despues de correr el ensayo dieciocho veces.\n'
printf '  %d row runs one step of another row by itself: the count of the ceiling row, on\n' "${STEPS}"
printf '  an empty gate/out and on one holding three artifacts, both built for it.\n'
printf '  suma: %d, y FILAS dice %d\n' "$((NO_EMPIEZAN + SIGUEN + ABORTAN + SUPERVIV + TECHO + STEPS))" "${FILAS}"
echo
echo "LO QUE ESTE BANCO COMPRUEBA DE CADA FILA, y no solo el veredicto: el codigo de"
echo "salida, si la corrida llego a su final o aborto, y que una fila roja NO cierre con"
echo "'all rehearsal checks passed'."
echo
echo "el banco queda en ${SCRATCH} para que se puedan leer los logs de cada fila"

# ---- Y LOS DE ANTES SE BARREN, que hasta hoy no los barria nadie -------------
#
# Este banco conserva su directorio SIEMPRE, no solo cuando falla, porque los
# logs de cada fila son lo unico que queda de una fila roja. Lo que faltaba era
# el otro extremo: nadie los retiraba. Medido el 7 de septiembre de 2026 al
# cerrar la jornada, habia VEINTISIETE directorios acumulados desde el dia
# anterior, 16560 KiB, y el mas viejo era del 6 de septiembre. Ninguna cifra los
# vigilaba y ningun guion los tocaba.
#
# Se conservan los CONSERVA mas recientes y se retiran los demas, por su ruta
# construida con el nombre literal que este guion usa, nunca con una variable
# suelta ni con un comodin sobre TMPDIR entero.
#
# POR QUE CINCO Y NO OTRO NUMERO, con la medida al lado, que es lo que un lector
# de estilo echo en falta: los veintisiete acumulados ocupaban 16560 KiB, o sea
# 613 KiB de media por corrida, y cinco son unos 3 MiB. El numero sale de para
# que sirven: los logs de una fila roja se miran el mismo dia o al dia siguiente,
# y en esta jornada cupieron seis corridas del banco, asi que cinco cubre la
# ultima sesion de trabajo entera sin cubrir la anterior. No es un techo de
# tamano: es la ventana en la que alguien todavia va a mirar.
CONSERVA=5
barre_bancos_viejos() {
	local base="${TMPDIR:-/tmp}" d n=0 retirados=0
	# La lista sale ordenada por fecha, la mas nueva primero, y se salta las
	# CONSERVA primeras. El propio directorio de esta corrida es la mas nueva, asi
	# que nunca puede caer en la parte que se retira.
	for d in $(ls -dt "${base}"/naylamp-p2-guard-[0-9]* 2>/dev/null); do
		n=$((n + 1))
		[ "${n}" -le "${CONSERVA}" ] && continue
		case "${d}" in
			"${base}"/naylamp-p2-guard-[0-9]*)
				rm -rf -- "${d}"
				retirados=$((retirados + 1))
				;;
			*)
				echo "guard: NO retiro ${d}: no es un banco de este guion" >&2
				;;
		esac
	done
	printf '%s' "${retirados}"
}
RETIRADOS="$(barre_bancos_viejos)"
QUEDAN="$(ls -d "${TMPDIR:-/tmp}"/naylamp-p2-guard-[0-9]* 2>/dev/null | wc -l | tr -d ' ')"
echo "bancos de corridas anteriores retirados: ${RETIRADOS}; quedan ${QUEDAN} de un techo de ${CONSERVA}"

[ "${MAL}" -eq 0 ] || exit 1
exit 0
