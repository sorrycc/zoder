#!/bin/bash
# Tests of src/agent/worktree.zig, and with agents.py of agents that use it, in
# throwaway repositories:
#
#   tests/worktree/run.sh [git binary...]
#
# Without arguments: the first git in PATH and /usr/bin/git. Never touches a
# real repository or the configuration of the user, and needs no network.
# Numbers in names are those of the design, 05 §13.14. The one that needs the
# source of QC, 18, is in qc.ts.
set -u
cd "$(dirname "$0")/../.." || exit 1
here=$PWD
if [ -z "${PROBE:-}" ]; then
  zig build install worktree-probe || exit 1
  PROBE=$PWD/zig-out/bin/worktree-probe
fi
export PROBE
export ZIG_SDK_BIN=${ZIG_SDK_BIN:-$PWD/zig-out/bin/zoder}

if [ "${WORKTREE_GIT:-}" = "" ]; then
  gits=("$@")
  [ ${#gits[@]} -eq 0 ] && gits=("$(type -P git)" /usr/bin/git)
  pids=()
  seen=" "
  for g in "${gits[@]}"; do
    version=$("$g" --version) || exit 1
    case "$seen" in *" $version "*) continue ;; esac
    seen="$seen$version "
    WORKTREE_GIT=$g bash "$0" &
    pids+=($!)
  done
  bad=0
  for p in "${pids[@]}"; do wait "$p" || bad=1; done
  exit $bad
fi

# ---- one version of git -------------------------------------------------------

root=$(mktemp -d "${TMPDIR:-/tmp}/qz-worktree-XXXXXX") || exit 1
root=$(cd "$root" && pwd -P)
# Waits for programs that still write there.
trap 'chmod -R u+w "$root" 2>/dev/null; rm -rf "$root"' EXIT
mkdir -p "$root/bin" "$root/home"
ln -s "$WORKTREE_GIT" "$root/bin/git"
for name in $(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p'); do unset "$name"; done
export PATH="$root/bin:/usr/bin:/bin" HOME=$root/home
export GIT_CONFIG_GLOBAL=$root/gitconfig GIT_CONFIG_NOSYSTEM=1
unset QODER_CONFIG_DIR_NAME
git config --global user.name t
git config --global user.email t@example.com
git config --global init.defaultBranch main
git config --global protocol.file.allow always
version=$(git --version)

checks=0
failures=0
name=
W= D=
id=a0123456789abcdef

fail() {
  failures=$((failures + 1))
  echo "FAIL [$version] $name: $*"
}
is() { # what, got, wanted
  checks=$((checks + 1))
  [ "$2" = "$3" ] || fail "$1: got '$2', want '$3'"
}
ok() { # what, command...
  local what=$1
  shift
  checks=$((checks + 1))
  "$@" >/dev/null 2>&1 || fail "$what"
}
no() {
  local what=$1
  shift
  checks=$((checks + 1))
  if "$@" >/dev/null 2>&1; then fail "$what"; fi
}
get() { printf '%s\n' "$out" | sed -n "s/^$1=//p"; }

# A repository with one commit in $W, and data of its own.
begin() {
  name=$1
  D="$root/$2"
  W=$D/repo
  mkdir -p "$W/packages/core"
  export QODER_CONFIG_DIR=$D/data
  cd "$W" || exit 1
  git init -q .
  echo a >a
  echo c >packages/core/c
  printf '.qoder/\nbuild/\nnode_modules/\n*.env\n' >.gitignore
  git add . && git commit -qm one
}
create() { out=$("$PROBE" create "$W" "$id" s "$@" 2>&1); }
state() { "$PROBE" check "$1" s ${2+"$2"} 2>&1; }
remove() { "$PROBE" remove "$1" s 2>&1; }
# Everything of the user that must not change.
facts() { (cd "$W" && cat .git/config .git/info/exclude .gitignore .git/HEAD && git status --porcelain && git for-each-ref) 2>/dev/null | shasum; }

plain() {

# ---- 2: nothing changed -------------------------------------------------------

begin "2 unchanged" plain
before=$(facts)
create
tree=$(get root)
is path "$tree" "$W/.qoder/worktrees/agent-general-purpose-89abcdef"
is branch "$(get branch)" worktree-agent-general-purpose-89abcdef
is base "$(get base)" "$(git rev-parse HEAD)"
is ref "$(get ref)" HEAD
is differs "$(get differs)" false
is unignored "$(get unignored)" false
is owner "$(tr -d ' \n' <.git/worktrees/agent-general-purpose-89abcdef/qoder-worktree.json)" '{"version":1,"ownerSessionId":"s","ownerPid":0}'
is start "$(cat .git/worktrees/agent-general-purpose-89abcdef/QODER_BASE)" "$(git rev-parse HEAD)"
is state "$(state "$tree")" unchanged
is remove "$(remove "$tree")" removed
no directory test -e "$tree"
no registration test -e .git/worktrees/agent-general-purpose-89abcdef
is "files of the user" "$(facts)" "$before"
ok "record stays for resuming" grep -q removed_clean "$D"/data/worktree-index/repo-*/agent-general-purpose-89abcdef.json

# ---- 14: resuming ---------------------------------------------------------------

name="14 resume"
again=$("$PROBE" reopen "$tree" s)
is "made again" "$(printf '%s\n' "$again" | sed -n 's/^root=//p')" "$tree"
ok "is there" test -f "$tree/a"
echo work >"$tree/work"
again=$("$PROBE" reopen "$tree" s)
ok "kept as it was" test -f "$tree/work"
is "another session" "$("$PROBE" reopen "$tree" other | head -1)" error=Gone
mkfifo "$D/pipe"
"$PROBE" hold "$W" a1111111111111111 s <"$D/pipe" >"$D/held" 2>&1 &
exec 9>"$D/pipe"
until [ -s "$D/held" ]; do sleep 0.05; done
held=$(sed -n 's/^root=//p' "$D/held")
is "in use" "$("$PROBE" reopen "$held" s | head -1)" error=Busy
"$PROBE" sweep "$W" 9999
ok "in use, not swept" test -d "$held"
exec 9>&-
wait
rm -rf "$tree"
is "deleted by the user" "$("$PROBE" reopen "$tree" s | head -1)" error=Gone

}

changes() {

# ---- 3, 4: what counts as a change ----------------------------------------------

begin "3 changes" changes
n=0
kept() { # what, script, expected state, [file that Write wrote]
  n=$((n + 1))
  id=$(printf 'ab%015x' $n)
  create
  local dir
  dir=$(get root)
  (cd "$dir" && eval "$2") >/dev/null 2>&1 || fail "$1: setup"
  is "$1" "$(state "$dir" ${4+"$dir/$4"})" "$3"
  is "$1, remove" "$("$PROBE" remove "$dir" s ${4+"$dir/$4"})" "$([ "$3" = unchanged ] && echo removed || echo kept)"
  if [ "$3" = unchanged ]; then no "$1, gone" test -e "$dir"; else ok "$1, there" test -e "$dir/.git"; fi
}
kept modified 'echo x >>a' changed:files
kept staged 'echo x >>a; git add a' changed:files
kept untracked 'echo x >new' changed:files
kept "untracked although hidden" 'git config --worktree x.y z 2>/dev/null; echo x >new; git config status.showUntrackedFiles no' changed:files
git config --unset status.showUntrackedFiles
kept deleted 'rm a' changed:files
kept commit 'echo x >>a; git commit -qam x' changed:commits
kept "detached commit" 'git checkout -q --detach; echo x >>a; git commit -qam x; git checkout -q -' changed:commits
kept detached 'git checkout -q --detach' changed:other_branch
kept "other branch" 'git checkout -qb mine-$RANDOM' changed:other_branch
kept "assume unchanged" 'git update-index --assume-unchanged a; echo x >>a' changed:hidden_files
kept "skip worktree" 'git update-index --skip-worktree a; echo x >>a' changed:hidden_files
kept bisect 'git bisect start' changed:operation
kept rebase 'git commit -q --allow-empty -m x; git reset -q --hard HEAD~1; mkdir "$(git rev-parse --git-dir)/rebase-merge"; : >"$(git rev-parse --git-dir)/logs/HEAD"; echo "$(git rev-parse HEAD) $(git rev-parse HEAD) t" >"$(git rev-parse --git-dir)/logs/HEAD"' changed:operation
kept "no reflog" 'rm "$(git rev-parse --git-dir)/logs/HEAD"' "unknown:It has no reflog."
id=accccccccccccccc2
create
dir=$(get root)
rm ".git/worktrees/$(basename "$dir")/qoder-worktree.json"
is "no marker" "$(state "$dir" | head -1)" error=Gone
"$PROBE" sweep "$W" 48
ok "no marker, there" test -f "$dir/a"
name="4 ignored files"
kept "build output" 'mkdir build; echo x >build/o' unchanged
kept "written by Write" 'mkdir build; echo x >build/o' changed:ignored_files build/o
kept "written and deleted" 'true' unchanged build/o
kept "written, as it was" 'true' unchanged a

name="3 no reflogs in the repository"
git config core.logAllRefUpdates false
kept "without reflogs" true unchanged
kept "detached, without reflogs" 'git checkout -q --detach; echo x >>a; git commit -qam x; git checkout -q -' changed:commits
git config --unset core.logAllRefUpdates

name="3 the .git file is gone"
id=accccccccccccccc1
create
dir=$(get root)
rm "$dir/.git"
is "would find the main checkout" "$(state "$dir" | head -1)" error=Gone
"$PROBE" sweep "$W" 48
ok "stays" test -f "$dir/a"

}

submodules() {

# ---- submodules -----------------------------------------------------------------

begin "3 submodules" sub
git init -q "$D/lib" && (cd "$D/lib" && echo l >l && git add l && git commit -qm l)
git submodule --quiet add "$D/lib" lib 2>/dev/null && git commit -qam sub
create
tree=$(get root)
is told "$(get submodules)" true
is "not initialized" "$(state "$tree")" unchanged
(cd "$tree" && git submodule --quiet update --init) >/dev/null 2>&1
is initialized "$(state "$tree")" changed:submodules
out=$("$PROBE" create "$W/lib" a2222222222222222 s 2>&1)
is "inside of one" "$(get root)" "$W/lib/.qoder/worktrees/agent-general-purpose-22222222"
is "only its files" "$(ls "$(get root)")" l
out=$("$PROBE" create "$(get root)" a3333333333333333 s 2>&1)
is "not nested" "$(get root)" "$W/lib/.qoder/worktrees/agent-general-purpose-33333333"

# ---- 5: no repository -------------------------------------------------------------

name="5 no repository"
mkdir -p "$D/none" "$D/empty"
out=$("$PROBE" create "$D/none" "$id" s)
is error "$(get error)" NotARepository
is text "$(get diag)" "Cannot create an isolated worktree: $D/none is not inside a Git repository. Retry with isolation: \"default\" to share the current directory."
git init -q --bare "$D/bare.git"
out=$("$PROBE" create "$D/bare.git" "$id" s)
is bare "$(get error)" BareRepository
git init -q "$D/empty"
out=$("$PROBE" create "$D/empty" "$id" s)
is "no commits" "$(get error)" NoCommits
is "nothing created" "$(ls -A "$D/empty")" .git
out=$(PATH=/nonexistent "$PROBE" create "$W" "$id" s)
is "no git" "$(get error)" NotARepository

name="5 worktree of a bare repository"
git clone -q --bare "$W" "$D/hub/project.git" 2>/dev/null
git -C "$D/hub/project.git" worktree add -q "$D/hub/main" 2>/dev/null
out=$("$PROBE" create "$D/hub/main" a4444444444444444 s)
is location "$(get root)" "$D/hub/.qoder/worktrees/agent-general-purpose-44444444"
is removed "$(remove "$(get root)")" removed

}

base() {

# ---- 6: base ----------------------------------------------------------------------

begin "6 base" base
git clone -q --bare . "$D/origin.git" 2>/dev/null
git remote add origin "$D/origin.git"
git fetch -q origin
pushed=$(git rev-parse HEAD)
echo two >two && git add two && git commit -qm two
id=a5555555555555555
create
is "fresh ref" "$(get ref)" origin/main
is "fresh commit" "$(get base)" "$pushed"
is "commit is missing" "$(get differs)" true
id=a6666666666666666
create '{"baseRef":"head"}'
is "head commit" "$(get base)" "$(git rev-parse HEAD)"
is "nothing missing" "$(get differs)" false
echo dirty >dirty
id=a7777777777777777
create '{"baseRef":"head"}'
is "changes are missing" "$(get differs)" true
no "are not copied" test -e "$(get root)/dirty"
rm dirty
name="6 old FETCH_HEAD"
git clone -q "$D/origin.git" "$D/other" 2>/dev/null
(cd "$D/other" && echo new >new && git add new && git commit -qm new && git push -q) 2>/dev/null
touch -t 202001010000 .git/FETCH_HEAD
id=a8888888888888888
create
is fetched "$(get base)" "$(git -C "$D/origin.git" rev-parse main)"
touch -t 202001010000 .git/FETCH_HEAD
mv "$D/origin.git" "$D/away.git"
id=a9999999999999999
create
is "fetch fails" "$(get base)" "$(git rev-parse origin/main)"
name="6 the parent is in a worktree"
git worktree add -q -b mine "$D/mine" 2>/dev/null
(cd "$D/mine" && echo m >m && git add m && git commit -qm m)
out=$("$PROBE" create "$D/mine" aaaaaaaaaaaaaaaa1 s '{"baseRef":"head"}')
is location "$(get root)" "$W/.qoder/worktrees/agent-general-purpose-aaaaaaa1"
is "its commit" "$(get base)" "$(git rev-parse mine)"
is main "$(get main)" "$W"
is source "$(get source)" "$D/mine"
out=$("$PROBE" create "$W" aaaaaaaaaaaaaaaa2 s '{"baseRef":"head"}' "$D/other")
is "another project stays closed" "$(get more)" "$D/other,$D/other"

}

directories() {

# ---- 7: directories -----------------------------------------------------------------

begin "7 subdirectory, blanks and Chinese" "ein Ort 目录"
out=$("$PROBE" create "$W/packages/core" "$id" s)
is root "$(get root)" "$W/.qoder/worktrees/agent-general-purpose-${id: -8}"
is cwd "$(get cwd)" "$(get root)/packages/core"
is remove "$(remove "$(get root)")" removed
mkdir later
out=$("$PROBE" create "$W/later" ad000000000000001 s)
is "not in the commit" "$(get subdir_missing) $(get cwd)" "true $(get root)"
out=$("$PROBE" create "$W" ad000000000000002 s "" "" "my agent/検査")
is "name of the type" "$(basename "$(get root)")" agent-my-agent-00000002

# ---- 9, 10: git from outside ----------------------------------------------------------

begin "9 GIT_DIR" selectors
other=$D/elsewhere
git init -q "$other"
out=$(GIT_DIR=$other/.git GIT_WORK_TREE=$other GIT_INDEX_FILE=$other/index "$PROBE" create "$W" "$id" s)
is "right repository" "$(get root)" "$W/.qoder/worktrees/agent-general-purpose-${id: -8}"
name="10 programs of the repository"
for h in post-checkout reference-transaction post-index-change; do
  printf '#!/bin/sh\ntouch "%s/ran-%s"\n' "$D" $h >.git/hooks/$h
  chmod +x .git/hooks/$h
done
printf '#!/bin/sh\ntouch "%s/ran-fsmonitor"\n' "$D" >"$D/monitor"
chmod +x "$D/monitor"
git config core.fsmonitor "$D/monitor"
id=ad000000000000003
create
rm -f "$D"/ran-*
is state "$(state "$(get root)")" unchanged
is remove "$(remove "$(get root)")" removed
create
is "nothing ran" "$(ls "$D" | grep ran-)" ""

}

interrupted() {

# ---- 11: many at once -------------------------------------------------------------------

begin "11 many" many
"$PROBE" many "$W" 10 1 >"$D/one" 2>&1 &
"$PROBE" many "$W" 10 2 >"$D/two" 2>&1 &
wait
is "first process" "$(cat "$D/one")" ok=10
is "second process" "$(cat "$D/two")" ok=10
is directories "$(ls .qoder/worktrees | wc -l | tr -d ' ')" 20
is registered "$(git worktree list | wc -l | tr -d ' ')" 21

# ---- 12: interrupted -----------------------------------------------------------------------

begin "12 interrupted" broken
mkdir big && (cd big && for i in $(seq 1 1500); do echo $i >f$i; done) && git add big && git commit -qm big
for ms in 0 20 60 100; do
  out=$("$PROBE" cancel "$W" ae00000000000000$((ms / 20)) s $ms)
  if [ -n "$(get error)" ]; then
    is "canceled after $ms ms" "$(get error)" Canceled
    is "left after $ms ms" "$(ls -A .qoder/worktrees 2>/dev/null | wc -l | tr -d ' ') $(git branch --list 'worktree-*' | wc -l | tr -d ' ') $(ls "$D"/data/worktree-index/*/*.json 2>/dev/null | wc -l | tr -d ' ')" "0 0 0"
  else
    is "in time" "$(remove "$(get root)")" removed
    rm -f "$D"/data/worktree-index/*/agent-*
  fi
done
for i in 1 2 3 4 5 6; do
  "$PROBE" create "$W" af0000000000000$((10 + i)) s >/dev/null 2>&1 &
  p=$!
  sleep 0.0$((i * 2 - 1))
  kill -9 $p 2>/dev/null
  wait $p 2>/dev/null
done
sleep 0.5 # git goes on without its parent
"$PROBE" sweep "$W" 1
young=$(git worktree list | wc -l)
"$PROBE" sweep "$W" 48
# Those whose owner was never written stay: nobody knows whose they are.
for dir in .qoder/worktrees/*/; do
  [ -d "$dir" ] || continue
  no "kept without a reason: $dir" test -e ".git/worktrees/$(basename "$dir")/qoder-worktree.json"
done
ok "the repository is intact" git fsck --no-dangling
is "nothing new in the checkout" "$(git status --porcelain)" ""

}

sweep() {

# ---- 12: sweep ------------------------------------------------------------------------------

begin "12 sweep" sweep
id=ad000000000000011
create
clean=$(get root)
id=ad000000000000012
create
dirty=$(get root)
echo x >"$dirty/new"
name="17 worktrees of others"
git worktree add -q --no-track -b worktree-agent-qc-11111111 .qoder/worktrees/agent-qc-11111111 2>/dev/null
git worktree add -q --no-track -b worktree-agent-qc-22222222 .qoder/worktrees/agent-qc-22222222 2>/dev/null
printf '{"version":1,"ownerSessionId":"qc","ownerPid":0}' >.git/worktrees/agent-qc-22222222/qoder-worktree.json
git worktree add -q -b own "$D/own" 2>/dev/null
git worktree add -q -b lost "$D/lost" 2>/dev/null
rm -rf "$D/lost" # `git worktree prune` would forget it
others() { (git worktree list | grep -v ad0000 | grep -v 0000001; for x in .qoder/worktrees/agent-qc-* "$D/own"; do ls -lA "$x"; cat "$x/.git"; done; git for-each-ref | grep -v 0000001; ls .git/worktrees/lost) | shasum; }
seen=$(others)
name="12 sweep"
"$PROBE" sweep "$W" 1
ok "too young" test -d "$clean"
"$PROBE" sweep "$W" 48
no "old and unchanged" test -e "$clean"
ok "old, but changed" test -f "$dirty/new"
"$PROBE" sweep "$W" 9999
ok "very old, but changed" test -f "$dirty/new"
no "forgotten after 30 days" test -e "$D"/data/worktree-index/repo-*/agent-general-purpose-00000011.json
id=ad000000000000013
create
"$PROBE" sweep "$W" 48
is "17 others are as they were" "$(others)" "$seen"
name="17 a name that is taken"
git branch worktree-agent-general-purpose-00000014
id=ad000000000000014
create
is "longer name" "$(basename "$(get root)")" agent-general-purpose-d000000000000014
git branch worktree-agent-general-purpose-d000000000000015
git branch worktree-agent-general-purpose-00000015
id=ad000000000000015
create
is "both taken" "$(get error)" AlreadyExists
ok "the branch is not deleted" git rev-parse --verify -q worktree-agent-general-purpose-00000015

}

race() {

# ---- 15: cleaning up and resuming at once ------------------------------------------------------

begin "15 race" race
out=$("$PROBE" race "$W" "${RACE_ROUNDS:-200}" 2>&1)
is "no work is lost" "$(get lost)$(get rounds)" "${RACE_ROUNDS:-200}"

}

trouble() {

# ---- 16: git fails --------------------------------------------------------------------------------

begin "16 git fails" fails
id=ad000000000000021
create
tree=$(get root)
mkdir "$D/bad"
real=$(readlink "$root/bin/git")
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = status ] && exec sleep 20; done\nexec "%s" "$@"\n' "$real" >"$D/bad/git"
chmod +x "$D/bad/git"
is "status takes too long" "$(PATH=$D/bad:$PATH state "$tree")" unknown:Timeout
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = status ] && exit 1; done\nexec "%s" "$@"\n' "$real" >"$D/bad/git"
is "status fails" "$(PATH=$D/bad:$PATH remove "$tree")" kept
is "no git" "$(PATH=/nonexistent remove "$tree" | head -1)" error=Gone
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = worktree ] && { echo "fatal: No space left on device" >&2; exit 128; }; done\nexec "%s" "$@"\n' "$real" >"$D/bad/git"
out=$(PATH=$D/bad:$PATH "$PROBE" create "$W" ad000000000000022 s)
is "disk is full" "$(get diag)" "Failed to create worktree: fatal: No space left on device"
is "branches" "$(git branch --list '*00000022')" ""
ok "all is kept" test -f "$tree/a"

# ---- 19, 21, 22: location ----------------------------------------------------------------------------

begin "19 other directory name" named
export QODER_CONFIG_DIR_NAME=abc
create
is location "$(get root)" "$W/abc/worktrees/agent-general-purpose-${id: -8}"
no "nothing in .qoder" test -e .qoder
is "22 not ignored" "$(get unignored)" true
is "22 not changed" "$(git diff --stat)$(cat .git/info/exclude | grep -v '^#')" ""
unset QODER_CONFIG_DIR_NAME

for which in .qoder .qoder/worktrees; do
  begin "21 $which leads outside" "link${which//\//-}"
  mkdir -p "$D/outside" "$(dirname $which)"
  ln -s "$D/outside" $which
  create
  is error "$(get error)" UnsafeLocation
  is "nothing outside" "$(ls -A "$D/outside")" ""
  is "no branch" "$(git branch --list 'worktree-*')" ""
done

}

files() {

# ---- files that are brought along ----------------------------------------------------------------------

begin ".worktreeinclude" include
mkdir -p conf .qoder/worktrees/x
echo 1 >one.env
echo 2 >conf/two.env
echo 5 >'q"目.env'
echo 3 >skip.env
echo 4 >.qoder/worktrees/x/four.env
ln -s one.env link.env
printf '*.env\n!skip.env\n' >.worktreeinclude
git add .worktreeinclude && git commit -qm include
id=ad000000000000031
create
tree=$(get root)
is copied "$(cd "$tree" && find . -name '*.env' | sort | tr '\n' ' ')" "./conf/two.env ./one.env ./q\"目.env "
is "no change" "$(state "$tree")" unchanged
is remove "$(remove "$tree")" removed
rm -rf .qoder/worktrees/x
# Ignored here, but not in the commit the worktree starts from.
echo secret >.token
echo .token >>.gitignore
echo .token >>.worktreeinclude
id=ad000000000000039
create
tree=$(get root)
no "a file that git would add" test -e "$tree/.token"
ok "the others" test -f "$tree/one.env"
is "told" "$(get warning | grep -c '^.token was not copied')" 1
is "no change" "$(state "$tree")" unchanged
is remove "$(remove "$tree")" removed
git checkout -q .gitignore .worktreeinclude
rm .token

name="symlinkDirectories"
mkdir -p node_modules/m deep/node_modules
echo m >node_modules/m/i
ln -s node_modules linked
id=ad000000000000032
create '{"symlinkDirectories":["node_modules","deep/node_modules","linked","../x","gone"]}'
tree=$(get root)
is linked "$(get links)" node_modules,deep/node_modules
is "through the link" "$(cat "$tree/node_modules/m/i")" m
is warnings "$(get warning | wc -l | tr -d ' ')" 2
is "no change" "$(state "$tree")" unchanged
rm "$tree/node_modules" && ln -s /tmp "$tree/node_modules"
is "changed link" "$(state "$tree")" changed:files
rm "$tree/node_modules" && ln -s "$W/node_modules" "$tree/node_modules"
is remove "$(remove "$tree")" removed
is "what it leads to" "$(cat node_modules/m/i)" m
id=ad000000000000034
create '{"symlinkDirectories":["node_modules"]}'
echo x >"$(get root)/new"
is "kept with its link" "$(remove "$(get root)") $(cat "$(get root)/node_modules/m/i")" "kept m"

name="sparsePaths"
rm linked
mkdir -p x y && echo x >x/f && echo y >y/f && git add x y && git commit -qm xy
config=$(shasum .git/config)
id=ad000000000000035
create '{"sparsePaths":["x"]}'
ok "all files" test -f "$(get root)/y/f"
is warned "$(get warning | grep -c extensions.worktreeConfig)" 1
is "configuration of the user" "$(shasum .git/config)" "$config"
git config extensions.worktreeConfig true
config=$(shasum .git/config)
id=ad000000000000036
create '{"sparsePaths":["x"]}'
tree=$(get root)
ok "wanted" test -f "$tree/x/f"
no "not wanted" test -e "$tree/y/f"
is "configuration of the user" "$(shasum .git/config)" "$config"
is "no change" "$(state "$tree")" unchanged
mkdir -p "$tree/y" && echo changed >"$tree/y/f"
no "a hidden change is seen" test "$(state "$tree")" = unchanged
rm -r "$tree/y"
is remove "$(remove "$tree")" removed
id=ad000000000000037
create '{"sparsePaths":["../x"]}'
is "bad path" "$(get error)" GitFailed
is "no trace" "$(ls .qoder/worktrees | grep 00000037)$(git branch --list '*00000037')" ""
# The checkout of the user is sparse; new worktrees take that over.
git sparse-checkout set x
id=ad000000000000038
create
tree=$(get root)
is "no change in a sparse repository" "$(state "$tree")" unchanged
is "remove in a sparse repository" "$(remove "$tree")" removed
git sparse-checkout disable
}

main_session() {

# ---- main-session EnterWorktree / ExitWorktree ---------------------------------

begin "main behind origin, leftover branch, failed remove, takeover, path, switched branch" main_sess
git clone -q --bare . "$D/origin.git" 2>/dev/null
git remote add origin "$D/origin.git"
git fetch -q origin
git clone -q "$D/origin.git" "$D/peer" 2>/dev/null
(cd "$D/peer" && echo p >peer.txt && git add peer.txt && git commit -qm peer-ahead && git push -q origin main) 2>/dev/null
git fetch -q origin

# 1. Clean remove when local main is behind origin/main deletes branch and allows reuse.
out=$("$PROBE" main-create "$W" behind s1)
tree=$(get root)
base=$(get base)
is "starts at origin/main" "$base" "$(git rev-parse origin/main)"
is "lifecycle owner" "$(get lifecycle)" owner
out=$("$PROBE" main-remove "$tree" worktree-behind "$base" "$W" s1 0)
is "clean remove behind origin" "$(get status)" removed
no "checkout gone" test -e "$tree"
no "branch gone" git show-ref --verify --quiet refs/heads/worktree-behind

# Re-creating same slug immediately works; unpushed commit + untracked file detected;
# direct removeMain(force=0) with an unverified commit keeps branch with checkout_removed=true.
out=$("$PROBE" main-create "$W" behind s1)
tree=$(get root)
base=$(get base)
echo untracked >"$tree/u.txt"
out=$("$PROBE" main-inspect "$tree" "$base" worktree-behind)
is "untracked file counted" "$(get files)" 1
is "no commits yet" "$(get commits)" 0
(cd "$tree" && echo c >c.txt && git add c.txt && git commit -qm unpushed) >/dev/null 2>&1
out=$("$PROBE" main-inspect "$tree" "$base" worktree-behind)
is "still 1 untracked" "$(get files)" 1
is "1 unpushed commit" "$(get commits)" 1
rm "$tree/u.txt"
out=$("$PROBE" main-remove "$tree" worktree-behind "$base" "$W" s1 0)
is "branch kept when commit unverified" "$(get status)" partial
is "checkout removed" "$(get checkout_removed)" true
is "kept branch named" "$(get kept_branch)" worktree-behind
ok "branch still exists" git show-ref --verify --quiet refs/heads/worktree-behind

# 6. Leftover branch pointing elsewhere refused; pointing at exact base reused and preserved on removal.
out=$("$PROBE" main-create "$W" behind s1)
is "diverged leftover refused" "$(get error)" AlreadyExists
ok "diverged message" grep -q "Refusing to reset existing worktree branch" <<<"$(get diag)"
git branch -D worktree-behind >/dev/null 2>&1
git branch -q --no-track worktree-reuse origin/main
out=$("$PROBE" main-create "$W" reuse s1)
is "reused branch at base" "$(get branch_existed)" true
is "reused branch not owned as created" "$(get created_branch)" ""
tree=$(get root)
base=$(get base)
out=$("$PROBE" main-remove "$tree" "" "$base" "$W" s1 0)
is "reused worktree removed when clean" "$(get status)" removed
ok "reused branch preserved" git show-ref --verify --quiet refs/heads/worktree-reuse
git branch -D worktree-reuse >/dev/null 2>&1

# 2. Failed git worktree remove while still valid returns failed; retry after unlock succeeds.
out=$("$PROBE" main-create "$W" locked-wt s1)
tree=$(get root)
base=$(get base)
git worktree lock "$tree"
out=$("$PROBE" main-remove "$tree" worktree-locked-wt "$base" "$W" s1 0)
is "locked remove fails in place" "$(get status)" failed
ok "checkout still exists" test -d "$tree"
ok "owner kept" test -f ".git/worktrees/locked-wt/qoder-worktree.json"
git worktree unlock "$tree"
out=$("$PROBE" main-remove "$tree" worktree-locked-wt "$base" "$W" s1 0)
is "retry after unlock removes" "$(get status)" removed

# 4. Takeover by name: dead PID and ownerPid=0 -> owner; live PID and legacy -> attached; corrupt -> error.
out=$("$PROBE" main-create "$W" take s1)
tree=$(get root)
base=$(get base)
owner_file=".git/worktrees/take/qoder-worktree.json"
# Live PID (this shell) owned by s1 -> s2 attaches, never takes over.
printf '{"version":1,"ownerSessionId":"s1","ownerPid":%d}\n' "$$" >"$owner_file"
out=$("$PROBE" main-create "$W" take s2)
is "live owner -> attached" "$(get lifecycle)" attached
ok "owner still s1" grep -q '"s1"' "$owner_file"
# Legacy record without PID -> s2 attaches.
printf '{"version":1,"ownerSessionId":"s1"}\n' >"$owner_file"
out=$("$PROBE" main-create "$W" take s2)
is "legacy owner -> attached" "$(get lifecycle)" attached
# Corrupt owner -> fails closed.
printf '{corrupt' >"$owner_file"
out=$("$PROBE" main-create "$W" take s2)
is "corrupt owner refused" "$(get error)" GitFailed
# Provably dead PID -> s2 takes over as owner.
(exit 0) &
dead_pid=$!
wait "$dead_pid"
printf '{"version":1,"ownerSessionId":"s1","ownerPid":%d}\n' "$dead_pid" >"$owner_file"
out=$("$PROBE" main-create "$W" take s2)
is "dead pid -> takeover owner" "$(get lifecycle)" owner
ok "owner now s2" grep -q '"s2"' "$owner_file"
# Deactivated owner (ownerPid=0) -> s3 takes over as owner; path attach refused until released.
"$PROBE" main-deactivate "$tree" s2
out=$("$PROBE" main-attach "$tree" "$W" "$W" s3)
is "path refused while deactivated owner present" "$(get error)" Busy
out=$("$PROBE" main-create "$W" take s3)
is "deactivated owner -> takeover owner" "$(get lifecycle)" owner
"$PROBE" main-release "$tree" s3
no "release removes owner file" test -e "$owner_file"
out=$("$PROBE" main-attach "$tree" "$W" "$W" s4)
is "path allowed after release" "$(get lifecycle)" attached
out=$("$PROBE" main-create "$W" take s3)
out=$("$PROBE" main-remove "$tree" worktree-take "$base" "$W" s3 0)
is "taken-over worktree removed" "$(get status)" removed

# 5. Path rules: nested repo on first entry; mid-worktree switch limited to .qoder/worktrees.
mkdir -p "$D/ws/nested"
(cd "$D/ws/nested" && git init -q . && echo n >n && git add n && git commit -qm init && git worktree add -q -b nested-b .qoder/worktrees/n1) 2>/dev/null
out=$("$PROBE" main-attach "$D/ws/nested/.qoder/worktrees/n1" "$D/ws" "$D/ws" s1)
is "nested repo attach allowed on first entry" "$(get root)" "$D/ws/nested/.qoder/worktrees/n1"
git worktree add -q -b ext-b "$D/ext-wt" 2>/dev/null
git worktree add -q -b mgd-b "$W/.qoder/worktrees/mgd-wt" 2>/dev/null
out=$("$PROBE" main-create "$W" active-wt s1)
active=$(get root)
base=$(get base)
out=$("$PROBE" main-attach "$D/ext-wt" "$active" "$W" s1 "$active")
is "mid-worktree switch to non-managed refused" "$(get error)" GitFailed
out=$("$PROBE" main-attach "$W/.qoder/worktrees/mgd-wt" "$active" "$W" s1 "$active")
is "mid-worktree switch to managed allowed" "$(get root)" "$W/.qoder/worktrees/mgd-wt"
mkdir -p "$W/.qoder/worktrees/mgd-wt/sub"
out=$("$PROBE" main-attach "$W/.qoder/worktrees/mgd-wt/sub" "$W" "$W" s1)
is "subdirectory of registered worktree refused" "$(get error)" GitFailed
ok "subdirectory error mentions registration" grep -q "not registered by git" <<<"$(get diag)"
out=$("$PROBE" main-remove "$active" worktree-active-wt "$base" "$W" s1 0)
is "active-wt removed" "$(get status)" removed

# 8. Ignored files, build products, and nested git repositories below ignored dirs.
out=$("$PROBE" main-create "$W" ign-wt s1)
tree=$(get root)
base=$(get base)
mkdir -p "$tree/node_modules/pkg" "$tree/build"
echo m >"$tree/node_modules/pkg/index.js"
echo o >"$tree/build/app.o"
out=$("$PROBE" main-inspect "$tree" "$base" worktree-ign-wt)
is "disposable build products do not block" "$(get ignored_count)" 0
out=$("$PROBE" main-inspect "$tree" "$base" worktree-ign-wt "$tree/build/app.o")
is "explicit Write into build/ is protected" "$(get ignored)" build/app.o
echo S=1 >"$tree/secret.env"
mkdir -p "$tree/build/subrepo"
(cd "$tree/build/subrepo" && git init -q -b main . && echo x >x && git add x && git commit -qm sub) >/dev/null 2>&1
out=$("$PROBE" main-inspect "$tree" "$base" worktree-ign-wt)
is "env and nested repo both listed" "$(get ignored)" "build/subrepo (nested git repository),secret.env"
out=$("$PROBE" main-remove "$tree" worktree-ign-wt "$base" "$W" s1 0)
is "remove without force refuses ignored work" "$(get status)" failed
ok "secret.env preserved" test -f "$tree/secret.env"
out=$("$PROBE" main-remove "$tree" worktree-ign-wt "$base" "$W" s1 1)
is "remove with force removes ignored work" "$(get status)" removed

# 7. Switched branch inside worktree: never delete a branch the session did not create.
git branch -q --no-track user-keep origin/main
out=$("$PROBE" main-create "$W" sw-wt s1)
tree=$(get root)
base=$(get base)
(cd "$tree" && echo s >s.txt && git add s.txt && git commit -qm on-wt && git checkout -q user-keep) >/dev/null 2>&1
out=$("$PROBE" main-inspect "$tree" "$base" worktree-sw-wt)
is "commit on created branch detected after switch" "$(get commits)" 1
out=$("$PROBE" main-remove "$tree" worktree-sw-wt "$base" "$W" s1 1)
is "force remove after switch succeeds" "$(get status)" removed
no "created branch deleted" git show-ref --verify --quiet refs/heads/worktree-sw-wt
ok "user branch preserved" git show-ref --verify --quiet refs/heads/user-keep
}

# ---- run ------------------------------------------------------------------------

# Each group has repositories of its own.
group() {
  "$1"
  cd / && echo "$checks $failures" >"$root/count-$1"
}
for batch in "race changes trouble files" "plain submodules base main_session" "directories interrupted sweep"; do
  for g in $batch; do group "$g" & done
  wait
done
for g in race changes trouble files plain submodules base main_session directories interrupted sweep; do
  read -r c f <"$root/count-$g" || { c=0 f=1; echo "FAIL [$version] $g did not finish"; }
  checks=$((checks + c))
  failures=$((failures + f))
done
PYTHONDONTWRITEBYTECODE=1 python3 "$here/tests/worktree/agents.py" || failures=$((failures + 1))
echo "$((checks - failures))/$checks checks passed with $version"
[ $failures -eq 0 ]
