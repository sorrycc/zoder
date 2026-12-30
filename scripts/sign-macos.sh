#!/usr/bin/env bash
# Signs and notarizes one or more macOS executables for release.
# Usage:
#   scripts/sign-macos.sh [options] <binary> [<binary>...]
#
# Options (or environment variables):
#   --identity <name>         Developer ID Application identity (SIGN_IDENTITY)
#   --notary-profile <name>   notarytool keychain profile (NOTARY_PROFILE)
#   --keychain <path>         Optional keychain path (SIGN_KEYCHAIN)
#   --timeout <duration>      notarytool wait limit, default 20m (NOTARY_TIMEOUT)
set -euo pipefail

usage() {
    sed -n '2,10s/^# \{0,1\}//p' "$0" >&2
}

identity="${SIGN_IDENTITY:-}"
notary_profile="${NOTARY_PROFILE:-}"
keychain="${SIGN_KEYCHAIN:-}"
timeout="${NOTARY_TIMEOUT:-20m}"
binaries=()

while [ $# -gt 0 ]; do
    case "$1" in
        --identity)
            if [ $# -lt 2 ]; then
                echo "error: --identity requires a value" >&2
                exit 1
            fi
            identity="$2"
            shift 2
            ;;
        --notary-profile)
            if [ $# -lt 2 ]; then
                echo "error: --notary-profile requires a value" >&2
                exit 1
            fi
            notary_profile="$2"
            shift 2
            ;;
        --keychain)
            if [ $# -lt 2 ]; then
                echo "error: --keychain requires a value" >&2
                exit 1
            fi
            keychain="$2"
            shift 2
            ;;
        --timeout)
            if [ $# -lt 2 ]; then
                echo "error: --timeout requires a value" >&2
                exit 1
            fi
            timeout="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            while [ $# -gt 0 ]; do
                binaries+=("$1")
                shift
            done
            ;;
        -*)
            echo "error: unknown option: $1" >&2
            usage
            exit 1
            ;;
        *)
            binaries+=("$1")
            shift
            ;;
    esac
done

if [ -z "$identity" ]; then
    echo "error: signing identity is required (--identity or SIGN_IDENTITY)" >&2
    exit 1
fi
if [ -z "$notary_profile" ]; then
    echo "error: notarytool profile is required (--notary-profile or NOTARY_PROFILE)" >&2
    exit 1
fi
if [ "${#binaries[@]}" -eq 0 ]; then
    echo "error: at least one macOS binary path is required" >&2
    usage
    exit 1
fi

for bin in "${binaries[@]}"; do
    if [ ! -f "$bin" ]; then
        echo "error: binary not found: $bin" >&2
        exit 1
    fi
done

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/zoder-sign.XXXXXX")"
chmod 700 "$tmp_dir"
trap 'rm -rf "$tmp_dir"' EXIT

codesign_args=(
    --force
    --sign "$identity"
    --options runtime
    --timestamp
    --identifier com.sorrycc.zoder
)
notary_auth=(
    --keychain-profile "$notary_profile"
)
if [ -n "$keychain" ]; then
    codesign_args+=(--keychain "$keychain")
    notary_auth+=(--keychain "$keychain")
fi

index=0
for bin in "${binaries[@]}"; do
    index=$((index + 1))
    echo "==> Signing $bin"
    codesign "${codesign_args[@]}" -- "$bin"
    codesign --verify --strict --verbose=2 -- "$bin"

    zip_path="$tmp_dir/payload-$index.zip"
    submit_json="$tmp_dir/submit-$index.json"
    submit_err="$tmp_dir/submit-$index.err"

    (
        umask 077
        zip -q -j "$zip_path" -- "$bin"
    )
    chmod 600 "$zip_path"

    echo "==> Submitting $bin for notarization (timeout: $timeout)"
    submit_rc=0
    (
        umask 077
        xcrun notarytool submit "$zip_path" \
            "${notary_auth[@]}" \
            --wait \
            --timeout "$timeout" \
            --output-format json \
            >"$submit_json" 2>"$submit_err"
    ) || submit_rc=$?

    rm -f "$zip_path"

    status=""
    submission_id=""
    if [ -s "$submit_json" ]; then
        parsed="$(python3 - "$submit_json" <<'PY'
import json, sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(0)

if isinstance(data, dict):
    status = str(data.get("status", "") or "").replace("\n", " ").replace("\r", " ")
    sub_id = str(data.get("id", "") or "").replace("\n", " ").replace("\r", " ")
    print(status)
    print(sub_id)
PY
        )"
        if [ -n "$parsed" ]; then
            {
                IFS= read -r status || true
                IFS= read -r submission_id || true
            } <<< "$parsed"
        fi
    fi

    if [ "$submit_rc" -eq 0 ] && [ "$status" = "Accepted" ]; then
        # Single Mach-O executables cannot be stapled; Gatekeeper checks online.
        echo "==> Notarized $bin (id: $submission_id, status: $status)"
        rm -f "$submit_json" "$submit_err"
        continue
    fi

    echo "error: notarization failed for $bin (exit=$submit_rc, status=${status:-unknown}, id=${submission_id:-none})" >&2
    if [ -s "$submit_err" ]; then
        cat "$submit_err" >&2
    fi
    if [ -s "$submit_json" ]; then
        cat "$submit_json" >&2
    fi
    if [ -n "$submission_id" ]; then
        echo "==> Fetching notarytool log for $submission_id" >&2
        xcrun notarytool log "$submission_id" "${notary_auth[@]}" >&2 || true
    fi
    exit 1
done
