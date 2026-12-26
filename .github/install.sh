#!/usr/bin/env bash
# install.sh: puts on a runner the programs that the workflows use. Each comes
# from the page of its release and is checked against a sum that is written here,
# so what runs is what was looked at when the version was chosen.
#
# The version of Go is the one of go.work. When it changes there, its sums change
# here too, and until then this script stops. They are on https://go.dev/dl/. The
# one of golangci-lint is in the file of sums of its release, and the page of the
# release of ShellCheck shows the one of each archive.
#
# Usage: .github/install.sh <go|golangci-lint|shellcheck>...
set -euo pipefail
export LC_ALL=C

GO_VERSION=1.27.5
GO_AMD64=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91
GO_ARM64=6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb
LINT_VERSION=2.16.0
LINT_AMD64=9bb2f6f4a1d527a30f4dbf185efcb6435e86578f3bef62eb0a476467ca15e758
SHELLCHECK_VERSION=0.12.0
SHELLCHECK_AMD64=28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TO="${RUNNER_TEMP:-/tmp}/naylamp-tools"

# get <url> <sha256> <folder>: unpacks an archive, without its first folder, if
# it is the one that was expected.
get() {
	local file
	file="$(mktemp)"
	curl -sSfL --retry 3 -o "${file}" "$1"
	if [ "$(sha256sum "${file}" | cut -d' ' -f1)" != "$2" ]; then
		echo "install: $1 has the sum $(sha256sum "${file}" | cut -d' ' -f1), and $2 was expected" >&2
		exit 1
	fi
	mkdir -p "$3"
	tar -xf "${file}" -C "$3" --strip-components=1
	rm -f -- "${file}"
}

# on_path <folder>: for the steps that come after this one.
on_path() { [ -z "${GITHUB_PATH:-}" ] || echo "$1" >> "${GITHUB_PATH}"; }

for what in "$@"; do
	case "${what} $(uname -m)" in
		'go x86_64' | 'go aarch64')
			wanted="$(sed -n 's/^toolchain go//p' "${ROOT}/go.work")"
			[ "${wanted}" = "${GO_VERSION}" ] || { echo "install: go.work asks for Go ${wanted}, and the sums here are of ${GO_VERSION}" >&2; exit 1; }
			case "$(uname -m)" in
				x86_64) arch=amd64 sum="${GO_AMD64}" ;;
				*) arch=arm64 sum="${GO_ARM64}" ;;
			esac
			get "https://go.dev/dl/go${GO_VERSION}.linux-${arch}.tar.gz" "${sum}" "${TO}/go"
			on_path "${TO}/go/bin"
			# No step after this one changes to another version by itself.
			[ -z "${GITHUB_ENV:-}" ] || echo "GOTOOLCHAIN=local" >> "${GITHUB_ENV}"
			"${TO}/go/bin/go" version
			;;
		'golangci-lint x86_64')
			get "https://github.com/golangci/golangci-lint/releases/download/v${LINT_VERSION}/golangci-lint-${LINT_VERSION}-linux-amd64.tar.gz" \
				"${LINT_AMD64}" "${TO}/golangci-lint"
			on_path "${TO}/golangci-lint"
			"${TO}/golangci-lint/golangci-lint" version
			;;
		'shellcheck x86_64')
			get "https://github.com/koalaman/shellcheck/releases/download/v${SHELLCHECK_VERSION}/shellcheck-v${SHELLCHECK_VERSION}.linux.x86_64.tar.xz" \
				"${SHELLCHECK_AMD64}" "${TO}/shellcheck"
			on_path "${TO}/shellcheck"
			"${TO}/shellcheck/shellcheck" --version
			;;
		*)
			echo "install: there is no ${what} here for $(uname -m)" >&2
			exit 2
			;;
	esac
done
