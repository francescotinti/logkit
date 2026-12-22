#!/bin/sh
# Builds and tests the library with PasBuild. Usage: ./build.sh [PasBuild goal, default: test]
# PASBUILD and BLAISE say where the two programs are; without them, they are looked up in the PATH.
set -eu
cd "$(dirname "$0")"
# Where the system libraries live: by itself Blaise only looks in /lib and /usr/lib. If it does not
# find one, it writes the unversioned name (libsqlite3.so) into the program, which exists only with
# the development package.
export LIBRARY_PATH="/usr/lib64:/usr/lib/x86_64-linux-gnu${LIBRARY_PATH:+:$LIBRARY_PATH}"
"${PASBUILD:-pasbuild}" "${1:-test}" --compiler "${BLAISE:-blaise}"
