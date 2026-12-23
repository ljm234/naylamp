#!/usr/bin/env bash
# sitio-test.sh: finds the functions of gate/p2.sh that gate/p2-iron-test.sh
# tests by their name while nothing tests the place where the script calls them.
#
# A row that calls a function shows that the function works. It does not show
# that gate/p2.sh calls it, or calls it at the right moment: that call can be
# missing, or come too early, with every row green.
#
# What counts as not covered: a function that a row calls by its name,
# that gate/p2.sh also calls as a statement of its own, inside another
# function that no row runs.
#
# A call whose value is used, in an `if`, a substitution or a condition, is left
# out. There the row and the script ask the function for the same thing.
#
# What is not covered has to be declared below, with its reason. A call that is
# neither covered nor declared makes this script fail.
set -uo pipefail

echo "BENCH: sitio-test"

. "$(dirname "$0")/entorno.sh"

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUION="${GATE_DIR}/p2.sh"
BANCO="${GATE_DIR}/p2-iron-test.sh"
[ -r "${GUION}" ] || { echo "sitio-test: cannot find ${GUION}" >&2; exit 2; }
[ -r "${BANCO}" ] || { echo "sitio-test: cannot find ${BANCO}" >&2; exit 2; }

COMPLETO=0
trap 'if [ "${COMPLETO}" -ne 1 ]; then echo "test: stopped before its total, so what is printed above is not a result" >&2; exit 1; fi' EXIT

/usr/bin/python3 - "${GUION}" "${BANCO}" <<'FINDELPYTHON'
import re, sys, collections, io

guion, banco = sys.argv[1], sys.argv[2]

# Each declared pair, a function and the place that calls it, with the reason
# why no row runs that place.
DECLARADO = {
    ('escribe_running', 'phase_build'):
        'phase_build compiles and deploys, and the bench starts nothing. The call is one line with no condition.',
    ('emit_final_verdict', 'main'):
        'main runs the whole gate and the bench does not. The call is its last line, with no condition.',
    ('banner', 'main'):
        'main runs the whole gate and the bench does not. The rows call banner itself, so the choice of its text is covered.',
    ('phase_hygiene', 'main'):
        'main runs the whole gate and the bench does not. No row covers the order of the phases.',
    ('phase_cut', 'main'):
        'main runs the whole gate and the bench does not. Row 17ia runs the phase itself.',
}

# The functions that keep the account of the gate are left out. Rows use them to
# build the sequence they test, so a call by name says nothing here.
CONTABILIDAD = {'begin_check', 'end_check', 'fail', 'pass', 'note',
                'record_verdict', 'not_run', 'verdict_of', 'stop'}

src = io.open(guion, encoding='utf-8').read().split('\n')
defs, orden = {}, []
i = 0
while i < len(src):
    m = re.match(r'^([a-z_][a-z0-9_]*)\(\) \{$', src[i])
    if m:
        j = i + 1
        while j < len(src) and src[j] != '}':
            j += 1
        defs[m.group(1)] = (i, j)
        orden.append(m.group(1))
    i += 1

if len(defs) < 20:
    print('test: only %d functions were found in %s, so nothing was checked' % (len(defs), guion), file=sys.stderr)
    raise SystemExit(1)

def dentro_de(k):
    for n, (a, b) in defs.items():
        if a < k <= b:
            return n
    return None

def es_com(l):
    return l.lstrip().startswith('#')

def solo_codigo(l):
    # Walks the line and keeps the code, without the text in quotes. A
    # parenthesis inside quotes is not counted, so a pattern such as
    # `os.fsync(os.open` does not upset the count.
    #
    # Substitutions are walked in the same way. A row that reads the
    # text of a phase, as in $(awk '/^phase_cut_fierro/,/^}/' p2.sh),
    # names it and does not run it.
    fuera, i, n = [], 0, len(l)
    while i < n:
        c = l[i]
        if c == "'":
            j = l.find("'", i + 1)
            i = n if j < 0 else j + 1
            fuera.append(' ')
            continue
        if c == '"':
            # A text in double quotes can hold substitutions, and those are
            # code. Only they are kept.
            i += 1
            while i < n and l[i] != '"':
                if l[i] == '$' and i + 1 < n and l[i + 1] == '(':
                    trozo, i = _sustitucion(l, i, n)
                    fuera.append(solo_codigo(trozo[2:-1]) if trozo.endswith(')') else trozo)
                else:
                    i += 1
            i += 1
            fuera.append(' ')
            continue
        if c == '$' and i + 1 < n and l[i + 1] == '(':
            trozo, i = _sustitucion(l, i, n)
            fuera.append(solo_codigo(trozo[2:-1]) if trozo.endswith(')') else trozo)
            continue
        fuera.append(c)
        i += 1
    return ''.join(fuera)

def _sustitucion(l, i, n):
    # Returns the text of the substitution that begins at i, and where it ends.
    # The parentheses inside quotes are not counted.
    j, hondo = i + 2, 1
    while j < n and hondo:
        c = l[j]
        if c == "'":
            k = l.find("'", j + 1)
            j = n if k < 0 else k + 1
            continue
        if c == '"':
            k = j + 1
            while k < n and l[k] != '"':
                k += 1
            j = k + 1
            continue
        if c == '(':
            hondo += 1
        elif c == ')':
            hondo -= 1
        j += 1
    return l[i:j], j

sitios = collections.defaultdict(list)
for n in defs:
    pat = re.compile(r'(?<![A-Za-z0-9_])' + re.escape(n) + r'(?![A-Za-z0-9_])')
    a, b = defs[n]
    for k, l in enumerate(src):
        if a <= k <= b or es_com(l):
            continue
        # The script is read with the same rule as the bench, so that the name
        # of a function inside a message does not count as a call.
        l = solo_codigo(l)
        if not pat.search(l):
            continue
        s = l.strip()
        desnuda = bool(re.match(r'^' + re.escape(n) + r'(\s|$)', s))
        sitios[n].append((k + 1, dentro_de(k), 'STATEMENT' if desnuda else 'VALUE'))

b = io.open(banco, encoding='utf-8').read().split('\n')
filas, ini = [], 0
for k, l in enumerate(b):
    m = re.match(r'^\s*(fila|roja|no_aplica)\s+(\S+)', l)
    if m:
        # `roja` is written in terms of `fila`, so its own body
        # matches this pattern. An id that is not a literal belongs to
        # a helper and not to a row.
        if not re.match(r'^[0-9A-Za-z]+$', m.group(2)):
            continue
        filas.append({'id': m.group(2), 'cuerpo': b[ini:k + 1]})
        ini = k + 1

if len(filas) < 50:
    print('test: only %d rows were found in %s, so nothing was checked' % (len(filas), banco), file=sys.stderr)
    raise SystemExit(1)

# What a row prints does not count as a call. The substitutions are set aside,
# the text in quotes is dropped, and only then is the name looked for.
#
# The pattern given to grep, sed or awk is not a call either, also
# when it has no quotes.
_BUSCADORES = re.compile(r'\b(?:grep|egrep|fgrep|sed|awk)\b((?:\s+-{1,2}[A-Za-z0-9-]+)*)\s+(\S+)')

def sin_patron(l):
    return _BUSCADORES.sub(lambda m: 'grep' + m.group(1) + ' ', l)

for f in filas:
    txt = [sin_patron(solo_codigo(l)) for l in f['cuerpo'] if not es_com(l)]
    inv = set()
    for n in defs:
        p = re.compile(r'(?<![A-Za-z0-9_$"])' + re.escape(n) + r'(?![A-Za-z0-9_])')
        if any(p.search(l) for l in txt):
            inv.add(n)
    f['invoca'] = inv

ejercidas = set()
for f in filas:
    ejercidas |= f['invoca']

# What a row runs also runs what it calls, so the calls inside a function
# that a row runs count as covered, and so on down. It says a little too
# much, because a call in a branch that is not taken counts too. `main` is
# run by no row. If one ran it one day, everything would count as covered and
# this rule would have to change.
llama = collections.defaultdict(set)
for n in sitios:
    for (_, c, _t) in sitios[n]:
        if c:
            llama[c].add(n)
alcanzadas, frontera = set(ejercidas), list(ejercidas)
while frontera:
    f = frontera.pop()
    for g in llama.get(f, ()):
        if g not in alcanzadas:
            alcanzadas.add(g)
            frontera.append(g)

sin_cubrir = []
for f in filas:
    for n in sorted(f['invoca']):
        if n in CONTABILIDAD:
            continue
        for (_, c, t) in sitios[n]:
            if t != 'STATEMENT' or not c or c in alcanzadas:
                continue
            sin_cubrir.append((f['id'], n, c))

pares = sorted({(n, c) for (_, n, c) in sin_cubrir})
declarados = [p for p in pares if p in DECLARADO]
sin_declarar = [p for p in pares if p not in DECLARADO]

print('script: %s, %d functions' % (guion.split('/')[-1], len(defs)))
# These are the blocks of the bench, one for each `fila`, `roja` or
# `no_aplica` with a literal id. They are not the rows it runs: some blocks
# are the two sides of one `if`.
print('bench: %s, %d rows in its text, %d ids'
      % (banco.split('/')[-1], len(filas), len({f['id'] for f in filas})))
print()
print('not covered, and declared with its reason:')
for (n, c) in declarados:
    print('  %-20s called in %-12s %s' % (n, c, DECLARADO[(n, c)]))
print()
if sin_declarar:
    print('not covered and not declared:')
    for (n, c) in sin_declarar:
        quien = sorted({f for (f, nn, cc) in sin_cubrir if (nn, cc) == (n, c)})
        print('  %-20s called in %-12s and tested by itself in %s'
              % (n, c, ', '.join(quien)))
print()

# A declaration that is no longer needed has to be removed. If it stayed, it
# would hide the loss of the row that covers the call today.
sobran = sorted(p for p in DECLARADO if p not in pares)
if sobran:
    print('declared and no longer needed:')
    for (n, c) in sobran:
        print('  %-20s called in %-12s is covered now, or one of the two has another name' % (n, c))
    print()
# The total counts pairs and not rows.
print('RESULT: %d pairs, %d failing' % (len(pares), len(sin_declarar) + len(sobran)))
if sin_declarar:
    print('test: %d pair(s) are neither covered nor declared' % len(sin_declarar), file=sys.stderr)
    print('test: add a row that runs the function with the call, or declare the pair here with its reason', file=sys.stderr)
if sobran:
    print('test: %d declaration(s) are no longer needed' % len(sobran), file=sys.stderr)
if sin_declarar or sobran:
    raise SystemExit(1)
print('test: every call that no row covers is declared, with its reason')
FINDELPYTHON
rc=$?
COMPLETO=1
exit "${rc}"
