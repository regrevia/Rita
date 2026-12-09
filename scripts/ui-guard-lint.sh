#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_SRC="${REPO_ROOT}/app/Sources/RitaApp"
FAILED=0

echo "==> Running Rita UI-Guard & Design Token Lint..."

# 1. Zero forbidden metadata separators (·) inside UI Text strings
if grep -rnE 'Text\("[^"]*·[^"]*"\)' "${APP_SRC}" >/dev/null 2>&1; then
  echo "❌ [UI-Guard] Found forbidden '·' metadata separator in UI Text:"
  grep -rnE 'Text\("[^"]*·[^"]*"\)' "${APP_SRC}"
  FAILED=1
fi

# 2. Enforce availability-gated Liquid Glass only via LiquidGlass.swift
if grep -rnE '\.glassEffect\(|GlassEffectContainer' "${APP_SRC}" --exclude="LiquidGlass.swift" >/dev/null 2>&1; then
  echo "❌ [LiquidGlass] Direct .glassEffect / GlassEffectContainer call outside LiquidGlass.swift:"
  grep -rnE '\.glassEffect\(|GlassEffectContainer' "${APP_SRC}" --exclude="LiquidGlass.swift"
  FAILED=1
fi

# 3. Enforce RitaTokens.Icon.* instead of hardcoded magic numbers in EngineIconView
if grep -rnE 'EngineIconView\([^)]*size:[[:space:]]*[0-9]' "${APP_SRC}" --exclude="QuotaRingView.swift" >/dev/null 2>&1; then
  echo "❌ [RitaTokens] Hardcoded numeric size in EngineIconView (use RitaTokens.Icon.*):"
  grep -rnE 'EngineIconView\([^)]*size:[[:space:]]*[0-9]' "${APP_SRC}" --exclude="QuotaRingView.swift"
  FAILED=1
fi

if [[ "${FAILED}" -ne 0 ]]; then
  exit 1
fi

echo "✅ UI-Guard & RitaTokens lint passed with 0 violations."
