#!/usr/bin/env bash
# cert-margin.sh: how much time the TLS material of the gate must have left, in
# seconds. It is written once, because build.sh, p2-preflight.sh and p2.sh need
# the same number.
#
# build.sh mints again only when the material fails this margin, and
# p2-preflight.sh refuses to start when it fails it. With two numbers there
# would be a stretch between them in which the preflight says no and building
# again, which is the remedy, keeps the certificates as they are.
#
# It is not in common.sh, because that file exits with 2 when the addresses of
# the hosts are not set, and build.sh and p2-preflight.sh have to run without
# hosts. This file sets one variable and does nothing else.
#
# gencerts issues certificates valid for 24 hours from now, and dates them one
# hour back for clocks that differ (engine/cluster/tlstest/tlstest.go). Six
# hours of margin is longer than a run on the hosts. Raising it only means
# minting more often. It must not go below the length of a run.
#
# shellcheck disable=SC2034  # the scripts that load this file use what it sets
CERT_MARGIN_S=21600
