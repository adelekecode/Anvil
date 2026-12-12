#!/bin/sh

set -eu

REPOSITORY_ROOT="${SRCROOT}/../../.."
# Set in Flutter/*.xcconfig: the phone or the simulator target.
TARGET="${ANVIL_RUST_TARGET}"

# Xcode exports compiler variables and an iPhoneOS SDKROOT. Cargo build-script
# executables are macOS host binaries; do not let target compiler settings leak
# into those host tools.
unset CC CXX LD AR CFLAGS CXXFLAGS CPPFLAGS LDFLAGS \
  SDKROOT IPHONEOS_DEPLOYMENT_TARGET MACOSX_DEPLOYMENT_TARGET

# Xcode 26's `cc` no longer discovers the macOS SDK when SDKROOT is empty.
# Build scripts run for the host, so give them the host SDK explicitly; rustc
# still supplies the iPhoneOS SDK when linking the aarch64-apple-ios target.
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export MACOSX_DEPLOYMENT_TARGET="11.0"
# audiopus-sys runs Autoconf from a copied `opus` directory. The wrapper keeps
# that one build on the iOS SDK while allowing Cargo's host build scripts to use
# the macOS compiler and SDK.
export CC="${SRCROOT}/opus_cc_wrapper.sh"
# Only tells Autoconf that it is cross-compiling. Its config.sub does not know
# the simulator triple, so both targets use the phone's.
export host_alias="aarch64-apple-ios"

CARGO_PATH="$(command -v cargo || true)"
if [ -z "${CARGO_PATH}" ]; then
  CARGO_PATH="${HOME}/.cargo/bin/cargo"
fi

if [ "${CONFIGURATION}" = "Debug" ]; then
  "${CARGO_PATH}" build \
    --manifest-path "${REPOSITORY_ROOT}/Cargo.toml" \
    --package anvil-ffi \
    --no-default-features \
    --features crypto,quic,opus \
    --target "${TARGET}"
else
  "${CARGO_PATH}" build \
    --manifest-path "${REPOSITORY_ROOT}/Cargo.toml" \
    --package anvil-ffi \
    --no-default-features \
    --features crypto,quic,opus \
    --target "${TARGET}" \
    --release
fi
