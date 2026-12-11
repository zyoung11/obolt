#!/usr/bin/env bash
# FFI harness: build the C ABI shared library, compile the C driver
# against obolt.h and run it against obolt.so.
set -u
cd "$(dirname "$0")"

WORK=l5ffiwork
PASS=0
FAIL=0

mkdir -p "$WORK"

check() {
	local name=$1
	if [ "$2" = 0 ]; then
		echo "PASS $name"
		PASS=$((PASS + 1))
	else
		echo "FAIL $name"
		FAIL=$((FAIL + 1))
	fi
}

echo "[i] building obolt.so"
(cd ../../.. && odin build . -build-mode:shared) >"$WORK/build.log" 2>&1
check "obolt.so build" $?

echo "[i] compiling the C driver"
cc -I../../.. c/main.c -L../../.. -l:obolt.so -Wl,-rpath,'$ORIGIN/../../../..' -o "$WORK/ffi_c" >"$WORK/cc.log" 2>&1
check "c driver build" $?

echo "[i] running the C driver"
(cd "$WORK" && ./ffi_c) >"$WORK/out.log" 2>"$WORK/err.log"
check "c driver run" $?

echo "[i] transcript"
cat "$WORK/out.log"

grep -q "^close: 0" "$WORK/out.log"
check "close reports success" $?

grep -q "^commit: 0" "$WORK/out.log"
check "commit reports success" $?

grep -q "^compact: 0" "$WORK/out.log"
check "compact reports success" $?

echo
echo "pass: $PASS fail: $FAIL"
if [ "$FAIL" != 0 ]; then
	exit 1
fi
