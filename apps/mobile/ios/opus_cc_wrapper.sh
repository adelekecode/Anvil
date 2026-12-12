#!/bin/sh

# audiopus-sys invokes Autoconf from a temporary directory whose basename is
# `opus`. Cargo also runs other C build scripts for the host while assembling
# the iOS target. Only the former must use the iOS SDK; sending iOS flags
# to host build scripts produces misleading failures such as "library System
# not found".

case "$(pwd)" in
  */opus|*/opus/*)
    # Exported by Xcode: iphoneos or iphonesimulator.
    case "${PLATFORM_NAME}" in
      iphonesimulator) MIN_VERSION="-mios-simulator-version-min=13.0" ;;
      *) MIN_VERSION="-miphoneos-version-min=10.0" ;;
    esac
    IOS_SDK="$(xcrun --sdk "${PLATFORM_NAME}" --show-sdk-path)"
    IOS_CLANG="$(xcrun --sdk "${PLATFORM_NAME}" --find clang)"
    exec "${IOS_CLANG}" \
      -arch arm64 \
      -isysroot "${IOS_SDK}" \
      "${MIN_VERSION}" \
      -fno-stack-check \
      -fno-stack-clash-protection \
      "$@"
    ;;
  *)
    exec /usr/bin/clang "$@"
    ;;
esac
