#!/usr/bin/env bash
# Runs the client's unit tests. With only the Command Line Tools installed (no
# Xcode), swift-testing lives outside the default search paths, and SwiftPM
# only picks it up when the paths are passed on the command line.
set -euo pipefail
cd "$(dirname "$0")"

clt=/Library/Developer/CommandLineTools
if [[ "$(xcode-select -p 2>/dev/null)" == "$clt" ]]; then
    frameworks="$clt/Library/Developer/Frameworks"
    libs="$clt/Library/Developer/usr/lib"
    exec swift test \
        -Xswiftc -F"$frameworks" \
        -Xlinker -F"$frameworks" \
        -Xlinker -rpath -Xlinker "$frameworks" \
        -Xlinker -rpath -Xlinker "$libs" \
        "$@"
fi
exec swift test "$@"
