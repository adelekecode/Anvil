#!/usr/bin/env bash
#
# Checks the iOS signing material for the App Store release workflow
# (.github/workflows/release-ios-macos.yml) using only tools that exist on a
# plain Linux runner: openssl and python3. No macOS, Xcode or keychain needed,
# so a broken certificate or profile surfaces in the cheap preflight job
# instead of 20 minutes into the macOS build.
#
# It proves, in order:
#   1. the .p12 opens with the given password and contains a private key
#   2. its certificate is an Apple/iPhone Distribution certificate, not expired
#   3. the provisioning profile is an App Store profile (no device list,
#      get-task-allow false) that has not expired
#   4. the profile is for this team and this bundle id
#   5. the profile was made with the .p12's certificate (SHA1 match)
#   6. with --require-push: the profile carries the aps-environment
#      entitlement (Push Notifications enabled on the App ID)
#
# Usage:
#   bash scripts/ios-verify-signing.sh [--require-push]
#
# Env (secrets are read from the environment, never from arguments, and are
# never printed):
#   IOS_DISTRIBUTION_CERT_BASE64       base64 of the .p12
#   IOS_DISTRIBUTION_CERT_PASSWORD     the .p12 export password
#   IOS_PROVISIONING_PROFILE_BASE64    base64 of the .mobileprovision
#   APPLE_TEAM_ID                      10-character Apple Developer Team ID
#   IOS_BUNDLE_ID                      required, the bundle id the profile must
#                                      be for (com.adeleke.anvil.mobile; the workflow
#                                      sets it, so there is no default)
#   IOS_PROFILE_SECRET_NAME            optional, defaults to
#                                      IOS_PROVISIONING_PROFILE_BASE64. It is
#                                      the name printed in error messages so
#                                      they point at the secret to fix.
#
# Failures are reported as GitHub `::error::` annotations; exit status is 1 if
# anything is wrong.

set -euo pipefail

require_push=0
for arg in "$@"; do
  case "$arg" in
    --require-push) require_push=1 ;;
    *)
      echo "Unknown argument: $arg (usage: ios-verify-signing.sh [--require-push])" >&2
      exit 2
      ;;
  esac
done
export REQUIRE_PUSH="$require_push"

: "${IOS_DISTRIBUTION_CERT_BASE64:?IOS_DISTRIBUTION_CERT_BASE64 is required}"
: "${IOS_DISTRIBUTION_CERT_PASSWORD:?IOS_DISTRIBUTION_CERT_PASSWORD is required}"
export IOS_PROFILE_SECRET_NAME="${IOS_PROFILE_SECRET_NAME:-IOS_PROVISIONING_PROFILE_BASE64}"
: "${IOS_PROVISIONING_PROFILE_BASE64:?${IOS_PROFILE_SECRET_NAME} is required}"
: "${APPLE_TEAM_ID:?APPLE_TEAM_ID is required}"
: "${IOS_BUNDLE_ID:?IOS_BUNDLE_ID is required}"
export IOS_BUNDLE_ID

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
  echo "::error::$1"
  exit 1
}

# Strip all whitespace before decoding: a secret pasted from `base64 -i` often
# carries a trailing newline (or wrapped lines), which `base64 --decode` can
# reject.
decode_base64() {
  printf '%s' "$1" | tr -d '[:space:]' | base64 --decode
}

# ---------------------------------------------------------------- certificate

decode_base64 "$IOS_DISTRIBUTION_CERT_BASE64" > "$work/cert.p12" 2> /dev/null \
  || fail "IOS_DISTRIBUTION_CERT_BASE64 is not valid base64. Re-create it with: base64 -i cert.p12 | pbcopy"
[[ -s "$work/cert.p12" ]] \
  || fail "IOS_DISTRIBUTION_CERT_BASE64 decoded to an empty file."

# Apple's Keychain Access exports .p12 files with legacy ciphers (RC2/3DES).
# OpenSSL 3 only reads those with -legacy, so try the default provider first
# and fall back. A wrong password fails both, which is reported once below.
p12_args=(-in "$work/cert.p12" -passin env:IOS_DISTRIBUTION_CERT_PASSWORD)
legacy=()
if ! openssl pkcs12 "${p12_args[@]}" -nokeys -clcerts -out "$work/leaf.pem" 2> /dev/null; then
  if openssl pkcs12 -legacy "${p12_args[@]}" -nokeys -clcerts -out "$work/leaf.pem" 2> /dev/null; then
    legacy=(-legacy)
  else
    fail "Could not open the .p12 in IOS_DISTRIBUTION_CERT_BASE64: the password in IOS_DISTRIBUTION_CERT_PASSWORD is wrong, or the file is not a .p12."
  fi
fi

# A .p12 exported without its private key (for example from a .cer that was
# never paired with the key that made the CSR) cannot sign anything.
openssl pkcs12 ${legacy[@]+"${legacy[@]}"} "${p12_args[@]}" -nocerts -nodes -out "$work/key.pem" 2> /dev/null || true
grep -q "PRIVATE KEY" "$work/key.pem" 2> /dev/null \
  || fail "The .p12 contains no private key. Export the certificate together with its private key from Keychain Access (the .p12 must be exported from the 'My Certificates' list, on the Mac that created the CSR)."
rm -f "$work/key.pem"

[[ -s "$work/leaf.pem" ]] \
  || fail "The .p12 contains no certificate."

subject="$(openssl x509 -in "$work/leaf.pem" -noout -subject)"
not_after="$(openssl x509 -in "$work/leaf.pem" -noout -enddate | cut -d= -f2)"
openssl x509 -in "$work/leaf.pem" -outform DER -out "$work/leaf.der"

echo "Distribution certificate"
echo "  Subject:   ${subject#subject=}"
echo "  Not after: $not_after"

if ! grep -Eiq "Apple Distribution|iPhone Distribution" <<< "$subject"; then
  fail "The .p12 certificate is not a distribution certificate (subject must contain 'Apple Distribution' or 'iPhone Distribution'). Development and Developer ID certificates cannot sign an App Store build."
fi

if ! openssl x509 -in "$work/leaf.pem" -noout -checkend 0 > /dev/null; then
  fail "The distribution certificate expired on $not_after. Create a new Apple Distribution certificate, regenerate the provisioning profile with it, and update both secrets."
fi

# ----------------------------------------------------------------- profile

decode_base64 "$IOS_PROVISIONING_PROFILE_BASE64" > "$work/profile.mobileprovision" 2> /dev/null \
  || fail "${IOS_PROFILE_SECRET_NAME} is not valid base64. Re-create it with: base64 -i profile.mobileprovision | pbcopy"
[[ -s "$work/profile.mobileprovision" ]] \
  || fail "${IOS_PROFILE_SECRET_NAME} decoded to an empty file."

# A .mobileprovision is a CMS (PKCS7) envelope around an XML plist. Unwrap it
# with openssl; the signature chain is irrelevant here (-noverify), we only
# want the content. If every openssl variant refuses, python falls back to
# cutting the plist out of the envelope bytes.
rm -f "$work/profile.plist"
openssl smime -inform DER -verify -noverify \
  -in "$work/profile.mobileprovision" -out "$work/profile.plist" 2> /dev/null \
  || openssl cms -inform DER -verify -noverify \
    -in "$work/profile.mobileprovision" -out "$work/profile.plist" 2> /dev/null \
  || rm -f "$work/profile.plist"

# Inspect the profile in python (plistlib handles the plist; openssl cannot).
# Everything it needs is passed through the environment.
WORK="$work" python3 - << 'PY'
import hashlib
import os
import plistlib
import sys
from datetime import datetime, timezone

work = os.environ["WORK"]
team_id = os.environ["APPLE_TEAM_ID"]
bundle_id = os.environ["IOS_BUNDLE_ID"]
secret_name = os.environ["IOS_PROFILE_SECRET_NAME"]
require_push = os.environ.get("REQUIRE_PUSH") == "1"
errors = []


def error(message):
    errors.append(message)
    print(f"::error::{message}")


def read_profile():
    plist_path = os.path.join(work, "profile.plist")
    if os.path.exists(plist_path):
        with open(plist_path, "rb") as handle:
            return plistlib.load(handle)
    # Fallback: the plist sits unencoded inside the CMS envelope.
    with open(os.path.join(work, "profile.mobileprovision"), "rb") as handle:
        raw = handle.read()
    start = raw.find(b"<?xml")
    end = raw.find(b"</plist>")
    if start == -1 or end == -1:
        return None
    return plistlib.loads(raw[start : end + len(b"</plist>")])


try:
    profile = read_profile()
except Exception as exc:  # plistlib raises several unrelated types
    profile = None
    print(f"(plist parse error: {type(exc).__name__})", file=sys.stderr)

if profile is None:
    error(
        f"{secret_name} is not a readable .mobileprovision file. "
        "Download the profile from developer.apple.com and re-encode it."
    )
    sys.exit(1)

with open(os.path.join(work, "leaf.der"), "rb") as handle:
    leaf_sha1 = hashlib.sha1(handle.read()).hexdigest().upper()

entitlements = profile.get("Entitlements", {}) or {}
now = datetime.now(timezone.utc)


def as_aware(value):
    # plistlib returns naive datetimes, which are UTC.
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


print("Provisioning profile")
print(f"  Name:       {profile.get('Name')}")
print(f"  UUID:       {profile.get('UUID')}")
print(f"  Team:       {', '.join(profile.get('TeamIdentifier', []))}")
print(f"  App ID:     {entitlements.get('application-identifier')}")
print(f"  Expires:    {profile.get('ExpirationDate')}")
print(f"  Cert SHA1:  {leaf_sha1}")

# App Store profile = no device list and not a debuggable (development) build.
if "ProvisionedDevices" in profile:
    error(
        "The provisioning profile lists devices, so it is a Development or Ad Hoc profile. "
        "Create an 'App Store' distribution profile instead."
    )
if profile.get("ProvisionsAllDevices"):
    error(
        "The provisioning profile is an Enterprise profile (ProvisionsAllDevices). "
        "Create an 'App Store' distribution profile instead."
    )
if entitlements.get("get-task-allow") is not False:
    error(
        "The provisioning profile has get-task-allow enabled (or unset), which "
        "means a Development profile. Create an 'App Store' distribution profile."
    )
platforms = profile.get("Platform")
if platforms and "iOS" not in platforms:
    error(f"The provisioning profile is for {platforms}, not iOS.")

expiry = profile.get("ExpirationDate")
if not isinstance(expiry, datetime):
    error("The provisioning profile has no ExpirationDate.")
else:
    days_left = (as_aware(expiry) - now).days
    if as_aware(expiry) <= now:
        error(
            f"The provisioning profile expired on {expiry:%Y-%m-%d}. "
            f"Regenerate it at developer.apple.com and update {secret_name}."
        )
    elif days_left < 30:
        print(
            f"::warning::The provisioning profile expires in {days_left} days "
            f"({expiry:%Y-%m-%d}). Regenerate it soon."
        )

if team_id not in (profile.get("TeamIdentifier") or []):
    error(
        f"The provisioning profile belongs to team {', '.join(profile.get('TeamIdentifier') or [])}, "
        f"but the APPLE_TEAM_ID variable is {team_id}."
    )

expected_app_id = f"{team_id}.{bundle_id}"
actual_app_id = entitlements.get("application-identifier")
if actual_app_id != expected_app_id:
    error(
        f"The provisioning profile's application-identifier is '{actual_app_id}', "
        f"expected '{expected_app_id}'. Create the profile for the {bundle_id} App ID "
        f"(a wildcard App ID does not match), then update {secret_name}."
    )

# Push notifications. The profile carries aps-environment only when Push
# Notifications is enabled on the App ID before the profile is generated; a
# profile made earlier does not pick the capability up retroactively. The
# app's own entitlement is written by the build, and Xcode refuses to sign if
# the profile does not grant it, which on a runner is 20 minutes in.
if require_push:
    aps_environment = entitlements.get("aps-environment")
    if not aps_environment:
        error(
            f"The provisioning profile in {secret_name} has no aps-environment "
            f"entitlement, so {bundle_id} cannot receive push notifications. "
            f"Enable Push Notifications on the {bundle_id} App ID at "
            "developer.apple.com, then regenerate the App Store profile, "
            f"download it and update {secret_name}."
        )
    elif aps_environment != "production":
        error(
            f"The provisioning profile in {secret_name} has aps-environment "
            f"'{aps_environment}', expected 'production'. Regenerate it as an "
            f"App Store distribution profile for {bundle_id} and update {secret_name}."
        )
    else:
        print("  Push:       aps-environment = production")

profile_cert_sha1s = {
    hashlib.sha1(bytes(cert)).hexdigest().upper()
    for cert in profile.get("DeveloperCertificates", [])
}
if leaf_sha1 not in profile_cert_sha1s:
    error(
        f"The provisioning profile was not created with the certificate in the .p12 "
        f"(certificate SHA1 {leaf_sha1} is not among the {len(profile_cert_sha1s)} "
        "certificate(s) in the profile). Edit the profile at developer.apple.com, "
        "select this Apple Distribution certificate, regenerate it, and update "
        f"{secret_name}."
    )

if errors:
    sys.exit(1)

print("Signing material is consistent: App Store profile, valid, matches the certificate, team and bundle id" + (", with Push Notifications." if require_push else "."))
PY
