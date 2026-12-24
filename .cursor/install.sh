#!/usr/bin/env bash
# Idempotent repo bootstrap for Grok Build Cloud Agent Builds.
# Run from the logseq repository root after checkout.
set -euo pipefail

pnpm install --frozen-lockfile

clojure -P -M:cljs
clojure -P -M:test

# Warm babashka deps used by `bb dev:lint-and-test` and related tasks.
bb tasks >/dev/null

# clj-e2e Maven/gitlibs plus the Java Playwright Chromium used by UX E2E tests.
(
  cd clj-e2e
  clojure -P -M:test
  java -cp "$(clojure -Spath -M:test)" com.microsoft.playwright.CLI install chromium
)

# JS Playwright Chromium (package.json). Harmless if the revision is already cached.
pnpm exec playwright install chromium
