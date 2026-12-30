#!/usr/bin/env bash
# Sets a new version in build.zig.zon, commits it as v<version> with a tag of
# the same name, and pushes main and the tag, which makes the Release workflow
# test, build and publish it.
# Usage: scripts/bump.sh <version | patch | minor | major>
#
# Pre-release versions such as 1.2.0-beta.1 are refused, as build.zig and the
# Release workflow take only X.Y.Z.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ $# -ne 1 ]; then
    sed -n '2,8s/^# \{0,1\}//p' "$0" >&2
    exit 1
fi

cd "$ROOT"
# The same expression as in .github/workflows/release.yml.
CURRENT="$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' build.zig.zon)"
# Prints the new version, or fails when the argument isn't a version or
# keyword or doesn't come after the current version.
VERSION="$(python3 - "$CURRENT" "$1" <<'PY'
import re, sys

def parse(v):
    m = re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", v)
    if not m:
        sys.exit(f"\"{v}\" isn't a version such as 1.2.0.")
    return tuple(int(x) for x in m.groups())

current, arg = parse(sys.argv[1]), sys.argv[2]
major, minor, patch = current
new = {
    "patch": (major, minor, patch + 1),
    "minor": (major, minor + 1, 0),
    "major": (major + 1, 0, 0),
}.get(arg) or parse(arg)
if new <= current:
    sys.exit("%d.%d.%d doesn't come after the current version %s." % (*new, sys.argv[1]))
print("%d.%d.%d" % new)
PY
)"
TAG="v$VERSION"

if [ "$(git symbolic-ref --short HEAD 2>/dev/null)" != main ]; then
    echo "Releases are made from main. Switch to it first." >&2
    exit 1
fi
if [ -n "$(git status --porcelain)" ]; then
    echo "The working tree has changes. Commit them first." >&2
    exit 1
fi
git fetch --quiet --tags origin main
if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]; then
    echo "main differs from origin/main. Pull or push first." >&2
    exit 1
fi
# Assigned on its own, so that set -e stops the script when origin can't be
# reached instead of taking the empty output for a missing tag.
REMOTE_TAG="$(git ls-remote --tags origin "refs/tags/$TAG")"
if git rev-parse --verify --quiet "refs/tags/$TAG" >/dev/null || [ -n "$REMOTE_TAG" ]; then
    echo "Tag $TAG exists already." >&2
    exit 1
fi
if gh release view "$TAG" >/dev/null 2>&1; then
    echo "Release $TAG exists already." >&2
    exit 1
fi

echo "==> $CURRENT -> $VERSION"
# Rewrites only the version line, so the rest of build.zig.zon keeps its
# formatting.
python3 - "$VERSION" <<'PY'
import re, sys
with open("build.zig.zon") as f:
    text = f.read()
text, n = re.subn(r'^(    \.version = )"[^"]*"', r'\g<1>"%s"' % sys.argv[1], text, count=1, flags=re.M)
if n != 1:
    sys.exit("build.zig.zon has no top-level .version line to change.")
with open("build.zig.zon", "w") as f:
    f.write(text)
PY
if [ "$(git diff --name-only)" != build.zig.zon ] \
    || [ "$(git diff -U0 build.zig.zon | grep -c '^[-+] ')" != 2 ]; then
    echo "Expected only the version in build.zig.zon to change:" >&2
    git diff >&2
    echo "Undo with: git checkout -- build.zig.zon" >&2
    exit 1
fi
git commit --quiet -m "$TAG" build.zig.zon
git tag "$TAG"
git --no-pager log -1 --stat --format='%h %s' "$TAG"
echo

git push --quiet --atomic origin main "$TAG"
echo "==> pushed $TAG. The Release workflow: https://github.com/sorrycc/zoder/actions/workflows/release.yml"
