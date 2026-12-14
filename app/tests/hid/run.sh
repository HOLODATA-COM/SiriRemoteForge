#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
clang -Wall -Werror -Iapp -c app/tests/hid/Replay.c -o "$work/replay.o"
clang -Wall -Werror -Iapp -c app/tests/ring/Devices.c -o "$work/devices.o"
swiftc -O -whole-module-optimization -module-cache-path "$PWD/app/.build/module-cache" -Xcc -I"$PWD/app" \
    -import-objc-header app/tests/hid/Replay.h app/tests/TouchReplay.swift \
    app/tests/hid/main.swift app/tests/hid/Pointer.swift app/RemoteDetector.swift app/RemoteInputHandler.swift \
    app/RemoteEventSource.swift app/MediaKeyInterceptor.swift app/KeyMap.swift \
    app/TouchHandler.swift app/TouchSnapshot.swift SiriRemoteCore/Sources/SiriRemoteCore/*.swift \
    "$work/replay.o" "$work/devices.o" -o "$work/hid-tests"
"$work/hid-tests"
