#!/bin/sh
# AA4C CLI Official Installer (macOS Apple Silicon & x86_64 GNU/Linux)
# - Pure POSIX sh + standard system tools (curl, tar, ssh-keygen, shasum/sha256sum, awk)
# - Zero Python / Node / jq / GPG dependencies
# - Verifies OpenSSH Ed25519 signed manifest + expiry + archive & binary SHA-256
# - Supports multi-origin fallback (https://dl.aa4c.com -> GitHub Releases), HTTP 206 resume,
#   offline archive extraction (--offline), dry-run preflight, JSON output, and safe rollback.
# - Never starts a daemon, edits shell profiles, modifies MCP configs, or creates an identity DB.

set -eu

# Trusted AA4C release signing key (must stay byte-identical with keys/release-signing.pub)
DEFAULT_ALLOWED_SIGNERS='release@aa4c.com namespaces="aa4c-release-manifest,aa4c-release-channel,aa4c-installer" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBTI4E79QGnzY9dYdzMKwwJVRtQh2wZJwONZPDvKTbAy'
SIGNER_IDENTITY="release@aa4c.com"
MANIFEST_NAMESPACE="aa4c-release-manifest"
CHANNEL_NAMESPACE="aa4c-release-channel"
DEFAULT_CDN_ORIGIN="https://dl.aa4c.com"
DEFAULT_GITHUB_REPO="AA4C-ORG/AA4C"

# Exit codes (kept identical with install.ps1)
EXIT_OK=0
EXIT_USAGE=2
EXIT_MISSING_TOOL=10
EXIT_NETWORK=11
EXIT_UNSUPPORTED_PLATFORM=12
EXIT_CONFLICT=14
EXIT_SIGNATURE=21
EXIT_CHECKSUM=22
EXIT_EXPIRED=23
EXIT_MANIFEST_INVALID=24
EXIT_VERIFY_FAILED=25
EXIT_IO_ERROR=26

# Defaults
CHANNEL="preview"
PIN_VERSION=""
SOURCE_MODE="auto"
MIRROR_BASES=""
DEST_DIR=""
OFFLINE_ARCHIVE=""
MANIFEST_FILE=""
MANIFEST_SIG_FILE=""
EXPECTED_SHA256=""
ALLOWED_SIGNERS_FILE=""
UPGRADE=0
DRY_RUN=0
JSON_OUT=0
ALLOW_EXPIRED=0
SKIP_EXEC_VERIFY=0

# Runtime state for structured reporting & cleanup
WORK_DIR=""
ROLLBACK_BACKUP=""
FINAL_DEST=""
TARGET=""
RESOLVED_VERSION=""
RESOLVED_CHANNEL=""
SELECTED_SOURCE=""
ARCHIVE_SHA=""
BINARY_SHA=""
VERIFIED_SIG=0
ALREADY_INSTALLED=0

cleanup() {
  if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR" 2>/dev/null || true
  fi
}
trap cleanup EXIT HUP INT TERM

log() {
  printf '[aa4c-install] %s\n' "$*" >&2
}

json_escape() {
  printf '%s' "$1" | awk '
    BEGIN { ORS = "" }
    {
      gsub(/\\/, "\\\\")
      gsub(/"/, "\\\"")
      gsub(/\t/, "\\t")
      gsub(/\r/, "\\r")
      if (NR > 1) printf "\\n"
      printf "%s", $0
    }
  '
}

redact_url() {
  # Strip query string and embedded userinfo before logging
  printf '%s' "$1" | sed -E 's#^(https?://)[^/@]+@#\1***@#; s#\?.*$##'
}

emit_result() {
  ec="$1"
  status="$2"
  code="$3"
  msg="$4"
  if [ "$JSON_OUT" -eq 1 ]; then
    sig_bool="false"
    [ "$VERIFIED_SIG" -eq 1 ] && sig_bool="true"
    already_bool="false"
    [ "$ALREADY_INSTALLED" -eq 1 ] && already_bool="true"
    dry_bool="false"
    [ "$DRY_RUN" -eq 1 ] && dry_bool="true"
    printf '{"status":"%s","code":"%s","exit_code":%s,"message":"%s","version":"%s","channel":"%s","target":"%s","source":"%s","install_path":"%s","archive_sha256":"%s","binary_sha256":"%s","verified_signature":%s,"already_installed":%s,"dry_run":%s}\n' \
      "$(json_escape "$status")" \
      "$(json_escape "$code")" \
      "$ec" \
      "$(json_escape "$msg")" \
      "$(json_escape "$RESOLVED_VERSION")" \
      "$(json_escape "$RESOLVED_CHANNEL")" \
      "$(json_escape "$TARGET")" \
      "$(json_escape "$SELECTED_SOURCE")" \
      "$(json_escape "$FINAL_DEST")" \
      "$(json_escape "$ARCHIVE_SHA")" \
      "$(json_escape "$BINARY_SHA")" \
      "$sig_bool" \
      "$already_bool" \
      "$dry_bool"
  else
    if [ "$ec" -eq 0 ]; then
      printf '%s\n' "$msg"
    else
      printf 'ERROR [%s]: %s\n' "$code" "$msg" >&2
    fi
  fi
  exit "$ec"
}

usage() {
  cat <<'EOF'
AA4C CLI Installer (macOS Apple Silicon & x86_64 GNU/Linux)

Usage:
  sh install.sh [options]

Options:
  --channel <preview|stable>   Release channel (default: preview)
  --version <vX.Y.Z>           Pin an exact release tag instead of channel pointer
  --source <auto|dl|github>    Download origin preference (default: auto: dl.aa4c.com -> github)
  --mirror <base_url>          Use a custom mirror base URL (https:// or loopback http://)
  --dest <dir>                 Install directory (default: $HOME/.local/bin)
  --offline <archive>          Install CLI from a verified local .tar.gz archive (CLI or bundle)
  --manifest <file>            Local manifest.json (for offline verification)
  --manifest-sig <file>        Local manifest.json.sig (for offline signature verification)
  --sha256 <64-hex>            Expected SHA-256 of offline archive (when manifest is unavailable)
  --allowed-signers <file>     Override OpenSSH allowed_signers file (for self-hosted tests)
  --upgrade                    Allow atomic upgrade with automatic rollback if aa4c already exists
  --dry-run                    Preflight only (detect platform, verify manifest, check conflicts)
  --json                       Emit a single JSON result on stdout; logs go to stderr
  --allow-expired              Allow expired manifest metadata (offline archival use only)
  --skip-exec-verify           Skip executing staged binary for version/commands verification
  -h, --help                   Show this help text

Exit codes:
  0  ok / already installed (matching hash) / dry-run ok
  2  usage error
  10 missing required system tool
  11 network / timeout / origin unreachable
  12 unsupported OS, CPU architecture, or C library ABI (e.g. Alpine/musl)
  14 existing conflicting aa4c found (re-run with --upgrade to replace safely)
  21 OpenSSH signature verification failed
  22 SHA-256 checksum mismatch
  23 signed manifest or channel pointer expired
  24 manifest invalid or missing target
  25 zero-side-effect binary self-check failed
  26 local filesystem / extraction I/O error
EOF
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --channel)
        [ "$#" -ge 2 ] || emit_result "$EXIT_USAGE" "error" "usage_error" "--channel requires a value"
        CHANNEL="$2"; shift 2 ;;
      --version)
        [ "$#" -ge 2 ] || emit_result "$EXIT_USAGE" "error" "usage_error" "--version requires a value"
        PIN_VERSION="$2"; shift 2 ;;
      --source)
        [ "$#" -ge 2 ] || emit_result "$EXIT_USAGE" "error" "usage_error" "--source requires a value"
        SOURCE_MODE="$2"; shift 2 ;;
      --mirror)
        [ "$#" -ge 2 ] || emit_result "$EXIT_USAGE" "error" "usage_error" "--mirror requires a value"
        m_val="${2%/}"
        case "$m_val" in
          https://*|http://127.0.0.1:*|http://localhost:*|http://\[::1\]:*) ;;
          *) emit_result "$EXIT_USAGE" "error" "usage_error" "--mirror must use https:// (or loopback http:// for local testing)" ;;
        esac
        if [ -n "$MIRROR_BASES" ]; then
          MIRROR_BASES="$MIRROR_BASES $m_val"
        else
          MIRROR_BASES="$m_val"
        fi
        shift 2 ;;
      --dest)
        [ "$#" -ge 2 ] || emit_result "$EXIT_USAGE" "error" "usage_error" "--dest requires a value"
        DEST_DIR="$2"; shift 2 ;;
      --offline)
        [ "$#" -ge 2 ] || emit_result "$EXIT_USAGE" "error" "usage_error" "--offline requires an archive path"
        OFFLINE_ARCHIVE="$2"; shift 2 ;;
      --manifest)
        [ "$#" -ge 2 ] || emit_result "$EXIT_USAGE" "error" "usage_error" "--manifest requires a file path"
        MANIFEST_FILE="$2"; shift 2 ;;
      --manifest-sig)
        [ "$#" -ge 2 ] || emit_result "$EXIT_USAGE" "error" "usage_error" "--manifest-sig requires a file path"
        MANIFEST_SIG_FILE="$2"; shift 2 ;;
      --sha256)
        [ "$#" -ge 2 ] || emit_result "$EXIT_USAGE" "error" "usage_error" "--sha256 requires a 64-hex digest"
        EXPECTED_SHA256="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"; shift 2 ;;
      --allowed-signers)
        [ "$#" -ge 2 ] || emit_result "$EXIT_USAGE" "error" "usage_error" "--allowed-signers requires a file path"
        ALLOWED_SIGNERS_FILE="$2"; shift 2 ;;
      --upgrade) UPGRADE=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      --json) JSON_OUT=1; shift ;;
      --allow-expired) ALLOW_EXPIRED=1; shift ;;
      --skip-exec-verify) SKIP_EXEC_VERIFY=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) emit_result "$EXIT_USAGE" "error" "usage_error" "Unknown option: $1" ;;
    esac
  done

  case "$CHANNEL" in
    preview|stable) ;;
    *) emit_result "$EXIT_USAGE" "error" "usage_error" "Unsupported --channel: $CHANNEL (expected preview or stable)" ;;
  esac
  case "$SOURCE_MODE" in
    auto|dl|github) ;;
    *) emit_result "$EXIT_USAGE" "error" "usage_error" "Unsupported --source: $SOURCE_MODE (expected auto, dl, or github)" ;;
  esac
  if [ -n "$PIN_VERSION" ]; then
    case "$PIN_VERSION" in
      v[0-9]*.[0-9]*.[0-9]*) ;;
      *) emit_result "$EXIT_USAGE" "error" "usage_error" "Invalid --version format: $PIN_VERSION (expected e.g. v0.0.8)" ;;
    esac
  fi
  if [ -n "$EXPECTED_SHA256" ]; then
    if ! printf '%s\n' "$EXPECTED_SHA256" | grep -Eq '^[0-9a-f]{64}$'; then
      emit_result "$EXIT_USAGE" "error" "usage_error" "Invalid --sha256 digest (must be 64 lowercase hex characters)"
    fi
  fi
  if [ -z "$DEST_DIR" ]; then
    if [ -z "${HOME:-}" ]; then
      emit_result "$EXIT_USAGE" "error" "usage_error" "HOME is unset; pass --dest explicitly"
    fi
    DEST_DIR="$HOME/.local/bin"
  fi
  FINAL_DEST="$DEST_DIR/aa4c"
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    emit_result "$EXIT_MISSING_TOOL" "error" "missing_tool" "Required system tool not found in PATH: $1"
  fi
}

sha256_of_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  else
    emit_result "$EXIT_MISSING_TOOL" "error" "missing_tool" "Neither sha256sum nor shasum is available"
  fi
}

file_size_bytes() {
  wc -c < "$1" | tr -d '[:space:]'
}

detect_platform() {
  if [ "${AA4C_TEST_PLATFORM_OVERRIDE:-0}" = "1" ]; then
    os_name="${AA4C_TEST_OS:-$(uname -s)}"
    arch_name="${AA4C_TEST_ARCH:-$(uname -m)}"
    test_abi="${AA4C_TEST_ABI:-}"
  else
    os_name="$(uname -s)"
    arch_name="$(uname -m)"
    test_abi=""
  fi

  case "${os_name}-${arch_name}" in
    Darwin-arm64)
      TARGET="aarch64-apple-darwin"
      ;;
    Linux-x86_64)
      if [ -n "$test_abi" ]; then
        if [ "$test_abi" != "gnu" ]; then
          emit_result "$EXIT_UNSUPPORTED_PLATFORM" "error" "unsupported_platform" \
            "Prebuilt Linux packages require glibc (GNU); detected ABI '$test_abi' (musl/Alpine is unsupported)"
        fi
      else
        if [ -f /etc/alpine-release ]; then
          emit_result "$EXIT_UNSUPPORTED_PLATFORM" "error" "unsupported_platform" \
            "Alpine/musl Linux is not supported by x86_64-unknown-linux-gnu prebuilt binaries"
        fi
        if command -v ldd >/dev/null 2>&1; then
          ldd_out="$(ldd --version 2>&1 || true)"
          if printf '%s' "$ldd_out" | grep -qi 'musl'; then
            emit_result "$EXIT_UNSUPPORTED_PLATFORM" "error" "unsupported_platform" \
              "musl libc detected; x86_64-unknown-linux-gnu prebuilt binaries require GNU glibc"
          fi
        fi
      fi
      TARGET="x86_64-unknown-linux-gnu"
      ;;
    *)
      emit_result "$EXIT_UNSUPPORTED_PLATFORM" "error" "unsupported_platform" \
        "Unsupported platform ${os_name}/${arch_name}; supported Unix targets: Darwin/arm64 (aarch64-apple-darwin), Linux/x86_64 GNU (x86_64-unknown-linux-gnu)"
      ;;
  esac
}

# Pure POSIX awk extractors for deterministic JSON generated by build_manifest.py
json_top_str() {
  file="$1"
  key="$2"
  awk -v k="\"$key\"" '
    BEGIN { depth = 0 }
    {
      line = $0
      if (depth == 1) {
        pat = "^[[:space:]]*" k "[[:space:]]*:[[:space:]]*\"([^\"]*)\""
        if (match(line, pat)) {
          val = substr(line, RSTART, RLENGTH)
          sub("^[[:space:]]*" k "[[:space:]]*:[[:space:]]*\"", "", val)
          sub("\"$", "", val)
          print val
          exit 0
        }
      }
      n1 = gsub(/\{/, "{", line)
      n2 = gsub(/\}/, "}", line)
      depth += n1 - n2
    }
  ' "$file"
}

json_top_int() {
  file="$1"
  key="$2"
  awk -v k="\"$key\"" '
    BEGIN { depth = 0 }
    {
      line = $0
      if (depth == 1) {
        pat = "^[[:space:]]*" k "[[:space:]]*:[[:space:]]*[0-9]+"
        if (match(line, pat)) {
          val = substr(line, RSTART, RLENGTH)
          sub("^[[:space:]]*" k "[[:space:]]*:[[:space:]]*", "", val)
          print val
          exit 0
        }
      }
      n1 = gsub(/\{/, "{", line)
      n2 = gsub(/\}/, "}", line)
      depth += n1 - n2
    }
  ' "$file"
}

# Extract a field inside manifest.json -> targets[target==T] -> section ("cli" or "bundle")
manifest_target_field() {
  file="$1"
  want_target="$2"
  section="$3"
  field="$4"
  awk -v tgt="$want_target" -v sec="$section" -v fld="$field" '
    BEGIN {
      in_targets = 0
      depth = 0
      in_want_target = 0
      target_depth = 0
      in_section = 0
      sec_depth = 0
    }
    {
      line = $0
      if (!in_targets && line ~ /"targets"[[:space:]]*:[[:space:]]*\[/) {
        in_targets = 1
      }
      if (in_targets) {
        if (!in_want_target && line ~ ("\"target\"[[:space:]]*:[[:space:]]*\"" tgt "\"")) {
          in_want_target = 1
          target_depth = depth
        }
        if (in_want_target && !in_section && line ~ ("\"" sec "\"[[:space:]]*:[[:space:]]*\\{")) {
          in_section = 1
          sec_depth = depth + 1
        }
        if (in_section && depth == sec_depth) {
          pat_s = "^[[:space:]]*\"" fld "\"[[:space:]]*:[[:space:]]*\"([^\"]*)\""
          pat_n = "^[[:space:]]*\"" fld "\"[[:space:]]*:[[:space:]]*[0-9]+"
          if (match(line, pat_s)) {
            val = substr(line, RSTART, RLENGTH)
            sub("^[[:space:]]*\"" fld "\"[[:space:]]*:[[:space:]]*\"", "", val)
            sub("\"$", "", val)
            print val
            exit 0
          } else if (match(line, pat_n)) {
            val = substr(line, RSTART, RLENGTH)
            sub("^[[:space:]]*\"" fld "\"[[:space:]]*:[[:space:]]*", "", val)
            print val
            exit 0
          }
        }
      }
      n1 = gsub(/\{/, "{", line)
      n2 = gsub(/\}/, "}", line)
      depth += n1 - n2
      if (in_section && depth < sec_depth) {
        in_section = 0
      }
      if (in_want_target && depth < target_depth) {
        in_want_target = 0
      }
    }
  ' "$file"
}

verify_signature() {
  data_file="$1"
  sig_file="$2"
  namespace="$3"
  label="$4"
  if [ ! -s "$data_file" ] || [ ! -s "$sig_file" ]; then
    emit_result "$EXIT_SIGNATURE" "error" "signature_invalid" "Missing data or signature file for $label"
  fi
  if ! ssh-keygen -Y verify \
      -f "$SIGNERS_PATH" \
      -I "$SIGNER_IDENTITY" \
      -n "$namespace" \
      -s "$sig_file" < "$data_file" >/dev/null 2>&1; then
    emit_result "$EXIT_SIGNATURE" "error" "signature_invalid" \
      "OpenSSH Ed25519 signature verification failed for $label (namespace=$namespace)"
  fi
}

check_not_expired() {
  exp_epoch="$1"
  label="$2"
  if [ -z "$exp_epoch" ]; then
    emit_result "$EXIT_MANIFEST_INVALID" "error" "manifest_invalid" "$label is missing expires_epoch"
  fi
  if [ "$ALLOW_EXPIRED" -eq 1 ]; then
    log "Skipping expiry check for $label (--allow-expired)"
    return 0
  fi
  now_epoch="$(date -u +%s)"
  if [ "$now_epoch" -gt "$exp_epoch" ]; then
    emit_result "$EXIT_EXPIRED" "error" "manifest_expired" \
      "$label expired (expires_epoch=$exp_epoch, now=$now_epoch); refusing stale metadata"
  fi
}

curl_proto_args() {
  url="$1"
  case "$url" in
    http://127.0.0.1:*|http://localhost:*|http://\[::1\]:*)
      printf '%s' "http,https"
      ;;
    *)
      printf '%s' "=https"
      ;;
  esac
}

# Fetch small metadata file (no resume needed, bounded retries)
fetch_small() {
  url="$1"
  out="$2"
  protos="$(curl_proto_args "$url")"
  attempt=1
  while [ "$attempt" -le 3 ]; do
    rm -f "$out.tmp"
    if curl --proto "$protos" --proto-redir "$protos" \
        -fsSL --connect-timeout 10 --max-time 30 \
        -o "$out.tmp" "$url" 2>/dev/null; then
      mv "$out.tmp" "$out"
      return 0
    fi
    rm -f "$out.tmp"
    attempt=$((attempt + 1))
    [ "$attempt" -le 3 ] && sleep 1
  done
  return 1
}

# Extract last origin HTTP status code (handles 302 -> 200/206 redirects cleanly
# and ignores HTTP proxy CONNECT tunnel headers like "HTTP/1.1 200 Connection established")
last_http_status() {
  awk '
    tolower($0) ~ /^http\/[0-9.]+[[:space:]]+200[[:space:]]+connection[[:space:]]+established/ { next }
    /^HTTP\// { code = $2 }
    END { print code }
  ' "$1" | tr -d '\r'
}

# Extract Content-Range from the final origin HTTP response header block
last_content_range() {
  awk '
    tolower($0) ~ /^http\/[0-9.]+[[:space:]]+200[[:space:]]+connection[[:space:]]+established/ { next }
    /^HTTP\// { cr = "" }
    tolower($0) ~ /^content-range:/ {
      val = $0
      sub(/^[^:]*:[[:space:]]*/, "", val)
      gsub(/\r$/, "", val)
      cr = val
    }
    END { print cr }
  ' "$1"
}

# Download large archive with strict HTTP 206 Range resume, Content-Range verification,
# 200 full-rewrite safety, and bounded retries on a single origin URL.
download_with_resume_one_origin() {
  url="$1"
  part_file="$2"
  expected_size="$3"
  protos="$(curl_proto_args "$url")"
  hdr_file="$WORK_DIR/dl.headers"
  chunk_file="$WORK_DIR/dl.chunk"
  attempt=1
  max_attempts=4

  while [ "$attempt" -le "$max_attempts" ]; do
    offset=0
    if [ -f "$part_file" ]; then
      offset="$(file_size_bytes "$part_file")"
    fi
    if [ "$offset" -gt "$expected_size" ]; then
      log "Partial file exceeded expected size ($offset > $expected_size); restarting clean"
      rm -f "$part_file"
      offset=0
    elif [ "$offset" -eq "$expected_size" ] && [ "$expected_size" -gt 0 ]; then
      return 0
    fi

    rm -f "$hdr_file" "$chunk_file"
    curl_rc=0
    if [ "$offset" -gt 0 ]; then
      log "Resuming $(redact_url "$url") from byte $offset/$expected_size (attempt $attempt/$max_attempts)"
      curl --proto "$protos" --proto-redir "$protos" \
        -sSL --connect-timeout 10 --speed-time 20 --speed-limit 1024 --max-time 300 \
        -H "Range: bytes=${offset}-" \
        -D "$hdr_file" -o "$chunk_file" "$url" 2>/dev/null || curl_rc=$?
    else
      log "Downloading $(redact_url "$url") ($expected_size bytes, attempt $attempt/$max_attempts)"
      curl --proto "$protos" --proto-redir "$protos" \
        -sSL --connect-timeout 10 --speed-time 20 --speed-limit 1024 --max-time 300 \
        -D "$hdr_file" -o "$chunk_file" "$url" 2>/dev/null || curl_rc=$?
    fi

    status=""
    if [ -f "$hdr_file" ]; then
      status="$(last_http_status "$hdr_file")"
    fi

    if [ "$offset" -gt 0 ]; then
      if [ "$status" = "206" ] && [ -f "$chunk_file" ]; then
        cr="$(last_content_range "$hdr_file")"
        # Expected: "bytes <start>-<end>/<total>"
        cr_start="$(printf '%s' "$cr" | sed -nE 's/^bytes ([0-9]+)-([0-9]+)\/([0-9]+)$/\1/p')"
        cr_end="$(printf '%s' "$cr" | sed -nE 's/^bytes ([0-9]+)-([0-9]+)\/([0-9]+)$/\2/p')"
        cr_total="$(printf '%s' "$cr" | sed -nE 's/^bytes ([0-9]+)-([0-9]+)\/([0-9]+)$/\3/p')"
        chunk_len="$(file_size_bytes "$chunk_file")"
        if [ "$cr_start" = "$offset" ] && [ "$cr_total" = "$expected_size" ] && [ -n "$cr_end" ] && [ "$chunk_len" -gt 0 ]; then
          max_allowed=$((cr_end - cr_start + 1))
          if [ "$chunk_len" -le "$max_allowed" ]; then
            cat "$chunk_file" >> "$part_file"
            rm -f "$chunk_file"
            new_len="$(file_size_bytes "$part_file")"
            if [ "$curl_rc" -eq 0 ] && [ "$new_len" -eq "$expected_size" ]; then
              return 0
            fi
            log "Partial 206 progress: $new_len/$expected_size bytes (curl_rc=$curl_rc)"
          else
            log "Server sent more bytes than Content-Range advertised; discarding chunk"
            rm -f "$chunk_file"
          fi
        else
          log "Content-Range mismatch ('$cr' vs expected offset=$offset total=$expected_size); resetting partial file"
          rm -f "$chunk_file" "$part_file"
        fi
      elif [ "$status" = "200" ] && [ -f "$chunk_file" ]; then
        # Server ignored Range and returned full 200: NEVER append; overwrite from byte 0
        # Guard against 0-byte bodies so a dropped connection never wipes an existing resume prefix
        chunk_len="$(file_size_bytes "$chunk_file")"
        if [ "$chunk_len" -gt 0 ] && [ "$chunk_len" -le "$expected_size" ]; then
          log "Origin returned HTTP 200 instead of 206; rewriting from byte 0 (never appending)"
          mv "$chunk_file" "$part_file"
          new_len="$(file_size_bytes "$part_file")"
          if [ "$curl_rc" -eq 0 ] && [ "$new_len" -eq "$expected_size" ]; then
            return 0
          fi
        else
          log "Origin returned HTTP 200 with invalid body length ($chunk_len vs expected $expected_size); preserving partial file"
          rm -f "$chunk_file"
        fi
      elif [ "$status" = "416" ]; then
        log "Origin returned HTTP 416; resetting partial file"
        rm -f "$part_file" "$chunk_file"
      else
        log "Resume attempt failed (status=${status:-none}, curl_rc=$curl_rc)"
        rm -f "$chunk_file"
      fi
    else
      if [ "$status" = "200" ] && [ -f "$chunk_file" ]; then
        chunk_len="$(file_size_bytes "$chunk_file")"
        if [ "$chunk_len" -gt 0 ] && [ "$chunk_len" -le "$expected_size" ]; then
          mv "$chunk_file" "$part_file"
          if [ "$curl_rc" -eq 0 ] && [ "$chunk_len" -eq "$expected_size" ]; then
            return 0
          fi
          log "Interrupted at $chunk_len/$expected_size bytes (curl_rc=$curl_rc); keeping valid prefix for resume"
        else
          log "Unexpected response body length ($chunk_len vs expected $expected_size); discarding"
          rm -f "$chunk_file"
        fi
      else
        log "Download attempt failed (status=${status:-none}, curl_rc=$curl_rc)"
        rm -f "$chunk_file"
      fi
    fi

    attempt=$((attempt + 1))
    [ "$attempt" -le "$max_attempts" ] && sleep 1
  done

  return 1
}

check_existing_install() {
  expected_bin_sha="$1"
  existing_in_path=""
  if command -v aa4c >/dev/null 2>&1; then
    existing_in_path="$(command -v aa4c)"
  fi

  # Check target path first
  if [ -e "$FINAL_DEST" ] || [ -L "$FINAL_DEST" ]; then
    if [ -f "$FINAL_DEST" ] && [ -n "$expected_bin_sha" ]; then
      cur_sha="$(sha256_of_file "$FINAL_DEST")"
      if [ "$cur_sha" = "$expected_bin_sha" ]; then
        ALREADY_INSTALLED=1
        ARCHIVE_SHA="${ARCHIVE_SHA:-}"
        BINARY_SHA="$cur_sha"
        emit_result "$EXIT_OK" "ok" "already_installed" \
          "AA4C $RESOLVED_VERSION ($TARGET) is already installed and verified at $FINAL_DEST"
      fi
    fi
    if [ "$UPGRADE" -eq 0 ]; then
      emit_result "$EXIT_CONFLICT" "error" "already_installed_conflict" \
        "Existing aa4c found at $FINAL_DEST (different version or unverified); re-run with --upgrade to replace with automatic rollback"
    fi
  elif [ -n "$existing_in_path" ] && [ "$existing_in_path" != "$FINAL_DEST" ]; then
    if [ -f "$existing_in_path" ] && [ -n "$expected_bin_sha" ]; then
      cur_sha="$(sha256_of_file "$existing_in_path")"
      if [ "$cur_sha" = "$expected_bin_sha" ]; then
        ALREADY_INSTALLED=1
        FINAL_DEST="$existing_in_path"
        BINARY_SHA="$cur_sha"
        emit_result "$EXIT_OK" "ok" "already_installed" \
          "AA4C $RESOLVED_VERSION ($TARGET) is already installed and verified at $existing_in_path"
      fi
    fi
    if [ "$UPGRADE" -eq 0 ]; then
      emit_result "$EXIT_CONFLICT" "error" "already_installed_conflict" \
        "Another aa4c exists in PATH at $existing_in_path; inspect it first or pass --upgrade / --dest explicitly"
    fi
  fi
}

main() {
  parse_args "$@"
  require_cmd tar
  require_cmd awk
  require_cmd sed
  if [ -z "$OFFLINE_ARCHIVE" ]; then
    require_cmd curl
  fi
  if [ -z "$OFFLINE_ARCHIVE" ] || [ -n "$MANIFEST_FILE" ]; then
    require_cmd ssh-keygen
  fi

  detect_platform

  # Create staging dir on same filesystem as DEST_DIR (or /tmp during dry-run)
  if [ "$DRY_RUN" -eq 1 ]; then
    WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aa4c-install.XXXXXXXX")" || \
      emit_result "$EXIT_IO_ERROR" "error" "install_io_error" "Failed to create temporary working directory"
  else
    mkdir -p "$DEST_DIR" || \
      emit_result "$EXIT_IO_ERROR" "error" "install_io_error" "Failed to create install directory: $DEST_DIR"
    WORK_DIR="$(mktemp -d "$DEST_DIR/.aa4c-install.XXXXXXXX")" || \
      emit_result "$EXIT_IO_ERROR" "error" "install_io_error" "Failed to create same-filesystem staging directory in $DEST_DIR"
  fi

  # Prepare allowed_signers file
  if [ -n "$ALLOWED_SIGNERS_FILE" ]; then
    if [ ! -f "$ALLOWED_SIGNERS_FILE" ]; then
      emit_result "$EXIT_USAGE" "error" "usage_error" "--allowed-signers file not found: $ALLOWED_SIGNERS_FILE"
    fi
    SIGNERS_PATH="$ALLOWED_SIGNERS_FILE"
  else
    SIGNERS_PATH="$WORK_DIR/allowed_signers"
    printf '%s\n' "$DEFAULT_ALLOWED_SIGNERS" > "$SIGNERS_PATH"
  fi

  ARCHIVE_PATH=""
  EXTRACT_MEMBER=""
  EXPECTED_ARCHIVE_SHA=""
  EXPECTED_ARCHIVE_SIZE=""
  EXPECTED_BIN_SHA=""

  if [ -n "$OFFLINE_ARCHIVE" ]; then
    # ---------------- OFFLINE MODE ----------------
    if [ ! -f "$OFFLINE_ARCHIVE" ]; then
      emit_result "$EXIT_IO_ERROR" "error" "install_io_error" "Offline archive not found: $OFFLINE_ARCHIVE"
    fi
    SELECTED_SOURCE="offline"
    ARCHIVE_PATH="$OFFLINE_ARCHIVE"
    base_name="$(basename "$OFFLINE_ARCHIVE")"

    if [ -n "$MANIFEST_FILE" ]; then
      [ -n "$MANIFEST_SIG_FILE" ] || \
        emit_result "$EXIT_USAGE" "error" "usage_error" "--manifest requires --manifest-sig for cryptographic verification"
      verify_signature "$MANIFEST_FILE" "$MANIFEST_SIG_FILE" "$MANIFEST_NAMESPACE" "offline manifest.json"
      VERIFIED_SIG=1
      RESOLVED_VERSION="$(json_top_str "$MANIFEST_FILE" "tag")"
      RESOLVED_CHANNEL="$(json_top_str "$MANIFEST_FILE" "channel")"
      exp_epoch="$(json_top_int "$MANIFEST_FILE" "expires_epoch")"
      check_not_expired "$exp_epoch" "offline manifest.json"

      cli_name="$(manifest_target_field "$MANIFEST_FILE" "$TARGET" "cli" "name")"
      bundle_name="$(manifest_target_field "$MANIFEST_FILE" "$TARGET" "bundle" "name")"
      if [ "$base_name" = "$cli_name" ]; then
        EXPECTED_ARCHIVE_SIZE="$(manifest_target_field "$MANIFEST_FILE" "$TARGET" "cli" "size")"
        EXPECTED_ARCHIVE_SHA="$(manifest_target_field "$MANIFEST_FILE" "$TARGET" "cli" "sha256")"
        EXTRACT_MEMBER="$(manifest_target_field "$MANIFEST_FILE" "$TARGET" "cli" "binary_path")"
        EXPECTED_BIN_SHA="$(manifest_target_field "$MANIFEST_FILE" "$TARGET" "cli" "binary_sha256")"
      elif [ "$base_name" = "$bundle_name" ]; then
        EXPECTED_ARCHIVE_SIZE="$(manifest_target_field "$MANIFEST_FILE" "$TARGET" "bundle" "size")"
        EXPECTED_ARCHIVE_SHA="$(manifest_target_field "$MANIFEST_FILE" "$TARGET" "bundle" "sha256")"
        EXTRACT_MEMBER="$(manifest_target_field "$MANIFEST_FILE" "$TARGET" "bundle" "cli_path")"
        EXPECTED_BIN_SHA="$(manifest_target_field "$MANIFEST_FILE" "$TARGET" "bundle" "cli_sha256")"
      else
        emit_result "$EXIT_MANIFEST_INVALID" "error" "manifest_invalid" \
          "Offline archive '$base_name' does not match signed manifest for target $TARGET (expected $cli_name or $bundle_name)"
      fi
    elif [ -n "$EXPECTED_SHA256" ]; then
      # Verified by caller-supplied SHA-256 (e.g., v0.0.7 bundle or air-gapped transfer)
      EXPECTED_ARCHIVE_SHA="$EXPECTED_SHA256"
      stem="${base_name%.tar.gz}"
      case "$base_name" in
        aa4c-cli-v*-"$TARGET".tar.gz|aa4c-v*-"$TARGET".tar.gz)
          EXTRACT_MEMBER="${stem}/aa4c"
          RESOLVED_VERSION="$(printf '%s' "$base_name" | sed -nE 's/^aa4c(-cli)?-(v[^-]+)-.*/\2/p')"
          RESOLVED_CHANNEL="$CHANNEL"
          ;;
        *)
          emit_result "$EXIT_UNSUPPORTED_PLATFORM" "error" "unsupported_platform" \
            "Offline archive name '$base_name' does not match current target $TARGET"
          ;;
      esac
    else
      emit_result "$EXIT_USAGE" "error" "usage_error" \
        "--offline requires either (--manifest + --manifest-sig) or --sha256 <64-hex> for verification"
    fi

    check_existing_install "$EXPECTED_BIN_SHA"

    ARCHIVE_SHA="$(sha256_of_file "$ARCHIVE_PATH")"
    if [ "$ARCHIVE_SHA" != "$EXPECTED_ARCHIVE_SHA" ]; then
      emit_result "$EXIT_CHECKSUM" "error" "checksum_mismatch" \
        "Offline archive SHA-256 mismatch (got $ARCHIVE_SHA, expected $EXPECTED_ARCHIVE_SHA)"
    fi
    if [ -n "$EXPECTED_ARCHIVE_SIZE" ]; then
      actual_size="$(file_size_bytes "$ARCHIVE_PATH")"
      if [ "$actual_size" != "$EXPECTED_ARCHIVE_SIZE" ]; then
        emit_result "$EXIT_CHECKSUM" "error" "checksum_mismatch" \
          "Offline archive size mismatch (got $actual_size, expected $EXPECTED_ARCHIVE_SIZE)"
      fi
    fi
  else
    # ---------------- ONLINE MODE ----------------
    # Build ordered list of base origins
    ORIGINS=""
    if [ -n "$MIRROR_BASES" ]; then
      ORIGINS="$MIRROR_BASES"
    else
      case "$SOURCE_MODE" in
        auto)   ORIGINS="${DEFAULT_CDN_ORIGIN} https://github.com/${DEFAULT_GITHUB_REPO}" ;;
        dl)     ORIGINS="${DEFAULT_CDN_ORIGIN}" ;;
        github) ORIGINS="https://github.com/${DEFAULT_GITHUB_REPO}" ;;
      esac
    fi

    manifest_local="$WORK_DIR/manifest.json"
    manifest_sig_local="$WORK_DIR/manifest.json.sig"
    expected_manifest_sha=""

    if [ -z "$PIN_VERSION" ]; then
      # Resolve latest verified tag from signed channel pointer
      chan_local="$WORK_DIR/channel.json"
      chan_sig_local="$WORK_DIR/channel.json.sig"
      chan_ok=0
      for base in $ORIGINS; do
        case "$base" in
          https://github.com/*) continue ;;
        esac
        c_url="${base}/channels/${CHANNEL}.json"
        cs_url="${base}/channels/${CHANNEL}.json.sig"
        log "Fetching signed channel pointer from $(redact_url "$c_url")"
        if fetch_small "$c_url" "$chan_local" && fetch_small "$cs_url" "$chan_sig_local"; then
          chan_ok=1
          break
        fi
        log "Channel pointer unavailable at $(redact_url "$base")"
      done
      if [ "$chan_ok" -ne 1 ]; then
        emit_result "$EXIT_NETWORK" "error" "network_error" \
          "Unable to fetch channel pointer for '$CHANNEL'; pass --version vX.Y.Z to pin an exact tag via GitHub fallback or check connectivity"
      fi

      verify_signature "$chan_local" "$chan_sig_local" "$CHANNEL_NAMESPACE" "channels/${CHANNEL}.json"
      chan_name="$(json_top_str "$chan_local" "channel")"
      if [ "$chan_name" != "$CHANNEL" ]; then
        emit_result "$EXIT_MANIFEST_INVALID" "error" "manifest_invalid" \
          "Channel pointer mismatch: requested '$CHANNEL', signed pointer says '$chan_name'"
      fi
      chan_exp="$(json_top_int "$chan_local" "expires_epoch")"
      check_not_expired "$chan_exp" "channels/${CHANNEL}.json"
      PIN_VERSION="$(json_top_str "$chan_local" "tag")"
      expected_manifest_sha="$(json_top_str "$chan_local" "manifest_sha256")"
      if [ -z "$PIN_VERSION" ]; then
        emit_result "$EXIT_MANIFEST_INVALID" "error" "manifest_invalid" "Signed channel pointer is missing tag"
      fi
    fi

    # Fetch signed manifest.json + manifest.json.sig with multi-origin fallback
    manifest_ok=0
    for base in $ORIGINS; do
      case "$base" in
        https://github.com/*)
          m_url="${base}/releases/download/${PIN_VERSION}/manifest.json"
          ms_url="${base}/releases/download/${PIN_VERSION}/manifest.json.sig"
          ;;
        *)
          m_url="${base}/releases/${PIN_VERSION}/manifest.json"
          ms_url="${base}/releases/${PIN_VERSION}/manifest.json.sig"
          ;;
      esac
      log "Fetching signed release manifest from $(redact_url "$m_url")"
      if fetch_small "$m_url" "$manifest_local" && fetch_small "$ms_url" "$manifest_sig_local"; then
        manifest_ok=1
        break
      fi
      log "Manifest unavailable at $(redact_url "$base"), trying next origin"
    done
    if [ "$manifest_ok" -ne 1 ]; then
      emit_result "$EXIT_NETWORK" "error" "network_error" \
        "Failed to fetch manifest.json and manifest.json.sig for $PIN_VERSION from all configured origins"
    fi

    verify_signature "$manifest_local" "$manifest_sig_local" "$MANIFEST_NAMESPACE" "releases/${PIN_VERSION}/manifest.json"
    VERIFIED_SIG=1

    if [ -n "$expected_manifest_sha" ]; then
      got_msha="$(sha256_of_file "$manifest_local")"
      if [ "$got_msha" != "$expected_manifest_sha" ]; then
        emit_result "$EXIT_CHECKSUM" "error" "checksum_mismatch" \
          "manifest.json SHA-256 does not match signed channel pointer"
      fi
    fi

    RESOLVED_VERSION="$(json_top_str "$manifest_local" "tag")"
    RESOLVED_CHANNEL="$(json_top_str "$manifest_local" "channel")"
    if [ "$RESOLVED_VERSION" != "$PIN_VERSION" ]; then
      emit_result "$EXIT_MANIFEST_INVALID" "error" "manifest_invalid" \
        "Signed manifest tag '$RESOLVED_VERSION' does not match requested version '$PIN_VERSION'"
    fi
    m_exp="$(json_top_int "$manifest_local" "expires_epoch")"
    check_not_expired "$m_exp" "manifest.json ($RESOLVED_VERSION)"

    cli_name="$(manifest_target_field "$manifest_local" "$TARGET" "cli" "name")"
    EXPECTED_ARCHIVE_SIZE="$(manifest_target_field "$manifest_local" "$TARGET" "cli" "size")"
    EXPECTED_ARCHIVE_SHA="$(manifest_target_field "$manifest_local" "$TARGET" "cli" "sha256")"
    EXTRACT_MEMBER="$(manifest_target_field "$manifest_local" "$TARGET" "cli" "binary_path")"
    EXPECTED_BIN_SHA="$(manifest_target_field "$manifest_local" "$TARGET" "cli" "binary_sha256")"

    if [ -z "$cli_name" ] || [ -z "$EXPECTED_ARCHIVE_SIZE" ] || [ -z "$EXPECTED_ARCHIVE_SHA" ] || [ -z "$EXTRACT_MEMBER" ] || [ -z "$EXPECTED_BIN_SHA" ]; then
      emit_result "$EXIT_MANIFEST_INVALID" "error" "manifest_invalid" \
        "Signed manifest for $RESOLVED_VERSION is missing complete standalone CLI metadata for $TARGET"
    fi

    check_existing_install "$EXPECTED_BIN_SHA"

    if [ "$DRY_RUN" -eq 1 ]; then
      ARCHIVE_SHA="$EXPECTED_ARCHIVE_SHA"
      BINARY_SHA="$EXPECTED_BIN_SHA"
      SELECTED_SOURCE="$(printf '%s' "$ORIGINS" | awk '{print $1}')"
      emit_result "$EXIT_OK" "ok" "dry_run_ok" \
        "Preflight passed: $RESOLVED_VERSION ($RESOLVED_CHANNEL) for $TARGET -> $FINAL_DEST (signature verified, no files written)"
    fi

    # Download standalone CLI archive with HTTP 206 resume and multi-origin fallback
    ARCHIVE_PATH="$WORK_DIR/${cli_name}.part"
    dl_ok=0
    for base in $ORIGINS; do
      case "$base" in
        https://github.com/*)
          a_url="${base}/releases/download/${RESOLVED_VERSION}/${cli_name}"
          ;;
        *)
          a_url="${base}/releases/${RESOLVED_VERSION}/${cli_name}"
          ;;
      esac
      if download_with_resume_one_origin "$a_url" "$ARCHIVE_PATH" "$EXPECTED_ARCHIVE_SIZE"; then
        SELECTED_SOURCE="$(redact_url "$base")"
        dl_ok=1
        break
      fi
      log "Origin $(redact_url "$base") did not complete download; switching to next origin if available"
    done

    if [ "$dl_ok" -ne 1 ]; then
      emit_result "$EXIT_NETWORK" "error" "network_error" \
        "Failed to download $cli_name from all official origins after retries"
    fi

    ARCHIVE_SHA="$(sha256_of_file "$ARCHIVE_PATH")"
    if [ "$ARCHIVE_SHA" != "$EXPECTED_ARCHIVE_SHA" ]; then
      emit_result "$EXIT_CHECKSUM" "error" "checksum_mismatch" \
        "Downloaded archive SHA-256 mismatch for $cli_name (got $ARCHIVE_SHA, expected $EXPECTED_ARCHIVE_SHA)"
    fi
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    BINARY_SHA="${EXPECTED_BIN_SHA:-}"
    emit_result "$EXIT_OK" "ok" "dry_run_ok" \
      "Offline preflight passed for $RESOLVED_VERSION ($TARGET) -> $FINAL_DEST (no files written)"
  fi

  # Single-file extraction via stdout stream: prevents tar path traversal / symlink attacks
  staged_bin="$WORK_DIR/aa4c.staged"
  if ! tar -xOf "$ARCHIVE_PATH" "$EXTRACT_MEMBER" > "$staged_bin" 2>/dev/null; then
    emit_result "$EXIT_IO_ERROR" "error" "install_io_error" \
      "Failed to extract expected CLI entry '$EXTRACT_MEMBER' from archive"
  fi
  if [ ! -s "$staged_bin" ]; then
    emit_result "$EXIT_IO_ERROR" "error" "install_io_error" "Extracted CLI binary is empty"
  fi

  BINARY_SHA="$(sha256_of_file "$staged_bin")"
  if [ -n "$EXPECTED_BIN_SHA" ] && [ "$BINARY_SHA" != "$EXPECTED_BIN_SHA" ]; then
    emit_result "$EXIT_CHECKSUM" "error" "checksum_mismatch" \
      "Extracted binary SHA-256 mismatch (got $BINARY_SHA, expected $EXPECTED_BIN_SHA)"
  fi
  chmod 755 "$staged_bin" || \
    emit_result "$EXIT_IO_ERROR" "error" "install_io_error" "Failed to chmod 755 staged binary"

  # Zero-side-effect self-check before placing into final destination
  if [ "$SKIP_EXEC_VERIFY" -eq 0 ]; then
    if ! "$staged_bin" version --json >/dev/null 2>&1; then
      emit_result "$EXIT_VERIFY_FAILED" "error" "verify_failed" \
        "Staged aa4c failed zero-side-effect 'version --json' check (if blocked by OS security policy, preserve the system prompt)"
    fi
    if ! "$staged_bin" commands --json >/dev/null 2>&1; then
      emit_result "$EXIT_VERIFY_FAILED" "error" "verify_failed" \
        "Staged aa4c failed zero-side-effect 'commands --json' check"
    fi
  fi

  # Same-filesystem atomic install with rollback protection on --upgrade
  if [ -e "$FINAL_DEST" ] || [ -L "$FINAL_DEST" ]; then
    if [ "$UPGRADE" -ne 1 ]; then
      emit_result "$EXIT_CONFLICT" "error" "already_installed_conflict" \
        "Refusing to overwrite existing $FINAL_DEST without --upgrade"
    fi
    ROLLBACK_BACKUP="$DEST_DIR/.aa4c.rollback.$$"
    mv "$FINAL_DEST" "$ROLLBACK_BACKUP" || \
      emit_result "$EXIT_IO_ERROR" "error" "install_io_error" "Failed to stage rollback backup for existing binary"
    if ! mv "$staged_bin" "$FINAL_DEST"; then
      mv "$ROLLBACK_BACKUP" "$FINAL_DEST" 2>/dev/null || true
      emit_result "$EXIT_IO_ERROR" "error" "install_io_error" "Failed to move new binary into place; previous binary restored"
    fi
    if [ "$SKIP_EXEC_VERIFY" -eq 0 ]; then
      if ! "$FINAL_DEST" doctor --json >/dev/null 2>&1; then
        mv "$ROLLBACK_BACKUP" "$FINAL_DEST" 2>/dev/null || true
        emit_result "$EXIT_VERIFY_FAILED" "error" "verify_failed" \
          "Post-upgrade 'doctor --json' check failed; previous binary restored"
      fi
    fi
    rm -f "$ROLLBACK_BACKUP" 2>/dev/null || true
  else
    mv "$staged_bin" "$FINAL_DEST" || \
      emit_result "$EXIT_IO_ERROR" "error" "install_io_error" "Failed to install binary into $FINAL_DEST"
    if [ "$SKIP_EXEC_VERIFY" -eq 0 ]; then
      if ! "$FINAL_DEST" doctor --json >/dev/null 2>&1; then
        rm -f "$FINAL_DEST" 2>/dev/null || true
        emit_result "$EXIT_VERIFY_FAILED" "error" "verify_failed" \
          "Post-install 'doctor --json' check failed; removed installed binary"
      fi
    fi
  fi

  emit_result "$EXIT_OK" "ok" "ok" \
    "Installed AA4C CLI $RESOLVED_VERSION ($TARGET) to $FINAL_DEST (source: $SELECTED_SOURCE). Run '\"$FINAL_DEST\" doctor --json' to inspect environment; no daemon started and no MCP config modified."
}

main "$@"
