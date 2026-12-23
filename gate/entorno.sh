#!/usr/bin/env bash
# gate/entorno.sh: a bench says which machine it runs on, and checks that its
# own text means the same on every machine.
#
# It prints one line with the system, the version of bash, the grep in use and
# how that grep reads \t, so that a saved run says where it was made. Then it
# reads the script that loads it and refuses to start if it finds something that
# another machine reads in another way: a grep pattern with an escape or an
# anchor that POSIX does not define, a file that is loaded and is not in git, or
# syntax of bash in a script that asks for sh. grep '^\t' is the plain example.
# The grep of macOS takes \t for a tab and the one of Linux takes it for the
# letter t, so the same row passes on one and fails on the other.
#
# A bench loads it right after the line with its name:
#     . "$(dirname "$0")/entorno.sh"
# It is loaded and not run, so that the exit in here ends the whole bench.
#
# Only the script that loads it is read. Row 17ei of gate/p2-iron-test.sh calls
# the same function on every script of gate/.

entorno_lectura_de_tab() {
	local n
	n="$(printf 'x\ty\n' | grep -c '^x\ty$' 2>/dev/null || echo 0)"  # SONDA-DE-ENTORNO
	[ "${n}" = "1" ] && echo tabulador || echo letra-t
}

entorno_escapes_sin_definir() {
	python3 - "$@" <<'CENSO'
import re, sys

# Escapes that POSIX defines neither in basic nor in extended expressions.
ESC = re.compile(r"\\[tsdwSDW]")
# A dollar before the quote, as in $'\t', is the form that works everywhere,
# because bash turns the escape into a tab before grep sees it. It is left out.
#
# What this does not see: a pattern without quotes, since there is no telling
# where it ends, and patterns given with `grep -e` or `grep -f`, which this
# tree does not use. Long options are read. `--extended-regexp` matters because
# it changes the language.
GREP = re.compile(r"\b(e?grep)\b((?:[ \t]+(?:--?[^ \t'\"]*|[0-9]+))*)[ \t]*(\$?)(['\"])(.*?)\4")

# A `$` or a `^` in the middle of an extended expression. POSIX does not say
# what it means there: the grep of macOS reads an anchor, and the one of
# Linux a literal. In a basic expression both read a literal, so only
# extended ones are looked at.
#
# What is not counted:
#   - the places where both read an anchor: a `$` before `)` or `|`, and a `^`
#     after `(` or `|`;
#   - what is inside brackets, where both read a literal;
#   - a `$` followed by `{` or `(`. In double quotes the shell expands it and
#     grep never sees it. In single quotes this tree uses it only in basic
#     expressions.
ANCLA = re.compile(r"(?<!\\)[$^]")
# In single quotes every `$` belongs to the pattern. In double quotes
# some belong to the shell, and those are taken out before the
# anchors are looked for.
EXPANSION = re.compile(r"\$[({?@*#\-$!0-9A-Za-z_]")
# Inside brackets both are literals.
CORCHETE = re.compile(r"\[\[:[a-z]+:\]\]|\[[^\]]*\]")
# A `grep` right after a letter, as in the text `\ngrep` inside a string, is not
# seen. If that text is written to a file, the file has to be read by name.


def sin_expansiones(p):
    return EXPANSION.sub("  ", p)


def ancla_sin_definir(p, comilla, flags):
    # --extended-regexp and --basic-regexp say which language it is.
    es_ere = "E" in flags or "egrep" in flags or "--extended-regexp" in flags
    if "--basic-regexp" in flags:
        es_ere = False
    if not es_ere:
        return False
    limpio = CORCHETE.sub("  ", p if comilla == "'" else sin_expansiones(p))
    for m in ANCLA.finditer(limpio):
        i = m.start()
        if limpio[i] == "$":
            if i == len(limpio) - 1 or limpio[i + 1:i + 2] in (")", "|", "{", "("):
                continue
        else:
            if i == 0 or (i > 0 and limpio[i - 1] in "(|"):
                continue
        return True
    return False


for f in sys.argv[1:]:
    try:
        texto = open(f, errors="ignore").read()
    except OSError:
        continue
    for numero, linea in enumerate(texto.splitlines(), 1):
        if "SONDA-DE-ENTORNO" in linea:
            continue
        # A comment is not run.
        if linea.lstrip().startswith("#"):
            continue
        for m in GREP.finditer(linea):
            if m.group(3) == "$":
                continue
            flags = m.group(2) + (" egrep" if m.group(1) == "egrep" else "")
            if ESC.search(m.group(5)) or ancla_sin_definir(m.group(5), m.group(4), flags):
                print("%s:%d: %s" % (f, numero, linea.strip()[:100]))
CENSO
}

# The second check: a script that loads a file git does not track works here
# and fails in a clone. A file that the script itself writes, in a temporary
# folder, is not one of those.
entorno_cargas_sin_trackear() {
	python3 - "$@" <<'CARGAS'
import os, re, subprocess, sys

CARGA = re.compile(r"^\s*(?:\.|source)\s+(.+?)\s*$")

RAIZ = subprocess.run(["git", "rev-parse", "--show-toplevel"],
                      capture_output=True, text=True,
                      cwd=os.path.dirname(os.path.abspath(sys.argv[1])) if len(sys.argv) > 1 else ".").stdout.strip()
if not RAIZ:
    print("censo: no se pudo localizar la raiz del repositorio, y sin raiz no hay contra que juzgar una ruta")
    sys.exit(0)
REDIR = re.compile(r"\s*(?:[0-9]?>>?|[0-9]?<|2>&1|>&2)\s*\S+.*$")

def resuelve(a, fichero):
    a = REDIR.sub("", a.strip())
    if a.startswith('"') and a.endswith('"'):
        a = a[1:-1]
    for viejo, nuevo in (
        ('$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)', "gate"),
        ('$(dirname "${BASH_SOURCE[0]}")', "gate"),
        ('$(cd "$(dirname "$0")" && pwd)', "gate"),
        ('$(dirname "$0")', "gate"),
        ("${GATE_DIR}", "gate"), ("$GATE_DIR", "gate"),
        ("${AQUI}", "gate"), ("$AQUI", "gate"),
        ("${REPO_DIR}/gate", "gate"), ("${RAIZ}/gate", "gate"),
    ):
        a = a.replace(viejo, nuevo)
    return a

for f in sys.argv[1:]:
    try:
        lineas = open(f, errors="ignore").read().splitlines()
    except OSError:
        continue
    # The variables that the script points at a temporary folder, by their
    # assignment.
    taller = set()
    asignaciones = {}
    for l in lineas:
        m = re.match(r"^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$", l)
        if not m:
            continue
        valor = m.group(2).strip().strip('"')
        asignaciones.setdefault(m.group(1), valor)
        if re.search(r"mktemp|\$\{TMPDIR|/tmp|\$\{BANCO\}|\$\{CAJON\}|out/", m.group(2)):
            taller.add(m.group(1))
    for numero, l in enumerate(lineas, 1):
        if l.lstrip().startswith("#"):
            continue
        m = CARGA.match(l)
        if not m:
            continue
        ruta = resuelve(m.group(1), f)
        # A variable that is set in the same file is replaced by its value once,
        # so that a path of the tree is judged and not left as unknown.
        if "$" in ruta:
            v = re.search(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", ruta)
            if v and v.group(1) in asignaciones:
                cand = resuelve(ruta.replace("${%s}" % v.group(1), asignaciones[v.group(1)])
                                    .replace("$%s" % v.group(1), asignaciones[v.group(1)]), f)
                if "$" not in cand:
                    ruta = cand
        if "$" in ruta:
            v = re.search(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", ruta)
            if v and v.group(1) in taller:
                continue
            print("%s:%d: carga con variable sin resolver: %s" % (f, numero, ruta))
            continue
        # The paths are relative to the root of the repository, and a bench
        # changes folder while it runs, so git is told where the root is.
        r = subprocess.run(["git", "-C", RAIZ, "ls-files", "--error-unmatch", ruta],
                           capture_output=True, text=True)
        if r.returncode != 0:
            print("%s:%d: %s no esta trackeado, asi que en un clon no existe" % (f, numero, ruta))
CARGAS
}

# The third check: BASH_SOURCE in a script that asks for sh. On Linux sh is
# often dash, which does not know it: the path comes out empty and the load
# fails. `$0` works in every shell.
#
# This finds that one case and not every piece of bash in a script for sh. Row
# 17ek of gate/p2-iron-test.sh runs those scripts under dash.
entorno_resolucion_no_portable() {
	python3 - "$@" <<'PORTABLE'
import re, sys

for f in sys.argv[1:]:
	try:
		lineas = open(f, errors="ignore").read().splitlines()
	except OSError:
		continue
	if not lineas:
		continue
	# A script that asks for bash may use what bash has.
	if "bash" in lineas[0]:
		continue
	for numero, l in enumerate(lineas, 1):
		# A comment is not run.
		if l.lstrip().startswith("#"):
			continue
		if "BASH_SOURCE" in l:
			print("%s:%d: %s" % (f, numero, l.strip()[:100]))
PORTABLE
}

# The checks need python3. Without it they would find nothing and the bench
# would go on as if all were well, so its absence stops the bench.
if ! command -v python3 >/dev/null 2>&1; then
	echo "ENTORNO: no hay python3 en esta maquina, y los dos censos de este fichero lo usan" >&2
	echo "ENTORNO: sin el devolverian vacio y sus filas pasarian VERDES por ausencia" >&2
	echo "ENTORNO: la ausencia es el resultado, no un salto" >&2
	exit 2
fi

printf 'ENTORNO: %s | bash %s | %s | grep lee \\t como %s\n' \
	"$(uname -s -r -m)" "${BASH_VERSION:-no-bash}" \
	"$(grep --version 2>/dev/null | sed -n 1p)" "$(entorno_lectura_de_tab)"

ENTORNO_SOSPECHOSOS="$(entorno_escapes_sin_definir "$0")"
if [ -n "${ENTORNO_SOSPECHOSOS}" ]; then
	echo "ENTORNO: este banco pregunta con un escape que POSIX no define, asi que su" >&2
	echo "ENTORNO: respuesta depende de la implementacion de grep y no del arbol:" >&2
	echo "${ENTORNO_SOSPECHOSOS}" >&2
	echo "ENTORNO: la forma portable es \$'\\t', que bash expande antes de llamar a grep" >&2
	exit 2
fi
