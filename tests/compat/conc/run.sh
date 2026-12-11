#!/usr/bin/env bash
# L5 concurrency harness: writer, reader and batch threads hammer one
# database. Optional helgrind run when valgrind is installed.
set -u
cd "$(dirname "$0")"

WORK=concwork
TIMEOUT=${CONC_TIMEOUT:-600}
mkdir -p "$WORK"
rm -f "$WORK"/*

echo "[i] building the concurrency driver"
odin build . -o:speed -out:conc || exit 1

PASS=0
FAIL=0

run_case() {
	local name=$1 db=$2
	shift 2
	if timeout "$TIMEOUT" ./conc "$db" "$@" > "$WORK/${name}.log" 2>&1; then
		echo "PASS $name"
		PASS=$((PASS + 1))
	else
		echo "FAIL $name"
		FAIL=$((FAIL + 1))
		tail -n 10 "$WORK/${name}.log"
	fi
}

run_case conc_8x4 "$WORK/db" 8 4 2000 2 100
run_case conc_4x2 "$WORK/db2" 4 2 500 1 50

if odin build . -sanitize:thread -out:"$WORK/conc_tsan" > "$WORK/build_tsan.log" 2>&1; then
	rm -f "$WORK/db3"
	if timeout "$TIMEOUT" "$WORK/conc_tsan" "$WORK/db3" 4 2 300 1 30 > "$WORK/conc_tsan.log" 2>&1; then
		echo "PASS tsan"
		PASS=$((PASS + 1))
	else
		echo "FAIL tsan"
		FAIL=$((FAIL + 1))
		tail -n 20 "$WORK/conc_tsan.log"
	fi
else
	echo "FAIL tsan build"
	FAIL=$((FAIL + 1))
	tail -n 5 "$WORK/build_tsan.log"
fi

echo ""
echo "total: $((PASS + FAIL)), pass: $PASS, fail: $FAIL"
[ "$FAIL" = 0 ]