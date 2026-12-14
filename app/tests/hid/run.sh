#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
clang -Wall -Werror -c app/tests/hid/Replay.c -o "$work/replay.o"
swiftc -module-cache-path "$PWD/app/.build/module-cache" -import-objc-header app/tests/hid/Replay.h \
    app/tests/hid/main.swift app/RemoteDetector.swift app/RemoteInputHandler.swift app/KeyMap.swift \
    SiriRemoteCore/Sources/SiriRemoteCore/*.swift "$work/replay.o" -o "$work/hid-tests"
"$work/hid-tests"
