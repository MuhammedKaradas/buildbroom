#!/usr/bin/env bash
# Safety test for buildbroom on unix (macOS and Linux).
#
# Builds a throwaway fixture tree, runs buildbroom with --apply and checks that exactly the
# right folders are gone and everything else survives. Exits 1 if any check fails.
#
# Run locally:  bash tests/safety.sh
# BB_BASH picks the shell that runs buildbroom (CI uses /bin/bash to test bash 3.2).
# BB_TEST_OS picks the platform checks (Darwin or Linux; default: uname -s).

here=$(cd -P -- "$(dirname -- "$0")" && pwd -P) || exit 2
script="$here/../unix/buildbroom.sh"
bb_bash=$(command -v "${BB_BASH:-bash}") || exit 2
# $TMPDIR lives under /private/var, which buildbroom refuses to scan, so use /tmp.
F=${BB_FIXTURE_DIR:-$(mktemp -d /tmp/bb-fixture.XXXXXX)} || exit 2
mkdir -p "$F" && F=$(cd -P -- "$F" && pwd -P) || exit 2
trap 'rm -rf "$F"' EXIT
# buildbroom saves sizes for the next run under the config dir: keep them in the fixture.
export XDG_CONFIG_HOME="$F/xdg"
# HOME is a fixture folder for the whole test, so no run can reach your real caches.
# Never run --apply in caches or all mode outside cbb (below): tools such as brew and
# docker clean their own data whatever HOME is.
export HOME="$F/home0"
mkdir -p "$HOME/Library"
# Stand-ins for every tool a cache cleanup calls. cbb runs buildbroom with an empty
# environment and these first on PATH, so no real tool (docker, npm, go, brew ...) is ever
# called and no variable such as GOCACHE or DOCKER_HOST leaks in.
stubs="$F/stubs"; mkdir -p "$stubs"
for t in docker npm yarn pnpm go dotnet brew pod pip pip3 xcodebuild; do
    printf '#!/bin/sh\nexit 0\n' > "$stubs/$t"; chmod +x "$stubs/$t"
done
# cbb HOME EXTRA_PATH ARGS...: caches run in an empty environment.
cbb() {
    local h=$1 extra=$2; shift 2
    env -i HOME="$h" PATH="${extra:+$extra:}$stubs:/usr/bin:/bin:/usr/sbin:/sbin" LC_ALL=C \
        XDG_CONFIG_HOME="${CBB_XDG:-$XDG_CONFIG_HOME}" BB_TMP_DIR="$BB_TMP_DIR" BB_DOCKER_STATE="${BB_DOCKER_STATE:-}" \
        "$bb_bash" "$script" --mode caches "$@"
}
# Caches follow XDG on Linux: with a fake HOME they must resolve inside it. /tmp cleanup
# (Linux) looks at an empty fixture folder, never at the real /tmp.
unset XDG_CACHE_HOME XDG_DATA_HOME
export BB_TMP_DIR="$F/tmpdir"
mkdir -p "$BB_TMP_DIR"
os=${BB_TEST_OS:-$(uname -s)}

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
# One value from a JSON file: jx FILE KEY.PATH (plutil on macOS, python3 elsewhere).
jx() {
    if have plutil; then plutil -extract "$2" raw -o - "$1" 2>/dev/null; return; fi
    python3 - "$1" "$2" <<'PY' 2>/dev/null
import json, sys
v = json.load(open(sys.argv[1]))
for k in sys.argv[2].split('.'):
    v = v[int(k)] if isinstance(v, list) else v[k]
if v is None: sys.exit(1)
print(str(v).lower() if isinstance(v, bool) else v)
PY
}
# shellcheck disable=SC2329  # called through check()
json_ok() {
    if have plutil; then plutil -convert json -o /dev/null "$1"; else python3 -m json.tool "$1" >/dev/null; fi
}
have() { command -v "$1" >/dev/null 2>&1; }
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
printf 'node_modules/\nbin/\nobj/\ntarget\ndist/\n' > "$F/repo/.gitignore"
echo '{}' > "$F/nogit/package.json"
echo y > "$F/nogit/node_modules/x/i.js"
ln -s "$F/shared/pkg" "$F/repo/node_modules/shared-pkg"   # pnpm / workspace style link
ln -s "$F/shared" "$F/repo/target"                         # artifact name, but a symlink

git -C "$F/repo" init -q
git -C "$F/repo" add -A
git -C "$F/repo" add -f dist                               # ignored, but its files are tracked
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
if [ "$os" = Darwin ]; then tool_dir="$F/home/Library/app"; else tool_dir="$F/home/.local/share/app"; fi
mkdir -p "$tool_dir/node_modules/m" "$F/home/.nvm/v20/lib/node_modules/n" "$F/home/code/node_modules/c"
for d in "$tool_dir" "$F/home/.nvm/v20/lib" "$F/home/code"; do echo '{}' > "$d/package.json"; done
set_old "$F/home"
HOME="$F/home" "$bb_bash" "$script" --mode artifacts --roots "$F/home" --config "$F/none.json" \
    --apply --older-than-days 0 --no-git-check >/dev/null
check "node_modules under ${tool_dir#"$F/home/"} kept" there "$tool_dir/node_modules"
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

if [ "$os" = Darwin ]; then
    printf '\n== a root under ~/Library is refused (any letter case)\n'
    out=$("$bb_bash" "$script" --mode artifacts --roots "$HOME/Library" --config "$F/none.json" 2>&1)
    check 'Library root skipped'           grep -q 'tool/system folder, skipped' <<<"$out"
    out=$("$bb_bash" "$script" --mode artifacts --roots "$HOME/library" --config "$F/none.json" 2>&1)
    check 'library root skipped'           grep -q 'tool/system folder, skipped' <<<"$out"
else
    printf '\n== system and tool roots are refused\n'
    mkdir -p "$F/home/.local/share"
    out=$(HOME="$F/home" "$bb_bash" "$script" --mode artifacts --roots "$F/home/.local/share" --config "$F/none.json" 2>&1)
    check 'home .local/share root skipped'    grep -q 'tool/system folder, skipped' <<<"$out"
    out=$("$bb_bash" "$script" --mode artifacts --roots /usr/lib --config "$F/none.json" 2>&1)
    check '/usr/lib root skipped'          grep -q 'tool/system folder, skipped' <<<"$out"
fi

printf '\n== default mode without roots does not scan the current folder\n'
out=$(cd "$F/repo" && "$bb_bash" "$script" --config "$F/none.json" 2>&1)
check 'artifacts skipped without roots'    grep -q 'Artifacts skipped' <<<"$out"

printf '\n== roots come from the config file\n'
# Run from an empty folder: if the config were not read, only that folder gets scanned.
mkdir -p "$F/cfgroot" "$F/empty"
printf '{ "roots": ["%s"], "olderThanDays": 3 }\n' "$F/cfgroot" > "$F/config.json"
out=$(cd "$F/empty" && "$bb_bash" "$script" --mode artifacts --config "$F/config.json" 2>&1)
check 'config root scanned'                grep -qF "Scanning $F/cfgroot" <<<"$out"
mkdir -p "$F/cfg \"q\" root"
printf '{ "exclude": [], "roots": [ "%s/cfg \\"q\\" root" ],\n  "other": { "roots": ["/nope"] } }\n' "$F" > "$F/config2.json"
out=$(cd "$F/empty" && "$bb_bash" "$script" --mode artifacts --config "$F/config2.json" 2>&1)
check 'escaped quotes in a config root'    grep -qF "Scanning $F/cfg \"q\" root" <<<"$out"
check 'nested keys are not read as roots'  not_in '/nope' "$out"
printf '{ "roots": ["D:\\code"], }\n' > "$F/bad.json"
out=$(cd "$F/empty" && "$bb_bash" "$script" --mode artifacts --config "$F/bad.json" 2>&1)
rc=0; out=$(cd "$F/empty" && "$bb_bash" "$script" --mode artifacts --config "$F/bad.json" 2>&1) || rc=$?
check 'invalid config stops the run'       [ "$rc" != 0 ]
check 'invalid config is reported'         grep -qF "could not read config $F/bad.json" <<<"$out"
check 'nothing scanned with a bad config'  not_in 'Scanning' "$out"
printf '{ "roots": ["%s/cfgroot", "/a\\n/"] }\n' "$F" > "$F/nl.json"
rc=0; out=$(cd "$F/empty" && "$bb_bash" "$script" --mode artifacts --config "$F/nl.json" 2>&1) || rc=$?
check 'a root with a line break is refused' [ "$rc" != 0 ]
check 'and / is never scanned'             not_in 'Scanning / ' "$out"

printf '\n== the JSON config reader (plain awk, used on Linux) on this awk\n'
# shellcheck disable=SC2016  # code for the child shell
jr() { "$bb_bash" -c '. "$1"; shift; json_config "$@"' _ "$here/../unix/lib/common.sh" "$@"; }
# shellcheck disable=SC2329  # called through check()
jr_bad() { ! jr valid "$1"; }
printf '{"a": ["x\\u00e7\\ud83d\\ude00", "q\\"b\\\\"], "n": 7, "o": {"a": ["no"]}}' > "$F/r1.json"
check 'valid JSON accepted'                jr valid "$F/r1.json"
check '\u escapes and surrogates decoded'  [ "$(jr list "$F/r1.json" a)" = $'x\303\247\360\237\230\200\nq"b\\' ]
check 'numbers read as scalars'            [ "$(jr scalar "$F/r1.json" n)" = 7 ]
check 'nested keys ignored'                [ "$(jr list "$F/r1.json" o)" = '' ]
for bad in '{"a":1,}' '{"a":"D:\code"}' '[1]' '{"a":1} x' '{"a":' '{"a":01}' '{"a":"\ud800"}' '{"a":[1 2]}'; do
    printf '%s' "$bad" > "$F/rb.json"
    check "invalid JSON refused: $bad"      jr_bad "$F/rb.json"
done

printf '\n== excludes match through ~ and symlinked roots, and config excludes always apply\n'
mkdir -p "$F/xreal/keep/node_modules/k" "$F/xreal/drop/node_modules/d" "$HOME/xcode/keep/node_modules/k"
for d in "$F/xreal/keep" "$F/xreal/drop" "$HOME/xcode/keep"; do echo '{}' > "$d/package.json"; done
ln -s "$F/xreal" "$F/xlink"
set_old "$F/xreal"; set_old "$HOME/xcode"
printf '{ "exclude": ["*/drop/*"] }\n' > "$F/xcfg.json"
"$bb_bash" "$script" --mode artifacts --roots "$F/xlink" --config "$F/xcfg.json" --exclude "$F/xlink/keep/*" \
    --no-git-check --older-than-days 0 --apply >/dev/null 2>&1
check 'exclude through a symlinked root'   there "$F/xreal/keep/node_modules/k"
check 'config exclude kept next to --exclude' there "$F/xreal/drop/node_modules/d"
# shellcheck disable=SC2088  # the literal ~ is what is tested
"$bb_bash" "$script" --mode artifacts --roots "$HOME/xcode" --config "$F/none.json" --exclude '~/xcode/keep/*' \
    --no-git-check --older-than-days 0 --apply >/dev/null 2>&1
check 'exclude with ~'                     there "$HOME/xcode/keep/node_modules/k"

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
dbb() { BB_DOCKER_STATE="$state" cbb "$F/dhome" "$fake" --config "$F/none.json" "$@" 2>&1; }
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
echo m > "$w/main/m.txt"; g "$w/main" add -A; g "$w/main" commit -qm 'main moves on'
git -C "$w/main" worktree add -q -b just-created "$w/fresh"               # at main's tip, made just now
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
check 'new worktree at the tip not reported' not_in "$w/fresh" "$out"
check 'main worktree not reported'         not_in "  $w/main" "$out"
check 'removal hint shown'                 grep -qF 'git worktree remove <path>' <<<"$out"
"$bb_bash" "$script" --mode artifacts --roots "$w" --config "$F/none.json" --apply --older-than-days 0 >/dev/null 2>&1
check 'apply does not remove a worktree'   there "$w/merged/a.txt"
check 'apply keeps uncommitted work'       there "$w/old/wip.txt"
check 'apply does not prune git metadata'  grep -q 'prunable' <<<"$(git -C "$w/main" worktree list --porcelain)"

printf '\n== --json prints only valid JSON on stdout\n'
j="$F/json"; odd="$j/we\"ird\\dir"
mkdir -p "$odd/node_modules/x"; echo '{}' > "$odd/package.json"; set_old "$odd/node_modules"
"$bb_bash" "$script" --json --mode artifacts --roots "$j" --no-git-check --config "$F/none.json" \
    >"$F/out.json" 2>"$F/err.txt"; rc=$?
jget() { jx "$F/out.json" "$1"; }
check 'exit code 0'                        [ "$rc" = 0 ]
check 'stdout is valid JSON'               json_ok "$F/out.json"
check 'progress went to stderr'            grep -q 'DRY RUN' "$F/err.txt"
check 'no table on stdout'                 not_in 'Reclaimable:' "$(cat "$F/out.json")"
check 'apply is false in a dry run'        [ "$(jget apply)" = false ]
check 'quote and backslash survive'        [ "$(jget items.0.path)" = "$odd/node_modules" ]
check 'artifact status'                    [ "$(jget items.0.status)" = 'would delete' ]
check 'newestWrite is ISO 8601 UTC'        grep -qE '^2020-01-0[12]T[0-9:]{8}Z$|^2019-12-31T[0-9:]{8}Z$' <<<"$(jget items.0.newestWrite)"
check 'nothing deleted by --json'          there "$odd/node_modules/x"

if [ "$os" = Darwin ]; then
    printf '\n== --schedule writes a launch agent and runs nothing (fake HOME and launchctl)\n'
    sh_home="$F/shome"; sfake="$F/sfakebin"; calls="$F/launchctl.log"
    mkdir -p "$sh_home" "$sfake" "$F/sched/A&B<x>/proj/node_modules/m"
    printf '#!/bin/sh\necho "$*" >> %s\n' "'$calls'" > "$sfake/launchctl"; chmod +x "$sfake/launchctl"
    echo '{}' > "$F/sched/A&B<x>/proj/package.json"; set_old "$F/sched"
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
    out=$(cd "$F/sched" && sbb --schedule --mode artifacts --roots 'A&B<x>' --no-git-check --older-than-days 0)
    check 'relative root stored as absolute, & < > escaped' grep -qxF "$F/sched/A&B<x>" <<<"$(sched_args)"
    check 'options kept'                       grep -qx -- '--no-git-check' <<<"$(sched_args)"
    check 'schedule itself deleted nothing'    there "$F/sched/A&B<x>/proj/node_modules/m"
    out=$(sbb --unschedule)
    check 'unschedule removes the agent'       gone "$agent"
    check 'launchctl bootout called'           grep -q '^bootout gui/.*/local.buildbroom$' "$calls"
    out=$(sbb --unschedule)
    check 'unschedule twice is fine'           grep -q 'No scheduled run found' <<<"$out"
else
    printf '\n== --schedule writes a systemd user timer and runs nothing (fake systemctl)\n'
    sfake="$F/sfakebin"; calls="$F/systemctl.log"; units="$XDG_CONFIG_HOME/systemd/user"
    # shellcheck disable=SC2016  # a literal $ in the folder name
    sroot='A&B %x "q" $v \b'
    mkdir -p "$sfake" "$F/sched/$sroot/proj/node_modules/m"
    printf '#!/bin/sh\necho "$*" >> %s\n' "'$calls'" > "$sfake/systemctl"; chmod +x "$sfake/systemctl"
    echo '{}' > "$F/sched/$sroot/proj/package.json"; set_old "$F/sched"
    sbb() { PATH="$sfake:$PATH" "$bb_bash" "$script" --config "$F/none.json" "$@" 2>&1; }
    out=$(sbb --schedule); rc=$?
    check 'schedule exits 0'               [ "$rc" = 0 ]
    check 'service unit written'           grep -q '^ExecStart=' "$units/buildbroom.service"
    check 'timer is weekly and persistent' grep -q '^Persistent=true' "$units/buildbroom.timer"
    check 'default is --mode caches'       grep -qE '^ExecStart=.* "--mode" "caches" .*"--apply"$' "$units/buildbroom.service"
    check 'timer enabled'                  grep -q '^--user enable --now buildbroom.timer' "$calls"
    out=$(sbb --schedule --mode artifacts); rc=$?
    check 'artifacts schedule without roots refused' [ "$rc" != 0 ]
    check 'refusal explains why'           grep -q 'needs --roots' <<<"$out"
    out=$(cd "$F/sched" && sbb --schedule --mode artifacts --roots "$sroot" --no-git-check --older-than-days 0)
    check 'root stored as absolute, % " $ \ escaped' grep -qF "\"$F/sched/A&B %%x \\\"q\\\" \$\$v \\\\b\"" "$units/buildbroom.service"
    check 'PATH kept in Environment='      grep -qF "Environment=\"PATH=$sfake:" "$units/buildbroom.service"
    check 'options kept'                   grep -qF '"--no-git-check"' "$units/buildbroom.service"
    check 'schedule itself deleted nothing' there "$F/sched/$sroot/proj/node_modules/m"
    out=$(sbb --unschedule)
    check 'unschedule removes the units'   gone "$units/buildbroom.timer"
    check 'timer disabled'                 grep -q '^--user disable --now buildbroom.timer' "$calls"
    out=$(sbb --unschedule)
    check 'unschedule twice is fine'       grep -q 'No scheduled run found' <<<"$out"
    # A systemctl that finds no user session (WSL without systemd): the real one is never called.
    nofake="$F/nosystemd"; mkdir -p "$nofake"
    printf '#!/bin/sh\necho "Failed to connect to bus" >&2\nexit 1\n' > "$nofake/systemctl"; chmod +x "$nofake/systemctl"
    out=$(PATH="$nofake:$PATH" "$bb_bash" "$script" --config "$F/none.json" --schedule 2>&1); rc=$?
    check 'no systemd: schedule refused'   [ "$rc" != 0 ]
    check 'no systemd: command line shown' grep -qE -- '--mode caches .*--apply' <<<"$out"
fi

printf '\n== config watch paths are reported, and growth since the last run is shown\n'
grow="$F/grow dir"; mkdir -p "$grow" "$F/whome"
printf '{ "watch": ["%s"] }\n' "$grow" > "$F/watch.json"
wbb() { CBB_XDG="$F/wxdg" cbb "$F/whome" '' --config "$F/watch.json" 2>&1; }
dd if=/dev/zero of="$grow/a.bin" bs=1048576 count=5 2>/dev/null
out=$(wbb)
check 'watch path reported'                grep -qF "report only  $grow" <<<"$out"
check 'no growth on the first run'         not_in 'Grew most' "$out"
check 'sizes saved for the next run'       grep -qF "watch||$grow" "$F/wxdg/buildbroom/last-run.tsv"
dd if=/dev/zero of="$grow/b.bin" bs=1048576 count=20 2>/dev/null
out=$(wbb)
check 'growth shown on the next run'       grep -qE '\+20 MB +watch +'"$grow"'$' <<<"$out"
CBB_XDG="$F/wxdg" cbb "$F/whome" '' --config "$F/watch.json" --json >"$F/w.json" 2>/dev/null
# 25 MB of files, plus the folder's own block on some file systems (4 KB on ext4).
check 'JSON previousBytes is set'          grep -qE '"kind": "watch".*"previousBytes": 262[0-9]{5},' "$F/w.json"
check 'JSON lastRun is set'                grep -qE '^20[0-9-]{8}T' <<<"$(jx "$F/w.json" lastRun)"
out=$(wbb)
check 'no growth when nothing changed'     not_in 'Grew most' "$out"

if [ "$os" = Linux ]; then
    printf '\n== your old /tmp entries are removed, sockets, links and fresh ones are kept\n'
    t="$BB_TMP_DIR"
    mkdir -p "$t/old-dir/sub" "$t/fresh-dir" "$t/with-pipe" "$t/tmux-1000" "$F/tmp-target"
    echo x > "$t/old-dir/sub/f"; echo x > "$t/old-file"; echo x > "$t/fresh-dir/f"
    echo x > "$t/tmux-1000/default"; echo keep > "$F/tmp-target/f"
    mkfifo "$t/with-pipe/fifo" "$t/old-fifo"
    mkdir -p "$t/-rf old" "$t/line
break"
    echo x > "$t/-rf old/f"; echo x > "$t/line
break/f"
    ln -s "$F/tmp-target" "$t/old-link"
    for p in "$t/old-dir" "$t/old-file" "$t/with-pipe" "$t/tmux-1000" "$F/tmp-target" "$t/-rf old" "$t/line
break"; do set_old "$p"; done
    touch -t 202001010000 "$t/old-fifo"
    touch -h -t 202001010000 "$t/old-link"                  # an old link: kept because it is a link
    tbb() { cbb "$F/thome" '' --config "$F/none.json" "$@" 2>&1; }
    mkdir -p "$F/thome"
    out=$(tbb)
    check 'dry run reports the old entries' grep -qE 'would clean +Your .* entries untouched for 7 days' <<<"$out"
    check 'dry run removes nothing'        there "$t/old-dir/sub/f"
    tbb --apply >/dev/null
    check 'old folder removed'             gone "$t/old-dir"
    check 'old file removed'               gone "$t/old-file"
    check 'fresh folder kept'              there "$t/fresh-dir/f"
    check 'folder with a pipe kept'        there "$t/with-pipe/fifo"
    check 'tmux folder kept'               there "$t/tmux-1000/default"
    check 'symlink kept'                   there "$t/old-link"
    check 'symlink target kept'            there "$F/tmp-target/f"
    check 'a pipe itself kept'             there "$t/old-fifo"
    check 'name starting with a dash removed' gone "$t/-rf old"
    check 'name with a line break removed' gone "$t/line
break"
fi

printf '\n== unknown options are rejected\n'
# shellcheck disable=SC2329
rejects() { ! "$bb_bash" "$script" "$@" >/dev/null 2>&1; }
check 'unknown option rejected'            rejects --bogus
check 'bad --mode rejected'                rejects --mode everything

if [ "$failed" -gt 0 ]; then printf '\n%s check(s) failed\n' "$failed"; exit 1; fi
printf '\nAll checks passed\n'
exit 0
