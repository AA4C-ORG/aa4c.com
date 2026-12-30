#!/usr/bin/env bash
# Cloudflare Pages / 本地统一构建与静态安全门禁脚本（零 Node，锁定 Zola 0.23.6）。
set -euo pipefail

EXPECTED_ZOLA="${EXPECTED_ZOLA:-0.23.6}"
ZOLA_OUT="$(zola --version)"
echo "Using ${ZOLA_OUT}"
if [[ "${ZOLA_OUT}" != "zola ${EXPECTED_ZOLA}" ]]; then
  echo "error: expected zola ${EXPECTED_ZOLA}, got '${ZOLA_OUT}'" >&2
  exit 1
fi

zola check --skip-external-links
zola build
python3 scripts/check.py public
python3 scripts/sync_releases.py --verify-local
echo "build-pages: all checks passed"
