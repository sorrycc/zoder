#!/bin/sh
# Installs zoder from its GitHub releases:
#   curl -fsSL https://raw.githubusercontent.com/sorrycc/zoder/main/install.sh | sh
set -eu

usage() {
  cat <<'EOF'
Usage: install.sh [--version X.Y.Z] [--dir DIRECTORY]

  --version  The release to install (default: the latest)
  --dir      Where to put zoder (default: ~/.local/bin)
EOF
}

fail() {
  echo "install.sh: $*" >&2
  exit 1
}

tmp=
staged=
cleanup() {
  if [ -n "$tmp" ]; then rm -rf "$tmp"; fi
  if [ -n "$staged" ]; then rm -f "$staged"; fi
}

download() {
  curl -fsSL --proto '=https' --retry 3 --connect-timeout 20 -o "$2" "$1" || fail "cannot download $1"
}

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum <"$1"
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 <"$1"
  else
    fail "sha256sum or shasum is required"
  fi
}

# In a function, so that a script cut off in transit does nothing.
main() {
  version=
  dir=
  while [ $# -gt 0 ]; do
    case $1 in
      --version | --dir)
        if [ $# -lt 2 ] || [ -z "$2" ]; then fail "$1 needs a value"; fi
        if [ "$1" = --version ]; then version=${2#v}; else dir=$2; fi
        shift 2
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) fail "unknown argument: $1 (see --help)" ;;
    esac
  done
  case $version in
    *[!0-9.]*) fail "the version must be X.Y.Z, got $version" ;;
  esac
  if [ -z "$dir" ]; then
    if [ -z "${HOME:-}" ]; then fail "HOME is not set; use --dir"; fi
    dir=$HOME/.local/bin
  fi
  case $dir in
    /*) ;;
    *) dir=$PWD/$dir ;;
  esac

  system=$(uname -s)
  machine=$(uname -m)
  case $system in
    Darwin) os=darwin ;;
    Linux) os=linux ;;
    *) fail "unsupported system: $system (there are builds for macOS and Linux)" ;;
  esac
  case $machine in
    arm64 | aarch64) arch=arm64 ;;
    x86_64 | amd64) arch=x64 ;;
    *) fail "unsupported architecture: $machine (there are builds for arm64 and x64)" ;;
  esac
  # A shell under Rosetta says x86_64.
  if [ "$os-$arch" = darwin-x64 ] && [ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" = 1 ]; then
    arch=arm64
  fi

  for tool in curl tar mktemp; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool is required"
  done

  archive=zoder-$os-$arch.tar.gz
  releases=https://github.com/sorrycc/zoder/releases
  if [ -n "$version" ]; then url=$releases/download/v$version; else url=$releases/latest/download; fi

  trap cleanup EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  tmp=$(mktemp -d) || fail "cannot make a temporary directory"

  echo "Downloading $url/$archive"
  download "$url/SHA256SUMS" "$tmp/SHA256SUMS"
  download "$url/$archive" "$tmp/$archive"

  want=$(awk -v name="$archive" '$2 == name { print $1 }' "$tmp/SHA256SUMS")
  if [ -z "$want" ]; then fail "SHA256SUMS has no checksum for $archive"; fi
  got=$(sha256 "$tmp/$archive")
  got=${got%% *}
  if [ "$got" != "$want" ]; then fail "wrong checksum for $archive: expected $want, got $got"; fi

  tar -xzf "$tmp/$archive" -C "$tmp" zoder || fail "cannot unpack $archive"

  mkdir -p "$dir" || fail "cannot create $dir"
  if [ -d "$dir/zoder" ]; then fail "$dir/zoder is a directory"; fi
  # Copied next to its place first: the rename replaces an old zoder at once.
  staged=$(mktemp "$dir/.zoder.XXXXXX") || fail "cannot write to $dir"
  cp "$tmp/zoder" "$staged" || fail "cannot write to $dir"
  chmod 755 "$staged"
  mv -f "$staged" "$dir/zoder" || fail "cannot write $dir/zoder"
  staged=

  echo "Installed $dir/zoder"
  case ":${PATH:-}:" in
    *":$dir:"*) ;;
    *) echo "$dir is not in PATH. Add it to run zoder by its name." ;;
  esac
}

main "$@"
