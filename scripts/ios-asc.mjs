#!/usr/bin/env node

// Talks to the App Store Connect API for the iOS release workflow
// (.github/workflows/release-ios-macos.yml at the repository root). App Store
// Connect is the only durable record of which build numbers have been
// uploaded, so the next build number is derived from it rather than from a
// local counter.
//
// Dependency-free on purpose (Node built-ins and the global fetch only), so
// the cheap preflight job can run it without `npm ci`.
//
// Usage:
//   node scripts/ios-asc.mjs check-app
//       Fails unless App Store Connect app ASC_APP_ID has the expected bundle
//       id. Proves the API key, issuer id and app id all work together.
//   node scripts/ios-asc.mjs highest-build-number
//       Prints the highest numeric build number (CFBundleVersion) App Store
//       Connect already has for the app, across every version. 0 if none.
//   node scripts/ios-asc.mjs check-version
//       Fails when RELEASE_VERSION is not higher than the newest version App
//       Store Connect has already approved or released. Apple then closes the
//       release train and rejects the upload with "Invalid Pre-Release Train"
//       (90186) or "train version is closed" (90062); this catches it early.
//
// Env:
//   ASC_KEY_ID      required — the API key's Key ID
//   ASC_ISSUER_ID   required — the Issuer ID shown on the API keys page
//   ASC_KEY_P8      required — the .p8 private key, as raw PEM or base64 of it
//   ASC_APP_ID      required — the app's numeric Apple ID
//   IOS_BUNDLE_ID   required — the bundle id the app must have
//                   (com.adeleke.anvil.mobile). The release workflow sets it, so
//                   there is deliberately no default.
//   RELEASE_VERSION required by check-version only — the marketing version
//                   (CFBundleShortVersionString) about to be built.
//   ASC_APP_ID_LABEL optional — the name to print in messages for ASC_APP_ID,
//                   so every message names the variable that has to be fixed.
//
// STDOUT carries ONLY the result of `highest-build-number` (a single
// integer), so `n="$(node scripts/ios-asc.mjs highest-build-number)"` is safe.
// Everything else, including all diagnostics and errors, goes to stderr.

import { Buffer } from "node:buffer";
import { createPrivateKey, sign } from "node:crypto";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const API_ORIGIN = "https://api.appstoreconnect.apple.com";
// 200 is the API's maximum page size. Builds are requested newest first, so
// the highest number is almost always on page one; a few pages are followed
// only as a safety net.
const PAGE_SIZE = 200;
const MAX_PAGES = 5;
// Apple rejects tokens that live longer than 20 minutes. One request batch
// here takes seconds, so 15 minutes leaves ample headroom.
const TOKEN_LIFETIME_SECONDS = 15 * 60;

const base64url = (input) => Buffer.from(input).toString("base64url");

/**
 * Accepts the .p8 key as raw PEM (what Apple's download contains) or as the
 * base64 of that file (what fits cleanly in a single-line GitHub secret), and
 * returns PEM text. Literal "\n" sequences, which some secret stores produce
 * when a multi-line value is pasted into one line, are turned back into
 * newlines.
 */
export function decodeKey(value) {
  const trimmed = String(value ?? "").trim();
  if (!trimmed) {
    throw new Error("ASC_KEY_P8 is empty.");
  }

  const candidate = trimmed.includes("-----BEGIN")
    ? trimmed
    : Buffer.from(trimmed, "base64").toString("utf8").trim();

  if (!candidate.includes("-----BEGIN")) {
    throw new Error(
      "ASC_KEY_P8 is neither a PEM private key nor base64 of one. Paste the contents of AuthKey_XXXX.p8, or `base64 -i AuthKey_XXXX.p8`.",
    );
  }

  return `${candidate.replace(/\\n/g, "\n").trim()}\n`;
}

/**
 * Builds the ES256 JWT App Store Connect expects as a bearer token.
 * `nowSeconds` is injectable so tests can pin the claims.
 */
export function buildJwt({
  keyId,
  issuerId,
  privateKey,
  nowSeconds = Math.floor(Date.now() / 1000),
}) {
  const header = { alg: "ES256", kid: keyId, typ: "JWT" };
  const payload = {
    iss: issuerId,
    iat: nowSeconds,
    exp: nowSeconds + TOKEN_LIFETIME_SECONDS,
    aud: "appstoreconnect-v1",
  };

  const signingInput = `${base64url(JSON.stringify(header))}.${base64url(
    JSON.stringify(payload),
  )}`;

  // ieee-p1363 is the raw r||s signature JWT requires. Node's default is
  // DER, which App Store Connect rejects as an invalid token.
  const signature = sign("sha256", Buffer.from(signingInput), {
    key: createPrivateKey(privateKey),
    dsaEncoding: "ieee-p1363",
  });

  return `${signingInput}.${base64url(signature)}`;
}

/**
 * Highest numeric build number among App Store Connect build resources
 * (`{ attributes: { version } }`). Only plain digit strings count: a build
 * whose version is something else cannot be compared with, or incremented
 * as, a CFBundleVersion integer. 0 when there is nothing numeric.
 */
export function highestBuild(builds) {
  let highest = 0;
  for (const build of builds ?? []) {
    const version = build?.attributes?.version;
    if (typeof version !== "string" || !/^\d+$/.test(version.trim())) continue;
    const value = Number(version.trim());
    if (Number.isSafeInteger(value) && value > highest) highest = value;
  }
  return highest;
}

/** Versions in these states are approved or live: their train is closed. */
const CLOSED_TRAIN_STATES = new Set([
  "READY_FOR_SALE",
  "READY_FOR_DISTRIBUTION",
  "ACCEPTED",
  "PENDING_DEVELOPER_RELEASE",
  "PENDING_APPLE_RELEASE",
  "PROCESSING_FOR_APP_STORE",
  "PROCESSING_FOR_DISTRIBUTION",
  "REPLACED_WITH_NEW_VERSION",
  "REMOVED_FROM_SALE",
  "DEVELOPER_REMOVED_FROM_SALE",
  "PREORDER_READY_FOR_SALE",
]);

/** Compares dotted numeric versions ("1.10.0" > "1.9.2"). Missing parts are 0. */
export function compareVersions(a, b) {
  const left = String(a).split(".").map((part) => Number.parseInt(part, 10) || 0);
  const right = String(b).split(".").map((part) => Number.parseInt(part, 10) || 0);
  for (let index = 0; index < Math.max(left.length, right.length); index += 1) {
    const difference = (left[index] ?? 0) - (right[index] ?? 0);
    if (difference !== 0) return difference < 0 ? -1 : 1;
  }
  return 0;
}

/**
 * Explains why `version` cannot be uploaded, or returns null when it can.
 * `versions` are App Store Connect appStoreVersions resources. A version that
 * is still being prepared, in review or rejected has an open train and may be
 * built again; one that was approved or released has a closed train, and so
 * does everything below it.
 */
export function trainProblem(versions, version) {
  let highestClosed = null;
  for (const entry of versions ?? []) {
    const attributes = entry?.attributes ?? {};
    const state = attributes.appStoreState ?? attributes.appVersionState;
    const name = attributes.versionString;
    if (!CLOSED_TRAIN_STATES.has(state) || typeof name !== "string") continue;
    if (highestClosed === null || compareVersions(name, highestClosed) > 0) {
      highestClosed = name;
    }
  }
  if (highestClosed === null) return null;
  if (compareVersions(version, highestClosed) > 0) return null;
  return `Version ${version} is not higher than ${highestClosed}, which App Store Connect has already approved or released, so Apple has closed its release train and would reject the upload (error 90186 or 90062). Raise "version" in apps/mobile/pubspec.yaml above ${highestClosed}.`;
}

function readConfig() {
  const appIdLabel = process.env.ASC_APP_ID_LABEL || "ASC_APP_ID";
  const values = {
    ASC_KEY_ID: process.env.ASC_KEY_ID,
    ASC_ISSUER_ID: process.env.ASC_ISSUER_ID,
    ASC_KEY_P8: process.env.ASC_KEY_P8,
    [appIdLabel]: process.env.ASC_APP_ID,
    IOS_BUNDLE_ID: process.env.IOS_BUNDLE_ID,
  };

  const missing = Object.entries(values)
    .filter(([, value]) => !value)
    .map(([name]) => name);
  if (missing.length > 0) {
    throw new Error(`${missing.join(", ")} required.`);
  }

  return {
    keyId: values.ASC_KEY_ID,
    issuerId: values.ASC_ISSUER_ID,
    privateKey: decodeKey(values.ASC_KEY_P8),
    appId: process.env.ASC_APP_ID,
    appIdLabel,
    bundleId: values.IOS_BUNDLE_ID,
  };
}

function explainStatus(status, appId, appIdLabel) {
  if (status === 401) {
    return "App Store Connect rejected the API key (401). Check ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8 belong to the same key, and that the key has not been revoked.";
  }
  if (status === 403) {
    return "App Store Connect refused the request (403). The API key's role is too low for this app. It needs the App Manager role (or Admin), and access to this app if the key is restricted.";
  }
  if (status === 404) {
    return `App Store Connect has no such resource (404). ${appIdLabel} "${appId}" is probably wrong: it is the numeric Apple ID under App Store Connect > App > App Information, not the bundle id.`;
  }
  return null;
}

async function apiGet(url, token, appId, appIdLabel) {
  let response;
  try {
    response = await fetch(url, {
      headers: { Authorization: `Bearer ${token}`, Accept: "application/json" },
    });
  } catch (error) {
    throw new Error(`Could not reach App Store Connect: ${error.message}`);
  }

  if (response.ok) return response.json();

  const body = await response.json().catch(() => null);
  const detail = (body?.errors ?? [])
    .map((entry) => entry.detail || entry.title)
    .filter(Boolean)
    .join("; ");
  const explanation =
    explainStatus(response.status, appId, appIdLabel) ??
    `App Store Connect returned HTTP ${response.status}.`;
  throw new Error(
    detail ? `${explanation} Apple says: ${detail}` : explanation,
  );
}

async function checkApp(config, token) {
  const { data } = await apiGet(
    `${API_ORIGIN}/v1/apps/${encodeURIComponent(config.appId)}`,
    token,
    config.appId,
    config.appIdLabel,
  );

  const bundleId = data?.attributes?.bundleId;
  if (bundleId !== config.bundleId) {
    throw new Error(
      `${config.appIdLabel} ${config.appId} is app "${data?.attributes?.name}" with bundle id "${bundleId}", expected "${config.bundleId}". Use the Apple ID of the right app.`,
    );
  }

  console.error(
    `App Store Connect app: "${data.attributes.name}" (${bundleId}), Apple ID ${config.appId}.`,
  );
}

async function highestBuildNumber(config, token) {
  const query = new URLSearchParams({
    "filter[app]": config.appId,
    sort: "-uploadedDate",
    limit: String(PAGE_SIZE),
    "fields[builds]": "version",
  });

  const builds = [];
  let url = `${API_ORIGIN}/v1/builds?${query}`;
  for (let page = 0; url && page < MAX_PAGES; page += 1) {
    const body = await apiGet(url, token, config.appId, config.appIdLabel);
    builds.push(...(body.data ?? []));
    url = body.links?.next ?? null;
  }

  const highest = highestBuild(builds);
  console.error(
    `Inspected ${builds.length} build(s) for ${config.bundleId}; highest numeric build number: ${highest}.`,
  );
  console.log(highest);
}

async function checkVersion(config, token) {
  const version = process.env.RELEASE_VERSION;
  if (!version || !/^\d+(\.\d+){1,2}$/.test(version)) {
    throw new Error(
      `RELEASE_VERSION must be a version like 1.0.0 (got "${version ?? ""}").`,
    );
  }

  const query = new URLSearchParams({ "filter[platform]": "IOS", limit: "200" });
  const body = await apiGet(
    `${API_ORIGIN}/v1/apps/${encodeURIComponent(config.appId)}/appStoreVersions?${query}`,
    token,
    config.appId,
    config.appIdLabel,
  );
  const versions = body.data ?? [];

  const problem = trainProblem(versions, version);
  if (problem) throw new Error(problem);

  console.error(
    `Version ${version} is open for upload (App Store Connect lists ${versions.length} iOS version(s)).`,
  );
}

async function main(command) {
  if (
    command !== "check-app" &&
    command !== "highest-build-number" &&
    command !== "check-version"
  ) {
    console.error(
      "Usage: node scripts/ios-asc.mjs <check-app|highest-build-number|check-version>",
    );
    process.exit(1);
  }

  try {
    const config = readConfig();
    const token = buildJwt(config);
    if (command === "check-app") await checkApp(config, token);
    else if (command === "check-version") await checkVersion(config, token);
    else await highestBuildNumber(config, token);
  } catch (error) {
    console.error(`ios-asc ${command} failed: ${error.message}`);
    process.exit(1);
  }
}

// Runnable as a CLI, and importable by tests without making a request. No
// top-level await: the test runner loads this file through a CommonJS
// transform, which rejects it.
if (
  process.argv[1] &&
  resolve(process.argv[1]) === fileURLToPath(import.meta.url)
) {
  main(process.argv[2]);
}
