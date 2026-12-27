#!/usr/bin/env bash
# for-hosts.sh: how a program is built for the hosts. common.sh and build.sh
# load this file.
#
# The hosts run Linux on arm64. For hosts on amd64, like the machines that
# machines.sh makes on a PC, NAYLAMP_GATE_ARCH has to say so.
# shellcheck disable=SC2034  # p2.sh uses HOSTS_ELF

HOSTS_ARCH="${NAYLAMP_GATE_ARCH:-arm64}"
case "${HOSTS_ARCH}" in
	arm64) HOSTS_ELF='ARM aarch64' ;;
	amd64) HOSTS_ELF='x86-64' ;;
	*) echo "gate: NAYLAMP_GATE_ARCH is '${HOSTS_ARCH}', and it has to be arm64 or amd64" >&2; exit 2 ;;
esac

# for_hosts <command>...: runs a command of go that builds for the hosts, as a
# static file. With -trimpath the folder of the build is not in the program, so
# the same commit gives the same bytes in any folder, and the sha256 of a program
# is enough to say which one ran and to make it again.
for_hosts() { GOOS=linux GOARCH="${HOSTS_ARCH}" CGO_ENABLED=0 GOFLAGS=-trimpath "$@"; }
