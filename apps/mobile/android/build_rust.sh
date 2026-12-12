#!/bin/sh

set -eu

REPOSITORY_ROOT="$1"
JNI_LIBS_DIRECTORY="$2"

CARGO_PATH="$(command -v cargo || true)"
if [ -z "${CARGO_PATH}" ]; then
  CARGO_PATH="${HOME}/.cargo/bin/cargo"
fi
CARGO_HOME_DIRECTORY="${CARGO_HOME:-${HOME}/.cargo}"

# audiopus_sys 0.1.x builds Opus with Autoconf, but does not pass Cargo's
# Android target through to configure. Without this pre-build it silently
# creates a macOS libopus.a on a macOS host; the Android linker then leaves
# opus_decode unresolved in libanvil_ffi.so.
ANDROID_NDK="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"
if [ -z "${ANDROID_NDK}" ]; then
  ANDROID_SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-${HOME}/Library/Android/sdk}}"
  for candidate in "${ANDROID_SDK}"/ndk/*; do
    if [ -d "${candidate}" ]; then
      ANDROID_NDK="${candidate}"
    fi
  done
fi

if [ -z "${ANDROID_NDK}" ] || [ ! -d "${ANDROID_NDK}" ]; then
  echo "Android NDK not found; set ANDROID_NDK_HOME before building Anvil." >&2
  exit 1
fi

case "$(uname -s)" in
  Darwin) NDK_HOST_TAG="darwin-x86_64" ;;
  Linux) NDK_HOST_TAG="linux-x86_64" ;;
  *) echo "Unsupported Android host: $(uname -s)" >&2; exit 1 ;;
esac

NDK_TOOLCHAIN="${ANDROID_NDK}/toolchains/llvm/prebuilt/${NDK_HOST_TAG}/bin"
ANDROID_API_LEVEL="${ANDROID_API_LEVEL:-21}"
OPUS_SOURCE="$(find "${CARGO_HOME_DIRECTORY}/registry/src" -type d -path '*/audiopus_sys-0.1.8/opus' -print -quit 2>/dev/null || true)"
if [ -z "${OPUS_SOURCE}" ]; then
  "${CARGO_PATH}" fetch --manifest-path "${REPOSITORY_ROOT}/Cargo.toml"
  OPUS_SOURCE="$(find "${CARGO_HOME_DIRECTORY}/registry/src" -type d -path '*/audiopus_sys-0.1.8/opus' -print -quit 2>/dev/null || true)"
fi
if [ -z "${OPUS_SOURCE}" ]; then
  echo "Could not locate the audiopus_sys Opus sources in Cargo's registry." >&2
  exit 1
fi

OPUS_BUILD_DIRECTORY="${REPOSITORY_ROOT}/target/android-opus/arm64-v8a"
OPUS_INSTALL_DIRECTORY="${OPUS_BUILD_DIRECTORY}/install"
if [ ! -f "${OPUS_INSTALL_DIRECTORY}/lib/libopus.a" ]; then
  rm -rf "${OPUS_BUILD_DIRECTORY}"
  mkdir -p "${OPUS_BUILD_DIRECTORY}"
  cp -R "${OPUS_SOURCE}" "${OPUS_BUILD_DIRECTORY}/opus"
  (
    cd "${OPUS_BUILD_DIRECTORY}/opus"
    CC="${NDK_TOOLCHAIN}/aarch64-linux-android${ANDROID_API_LEVEL}-clang" \
      AR="${NDK_TOOLCHAIN}/llvm-ar" \
      RANLIB="${NDK_TOOLCHAIN}/llvm-ranlib" \
      STRIP="${NDK_TOOLCHAIN}/llvm-strip" \
      CFLAGS="-fPIC" \
      ./autogen.sh
    CC="${NDK_TOOLCHAIN}/aarch64-linux-android${ANDROID_API_LEVEL}-clang" \
      AR="${NDK_TOOLCHAIN}/llvm-ar" \
      RANLIB="${NDK_TOOLCHAIN}/llvm-ranlib" \
      STRIP="${NDK_TOOLCHAIN}/llvm-strip" \
      CFLAGS="-fPIC" \
      ./configure \
        --host=aarch64-linux-android \
        --enable-static \
        --disable-shared \
        --disable-doc \
        --disable-extra-programs \
        --with-pic \
        --prefix="${OPUS_INSTALL_DIRECTORY}"
    make -j"$(sysctl -n hw.ncpu 2>/dev/null || echo 2)"
    make install
  )
fi

export LIBOPUS_LIB_DIR="${OPUS_INSTALL_DIRECTORY}/lib"
export OPUS_NO_PKG=1

"${CARGO_PATH}" ndk \
  --target arm64-v8a \
  --output-dir "${JNI_LIBS_DIRECTORY}" \
  build \
  --manifest-path "${REPOSITORY_ROOT}/Cargo.toml" \
  --package anvil-ffi \
  --features opus \
  --release
