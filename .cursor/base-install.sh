#!/usr/bin/env bash
# Long-lived system tools for Grok Build Cloud Agent Builds.
# The default Ubuntu image already ships Node.js (>=22), pnpm, Yarn, Python,
# Git, Chrome, and OpenJDK 21. This script only fills in Clojure CLI and
# babashka when they are missing.
set -euo pipefail
cd /tmp

CLOJURE_VERSION="1.12.4.1618"
BABASHKA_VERSION="1.12.215"

if ! command -v java >/dev/null 2>&1; then
  sudo apt-get update
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    openjdk-21-jdk-headless rlwrap
fi

if ! command -v rlwrap >/dev/null 2>&1; then
  sudo apt-get update
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends rlwrap
fi

if ! command -v clojure >/dev/null 2>&1; then
  curl -fsSL -o /tmp/clojure-linux-install.sh \
    "https://github.com/clojure/brew-install/releases/download/${CLOJURE_VERSION}/linux-install.sh"
  chmod +x /tmp/clojure-linux-install.sh
  sudo /tmp/clojure-linux-install.sh
  rm -f /tmp/clojure-linux-install.sh
fi

if ! command -v bb >/dev/null 2>&1; then
  curl -fsSL -o /tmp/babashka.tar.gz \
    "https://github.com/babashka/babashka/releases/download/v${BABASHKA_VERSION}/babashka-${BABASHKA_VERSION}-linux-amd64-static.tar.gz"
  sudo tar -xzf /tmp/babashka.tar.gz -C /usr/local/bin bb
  rm -f /tmp/babashka.tar.gz
fi

java -version
clojure --version
bb --version
node -v
pnpm -v
