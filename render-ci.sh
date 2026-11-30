#!/usr/bin/env bash
# Linux/CI native render and merge for wolo.codes.
# Mirrors project/render-native.ps1 + project/PublishRunner.ps1 without Windows/Docker.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WEBSITE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MODE="prod"
OUTPUT_DIR=""
SKIP_BUILD_INCREMENT=0
SKIP_WORDLIST_SYNC=0
SKIP_APACHE_PROBE=0
SKIP_SCRIPT_VERSIONING=0
BUILD_NUMBER=""
HOST_HEADER="wolo.local"
SITE_ORIGIN="http://127.0.0.1:8084"
APP_ORIGIN="http://127.0.0.1:8085"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --website-root) WEBSITE_ROOT="$(cd "$2" && pwd)"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --build-number) BUILD_NUMBER="$2"; shift 2 ;;
    --skip-build-increment) SKIP_BUILD_INCREMENT=1; shift ;;
    --skip-wordlist-sync) SKIP_WORDLIST_SYNC=1; shift ;;
    --skip-apache-probe) SKIP_APACHE_PROBE=1; shift ;;
    --skip-script-versioning) SKIP_SCRIPT_VERSIONING=1; shift ;;
    --host-header) HOST_HEADER="$2"; shift 2 ;;
    --site-origin) SITE_ORIGIN="$2"; shift 2 ;;
    --app-origin) APP_ORIGIN="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [[ "$MODE" != "prod" && "$MODE" != "dev" ]]; then
  echo "Invalid --mode '$MODE': expected 'prod' or 'dev'." >&2
  exit 1
fi

if [[ -z "$OUTPUT_DIR" ]]; then
  if [[ "$MODE" == "dev" ]]; then
    OUTPUT_DIR="$WEBSITE_ROOT/project/build-dev"
  else
    OUTPUT_DIR="$WEBSITE_ROOT/project/build"
  fi
fi

APP_PROJECT="$WEBSITE_ROOT/app/project"
SITE_PROJECT="$WEBSITE_ROOT/site/project"
PROD_BUILD="$WEBSITE_ROOT/project/build"
TIGGU_BUILD="$WEBSITE_ROOT/tiggu/build.sh"
BUILD_INTERIM="$OUTPUT_DIR/interim"
BUILD_PUBLIC="$OUTPUT_DIR/public"

mkdir -p "$BUILD_INTERIM" "$BUILD_PUBLIC"

check_framework_css_base() {
  local project_path="$1"
  local css_base="$project_path/Root/Framework/CSS/Base"
  if [[ ! -d "$css_base" ]]; then
    echo "Native bake gate: Cutie Framework CSS is missing: $css_base" >&2
    exit 1
  fi
  if ! find "$css_base" -maxdepth 1 -type f -name '*.css' | grep -q .; then
    echo "Native bake gate: Cutie Framework CSS/Base has no .css files: $css_base" >&2
    exit 1
  fi
}

probe_apache_origin() {
  local origin="${1%/}"
  local probe_path="$2"
  local url="${origin}${probe_path}"
  local status
  status="$(curl -sI -H "Host: $HOST_HEADER" "$url" | head -n 1 | tr -d '\r')"
  if [[ ! "$status" =~ ^HTTP/[0-9.]+\ 200 ]]; then
    echo "Apache probe failed for $url (Host: $HOST_HEADER): $status" >&2
    exit 1
  fi
}

ensure_url_dirs() {
  local project_path="$1"
  local interim="$project_path/interim"
  mkdir -p "$interim"
  python3 - "$project_path" "$interim" <<'PY'
import glob, os, sys
project_path, interim = sys.argv[1], sys.argv[2]
candidates = []
for pat in ("Config/URL.tsv", "Config/Url.tsv", "config/URL.tsv", "Config/URL_*.tsv", "Config/Url_*.tsv"):
    candidates.extend(glob.glob(os.path.join(project_path, pat)))
seen = set()
for tsv in candidates:
    real = os.path.realpath(tsv)
    if real in seen or not os.path.isfile(real):
        continue
    seen.add(real)
    with open(real, "r", encoding="utf-8", errors="replace") as fh:
        for i, line in enumerate(fh):
            if i == 0:
                continue
            line = line.rstrip("\r\n")
            if not line or line.startswith("#"):
                continue
            cols = line.split("\t")
            if len(cols) < 2:
                continue
            p, name = cols[0].strip(), cols[1].strip()
            ext = cols[2].strip() if len(cols) >= 3 else ""
            if not name:
                continue
            rel = (p.rstrip("/") + "/" + name).replace("\\", "/") if p else name
            if ext:
                rel = f"{rel}.{ext}"
            parent = os.path.dirname(os.path.join(interim, rel))
            if parent:
                os.makedirs(parent, exist_ok=True)
PY
}

verify_sri() {
  local verify_script="$PROD_BUILD/scripts/verify-sri.mjs"
  if [[ ! -f "$verify_script" ]]; then
    echo "Missing SRI script: $verify_script" >&2
    exit 1
  fi
  node "$verify_script" "$@"
}

verify_public_clean() {
  local public_dir="$1"
  local assets_script="$PROD_BUILD/scripts/verify-hosting-assets.mjs"
  local guard_script="$PROD_BUILD/scripts/baked-html-guard.mjs"
  if [[ ! -d "$public_dir" ]]; then
    echo "Missing Tiggu public output: $public_dir" >&2
    exit 1
  fi
  node --input-type=module - "$guard_script" "$public_dir" <<'JS'
import { pathToFileURL } from 'node:url';
const [guardPath, publicDir] = process.argv.slice(2);
const { verifyPublicHtmlBundle, formatPoisonFindings } = await import(pathToFileURL(guardPath).href);
const res = verifyPublicHtmlBundle(publicDir);
if (!res.ok) {
  console.error('Native bake gate: PHP error leakage detected in public HTML:');
  for (const line of formatPoisonFindings(res.failures)) console.error('  ' + line);
  process.exit(1);
}
console.log(`ok html guard (${res.files.length} files clean in ${publicDir})`);
JS
  if [[ -f "$assets_script" && "$public_dir" == "$BUILD_PUBLIC" ]]; then
    node "$assets_script" --dir "$public_dir"
  fi
}

run_tiggu_bake() {
  local kind="$1"
  local project_path="$2"
  local origin="$3"
  local probe_path="$4"

  echo "=== Native Tiggu: $kind ($MODE) ==="
  check_framework_css_base "$project_path"
  if [[ "$SKIP_APACHE_PROBE" -eq 0 ]]; then
    probe_apache_origin "$origin" "$probe_path"
  fi
  if [[ "$kind" == "site" ]]; then
    verify_sri \
      --sentry-config "$project_path/Root/Config/Vars.tsv" \
      --sentry-src "$project_path/Root/Framework/JS/Fragment/Sentry_version.php"
  fi

  ensure_url_dirs "$project_path"

  (
    cd "$WEBSITE_ROOT"
    export TIGGU_ORIGIN="$origin"
    export TIGGU_HOST_HEADER="$HOST_HEADER"
    export TIGGU_MODE="$MODE"
    export TIGGU_NATIVE_PYTHON="${TIGGU_NATIVE_PYTHON:-python3}"
    if [[ "$SKIP_SCRIPT_VERSIONING" -eq 1 ]]; then
      export TIGGU_SKIP_SCRIPT_VERSIONING=1
    fi
    "$TIGGU_BUILD" "$project_path" "$MODE"
  )

  verify_public_clean "$project_path/public"
  verify_sri --dir "$project_path/public"
}

if [[ "$MODE" == "prod" ]]; then
  vars_path="$APP_PROJECT/Root/Config/Vars.tsv"
  if [[ -n "$BUILD_NUMBER" ]]; then
    echo "=== Set app build number to $BUILD_NUMBER ==="
    python3 - "$vars_path" "$BUILD_NUMBER" <<'PY'
import sys
path, num = sys.argv[1], sys.argv[2]
with open(path, 'r', encoding='utf-8') as f:
    text = f.read()
nl = '\r\n' if '\r\n' in text else '\n'
lines = text.splitlines()
found = False
for i, line in enumerate(lines):
    if line.startswith('build\t'):
        lines[i] = f'build\t{num}'
        found = True
        break
if not found:
    lines.append(f'build\t{num}')
with open(path, 'w', encoding='utf-8') as f:
    f.write(nl.join(lines) + nl)
PY
  elif [[ "$SKIP_BUILD_INCREMENT" -eq 0 ]]; then
    echo "=== Increment app build number ==="
    node "$APP_PROJECT/scripts/increment-build-number.js" "$vars_path"
  fi
fi

if [[ "$SKIP_WORDLIST_SYNC" -eq 0 && -f "$APP_PROJECT/scripts/sync-wordlist.js" ]]; then
  echo "=== Synchronize wordlist from wordlist.wcodes.org ==="
  if ! node "$APP_PROJECT/scripts/sync-wordlist.js"; then
    echo "WARNING: Could not fetch wordlist from wordlist.wcodes.org; using existing WordList.json." >&2
  fi
fi

run_tiggu_bake app "$APP_PROJECT" "$APP_ORIGIN" "/"
run_tiggu_bake site "$SITE_PROJECT" "$SITE_ORIGIN" "/about"

echo "=== Merge into $OUTPUT_DIR (site then app) ==="
rsync -a --exclude='.git' "$SITE_PROJECT/interim/" "$BUILD_INTERIM/"
rsync -a --exclude='.git' "$SITE_PROJECT/public/" "$BUILD_PUBLIC/"
rsync -a --exclude='.git' "$APP_PROJECT/interim/" "$BUILD_INTERIM/"
rsync -a --exclude='.git' "$APP_PROJECT/public/" "$BUILD_PUBLIC/"

if [[ "$OUTPUT_DIR" != "$PROD_BUILD" ]]; then
  if [[ -f "$PROD_BUILD/firebase.json" ]]; then
    cp -f "$PROD_BUILD/firebase.json" "$OUTPUT_DIR/firebase.json"
  fi
  if [[ -d "$PROD_BUILD/scripts" ]]; then
    mkdir -p "$OUTPUT_DIR/scripts"
    rsync -a "$PROD_BUILD/scripts/" "$OUTPUT_DIR/scripts/"
  fi
fi

echo "=== Generate offline manifest from the final merged bundle ==="
node "$APP_PROJECT/scripts/generate-precache-manifest.js" \
  --public-dir "$BUILD_PUBLIC" \
  --output "$BUILD_PUBLIC/precache-manifest.json"

echo "=== Final bundle gates ==="
verify_public_clean "$BUILD_PUBLIC"
verify_sri --dir "$BUILD_PUBLIC"

echo "CI render complete ($MODE). Output: $BUILD_PUBLIC"
