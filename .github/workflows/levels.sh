#!/usr/bin/env bash
# Runs riptide.exe (the argument) with RSTD_CPU_LEVEL at each x86-64 level
# and checks the level it runs at: the cap or the level found, whichever is
# lower, and never below the level it is built for (#998).
set -euo pipefail
exe=$1

field() { sed -n "s/^$1: v//p" <<< "$2"; }

plain=$(RSTD_CPU_LEVEL='' "$exe" cpu)
echo "$plain"
found=$(field detected "$plain")
floor=$(field floor "$plain")
[ "$(field level "$plain")" = "$found" ] || { echo "::error::without a cap, riptide runs below the level found"; exit 1; }
for cap in 1 2 3 4; do
  report=$(RSTD_CPU_LEVEL=v$cap "$exe" cpu)
  want=$((cap < found ? cap : found))
  want=$((want > floor ? want : floor))
  got=$(field level "$report")
  echo "RSTD_CPU_LEVEL=v$cap: level v$got"
  [ "$(field cap "$report")" = "$cap" ] || { echo "::error::RSTD_CPU_LEVEL=v$cap was not read"; exit 1; }
  [ "$got" = "$want" ] || { echo "::error::RSTD_CPU_LEVEL=v$cap runs at v$got, not v$want"; exit 1; }
  "$exe" version > /dev/null
done
