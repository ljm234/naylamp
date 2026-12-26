#!/usr/bin/env bash
# hosts-common.sh: what the tests that run a gate whole share: a copy of the
# tree, three hosts that are folders of this machine, and the rows. A test loads
# it after it has set BANCO, its name. It makes the folder TALLER, with this in
# it:
#
#   arbol    the copy, a repository of its own. The scripts that are tested run
#            from there
#   casa/N   the home of host N
#   estado   files that make a host behave in another way. Their names are said
#            where each one is read
#   bin      the stand-ins, first in PATH
#
# The addresses are reserved for documentation (RFC 5737), and NAYLAMP_RED_ARM=1
# makes gate/common.sh print that nothing of this is evidence.
RAIZ="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TALLER="$(mktemp -d "${TMPDIR:-/tmp}/naylamp-hosts.XXXXXX")" || exit 2
TALLER="$(cd "${TALLER}" && pwd -P)"
ARBOL="${TALLER}/arbol"
FILAS=0
FALLAS=0
COMPLETO=0
GRUPO_VIVO=""

# para_todo stops every process that a row started. The script that is running and
# its children are one group. The nodes and the sessions of a host that is gone
# are not in it, but they have the path of this folder in their command line. The
# path goes to awk through the environment, so that awk does not find itself.
para_todo() {
	local pid
	[ -z "${GRUPO_VIVO}" ] || kill -9 -- "-${GRUPO_VIVO}" 2>/dev/null
	GRUPO_VIVO=""
	for pid in $(ps -ww -A -o pid= -o args= | T="${TALLER}/" awk 'index($0, ENVIRON["T"]) { print $1 }'); do
		[ "${pid}" = "$$" ] || kill -9 "${pid}" 2>/dev/null
	done
	return 0
}

limpia() {
	local rc=$?
	# A second signal would end the script here and leave nodes running.
	trap '' INT TERM
	para_todo
	case "${TALLER}" in
		*/naylamp-hosts.*) rm -rf -- "${TALLER}" ;;
	esac
	if [ "${COMPLETO}" -ne 1 ]; then
		echo "${BANCO}: stopped before its total, so the rows above are not a result" >&2
		[ "${rc}" -eq 0 ] && rc=1
	fi
	exit "${rc}"
}
trap limpia EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---- the copy of the tree ----
#
# It is a repository of its own, because the gates record the commit they run
# from. The settings of git on this machine are left out: they may sign, or run
# hooks.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "${ARBOL}" "${TALLER}/bin" "${TALLER}/tmp" "${TALLER}/estado"
( cd "${RAIZ}" && git ls-files -z | xargs -0 tar cf - ) | ( cd "${ARBOL}" && tar xf - ) || exit 2
git_aqui() { git -C "${ARBOL}" -c user.name=test -c user.email=test@localhost "$@"; }
{ git_aqui init -q && git_aqui add -A && git_aqui commit -q -m 'the tree under test'; } >/dev/null 2>&1 || {
	echo "${BANCO}: the copy of the tree could not be made" >&2; exit 2; }

# ---- the stand-ins ----

# ssh and scp. The remote command runs in the folder of the host, which is also
# its HOME. A host does these things that the scripts depend on:
#
#   - without -n, ssh reads the input of whoever calls it, to the end
#   - it ends when the remote command and everything that holds its output end
#   - when the power goes, the session does not end. The two ServerAlive options
#     end it, and without them it stays there
#   - a host that is down does not answer, and ssh gives 255
#
# The addresses of the hosts become ports of loopback, /proc becomes a folder of
# the host, and the nodes run a binary of this machine while their files are the
# ones that were copied.
#
# Files of estado/ for one host, with its number first:
#
#   N.no-responde          it answers nothing
#   N.variable             its text, NAME=value, is in the environment there
#   N.falla                a command that has this text ends with 1
#   N.pierde               one line or more. The first command that has one of
#                          them runs, and the connection is lost before it answers
#   N.sudo-pide            sudo asks for a password
#   N.sin-python3          it has no python3
#   N.clock                its text is how many seconds its clock is ahead
#   N.no-se-corta          the power does not go
#   N.no-arma              the canary cannot be written
#   N.no-vuelve            it does not come back
#   N.reinicio-limpio      what was not synced is there after the restart
#   N.el-mutante-no-pierde the same, for the log of the mutant alone
#   N.corre-el-real        the mutant runs the real build
cat > "${TALLER}/bin/ssh" <<'SSH'
#!/usr/bin/python3
import glob, os, re, select, shutil, signal, subprocess, sys, time

TALLER = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
YO = os.path.basename(sys.argv[0])
HOSTS = {'192.0.2.1': '1', '192.0.2.2': '2', '192.0.2.3': '3'}
SEMILLA = 4096      # what gate/p2.sh syncs of its canary
VUELTA = 1.5        # how long a host is down

if os.environ.get('NAYLAMP_RED_ARM') != '1':
    sys.exit('this is not the real %s, and it does not answer without NAYLAMP_RED_ARM=1' % YO)

def casa(n): return os.path.join(TALLER, 'casa', n)
def estado(n, que): return os.path.join(TALLER, 'estado', n + '.' + que)
def hay(n, que): return os.path.exists(estado(n, que))
def disparo(n): return os.path.join(casa(n), 'proc', 'sysrq-trigger')
def texto(n, que):
    try: return open(estado(n, que)).read().strip()
    except OSError: return ''

def se_pierde(n, orden):
    "whether the answer of this command is lost. A line of N.pierde counts once"
    if not hay(n, 'pierde'): return False
    lineas = open(estado(n, 'pierde')).read().splitlines()
    for l in lineas:
        if l in orden:
            lineas.remove(l)
            with open(estado(n, 'pierde'), 'w') as f: f.write('\n'.join(lineas))
            return True
    return False

def opciones(args):
    o, sueltas = {}, set()
    while args and args[0].startswith('-'):
        a = args.pop(0)
        if a == '-o':
            k, v = args.pop(0).split('=', 1); o.setdefault(k, v)
        elif a == '-i': args.pop(0)
        elif a in ('-n', '-q', '-r'): sueltas.add(a)
        else: sys.exit('the stand-in of %s does not know %s' % (YO, a))
    return o, sueltas

def destino(d):
    n = HOSTS.get(d.split('@')[-1])
    if n is None: sys.exit('the stand-in of %s has no host %s' % (YO, d))
    return n

def nodos(n):
    "the pid files of the host, and the processes that are really its nodes"
    for nombre in ('naylampd', 'naylampd-mutante'):
        try: pid = int(open(os.path.join(casa(n), 'naylamp', nombre + '.pid')).read())
        except (OSError, ValueError): continue
        args = subprocess.run(['ps', '-ww', '-p', str(pid), '-o', 'args='], stdout=subprocess.PIPE, universal_newlines=True).stdout
        yield nombre, pid, args.startswith(os.path.join(TALLER, 'nativo', nombre) + ' ')

def proc(n):
    "/proc/<pid>/exe of the nodes that run now, and nothing of the ones that ended"
    for d in glob.glob(os.path.join(casa(n), 'proc', '[0-9]*')): shutil.rmtree(d, ignore_errors=True)
    for nombre, pid, vive in nodos(n):
        if not vive: continue
        d = os.path.join(casa(n), 'proc', str(pid)); os.makedirs(d, exist_ok=True)
        archivo = 'naylampd' if hay(n, 'corre-el-real') else nombre
        try: os.symlink(os.path.join(casa(n), 'naylamp', 'bin', archivo), os.path.join(d, 'exe'))
        except FileExistsError: pass

def corta(n):
    "the power goes"
    open(disparo(n), 'w').close()
    if hay(n, 'no-se-corta'): return
    open(estado(n, 'caido'), 'w').close()
    for _, pid, vive in nodos(n):
        if vive: os.kill(pid, signal.SIGKILL)
    if not hay(n, 'reinicio-limpio'):
        testigo = os.path.join(casa(n), 'naylamp', 'testigo-corte.bin')
        if os.path.exists(testigo) and os.path.getsize(testigo) > SEMILLA: os.truncate(testigo, SEMILLA)
        if not hay(n, 'el-mutante-no-pierde'):
            for f in glob.glob(os.path.join(casa(n), 'naylamp', 'data-mutante', 'raft-*.log')): os.truncate(f, 0)
    with open(os.path.join(casa(n), 'proc', 'sys', 'kernel', 'random', 'boot_id'), 'w') as f: f.write('%s-%.6f\n' % (n, time.time()))
    if not hay(n, 'no-vuelve') and os.fork() == 0:
        os.setsid()
        for fd in (0, 1, 2): os.close(fd)
        time.sleep(VUELTA)
        os.remove(estado(n, 'caido'))
        os._exit(0)

def cuelga(o):
    "the session of a host that is gone. Its times are a fortieth of the real ones"
    try: time.sleep(int(o['ServerAliveInterval']) * int(o['ServerAliveCountMax']) / 40)
    except KeyError: time.sleep(3600)
    sys.exit(255)

def ssh(args):
    o, sueltas = opciones(args)
    n = destino(args.pop(0))
    if '-n' not in sueltas and not sys.stdin.isatty(): sys.stdin.read()
    if hay(n, 'caido') or hay(n, 'no-responde'):
        time.sleep(0.2); sys.exit(255)
    orden = ' '.join(args)
    falla = bool(texto(n, 'falla')) and texto(n, 'falla') in orden
    pierde = se_pierde(n, orden)
    if hay(n, 'no-arma'): orden = orden.replace('head -c', 'false')
    orden = orden.replace('/proc/', casa(n) + '/proc/')
    orden = re.sub(r'198\.51\.100\.([123]):(\d+)', lambda m: '127.0.0.1:%d' % (11000 + 1000 * int(m.group(1)) + int(m.group(2))), orden)
    orden = re.sub(r'\./bin/(naylampd(-mutante)?) ', lambda m: os.path.join(TALLER, 'nativo', m.group(1)) + ' ', orden)
    proc(n)
    env = dict(os.environ, HOME=casa(n), HOSTS_ESTE=estado(n, ''))
    env.update([texto(n, 'variable').split('=', 1)] if hay(n, 'variable') else [])
    p = subprocess.Popen(['bash', '-c', orden], cwd=casa(n), env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, preexec_fn=os.setsid)
    salidas = {p.stdout.fileno(): 1, p.stderr.fileno(): 2}
    while salidas:
        for fd in select.select(list(salidas), [], [], 0.03)[0]:
            datos = os.read(fd, 65536)
            if not datos: del salidas[fd]
            elif not pierde: os.write(salidas[fd], datos)
        if os.path.getsize(disparo(n)) > 0: corta(n)
        if hay(n, 'caido'):
            os.killpg(p.pid, signal.SIGKILL); cuelga(o)
    rc = p.wait(); proc(n)
    sys.exit(1 if falla else 255 if pierde or rc < 0 else rc)

def scp(args):
    o, sueltas = opciones(args)
    rutas = []
    for a in args:
        if '@' in a and ':' in a:
            d, r = a.split(':', 1); n = destino(d)
            if hay(n, 'caido') or hay(n, 'no-responde'): sys.exit(255)
            a = os.path.join(casa(n), r)
        rutas.append(a)
    sys.exit(subprocess.call(['cp'] + (['-R'] if '-r' in sueltas else []) + rutas, stderr=subprocess.DEVNULL))

(scp if YO == 'scp' else ssh)(sys.argv[1:])
SSH
cp "${TALLER}/bin/ssh" "${TALLER}/bin/scp"

# What a host runs and this machine may not have, or has in another form. The
# scripts call the python3 of this machine by its whole path, so the one here is
# only found by what runs on a host.
printf '%s\n' '#!/bin/sh' '[ ! -e "${HOSTS_ESTE}sudo-pide" ] || exit 1' '[ "$1" = -n ] && shift' 'exec "$@"' > "${TALLER}/bin/sudo"
printf '%s\n' '#!/bin/sh' '[ ! -e "${HOSTS_ESTE}sin-python3" ] || exit 127' 'exec /usr/bin/python3 "$@"' > "${TALLER}/bin/python3"
# The gates also call date on this machine, where there is no HOSTS_ESTE.
printf '%s\n' '#!/bin/sh' '[ -n "${HOSTS_ESTE:-}" ] && [ -e "${HOSTS_ESTE}clock" ] && [ "$*" = +%s ] || exec /bin/date "$@"' 'echo $(( $(/bin/date +%s) + $(cat "${HOSTS_ESTE}clock") ))' > "${TALLER}/bin/date"
printf '%s\n' '#!/bin/sh' 'exec shasum -a 256 "$@"' > "${TALLER}/bin/sha256sum"
printf '%s\n' '#!/bin/sh' "trap '' HUP" 'exec "$@"' > "${TALLER}/bin/nohup"
chmod +x "${TALLER}"/bin/*

export PATH="${TALLER}/bin:${PATH}" TMPDIR="${TALLER}/tmp" NAYLAMP_RED_ARM=1
export NAYLAMP_GATE_HOSTS=192.0.2.1,192.0.2.2,192.0.2.3
export NAYLAMP_GATE_PRIVATE=198.51.100.1,198.51.100.2,198.51.100.3
export NAYLAMP_GATE_KEY="${TALLER}/llave" NAYLAMP_GATE_USER=nobody
: > "${NAYLAMP_GATE_KEY}"
unset NAYLAMP_P1_LOCAL NAYLAMP_P2_LOCAL NAYLAMP_GATE_NODE_FLAGS

# ---- what the rows use ----

# hosts_nuevos: the three hosts as they come, with nothing in them, and no output
# of an earlier row in the copy.
hosts_nuevos() {
	local n
	para_todo
	rm -rf -- "${TALLER}/casa" "${TALLER}/estado" "${ARBOL}"/gate/out/p[12]-[0-9]* "${ARBOL}"/gate/out/p2-fleet-*
	mkdir -p "${TALLER}/estado"
	for n in 1 2 3; do
		mkdir -p "${TALLER}/casa/${n}/proc/sys/kernel/random"
		echo 176 > "${TALLER}/casa/${n}/proc/sys/kernel/sysrq"
		echo "${n}-first" > "${TALLER}/casa/${n}/proc/sys/kernel/random/boot_id"
		: > "${TALLER}/casa/${n}/proc/sysrq-trigger"
	done
}

# con_limite <seconds> <log> <command>...: runs it in the copy with its output in
# the log, and returns its status, or 124 when it is still running after that
# time. It runs in a group of its own, so that whatever it left in the background
# ends with it, and does not write to the hosts of the next row.
con_limite() {
	local tope="$1" log="$2" i=0 rc=""
	shift 2
	( cd "${ARBOL}" && exec /usr/bin/python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@" ) > "${log}" 2>&1 < /dev/null &
	GRUPO_VIVO=$!
	while kill -0 "${GRUPO_VIVO}" 2>/dev/null; do
		[ "${i}" -lt $(( tope * 4 )) ] || { rc=124; break; }
		sleep 0.25; i=$((i + 1))
	done
	[ -n "${rc}" ] && kill -9 -- "-${GRUPO_VIVO}" 2>/dev/null
	wait "${GRUPO_VIVO}" 2>/dev/null; i=$?
	kill -9 -- "-${GRUPO_VIVO}" 2>/dev/null
	GRUPO_VIVO=""
	return "${rc:-${i}}"
}

# cambia <file> <text> <new text>: puts a mistake in a script of the copy. The
# text has to be there once. restaura takes it out.
cambia() {
	/usr/bin/python3 - "${ARBOL}/gate/$1" "$2" "$3" <<'PY' || { echo "${BANCO}: the text of a mistake is not in gate/$1 once" >&2; exit 2; }
import sys
p, viejo, nuevo = sys.argv[1:]
t = open(p, encoding='utf-8').read()
if t.count(viejo) != 1: sys.exit(1)
open(p, 'w', encoding='utf-8').write(t.replace(viejo, nuevo))
PY
}
restaura() { git_aqui checkout -q -- gate; }

# veredicto <log> <verdict>...: the word that a run gave to each of them, with a
# bar between two.
veredicto() {
	local log="$1" v salida=""
	shift
	for v in "$@"; do salida="${salida}${salida:+|}$(sed -n "s/^gate: verdict ${v} = //p" "${log}" | tail -1)"; done
	printf '%s' "${salida}"
}
dice() { grep -qF -- "$2" "$1" && echo yes || echo no; }

# fila <row> <wanted> <got> <what it shows> <log>
fila() {
	FILAS=$((FILAS + 1))
	if [ "$2" = "$3" ]; then
		printf 'ROW %-14s OK    %s\n' "$1" "$4"
	else
		printf 'ROW %-14s FAILING %s (wanted [%s], got [%s])\n' "$1" "$4" "$2" "$3"
		sed 's/^/    | /' "$5" | tail -n 40
		FALLAS=$((FALLAS + 1))
	fi
}

# corre_filas <all the rows> [row]...: runs the ones that are named, or all of
# them, and prints the total. Each row is a function named fila_<row>.
corre_filas() {
	local todas="$1" r
	shift
	# shellcheck disable=SC2086
	[ $# -gt 0 ] || set -- ${todas}
	for r in "$@"; do
		case " ${todas} " in
			*" ${r} "*) ;;
			*) echo "${BANCO}: there is no row ${r}. The rows are: ${todas}" >&2; exit 2 ;;
		esac
	done
	for r in "$@"; do "fila_${r}"; done
	echo "RESULT: ${FILAS} rows, ${FALLAS} failing"
	COMPLETO=1
	[ "${FILAS}" -gt 0 ] && [ "${FALLAS}" -eq 0 ] || exit 1
	exit 0
}
