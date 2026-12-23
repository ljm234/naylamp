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

echo "BANCO: sitio-test"

. "$(dirname "$0")/entorno.sh"

GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUION="${GATE_DIR}/p2.sh"
BANCO="${GATE_DIR}/p2-iron-test.sh"
[ -r "${GUION}" ] || { echo "sitio-test: no encuentro ${GUION}" >&2; exit 2; }
[ -r "${BANCO}" ] || { echo "sitio-test: no encuentro ${BANCO}" >&2; exit 2; }

COMPLETO=0
trap 'if [ "${COMPLETO}" -ne 1 ]; then echo "test: ABORTADO antes del resumen; lo impreso arriba NO es un resultado" >&2; exit 1; fi' EXIT

/usr/bin/python3 - "${GUION}" "${BANCO}" <<'FINDELPYTHON'
import re, sys, collections, io

guion, banco = sys.argv[1], sys.argv[2]

# Each declared pair, a function and the place that calls it, with the reason
# why no row runs that place.
DECLARADO = {
    ('escribe_running', 'phase_build'):
        'phase_build cruza-compila y despliega, o sea que ejercerla aqui seria construir binarios dentro de un banco que existe para no encender nada. El sitio es UNA linea sin condicion.',
    ('emit_final_verdict', 'main'):
        'main es el punto de entrada entero: ejercerlo es correr el gate, que es lo que este banco existe para no hacer. Su sitio es la ultima sentencia de main, sin condicion.',
    ('banner', 'main'):
        'mismo caso que el anterior. El DESPACHO de banner, que es lo que mordio, si esta cubierto por las filas que llaman a banner y no a sus mitades.',
    ('phase_hygiene', 'main'):
        'main es el punto de entrada entero, como en los dos casos de arriba: ejercerlo es correr el gate. Lo que el sitio decide, que es el ORDEN de las ocho fases, no lo mira este banco y va dicho aqui en vez de darse por cubierto.',
    ('phase_cut', 'main'):
        'mismo caso, y aparecio al enrutar la 17ia por el despacho: la fase del corte ya se ejerce entera, pero el ORDEN en que main la llama respecto de las otras siete no lo mira nadie, y eso se dice en vez de darse por cubierto.',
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
    print('test: VACIO. Solo %d funciones extraidas de %s, o sea que la extraccion' % (len(defs), guion))
    print('test: se rompio y este guion no ha comprobado nada, que NO es un pase', file=sys.stderr)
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
        sitios[n].append((k + 1, dentro_de(k), 'DESNUDO' if desnuda else 'VALOR'))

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
    print('test: VACIO. Solo %d filas extraidas de %s' % (len(filas), banco), file=sys.stderr)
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
            if t != 'DESNUDO' or not c or c in alcanzadas:
                continue
            sin_cubrir.append((f['id'], n, c))

pares = sorted({(n, c) for (_, n, c) in sin_cubrir})
declarados = [p for p in pares if p in DECLARADO]
huerfanos = [p for p in pares if p not in DECLARADO]

print('guion: %s, %d funciones' % (guion.split('/')[-1], len(defs)))
# These are the blocks of the bench, one for each `fila`, `roja` or
# `no_aplica` with a literal id. They are not the rows it runs: some blocks
# are the two sides of one `if`.
print('banco: %s, %d bloques de fila, %d ids distintos'
      % (banco.split('/')[-1], len(filas), len({f['id'] for f in filas})))
print()
print('DECLARADOS, con su razon leida y no contada:')
for (n, c) in declarados:
    print('  %-24s en %-22s %s' % (n, c, DECLARADO[(n, c)]))
print()
if huerfanos:
    print('SIN CUBRIR Y SIN DECLARAR, que es lo que este guion existe para parar:')
    for (n, c) in huerfanos:
        quien = sorted({f for (f, nn, cc) in sin_cubrir if (nn, cc) == (n, c)})
        print('  %-24s su sitio DESNUDO esta en %-20s y lo invocan por su nombre: %s'
              % (n, c, ', '.join(quien)))
print()

# A declaration that is no longer needed has to be removed. If it stayed, it
# would hide the loss of the row that covers the call today.
cadaveres = sorted(p for p in DECLARADO if p not in pares)
if cadaveres:
    print('DECLARACIONES MUERTAS, que exoneran un sitio que ya nadie descubre:')
    for (n, c) in cadaveres:
        print('  %-24s en %-22s ya no aparece como par: o el sitio esta cubierto y '
              'la linea sobra, o la funcion se renombro y la linea miente' % (n, c))
    print()
# The total counts pairs and not rows.
print('RESULTADO: %d pares, %d en FALLA' % (len(pares), len(huerfanos) + len(cadaveres)))
if huerfanos:
    print('test: %d par(es) prueban la PIEZA y no el SITIO, y no estan declarados.' % len(huerfanos), file=sys.stderr)
    print('test: o una fila corre la funcion que los llama, o se declaran aqui con su razon.', file=sys.stderr)
if cadaveres:
    print('test: %d declaracion(es) muertas: exoneran un sitio que el guion ya no descubre.' % len(cadaveres), file=sys.stderr)
if huerfanos or cadaveres:
    raise SystemExit(1)
print('test: toda funcion con sitio DESNUDO sin ejercer esta declarada con su razon, y ninguna se cuela')
FINDELPYTHON
rc=$?
COMPLETO=1
exit "${rc}"
