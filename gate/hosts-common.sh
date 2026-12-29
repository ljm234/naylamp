#!/usr/bin/env bash
# hosts-common.sh: what the tests that run a gate whole share: a copy of the
# tree, three hosts that are folders of this machine, and the rows. A test loads
# it after it has set BENCH, its name. It makes the folder WORK, with this in
# it:
#
#   tree    the copy, a repository of its own. The scripts that are tested run
#           from there
#   home/N  the home of host N
#   state   files that make a host behave in another way. Their names are said
#           where each one is read
#   bin     the stand-ins, first in PATH
#
# The addresses are reserved for documentation (RFC 5737), and NAYLAMP_RED_ARM=1
# makes gate/common.sh print that nothing of this is evidence.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/naylamp-hosts.XXXXXX")" || exit 2
WORK="$(cd "${WORK}" && pwd -P)"
TREE="${WORK}/tree"
ROWS=0
FAILING=0
WHOLE=0
LIVE_GROUP=""

# stop_all stops every process that a row started, and waits until they are gone.
# The script that is running and its children are one group. What runs on the
# hosts is not in it, but it has the path of this folder in its command line. The
# path goes to awk through the environment, so that awk does not find itself.
stop_all() {
	local pids i=0
	[ -z "${LIVE_GROUP}" ] || kill -9 -- "-${LIVE_GROUP}" 2>/dev/null
	LIVE_GROUP=""
	while [ "${i}" -lt 100 ]; do
		pids="$(ps -ww -A -o pid= -o args= | T="${WORK}/" awk -v me="$$" 'index($0, ENVIRON["T"]) && $1 != me { print $1 }')"
		[ -n "${pids}" ] || break
		# shellcheck disable=SC2086
		kill -9 ${pids} 2>/dev/null
		sleep 0.1; i=$((i + 1))
	done
	return 0
}

leave() {
	local rc=$?
	# A second signal would end the script here and leave nodes running.
	trap '' INT TERM
	stop_all
	case "${WORK}" in
		*/naylamp-hosts.*) rm -rf -- "${WORK}" ;;
	esac
	if [ "${WHOLE}" -ne 1 ]; then
		echo "${BENCH}: stopped before its total, so the rows above are not a result" >&2
		[ "${rc}" -eq 0 ] && rc=1
	fi
	exit "${rc}"
}
trap leave EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---- the copy of the tree ----
#
# It is a repository of its own, because the gates record the commit they run
# from. The settings of git on this machine are left out: they may sign, or run
# hooks.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "${TREE}" "${WORK}/bin" "${WORK}/tmp" "${WORK}/state"
( cd "${ROOT}" && git ls-files -z | xargs -0 tar cf - ) | ( cd "${TREE}" && tar xf - ) || exit 2
git_here() { git -C "${TREE}" -c user.name=test -c user.email=test@localhost "$@"; }
{ git_here init -q && git_here add -A && git_here commit -q -m 'the tree under test'; } >/dev/null 2>&1 || {
	echo "${BENCH}: the copy of the tree could not be made" >&2; exit 2; }

# ---- the stand-ins ----

# ssh and scp. The remote command runs in the folder of the host, which is also
# its HOME. A host does these things that the scripts depend on:
#
#   - without -n, ssh reads the input of whoever calls it, to the end
#   - it ends when the remote command and everything that holds its output end
#   - when the power goes, the session does not end. The two ServerAlive options
#     end it, and without them it stays there
#   - a file that was copied to it is empty after the power goes, if nobody synced
#     it
#   - a host that is down does not answer, and ssh gives 255
#
# The addresses of the hosts become ports of loopback, /proc becomes a folder of
# the host, and the nodes run a binary of this machine while their files are the
# ones that were copied. The tests of engine/persist are called by their whole
# path, so that stop_all finds them.
#
# N.unsynced has the inode and the size of each file that was copied to host N and
# not synced. The other files of state/ for one host, with its number first:
#
#   N.silent         it answers nothing
#   N.variable       its text, NAME=value, is in the environment there
#   N.fails          a command that has this text ends with 1
#   N.drops          one line or more. The first command that has one of
#                    them runs, and the connection is lost before it answers
#   N.sudo-asks      sudo asks for a password
#   N.no-python3     it has no python3
#   N.clock          its text is how many seconds its clock is ahead
#   N.not-cut        the power does not go
#   N.late           it goes two seconds later than in the others
#   N.cannot-arm     the canary cannot be written
#   N.not-back       it does not come back
#   N.clean-restart  what was not synced is there after the restart
#   N.mutant-keeps   the same, for what the red arms write alone
#   N.loses-synced   the database of gate/persist.sh is empty after the restart
#   N.damages        the snapshot of that database has a byte changed after it
#   N.runs-the-real  the mutant runs the real build
cat > "${WORK}/bin/ssh" <<'SSH'
#!/usr/bin/python3
import glob, os, re, select, shutil, signal, subprocess, sys, time

WORK = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ME = os.path.basename(sys.argv[0])
HOSTS = {'192.0.2.1': '1', '192.0.2.2': '2', '192.0.2.3': '3'}
SEED = 4096      # what gate/power-cut.sh syncs of the canary
DOWN_S = 1.5        # how long a host is down

if os.environ.get('NAYLAMP_RED_ARM') != '1':
    sys.exit('this is not the real %s, and it does not answer without NAYLAMP_RED_ARM=1' % ME)

def home(n): return os.path.join(WORK, 'home', n)
def state(n, what): return os.path.join(WORK, 'state', n + '.' + what)
def there_is(n, what): return os.path.exists(state(n, what))
def trigger(n): return os.path.join(home(n), 'proc', 'sysrq-trigger')
def text(n, what):
    try: return open(state(n, what)).read().strip()
    except OSError: return ''

def is_dropped(n, command):
    "whether the answer of this command is lost. A line of N.drops counts once"
    if not there_is(n, 'drops'): return False
    lines = open(state(n, 'drops')).read().splitlines()
    for l in lines:
        if l in command:
            lines.remove(l)
            with open(state(n, 'drops'), 'w') as f: f.write('\n'.join(lines))
            return True
    return False

def options(args):
    o, flags = {}, set()
    while args and args[0].startswith('-'):
        a = args.pop(0)
        if a == '-o':
            k, v = args.pop(0).split('=', 1); o.setdefault(k, v)
        elif a == '-i': args.pop(0)
        elif a in ('-n', '-q', '-r'): flags.add(a)
        else: sys.exit('the stand-in of %s does not know %s' % (ME, a))
    return o, flags

def target(d):
    n = HOSTS.get(d.split('@')[-1])
    if n is None: sys.exit('the stand-in of %s has no host %s' % (ME, d))
    return n

def marks(paths): return set('%d:%d' % (s.st_ino, s.st_size) for s in map(os.lstat, paths))
def files(folder): return [os.path.join(d, f) for d, _, names in os.walk(folder) for f in names]
def set_unsynced(n, copies):
    with open(state(n, 'unsynced'), 'w') as f: f.write('\n'.join(sorted(copies)))

def nodes(n):
    "the pid files of the host, and the processes that are really its nodes"
    for name in ('naylampd', 'naylampd-mutant'):
        try: pid = int(open(os.path.join(home(n), 'naylamp', name + '.pid')).read())
        except (OSError, ValueError): continue
        args = subprocess.run(['ps', '-ww', '-p', str(pid), '-o', 'args='], stdout=subprocess.PIPE, universal_newlines=True).stdout
        yield name, pid, args.startswith(os.path.join(WORK, 'native', name) + ' ')

def proc(n):
    "/proc/<pid>/exe of the nodes that run now, and nothing of the ones that ended"
    for d in glob.glob(os.path.join(home(n), 'proc', '[0-9]*')): shutil.rmtree(d, ignore_errors=True)
    for name, pid, lives in nodes(n):
        if not lives: continue
        d = os.path.join(home(n), 'proc', str(pid)); os.makedirs(d, exist_ok=True)
        file = 'naylampd' if there_is(n, 'runs-the-real') else name
        try: os.symlink(os.path.join(home(n), 'naylamp', 'bin', file), os.path.join(d, 'exe'))
        except FileExistsError: pass

def end_group(pid):
    "ends a session. A Mac says that it is not permitted when everything in it has ended already"
    try: os.killpg(pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError): pass

def cut(n):
    "the power goes. Everything that runs there ends first, and then what was not synced is taken away"
    # Every session of the host looks at the trigger, and only one of them cuts.
    # The others wait until the host is down, because theirs end with it.
    try: os.close(os.open(state(n, 'cutting'), os.O_CREAT | os.O_EXCL))
    except FileExistsError:
        while there_is(n, 'cutting') and not there_is(n, 'down'): time.sleep(0.01)
        return
    if there_is(n, 'late'): time.sleep(2)
    goes = os.path.getsize(trigger(n)) > 0 and not there_is(n, 'not-cut')
    if goes: open(state(n, 'down'), 'w').close()
    open(trigger(n), 'w').close()
    if not goes:
        os.remove(state(n, 'cutting'))
        return
    for f in glob.glob(state(n, 'session-*')): end_group(int(f.rsplit('-', 1)[1]))
    for _, pid, lives in nodes(n):
        if lives: os.kill(pid, signal.SIGKILL)
    time.sleep(0.1)
    database = os.path.join(home(n), 'naylamp-persist-*')
    if there_is(n, 'loses-synced'):
        for f in glob.glob(os.path.join(database, 'always', '*')): os.remove(f)
    if there_is(n, 'damages'):
        for f in glob.glob(os.path.join(database, 'always', 'snapshot.snap')):
            with open(f, 'r+b') as g: g.seek(-1, 2); b = g.read(1); g.seek(-1, 2); g.write(bytes([b[0] ^ 1]))
    if not there_is(n, 'clean-restart'):
        lost = set(text(n, 'unsynced').split())
        for f in files(home(n)):
            if lost & marks([f]): os.truncate(f, 0)
        for canary in glob.glob(os.path.join(home(n), 'naylamp*', 'canary.bin')):
            if os.path.getsize(canary) > SEED: os.truncate(canary, SEED)
        for log in glob.glob(os.path.join(home(n), 'naylamp', 'logs', '*.log')): os.truncate(log, 0)
        if not there_is(n, 'mutant-keeps'):
            for f in glob.glob(os.path.join(home(n), 'naylamp', 'data-mutant', 'raft-*.log')) + glob.glob(os.path.join(database, 'never', 'wal-*')): os.truncate(f, 0)
    with open(os.path.join(home(n), 'proc', 'sys', 'kernel', 'random', 'boot_id'), 'w') as f: f.write('%s-%.6f\n' % (n, time.time()))
    if not there_is(n, 'not-back') and os.fork() == 0:
        os.setsid()
        for fd in (0, 1, 2): os.close(fd)
        time.sleep(DOWN_S)
        for what in ('cutting', 'down'): os.remove(state(n, what))
        os._exit(0)

def hang(o):
    "the session of a host that is gone. Its times are a fortieth of the real ones"
    try: time.sleep(int(o['ServerAliveInterval']) * int(o['ServerAliveCountMax']) / 40)
    except KeyError: time.sleep(3600)
    sys.exit(255)

def ssh(args):
    o, flags = options(args)
    n = target(args.pop(0))
    if '-n' not in flags and not sys.stdin.isatty(): sys.stdin.read()
    if there_is(n, 'down') or there_is(n, 'silent'):
        time.sleep(0.2); sys.exit(255)
    command = ' '.join(args)
    fails = bool(text(n, 'fails')) and text(n, 'fails') in command
    drops = is_dropped(n, command)
    if there_is(n, 'cannot-arm'): command = command.replace('test -w', 'false')
    command = command.replace('/proc/', home(n) + '/proc/')
    command = re.sub(r'198\.51\.100\.([123]):(\d+)', lambda m: '127.0.0.1:%d' % (11000 + 1000 * int(m.group(1)) + int(m.group(2))), command)
    command = re.sub(r'\./bin/(naylampd(-mutant)?) ', lambda m: os.path.join(WORK, 'native', m.group(1)) + ' ', command)
    folder = re.match(r'cd (naylamp-persist-\S+) ', command)
    if folder: command = command.replace('./persist.test ', os.path.join(home(n), folder.group(1), 'persist.test '))
    proc(n)
    env = dict(os.environ, HOME=home(n), HOSTS_THIS=state(n, ''))
    env.update([text(n, 'variable').split('=', 1)] if there_is(n, 'variable') else [])
    p = subprocess.Popen(['bash', '-c', command], cwd=home(n), env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, preexec_fn=os.setsid)
    session = state(n, 'session-%d' % p.pid)
    open(session, 'w').close()
    outputs = {p.stdout.fileno(): 1, p.stderr.fileno(): 2}
    while outputs:
        for fd in select.select(list(outputs), [], [], 0.03)[0]:
            data = os.read(fd, 65536)
            if not data: del outputs[fd]
            elif not drops: os.write(outputs[fd], data)
        if os.path.getsize(trigger(n)) > 0: cut(n)
        if there_is(n, 'down'):
            end_group(p.pid); hang(o)
    rc = p.wait(); proc(n); os.remove(session)
    sys.exit(1 if fails else 255 if drops or rc < 0 else rc)

def scp(args):
    o, flags = options(args)
    paths, to = [], None
    for a in args:
        to = None
        if '@' in a and ':' in a:
            d, r = a.split(':', 1); to = target(d)
            if there_is(to, 'down') or there_is(to, 'silent'): sys.exit(255)
            a = os.path.join(home(to), r)
        paths.append(a)
    rc = subprocess.call(['cp'] + (['-R'] if '-r' in flags else []) + paths, stderr=subprocess.DEVNULL)
    if to and rc == 0:
        at = paths[-1]
        if os.path.isdir(at) and '-r' not in flags: at = os.path.join(at, os.path.basename(paths[0]))
        set_unsynced(to, set(text(to, 'unsynced').split()) | marks(files(at) if os.path.isdir(at) else [at]))
    sys.exit(rc)

def sync(names):
    "sync as a host runs it: the files that it names, or all of them"
    n = os.path.basename(os.environ['HOSTS_THIS'])[:-1]
    set_unsynced(n, set(text(n, 'unsynced').split()) - marks(names) if names else [])

{'ssh': ssh, 'scp': scp, 'sync': sync}[ME](sys.argv[1:])
SSH
cp "${WORK}/bin/ssh" "${WORK}/bin/scp"
cp "${WORK}/bin/ssh" "${WORK}/bin/sync"

# What a host runs and this machine may not have, or has in another form. The
# scripts call the python3 of this machine by its whole path, so the one here is
# only found by what runs on a host.
printf '%s\n' '#!/bin/sh' '[ ! -e "${HOSTS_THIS}sudo-asks" ] || exit 1' '[ "$1" = -n ] && shift' 'exec "$@"' > "${WORK}/bin/sudo"
printf '%s\n' '#!/bin/sh' '[ ! -e "${HOSTS_THIS}no-python3" ] || exit 127' 'exec /usr/bin/python3 "$@"' > "${WORK}/bin/python3"
# The gates also call date on this machine, where there is no HOSTS_THIS.
printf '%s\n' '#!/bin/sh' '[ -n "${HOSTS_THIS:-}" ] && [ -e "${HOSTS_THIS}clock" ] && [ "$*" = +%s ] || exec /bin/date "$@"' 'echo $(( $(/bin/date +%s) + $(cat "${HOSTS_THIS}clock") ))' > "${WORK}/bin/date"
printf '%s\n' '#!/bin/sh' 'exec shasum -a 256 "$@"' > "${WORK}/bin/sha256sum"
printf '%s\n' '#!/bin/sh' "trap '' HUP" 'exec "$@"' > "${WORK}/bin/nohup"
chmod +x "${WORK}"/bin/*

export PATH="${WORK}/bin:${PATH}" TMPDIR="${WORK}/tmp" NAYLAMP_RED_ARM=1
# The hosts are of the kind of this machine.
case "$(uname -m)" in x86_64) export NAYLAMP_GATE_ARCH=amd64 ;; *) export NAYLAMP_GATE_ARCH=arm64 ;; esac
export NAYLAMP_GATE_HOSTS=192.0.2.1,192.0.2.2,192.0.2.3
export NAYLAMP_GATE_PRIVATE=198.51.100.1,198.51.100.2,198.51.100.3
export NAYLAMP_GATE_KEY="${WORK}/key" NAYLAMP_GATE_USER=nobody
: > "${NAYLAMP_GATE_KEY}"
unset NAYLAMP_P1_LOCAL NAYLAMP_P2_LOCAL NAYLAMP_GATE_NODE_FLAGS

# ---- what the rows use ----

# new_hosts: the three hosts as they come, with nothing in them, and no output
# of an earlier row in the copy.
new_hosts() {
	local n
	stop_all
	rm -rf -- "${WORK:?}/home" "${WORK:?}/state" "${TREE:?}"/gate/out/p[12]-[0-9]* "${TREE:?}"/gate/out/p2-fleet-* "${TREE:?}"/gate/out/persist-[0-9]*
	[ ! -e "${WORK}/home" ] || { echo "${BENCH}: something still writes in the hosts of the last row" >&2; exit 2; }
	mkdir -p "${WORK}/state"
	for n in 1 2 3; do
		mkdir -p "${WORK}/home/${n}/proc/sys/kernel/random"
		echo 176 > "${WORK}/home/${n}/proc/sys/kernel/sysrq"
		echo "${n}-first" > "${WORK}/home/${n}/proc/sys/kernel/random/boot_id"
		: > "${WORK}/home/${n}/proc/sysrq-trigger"
	done
}

# with_limit <seconds> <log> <command>...: runs it in the copy with its output
# in the log, and returns its status, or 124 when it is still running after that
# time. It runs in a group of its own, so that whatever it left in the
# background ends with it, and does not write to the hosts of the next row.
with_limit() {
	local limit="$1" log="$2" i=0 rc=""
	shift 2
	( cd "${TREE}" && exec /usr/bin/python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@" ) > "${log}" 2>&1 < /dev/null &
	LIVE_GROUP=$!
	while kill -0 "${LIVE_GROUP}" 2>/dev/null; do
		[ "${i}" -lt $(( limit * 4 )) ] || { rc=124; break; }
		sleep 0.25; i=$((i + 1))
	done
	[ -n "${rc}" ] && kill -9 -- "-${LIVE_GROUP}" 2>/dev/null
	wait "${LIVE_GROUP}" 2>/dev/null; i=$?
	kill -9 -- "-${LIVE_GROUP}" 2>/dev/null
	LIVE_GROUP=""
	return "${rc:-${i}}"
}

# change <file> <text> <new text>: puts a mistake in a script of the copy. The
# text has to be there once. restore takes it out.
change() {
	/usr/bin/python3 - "${TREE}/gate/$1" "$2" "$3" <<'PY' || { echo "${BENCH}: the text of a mistake is not in gate/$1 once" >&2; exit 2; }
import sys
p, old, new = sys.argv[1:]
t = open(p, encoding='utf-8').read()
if t.count(old) != 1: sys.exit(1)
open(p, 'w', encoding='utf-8').write(t.replace(old, new))
PY
}
restore() { git_here checkout -q -- gate; }

# verdict <log> <verdict>...: the word that a run gave to each of them, with a
# bar between two.
verdict() {
	local log="$1" v output=""
	shift
	for v in "$@"; do output="${output}${output:+|}$(sed -n "s/^gate: verdict ${v} = //p" "${log}" | tail -1)"; done
	printf '%s' "${output}"
}
says() { grep -qF -- "$2" "$1" && echo yes || echo no; }

# row <row> <wanted> <got> <what it shows> <log>
row() {
	ROWS=$((ROWS + 1))
	if [ "$2" = "$3" ]; then
		printf 'ROW %-14s OK    %s\n' "$1" "$4"
	else
		printf 'ROW %-14s FAILING %s (wanted [%s], got [%s])\n' "$1" "$4" "$2" "$3"
		sed 's/^/    | /' "$5" | tail -n 40
		FAILING=$((FAILING + 1))
	fi
}

# run_rows <all the rows> [row]...: runs the ones that are named, or all of
# them, and prints the total. Each row is a function named row_<row>.
run_rows() {
	local all="$1" r
	shift
	# shellcheck disable=SC2086
	[ $# -gt 0 ] || set -- ${all}
	for r in "$@"; do
		case " ${all} " in
			*" ${r} "*) ;;
			*) echo "${BENCH}: there is no row ${r}. The rows are: ${all}" >&2; exit 2 ;;
		esac
	done
	for r in "$@"; do "row_${r}"; done
	echo "RESULT: ${ROWS} rows, ${FAILING} failing"
	WHOLE=1
	[ "${ROWS}" -gt 0 ] && [ "${FAILING}" -eq 0 ] || exit 1
	exit 0
}
