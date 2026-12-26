#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  active_dev="$(xcode-select -p 2>/dev/null || true)"
  if [[ "$active_dev" != *.app/Contents/Developer && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
fi

RUN_PACKAGES=1
RUN_APP_TESTS=0
ONLY_SUITES=()
SKIP_SUITES=()

normalize_suite() {
  local suite="$1"
  if [[ "$suite" == CapsoTests/* ]]; then
    printf '%s\n' "$suite"
  else
    printf 'CapsoTests/%s\n' "$suite"
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      RUN_APP_TESTS=1
      shift
      ;;
    --app-only)
      RUN_PACKAGES=0
      RUN_APP_TESTS=1
      shift
      ;;
    --only)
      [[ $# -ge 2 ]] || { echo "Missing value for --only" >&2; exit 2; }
      RUN_APP_TESTS=1
      ONLY_SUITES+=("$(normalize_suite "$2")")
      shift 2
      ;;
    --skip)
      [[ $# -ge 2 ]] || { echo "Missing value for --skip" >&2; exit 2; }
      RUN_APP_TESTS=1
      SKIP_SUITES+=("$(normalize_suite "$2")")
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--app] [--app-only] [--only <Suite>]... [--skip <Suite>]..."
      echo "  (default)        Run static guardrails and all local Swift package test suites under Packages/*."
      echo "  --app            Also regenerate Capso.xcodeproj and run xcodebuild test for CapsoTests."
      echo "  --app-only       Run static guardrails and CapsoTests only (skip Packages/* swift test)."
      echo "  --only <Suite>   Run specific CapsoTests suite(s) (repeatable; implies --app)."
      echo "  --skip <Suite>   Skip specific CapsoTests suite(s) (repeatable; implies --app)."
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

echo "==> Running deterministic guardrails"
python3 .github/scripts/check_guardrails.py

if [[ "$RUN_PACKAGES" -eq 1 ]]; then
  echo "==> Running Swift package tests"
  for pkg in Packages/*/; do
    [[ -f "$pkg/Package.swift" ]] || continue
    name="$(basename "$pkg")"
    echo "--> swift test: $name"
    swift test --package-path "$pkg"
  done
fi

if [[ "$RUN_APP_TESTS" -eq 1 ]]; then
  export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
  if command -v xcodegen >/dev/null 2>&1; then
    echo "==> Regenerating Xcode project"
    xcodegen generate --use-cache
  elif [[ ! -d Capso.xcodeproj ]]; then
    echo "Error: Capso.xcodeproj is missing and xcodegen is not installed." >&2
    exit 1
  fi
  XCODEBUILD_FILTER_ARGS=()
  if [[ ${#ONLY_SUITES[@]} -gt 0 ]]; then
    for suite in "${ONLY_SUITES[@]}"; do
      XCODEBUILD_FILTER_ARGS+=("-only-testing:$suite")
    done
  fi
  if [[ ${#SKIP_SUITES[@]} -gt 0 ]]; then
    for suite in "${SKIP_SUITES[@]}"; do
      XCODEBUILD_FILTER_ARGS+=("-skip-testing:$suite")
    done
  fi
  echo "==> Running CapsoTests"
  xcodebuild test \
    -project Capso.xcodeproj \
    -scheme Capso \
    -destination 'platform=macOS' \
    CODE_SIGN_IDENTITY="-" \
    CODE_SIGNING_REQUIRED=NO \
    DEVELOPMENT_TEAM="" \
    "${XCODEBUILD_FILTER_ARGS[@]}"
fi
