#!/bin/bash
# run.sh <file list> <new run dir> [<patch>]: tb_kmac_start_race on the kmac that a Verilator file list names, masked and
# unmasked, with the patch applied first when given (leave it out when the sources have it already, as after heddle).
# The file list holds absolute paths, +incdir+ lines, and everything kmac needs. Exit code 0 when both pass.
# Needs Verilator 5.044.
set -eo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); F=$(cd "$(dirname "$1")" && pwd)/$(basename "$1"); P=${3:+$(cd "$(dirname "$3")" && pwd)/$(basename "$3")}
mkdir "$2"; cd "$2"
SRC=$(dirname "$(dirname "$(grep '/kmac_errchk\.sv$' "$F")")"); mkdir ip; cp -r "$SRC/rtl" ip/
[ -z "$P" ] || patch -d ip -p1 < "$P"
sed "s#$SRC/rtl#$PWD/ip/rtl#" "$F" > files.f
bad=0
for m in 0 1; do
  verilator --binary --timing -j 8 --top-module tb_kmac_start_race -GEnMasking=$m -Wno-fatal -f files.f \
    "$HERE/tb_kmac_start_race.sv" --Mdir obj$m -o tb > build$m.log 2>&1 || { tail -20 build$m.log; exit 2; }
  ./obj$m/tb | tee sim$m.log; grep -q 'RESULT: pass' sim$m.log || bad=1
done
exit $bad
