#!/bin/zsh
set -euo pipefail
tests="${0:a:h}"
temporary="$(mktemp -d "${TMPDIR:-/tmp}/vphone-human-touch-hid.XXXXXX")"
trap 'rm -rf "$temporary"' EXIT
xcrun --sdk macosx clang -fobjc-arc -fmodules -Wall -Wextra -Werror -Wno-nullability-completeness \
    -fmodules-cache-path="$temporary/modules" -framework Foundation \
    "$tests/HumanTouchHIDTests.m" -o "$temporary/human-touch-hid-tests"
"$temporary/human-touch-hid-tests"
