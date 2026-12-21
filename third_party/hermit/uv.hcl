# Local override of cashapp/hermit-packages' uv.hcl. Upstream's manifest (changed
# 2026-12-18) marks some old versions with `unsupported = true`, a field the pinned
# hermit v0.52.1 (bin/hermit) cannot parse, so EVERY uv resolution fails with
# `found extra fields "unsupported"`, locally after `hermit update` and in CI.
# This source is listed first in bin/hermit.hcl, so it shadows upstream. Drop it once
# hermit is upgraded past the version that understands `unsupported`.
description = "An extremely fast Python package installer and resolver, written in Rust."
binaries = ["*"]
homepage = "https://astral.sh/"
strip = 1
env = {
  "PYTHONUSERBASE": "${HERMIT_ENV}/.hermit/python",
}

platform "darwin" {
  source = "https://github.com/astral-sh/uv/releases/download/${version}/uv-${xarch}-apple-darwin.tar.gz"
  sha256-source = "https://github.com/astral-sh/uv/releases/download/${version}/uv-${xarch}-apple-darwin.tar.gz.sha256"
}

platform "linux" {
  source = "https://github.com/astral-sh/uv/releases/download/${version}/uv-${xarch}-unknown-linux-gnu.tar.gz"
  sha256-source = "https://github.com/astral-sh/uv/releases/download/${version}/uv-${xarch}-unknown-linux-gnu.tar.gz.sha256"
}

version "0.9.8" {}
