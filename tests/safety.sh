#!/usr/bin/env bash
# Safety test for buildbroom's artifact cleanup on unix (macOS today).
#
# Builds a throwaway fixture tree, runs buildbroom with --apply and checks that exactly the
# right folders are gone and everything else survives. Exits 1 if any check fails.
#
# Run locally:  bash tests/safety.sh
# BB_BASH picks the shell that runs buildbroom (CI uses /bin/bash to test bash 3.2).

here=$(cd -P -- "$(dirname -- "$0")" && pwd -P) || exit 2
script="$here/../unix/buildbroom.sh"
bb_bash=${BB_BASH:-bash}
# $TMPDIR lives under /private/var, which buildbroom refuses to scan, so use /tmp.
F=${BB_FIXTURE_DIR:-$(mktemp -d /tmp/bb-fixture.XXXXXX)} || exit 2
mkdir -p "$F" && F=$(cd -P -- "$F" && pwd -P) || exit 2
trap 'rm -rf "$F"' EXIT
# buildbroom saves sizes for the next run under the config dir: keep them in the fixture.
export XDG_CONFIG_HOME="$F/xdg"

failed=0
check() {
    # check NAME COMMAND...
    local name=$1; shift
    if "$@"; then printf '  PASS  %s\n' "$name"
    else printf '  FAIL  %s\n' "$name"; failed=$(( failed + 1 )); fi
}
# Helpers called through check(), which shellcheck cannot see.
# shellcheck disable=SC2329
gone() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
# shellcheck disable=SC2329
there() { [ -e "$1" ] || [ -L "$1" ]; }
# shellcheck disable=SC2329
not_in() { ! grep -qF -- "$1" <<<"$2"; }
# Set everything under a path (symlinks excluded, so they stay fresh) to an old date.
set_old() { find -P "$1" ! -type l -exec touch -t 202001010000 {} +; }
bb() {
    "$bb_bash" "$script" --mode artifacts --roots "$F" --config "$F/none.json" "$@" || {
        echo "buildbroom exited with $?"; exit 1; }
}

mkdir -p "$F/repo/node_modules/lodash" "$F/repo/node_modules/pkg-a" "$F/repo/bin/Debug/net8" \
    "$F/repo/obj" "$F/repo/dist" "$F/repo/build" "$F/shared/pkg" "$F/nogit/node_modules/x"

echo SOURCE > "$F/shared/pkg/index.js"
echo '{}' > "$F/repo/package.json"
echo '<Project/>' > "$F/repo/app.csproj"
echo '[package]' > "$F/repo/Cargo.toml"
head -c 10000 /dev/zero > "$F/repo/node_modules/lodash/a.js"
echo '{}' > "$F/repo/node_modules/pkg-a/package.json"     # a package, not a project
echo o > "$F/repo/obj/o.txt"
echo committed > "$F/repo/dist/out.js"
echo dll > "$F/repo/bin/Debug/net8/app.dll"
echo 'no marker next to this build folder' > "$F/repo/build/script.sh"
printf 'node_modules/\nbin/\nobj/\ntarget\n' > "$F/repo/.gitignore"
echo '{}' > "$F/nogit/package.json"
echo y > "$F/nogit/node_modules/x/i.js"
ln -s "$F/shared/pkg" "$F/repo/node_modules/shared-pkg"   # pnpm / workspace style link
ln -s "$F/shared" "$F/repo/target"                         # artifact name, but a symlink

git -C "$F/repo" init -q
git -C "$F/repo" add -A
git -C "$F/repo" -c user.name=test -c user.email=test@example.com commit -qm init

for p in "$F/repo/node_modules" "$F/repo/obj" "$F/repo/dist" "$F/repo/bin" "$F/nogit/node_modules" "$F/shared"; do
    set_old "$p"
done
touch "$F/repo/bin/Debug/net8/app.dll"                      # recent file deep inside bin

printf '\n== dry run deletes nothing\n'
bb
check 'dry run: obj still there'           there "$F/repo/obj"
check 'dry run: node_modules still there'  there "$F/repo/node_modules"

printf '\n== --apply (node_modules has a fresh symlink, so it is kept at 7 days)\n'
bb --apply
check 'old ignored obj deleted'            gone  "$F/repo/obj"
check 'bin kept: recent file deep inside'  there "$F/repo/bin/Debug/net8/app.dll"
check 'tracked dist kept'                  there "$F/repo/dist/out.js"
check 'build without a marker kept'        there "$F/repo/build/script.sh"
check 'non-git node_modules kept'          there "$F/nogit/node_modules"
check 'node_modules kept (fresh symlink)'  there "$F/repo/node_modules"

printf '\n== --apply --older-than-days 0, bin excluded\n'
bb --apply --older-than-days 0 --exclude '*/bin'
check 'node_modules deleted'               gone  "$F/repo/node_modules"
check 'symlink target (real source) survives' there "$F/shared/pkg/index.js"
check 'excluded bin kept'                  there "$F/repo/bin"
check 'tracked dist still kept'            there "$F/repo/dist/out.js"
check 'non-git node_modules still kept'    there "$F/nogit/node_modules"
check 'symlinked target is not a candidate' there "$F/repo/target"

printf '\n== tool folders under a root are never scanned (--no-git-check)\n'
mkdir -p "$F/home/Library/app/node_modules/m" "$F/home/.nvm/v20/lib/node_modules/n" "$F/home/code/node_modules/c"
for d in "$F/home/Library/app" "$F/home/.nvm/v20/lib" "$F/home/code"; do echo '{}' > "$d/package.json"; done
set_old "$F/home"
HOME="$F/home" "$bb_bash" "$script" --mode artifacts --roots "$F/home" --config "$F/none.json" \
    --apply --older-than-days 0 --no-git-check >/dev/null
check 'node_modules under ~/Library kept'  there "$F/home/Library/app/node_modules"
check 'node_modules under ~/.nvm kept'     there "$F/home/.nvm/v20/lib/node_modules"
check 'node_modules in a project deleted'  gone  "$F/home/code/node_modules"

printf '\n== a Flutter SDK checkout on PATH is never scanned\n'
sdk="$F/home/sdk/flutter"
mkdir -p "$sdk/bin" "$sdk/packages/flutter_tools/.dart_tool" "$F/home/app/.dart_tool"
printf '#!/bin/sh\n' > "$sdk/bin/flutter"; chmod +x "$sdk/bin/flutter"
echo 'name: flutter_tools' > "$sdk/packages/flutter_tools/pubspec.yaml"
echo 'name: app' > "$F/home/app/pubspec.yaml"
set_old "$F/home"
PATH="$sdk/bin:$PATH" "$bb_bash" "$script" --mode artifacts --roots "$F/home" --config "$F/none.json" \
    --apply --older-than-days 0 --no-git-check >/dev/null
check '.dart_tool inside the SDK kept'     there "$sdk/packages/flutter_tools/.dart_tool"
check '.dart_tool in an app deleted'       gone  "$F/home/app/.dart_tool"

printf '\n== a root under ~/Library is refused (any letter case)\n'
out=$("$bb_bash" "$script" --mode artifacts --roots "$HOME/Library" --config "$F/none.json" 2>&1)
check 'Library root skipped'               grep -q 'tool/system folder, skipped' <<<"$out"
out=$("$bb_bash" "$script" --mode artifacts --roots "$HOME/library" --config "$F/none.json" 2>&1)
check 'library root skipped'               grep -q 'tool/system folder, skipped' <<<"$out"

printf '\n== default mode without roots does not scan the current folder\n'
out=$(cd "$F/repo" && "$bb_bash" "$script" --config "$F/none.json" 2>&1)
check 'artifacts skipped without roots'    grep -q 'Artifacts skipped' <<<"$out"

printf '\n== roots come from the config file\n'
mkdir -p "$F/cfgroot"
printf '{ "roots": ["%s"], "olderThanDays": 3 }\n' "$F/cfgroot" > "$F/config.json"
out=$(cd / && "$bb_bash" "$script" --mode artifacts --config "$F/config.json" 2>&1)
check 'config root scanned'                grep -qF "Scanning $F/cfgroot" <<<"$out"

printf '\n== Docker build cache is measured from docker system df (fake docker, isolated HOME and PATH)\n'
# Only the fake docker and the base system tools are on PATH, and HOME is a fixture, so
# --apply in caches mode cannot touch any real cache on this machine.
fake="$F/fakebin"; state="$F/docker-state"
mkdir -p "$fake" "$state" "$F/dhome"
cat > "$fake/docker" <<'EOF'
#!/bin/sh
case "$1 $2" in
    "info "*) exit 0 ;;
    "system df")
        [ -f "$BB_DOCKER_STATE/fail" ] && { echo 'Error: failed to get snapshot usage' >&2; exit 1; }
        r=1.5GB; [ -f "$BB_DOCKER_STATE/pruned" ] && r=0B
        printf 'Images|1.2GB (50%%)\nContainers|0B (0%%)\nLocal Volumes|3GB (100%%)\nBuild Cache|%s\n' "$r" ;;
    "builder prune") touch "$BB_DOCKER_STATE/pruned" ;;
esac
EOF
chmod +x "$fake/docker"
dbb() {
    HOME="$F/dhome" PATH="$fake:/usr/bin:/bin:/usr/sbin:/sbin" BB_DOCKER_STATE="$state" \
        "$bb_bash" "$script" --mode caches --config "$F/none.json" "$@" 2>&1
}
out=$(dbb)
check 'dry run reports 1.5 GB build cache' grep -qE '1\.40 GB +would clean +Docker build cache' <<<"$out"
check 'dry run does not prune'             gone "$state/pruned"
out=$(dbb --apply)
check 'apply prunes the build cache'       there "$state/pruned"
check 'apply reports what was freed'       grep -qE '1\.40 GB +cleaned +Docker build cache' <<<"$out"
rm -f "$state/pruned"; touch "$state/fail"
out=$(dbb); rc=$?
check 'a failing docker system df is not fatal' [ "$rc" = 0 ]
check 'no Docker row when df fails'        not_in 'Docker build cache' "$out"

printf '\n== stale git worktrees are reported, never removed\n'
w="$F/wt"; mkdir -p "$w"
g() { local d=$1; shift; git -C "$d" -c user.name=test -c user.email=test@example.com "$@"; }
git -C "$w" init -q -b main main
echo a > "$w/main/a.txt"; g "$w/main" add -A; g "$w/main" commit -qm init
git -C "$w/main" worktree add -q -b merged-feature "$w/merged"            # nothing new: merged into main
git -C "$w/main" worktree add -q -b old-feature "$w/old"
echo b > "$w/old/b.txt"; g "$w/old" add -A
GIT_COMMITTER_DATE='2020-01-01T00:00:00' g "$w/old" commit -qm old --date '2020-01-01T00:00:00'
echo wip > "$w/old/wip.txt"                                                 # uncommitted work
git -C "$w/main" worktree add -q -b gone-feature "$w/gone"; rm -rf "$w/gone"  # folder deleted by hand
git -C "$w/main" worktree add -q -b active "$w/active"
echo c > "$w/active/c.txt"; g "$w/active" add -A; g "$w/active" commit -qm fresh
out=$("$bb_bash" "$script" --mode worktrees --roots "$w" --config "$F/none.json" 2>&1)
check 'merged worktree reported'           grep -qE "merged into main +$w/merged" <<<"$out"
check 'old worktree reported with its age' grep -qE "last commit [0-9]+ d ago; HAS UNCOMMITTED CHANGES +$w/old" <<<"$out"
check 'gone worktree reported'             grep -qE "folder is gone \\(git worktree prune\\) +$w/gone" <<<"$out"
check 'active worktree not reported'       not_in "$w/active" "$out"
check 'main worktree not reported'         not_in "  $w/main" "$out"
check 'removal hint shown'                 grep -qF 'git worktree remove <path>' <<<"$out"
"$bb_bash" "$script" --mode all --roots "$w" --config "$F/none.json" --apply --older-than-days 0 >/dev/null 2>&1
check 'apply does not remove a worktree'   there "$w/merged/a.txt"
check 'apply keeps uncommitted work'       there "$w/old/wip.txt"
check 'apply does not prune git metadata'  grep -q 'prunable' <<<"$(git -C "$w/main" worktree list --porcelain)"

printf '\n== --json prints only valid JSON on stdout\n'
j="$F/json"; odd="$j/we\"ird\\dir"
mkdir -p "$odd/node_modules/x"; echo '{}' > "$odd/package.json"; set_old "$odd/node_modules"
"$bb_bash" "$script" --json --mode artifacts --roots "$j" --no-git-check --config "$F/none.json" \
    >"$F/out.json" 2>"$F/err.txt"; rc=$?
jget() { plutil -extract "$1" raw -o - "$F/out.json" 2>/dev/null; }
check 'exit code 0'                        [ "$rc" = 0 ]
check 'stdout is valid JSON'               plutil -convert json -o /dev/null "$F/out.json"
check 'progress went to stderr'            grep -q 'DRY RUN' "$F/err.txt"
check 'no table on stdout'                 not_in 'Reclaimable:' "$(cat "$F/out.json")"
check 'apply is false in a dry run'        [ "$(jget apply)" = false ]
check 'quote and backslash survive'        [ "$(jget items.0.path)" = "$odd/node_modules" ]
check 'artifact status'                    [ "$(jget items.0.status)" = 'would delete' ]
check 'newestWrite is ISO 8601 UTC'        grep -qE '^2020-01-0[12]T[0-9:]{8}Z$|^2019-12-31T[0-9:]{8}Z$' <<<"$(jget items.0.newestWrite)"
check 'nothing deleted by --json'          there "$odd/node_modules/x"

printf '\n== --schedule writes a launch agent and runs nothing (fake HOME and launchctl)\n'
sh_home="$F/shome"; sfake="$F/sfakebin"; calls="$F/launchctl.log"
mkdir -p "$sh_home" "$sfake" "$F/sched/A&B/proj/node_modules/m"
printf '#!/bin/sh\necho "$*" >> %s\n' "'$calls'" > "$sfake/launchctl"; chmod +x "$sfake/launchctl"
echo '{}' > "$F/sched/A&B/proj/package.json"; set_old "$F/sched"
agent="$sh_home/Library/LaunchAgents/local.buildbroom.plist"
sbb() { HOME="$sh_home" PATH="$sfake:$PATH" "$bb_bash" "$script" --config "$F/none.json" "$@" 2>&1; }
sched_args() {   # the scheduled command line, one argument per line
    local i=0 v
    while v=$(plutil -extract "ProgramArguments.$i" raw -o - "$agent" 2>/dev/null); do
        printf '%s\n' "$v"; i=$(( i + 1 ))
    done
}
out=$(sbb --schedule); rc=$?
check 'schedule exits 0'                   [ "$rc" = 0 ]
check 'agent is a valid plist'             plutil -lint -s "$agent"
check 'default is --mode caches'           [ "$(sched_args | sed -n 3,4p | tr '\n' ' ')" = '--mode caches ' ]
check 'scheduled run always applies'       [ "$(sched_args | tail -n 1)" = '--apply' ]
check 'no roots in a caches schedule'      not_in '--roots' "$(sched_args)"
check 'PATH is kept for the agent'         [ "$(plutil -extract EnvironmentVariables.PATH raw -o - "$agent")" = "$sfake:$PATH" ]
check 'launchctl bootstrap called'         grep -q '^bootstrap gui/' "$calls"
out=$(sbb --schedule --mode artifacts); rc=$?
check 'artifacts schedule without roots refused' [ "$rc" != 0 ]
check 'refusal explains why'               grep -q 'needs --roots' <<<"$out"
out=$(cd "$F/sched" && sbb --schedule --mode artifacts --roots 'A&B' --no-git-check --older-than-days 0)
check 'relative root stored as absolute, & escaped' grep -qxF "$F/sched/A&B" <<<"$(sched_args)"
check 'options kept'                       grep -qx -- '--no-git-check' <<<"$(sched_args)"
check 'schedule itself deleted nothing'    there "$F/sched/A&B/proj/node_modules/m"
out=$(sbb --unschedule)
check 'unschedule removes the agent'       gone "$agent"
check 'launchctl bootout called'           grep -q '^bootout gui/.*/local.buildbroom$' "$calls"
out=$(sbb --unschedule)
check 'unschedule twice is fine'           grep -q 'No scheduled run found' <<<"$out"

printf '\n== config watch paths are reported, and growth since the last run is shown\n'
grow="$F/grow dir"; mkdir -p "$grow" "$F/whome"
printf '{ "watch": ["%s"] }\n' "$grow" > "$F/watch.json"
wbb() {
    HOME="$F/whome" PATH="/usr/bin:/bin:/usr/sbin:/sbin" XDG_CONFIG_HOME="$F/wxdg" \
        "$bb_bash" "$script" --mode caches --config "$F/watch.json" 2>&1
}
dd if=/dev/zero of="$grow/a.bin" bs=1048576 count=5 2>/dev/null
out=$(wbb)
check 'watch path reported'                grep -qF "report only  $grow" <<<"$out"
check 'no growth on the first run'         not_in 'Grew most' "$out"
check 'sizes saved for the next run'       grep -qF "watch||$grow" "$F/wxdg/buildbroom/last-run.tsv"
dd if=/dev/zero of="$grow/b.bin" bs=1048576 count=20 2>/dev/null
out=$(wbb)
check 'growth shown on the next run'       grep -qE '\+20 MB +watch +'"$grow"'$' <<<"$out"
HOME="$F/whome" PATH="/usr/bin:/bin:/usr/sbin:/sbin" XDG_CONFIG_HOME="$F/wxdg" \
    "$bb_bash" "$script" --mode caches --config "$F/watch.json" --json >"$F/w.json" 2>/dev/null
check 'JSON previousBytes is set'          grep -qE '"kind": "watch".*"previousBytes": 26214400,' "$F/w.json"
check 'JSON lastRun is set'                grep -qE '^20[0-9-]{8}T' <<<"$(plutil -extract lastRun raw -o - "$F/w.json")"
out=$(wbb)
check 'no growth when nothing changed'     not_in 'Grew most' "$out"

printf '\n== unknown options are rejected\n'
# shellcheck disable=SC2329
rejects() { ! "$bb_bash" "$script" "$@" >/dev/null 2>&1; }
check 'unknown option rejected'            rejects --bogus
check 'bad --mode rejected'                rejects --mode everything

if [ "$failed" -gt 0 ]; then printf '\n%s check(s) failed\n' "$failed"; exit 1; fi
printf '\nAll checks passed\n'
exit 0
