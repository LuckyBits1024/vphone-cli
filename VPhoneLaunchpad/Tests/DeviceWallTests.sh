#!/bin/zsh
set -euo pipefail

tests="${0:a:h}"
repo="${tests:h:h}"
launchpad="$repo/VPhoneLaunchpad"
temporary="$(/usr/bin/mktemp -d)"
trap '/bin/rm -rf "$temporary"' EXIT

# Build lightweight VPhoneCoreKit slice needed by Wall tests
core="$temporary/core"
mkdir -p "$core"
/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos15.0 \
    -emit-module -emit-library -static -module-name VPhoneCoreKit \
    -emit-module-path "$core/VPhoneCoreKit.swiftmodule" -o "$core/libVPhoneCoreKit.a" \
    "$repo/VPhoneKit/VPhoneCoreKit/Support/VPhoneHostScreenProtocol.swift" \
    "$repo/VPhoneKit/VPhoneCoreKit/Support/VPhoneSharedFrameHeader.swift"

/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -target arm64-apple-macos15.0 \
    -emit-module -emit-library -static -module-name VPhoneExternalAccessKit \
    -emit-module-path "$core/VPhoneExternalAccessKit.swiftmodule" -o "$core/libVPhoneExternalAccessKit.a" \
    "$repo/VPhoneKit/VPhoneExternalAccessKit/VPhoneAPIClient.swift"

/usr/bin/xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library -default-isolation MainActor \
    -enable-upcoming-feature InferIsolatedConformances -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -target arm64-apple-macos15.0 \
    -I "$core" -L "$core" -lVPhoneCoreKit -lVPhoneExternalAccessKit \
    "$launchpad/VPhoneLaunchpadShared/VPhoneLaunchpadControl.swift" \
    "$launchpad/VPhoneLaunchpad/Machines/VPhoneLaunchpadMachine.swift" \
    "$launchpad/VPhoneLaunchpad/Wall/Model/VPhoneWallTypes.swift" \
    "$launchpad/VPhoneLaunchpad/Wall/Model/VPhoneWallFramePacer.swift" \
    "$launchpad/VPhoneLaunchpad/Wall/Model/VPhoneWallResourceGuard.swift" \
    "$launchpad/VPhoneLaunchpad/Wall/Model/VPhoneWallBootQueue.swift" \
    "$launchpad/VPhoneLaunchpad/Wall/Model/VPhoneWallSyncController.swift" \
    "$launchpad/VPhoneLaunchpad/Wall/Transport/VPhoneWallScreenClient.swift" \
    "$launchpad/VPhoneLaunchpad/Wall/Transport/VPhoneWallSharedFrameClient.swift" \
    "$launchpad/VPhoneLaunchpad/Wall/Views/VPhoneWallDisplayView.swift" \
    "$launchpad/Tests/DeviceWallTests.swift" \
    -o "$temporary/device-wall-tests"
"$temporary/device-wall-tests"
