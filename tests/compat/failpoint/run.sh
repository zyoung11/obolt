#!/usr/bin/env bash
# L5 fault-injection harness: enable one BBOLT_FAILPOINT per scenario,
# verify the operation fails, then verify the database reopens clean.
# The resizeFileError scenario runs on POSIX only because bbolt's grow
# performs no file resize on Windows, so the injection point does not exist
# there.
set -u
cd "$(dirname "$0")"

FP=./failpoint
WORK=failpointwork
mkdir -p "$WORK"
rm -f "$WORK"/*

PASS=0
FAIL=0

expect() {
	local name=$1 want=$2
	shift 2
	out=$("$@" 2>&1)
	rc=$?
	if [ "$want" = ok ] && [ "$rc" -eq 0 ]; then
		echo "PASS $name"
		PASS=$((PASS + 1))
	elif [ "$want" = err ] && [ "$rc" -ne 0 ]; then
		echo "PASS $name"
		PASS=$((PASS + 1))
	else
		echo "FAIL $name (rc=$rc want=$want)"
		FAIL=$((FAIL + 1))
		echo "$out" | tail -3
	fi
}

echo "== mapError =="
rm -f "$WORK/m.db"
BBOLT_FAILPOINT=mapError expect map_open_err err "$FP" open "$WORK/m.db"
rm -f "$WORK/m2.db"
expect map_open_ok ok "$FP" open "$WORK/m2.db"

echo "== grow path =="
GROW_FPS="lackOfDiskSpace resizeFileError"
case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN*)
	GROW_FPS="lackOfDiskSpace"
	echo "SKIP grow_resizeFileError on Windows"
	;;
esac
for fp in $GROW_FPS; do
	rm -f "$WORK/g.db"
	BBOLT_FAILPOINT="$fp" expect "grow_${fp}_err" err "$FP" fill "$WORK/g.db" 200000 200
	expect "grow_${fp}_reopen" ok "$FP" open "$WORK/g.db"
	expect "grow_${fp}_check" ok "$FP" check "$WORK/g.db"
done

echo "== commit path =="
for fp in beforeSyncDataPages beforeWriteMetaError beforeSyncMetaPage; do
	rm -f "$WORK/c.db"
	BBOLT_FAILPOINT="$fp" expect "commit_${fp}_err" err "$FP" fill "$WORK/c.db" 1000 64
	expect "commit_${fp}_reopen" ok "$FP" open "$WORK/c.db"
	expect "commit_${fp}_check" ok "$FP" check "$WORK/c.db"
done

echo ""
echo "total: $((PASS + FAIL)), pass: $PASS, fail: $FAIL"
[ "$FAIL" = 0 ]