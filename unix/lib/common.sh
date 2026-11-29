# shellcheck shell=bash
# buildbroom shared logic for every unix platform (bash 3.2+, BSD and GNU tools).
#
# unix/buildbroom.sh sources this file first, then one OS file (lib/macos.sh or
# lib/linux.sh). The OS file fills in the os_* hooks below and may redefine any other
# function here when that platform needs different behavior. The safety rules (dry run,
# marker files, git check-ignore, newest-write age check, never following symlinks)
# live only in this file, so every platform gets the same ones.

BB_VERSION='0.2.0'
TAB=$(printf '\t')

# ---------------------------------------------------------------- options (defaults)
MODE=all
ROOTS=()
OLDER_THAN_DAYS=7
MAX_DEPTH=8
STALE_DAYS=30
EXCLUDE=()
NO_GIT_CHECK=0
DEEP=0
APPLY=0
JSON=0
CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/buildbroom/config.json"
# Sizes measured by the last run, to show what grew since then (see save_history).
HISTORY_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/buildbroom/last-run.tsv"
GROWTH_MIN=10485760     # report growth of 10 MB or more
CFG_WATCH=()            # extra report-only paths from the config file ("watch")
SET_ROOTS=0
SET_OLDER=0
SET_EXCLUDE=0
SET_STALE=0
SET_MODE=0
SET_DEPTH=0
SET_CONFIG=0
SCHEDULE=''        # install | remove

# ---------------------------------------------------------------- OS hooks (defaults)
OS_NAME=unix
FIND_PATH_TEST=-path            # -ipath on case-insensitive file systems
path_key() { printf '%s' "$1"; }  # comparison key for paths (lowercase on macOS)
os_never_scan() { :; }          # print one path per line: never scanned, even under a root
os_register_caches() { :; }     # call add_cache / add_watch
os_config_scalar() { json_config scalar "$@"; }  # FILE KEY -> print value
os_config_list() { json_config list "$@"; }      # FILE KEY -> print one element per line
os_config_valid() { json_config valid "$1"; }    # FILE -> 0 when the file can be read
MTIME_CMD=()                    # command printing the mtime (epoch) of each argument, e.g. stat -f %m
os_iso_time() { printf '%s' "$1"; }  # EPOCH -> ISO 8601 UTC
os_schedule_install() { die "--schedule is not supported on $OS_NAME yet"; }  # ARGS... of the scheduled run
os_schedule_remove() { die "--unschedule is not supported on $OS_NAME yet"; }

# ---------------------------------------------------------------- output helpers
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_INFO=$(printf '\033[36m'); C_DIM=$(printf '\033[90m'); C_OK=$(printf '\033[32m')
    C_WARN=$(printf '\033[33m'); C_OFF=$(printf '\033[0m')
else
    C_INFO=; C_DIM=; C_OK=; C_WARN=; C_OFF=
fi
info() { printf '%s%s%s\n' "$C_INFO" "$*" "$C_OFF"; }
dim()  { printf '%s%s%s\n' "$C_DIM" "$*" "$C_OFF"; }
note() { printf '%s%s%s\n' "$C_WARN" "$*" "$C_OFF"; }
warn() { printf '%sWARNING: %s%s\n' "$C_WARN" "$*" "$C_OFF" >&2; }
die()  { printf 'buildbroom: %s\n' "$*" >&2; exit 2; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

fmt_size() {
    awk -v b="$1" 'BEGIN {
        if (b >= 1073741824) printf "%.2f GB", b / 1073741824
        else if (b >= 1048576) printf "%.0f MB", b / 1048576
        else printf "%.0f KB", b / 1024 }'
}

free_bytes() { df -Pk "$HOME" 2>/dev/null | awk 'NR == 2 { print $4 * 1024 }'; }

# ---------------------------------------------------------------- file system helpers
# Disk usage of a tree. du -P never follows symlinks; a link counts as the link only.
dir_bytes() {
    if [ ! -e "$1" ] && [ ! -L "$1" ]; then echo 0; return; fi
    du -P -sk -- "$1" 2>/dev/null | awk '{ s = $1 } END { print (s + 0) * 1024 }'
}

# Sum of dir_bytes over several paths.
paths_bytes() {
    local total=0 p
    for p in "$@"; do
        [ -n "$p" ] || continue
        total=$(( total + $(dir_bytes "$p") ))
    done
    echo "$total"
}

# True when anything in the tree, the folder itself included, was written within $2 days.
# A folder's own mtime only changes when its direct children change, so the newest write
# anywhere inside is the only reliable "was this used recently" signal. find -P never
# follows symlinks; a symlink's own mtime counts, so a freshly made workspace link keeps
# its node_modules.
written_within_days() {
    [ "$2" -gt 0 ] || return 1
    [ -n "$(find -P "$1" -mmin "-$(( $2 * 1440 ))" -print -quit 2>/dev/null)" ]
}

# Delete a folder without following symlinks: rm -rf removes a link inside the tree as a
# link and never enters it; a link given as the path itself is removed as a link too.
# Returns 0 when the path is fully gone.
remove_dir_safe() {
    local p=$1
    [ "$APPLY" = 1 ] || return 1
    if [ ! -e "$p" ] && [ ! -L "$p" ]; then return 0; fi
    case $p in
        /*) ;;
        *) warn "Refusing to delete a relative path: $p"; return 1 ;;
    esac
    case $p in
        /|"$HOME"|"$HOME"/) warn "Refusing to delete $p"; return 1 ;;
    esac
    rm -rf -- "$p" 2>/dev/null
    [ ! -e "$p" ] && [ ! -L "$p" ]
}

# Reclaimable Docker build cache in bytes, from `docker system df` (decimal units such as
# "1.5GB"). Prints 0 when Docker is missing, not running or fails (seen with containerd
# snapshot issues). Reclaimable, not total: `docker builder prune` keeps cache in use.
docker_build_cache_bytes() {
    have_cmd docker || { echo 0; return; }
    docker system df --format '{{.Type}}|{{.Reclaimable}}' 2>/dev/null </dev/null | awk -F '|' '
        $1 == "Build Cache" {
            v = $2; sub(/^[ \t]+/, "", v); sub(/[ (].*$/, "", v)
            n = v; sub(/[A-Za-z]+$/, "", n); u = substr(v, length(n) + 1)
            m = 0
            if (u == "B") m = 1
            else if (u == "kB" || u == "KB") m = 1e3
            else if (u == "MB") m = 1e6
            else if (u == "GB") m = 1e9
            else if (u == "TB") m = 1e12
            if (n ~ /^[0-9.]+$/) bytes = n * m
            found = 1
        }
        END { printf "%.0f\n", found ? bytes : 0 }'
}

# Print the names (from $@) that have a running process with exactly that name.
running_of() {
    local n out=
    for n in "$@"; do
        if pgrep -x "$n" >/dev/null 2>&1; then out="${out:+$out, }$n"; fi
    done
    printf '%s' "$out"
}

# Physical path of an existing folder, or the input unchanged.
real_dir() {
    if [ -d "$1" ]; then (cd -P -- "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"
    else printf '%s\n' "$1"; fi
}

expand_tilde() {
    case $1 in
        \~) printf '%s\n' "$HOME" ;;
        \~/*) printf '%s/%s\n' "$HOME" "${1#\~/}" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

# ---------------------------------------------------------------- config file (JSON)
# json_config valid|scalar|list FILE [KEY]: a strict JSON reader in plain awk, for systems
# without a JSON tool (Linux has no plutil, and jq or python may be missing). It reads one
# top-level key of the config object:
#   valid   exit 0 when FILE is one valid JSON object
#   scalar  print the string, number or true/false of KEY (exit 1 when missing or not one)
#   list    print each string or number in the array KEY, one per line (exit 2 when one
#           of them contains a line break)
# LC_ALL=C: strings are handled as bytes, so UTF-8 passes through unchanged in every awk.
json_config() {
    LC_ALL=C awk -v mode="$1" -v key="${3:-}" '
        function fail() { bad = 1; exit 1 }
        function ws(   c) {
            while (i <= n) {
                c = substr(s, i, 1)
                if (c == " " || c == "\t" || c == "\n" || c == "\r") i++; else break
            }
        }
        function hex4(   v, k, d) {
            v = 0
            for (k = 0; k < 4; k++) {
                d = index("0123456789abcdef", tolower(substr(s, i + k, 1)))
                if (d == 0) fail()
                v = v * 16 + d - 1
            }
            i += 4
            return v
        }
        function utf8(c) {
            if (c < 128) return sprintf("%c", c)
            if (c < 2048) return sprintf("%c%c", 192 + int(c / 64), 128 + c % 64)
            if (c < 65536) return sprintf("%c%c%c", 224 + int(c / 4096), 128 + int(c / 64) % 64, 128 + c % 64)
            return sprintf("%c%c%c%c", 240 + int(c / 262144), 128 + int(c / 4096) % 64, 128 + int(c / 64) % 64, 128 + c % 64)
        }
        # A string starting at s[i] (a quote). Leaves i after the closing quote.
        function str(   v, c, e, u, lo) {
            v = ""; i++
            while (1) {
                if (i > n) fail()
                c = substr(s, i, 1)
                if (c == "\"") { i++; return v }
                if (c < " ") fail()
                if (c != "\\") { v = v c; i++; continue }
                e = substr(s, i + 1, 1); i += 2
                if (e == "\"" || e == "\\" || e == "/") v = v e
                else if (e == "b") v = v "\b"
                else if (e == "f") v = v "\f"
                else if (e == "n") v = v "\n"
                else if (e == "r") v = v "\r"
                else if (e == "t") v = v "\t"
                else if (e == "u") {
                    u = hex4()
                    if (u == 0) fail()
                    if (u >= 55296 && u < 56320) {
                        if (substr(s, i, 2) != "\\u") fail()
                        i += 2; lo = hex4()
                        if (lo < 56320 || lo >= 57344) fail()
                        u = 65536 + (u - 55296) * 1024 + (lo - 56320)
                    } else if (u >= 56320 && u < 57344) fail()
                    v = v utf8(u)
                } else fail()
            }
        }
        # Any value at s[i]. Returns its type: s(tring), n(umber), b(oolean), z (null),
        # a(rray), o(bject). Sets V for scalars and L (one element per line) for arrays.
        function val(   c, t, items) {
            ws(); c = substr(s, i, 1)
            if (c == "\"") { V = str(); return "s" }
            if (c == "{") { obj(0); return "o" }
            if (c == "[") {
                i++; ws(); items = ""
                if (substr(s, i, 1) == "]") { i++; L = ""; return "a" }
                while (1) {
                    t = val()
                    if (t == "s" || t == "n") items = items V "\n"
                    if (t == "s" && index(V, "\n")) nl = 1
                    ws(); c = substr(s, i, 1); i++
                    if (c == "]") { L = items; return "a" }
                    if (c != ",") fail()
                }
            }
            if (substr(s, i, 4) == "true") { i += 4; V = "true"; return "b" }
            if (substr(s, i, 5) == "false") { i += 5; V = "false"; return "b" }
            if (substr(s, i, 4) == "null") { i += 4; return "z" }
            if (match(substr(s, i), /^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?/)) {
                V = substr(s, i, RLENGTH); i += RLENGTH; return "n"
            }
            fail()
        }
        # An object at s[i]. At the top level, remembers the value of KEY (the last one wins).
        function obj(top,   c, k, t) {
            i++; ws()
            if (substr(s, i, 1) == "}") { i++; return }
            while (1) {
                ws(); if (substr(s, i, 1) != "\"") fail()
                k = str(); ws()
                if (substr(s, i, 1) != ":") fail()
                i++
                if (top) nl = 0
                t = val()
                # A list element with a line break would read as two values: exit 2.
                if (top && k == key && mode == "list" && t == "a" && nl) exit 2
                if (top && k == key) {
                    found = 0
                    if (mode == "scalar" && (t == "s" || t == "n" || t == "b")) { out = V; found = 1 }
                    if (mode == "list" && t == "a") { out = L; found = 1 }
                }
                ws(); c = substr(s, i, 1); i++
                if (c == "}") return
                if (c != ",") fail()
            }
        }
        { s = s $0 "\n" }
        END {
            if (bad) exit 1
            n = length(s); i = 1
            ws(); if (substr(s, i, 1) != "{") fail()
            obj(1); ws()
            if (i <= n) fail()
            if (mode == "valid") exit 0
            if (!found) exit 1
            printf "%s", out
            if (mode == "scalar") printf "\n"
        }' "$2" 2>/dev/null
}

# ---------------------------------------------------------------- report rows
# One tab-separated line per row: KIND BYTES STATUS NAME PATH NEWEST
#   NAME    cache / report-only label ('' for artifacts and worktrees)
#   PATH    folder ('' for caches)
#   NEWEST  newest write inside, ISO 8601 UTC ('' when not measured; only with --json)
ROWS_FILE=
add_row() { printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "${6:-}" >> "$ROWS_FILE"; }

# Newest write time anywhere in a tree (symlinks not followed), as ISO 8601 UTC.
# Costs a second walk of the tree, so it is only measured for --json.
newest_write() {
    local t
    [ "$JSON" = 1 ] && [ "${#MTIME_CMD[@]}" -gt 0 ] || return 0
    t=$(find -P "$1" -exec "${MTIME_CMD[@]}" {} + 2>/dev/null | awk '$1 > m { m = $1 } END { if (m) print m }')
    [ -z "$t" ] || os_iso_time "$t"
}
artifact_row() { add_row artifact "$1" "$2" '' "$3" "$(newest_write "$3")"; }

# ---------------------------------------------------------------- caches
# add_cache NAME TOOL BLOCK RUN MEASURE GUARD PATH...
#   TOOL     command that must be on PATH, or '' (skipped and reported when missing)
#   BLOCK    space-separated process names; skipped while one of them runs (IDEs ...)
#   RUN      function that cleans it (prefer the tool's own clean command)
#   MEASURE  function printing its size in bytes, or '' to measure PATH...
#   GUARD    function printing a reason to skip it right now, or ''
CT_N=0
add_cache() {
    CT_NAME[CT_N]=$1; CT_TOOL[CT_N]=$2; CT_BLOCK[CT_N]=$3
    CT_RUN[CT_N]=$4; CT_MEASURE[CT_N]=$5; CT_GUARD[CT_N]=$6
    shift 6
    local IFS
    IFS=$(printf '\n_'); IFS=${IFS%_}
    CT_PATHS[CT_N]="$*"
    CT_N=$(( CT_N + 1 ))
}

# Report-only items: big, but not safe to delete automatically.
WT_N=0
add_watch() { WT_LABEL[WT_N]=$1; WT_PATH[WT_N]=$2; WT_N=$(( WT_N + 1 )); }

cache_bytes() {
    local i=$1 old_ifs=$IFS
    if [ -n "${CT_MEASURE[i]}" ]; then "${CT_MEASURE[i]}"; return; fi
    set -f
    IFS=$(printf '\n_'); IFS=${IFS%_}
    # shellcheck disable=SC2086  # split on newlines on purpose, globbing is off
    paths_bytes ${CT_PATHS[i]}
    IFS=$old_ifs
    set +f
}

invoke_caches() {
    local i=0 name bytes busy reason after freed status
    while [ "$i" -lt "$CT_N" ]; do
        name=${CT_NAME[i]}
        bytes=$(cache_bytes "$i")
        # shellcheck disable=SC2086  # BLOCK is a word list
        busy=$(running_of ${CT_BLOCK[i]})
        reason=
        if [ -n "${CT_GUARD[i]}" ]; then reason=$("${CT_GUARD[i]}"); fi

        if [ -n "${CT_TOOL[i]}" ] && ! have_cmd "${CT_TOOL[i]}"; then
            add_row cache "$bytes" "skipped (${CT_TOOL[i]} not on PATH)" "$name" ''
        elif [ -n "$busy" ]; then
            add_row cache "$bytes" "skipped ($busy running)" "$name" ''
        elif [ -n "$reason" ]; then
            add_row cache "$bytes" "skipped ($reason)" "$name" ''
        elif [ "$APPLY" != 1 ]; then
            add_row cache "$bytes" 'would clean' "$name" ''
        else
            "${CT_RUN[i]}" >/dev/null 2>&1
            # Report what was really freed, not what we hoped to free.
            after=$(cache_bytes "$i")
            freed=$(( bytes - after )); [ "$freed" -ge 0 ] || freed=0
            if [ "$after" -gt 0 ] && [ "$freed" -lt "$bytes" ]; then
                status="cleaned ($(fmt_size "$after") left, in use or kept by the tool)"
            else
                status=cleaned
            fi
            add_row cache "$freed" "$status" "$name" ''
        fi
        i=$(( i + 1 ))
    done

    i=0
    while [ "$i" -lt "$WT_N" ]; do
        bytes=$(dir_bytes "${WT_PATH[i]}")
        [ "$bytes" -gt 0 ] && add_row watch "$bytes" 'report only' "${WT_LABEL[i]}" "${WT_PATH[i]}"
        i=$(( i + 1 ))
    done
}

# ---------------------------------------------------------------- artifacts
# folder name : markers that must exist in the parent folder (a * marker must be a file)
ARTIFACT_RULES=(
    'node_modules:package.json'
    '.next:package.json'
    '.nuxt:package.json'
    '.svelte-kit:package.json'
    '.turbo:package.json turbo.json'
    '.angular:angular.json'
    '.parcel-cache:package.json'
    'dist:package.json'
    'bin:*.csproj *.fsproj *.vbproj'
    'obj:*.csproj *.fsproj *.vbproj'
    'target:Cargo.toml pom.xml'
    'build:build.gradle build.gradle.kts settings.gradle settings.gradle.kts pubspec.yaml CMakeLists.txt'
    '.gradle:build.gradle build.gradle.kts settings.gradle settings.gradle.kts'
    '.dart_tool:pubspec.yaml'
    '__pycache__:*.py'
    '.pytest_cache:*.py pytest.ini pyproject.toml'
    '.mypy_cache:*.py pyproject.toml'
)
# Folder names never scanned into. node_modules is here too: when it is not itself a
# candidate, its packages (each with a package.json) must never be mistaken for projects.
NEVER_DESCEND=(.git .hg .svn .vs .idea node_modules)

# SDKs installed as git checkouts (Flutter) are full of folders that look like projects
# (pubspec.yaml next to .dart_tool and build). They belong to the tool: never scan them.
sdk_never_scan() {
    local f d
    if [ -n "${FLUTTER_ROOT:-}" ]; then printf '%s\n' "$FLUTTER_ROOT"; fi
    f=$(command -v flutter 2>/dev/null) || return 0
    case $f in /*) ;; *) return 0 ;; esac
    while [ -L "$f" ]; do
        d=$(cd -P -- "$(dirname -- "$f")" && pwd -P) || return 0
        f=$(readlink -- "$f")
        case $f in /*) ;; *) f="$d/$f" ;; esac
    done
    d=$(cd -P -- "$(dirname -- "$f")/.." 2>/dev/null && pwd -P) || return 0
    if [ -d "$d/packages/flutter_tools" ]; then printf '%s\n' "$d"; fi
}

NEVER_SCAN=()      # physical paths, filled by prepare_never_scan
prepare_never_scan() {
    local p
    NEVER_SCAN=()
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        p=$(real_dir "$p"); p=${p%/}
        [ -n "$p" ] && NEVER_SCAN+=("$p")
    done <<EOF
$(os_never_scan)
$(sdk_never_scan)
EOF
}

is_never_scan() {
    local k n
    k=$(path_key "$1")
    for n in ${NEVER_SCAN[@]+"${NEVER_SCAN[@]}"}; do
        n=$(path_key "$n")
        case $k in "$n"|"$n"/*) return 0 ;; esac
    done
    return 1
}

glob_escape() { printf '%s' "$1" | sed 's/[][*?\\]/\\&/g'; }

# find arguments that prune every never-scan path: ( -path A -o -path B ) -prune -o
NS_ARGS=()
never_scan_args() {
    local n first=1
    NS_ARGS=()
    [ "${#NEVER_SCAN[@]}" -gt 0 ] || return 0
    NS_ARGS+=('(')
    for n in "${NEVER_SCAN[@]}"; do
        [ "$first" = 1 ] || NS_ARGS+=(-o)
        NS_ARGS+=("$FIND_PATH_TEST" "$(glob_escape "$n")")
        first=0
    done
    NS_ARGS+=(')' -prune -o)
}

# Shell snippet run by find for each folder whose name is on the rule list:
# exits 0 when a matching marker sits next to it.
marker_script() {
    local s rule
    # shellcheck disable=SC2016  # this is code for the child shell, not expanded here
    s='p=$1; parent=${p%/*}; set -f; case ${p##*/} in'
    for rule in "${ARTIFACT_RULES[@]}"; do
        s="$s '${rule%%:*}') m='${rule#*:}' ;;"
    done
    # shellcheck disable=SC2016
    s="$s"' *) exit 1 ;; esac
for x in $m; do
    set +f
    for f in "$parent"/$x; do
        case $x in *"*"*) [ -f "$f" ] && exit 0 ;; *) [ -e "$f" ] && exit 0 ;; esac
    done
    set -f
done
exit 1'
    printf '%s' "$s"
}

# Print (NUL-separated) every artifact folder under $1. A single find walk:
# never-scan paths are pruned, candidates are printed and not entered, NEVER_DESCEND
# names are pruned, symlinks are never followed (-P) and never match -type d.
find_artifacts() {
    local root=$1 args=() n rule first
    never_scan_args
    args=(${NS_ARGS[@]+"${NS_ARGS[@]}"})
    args+=(-type d '(')
    first=1
    for rule in "${ARTIFACT_RULES[@]}"; do
        [ "$first" = 1 ] || args+=(-o)
        args+=(-name "${rule%%:*}")
        first=0
    done
    args+=(')' -exec sh -c "$(marker_script)" sh '{}' ';' -print0 -prune -o)
    args+=(-type d '(')
    first=1
    for n in "${NEVER_DESCEND[@]}"; do
        [ "$first" = 1 ] || args+=(-o)
        args+=(-name "$n")
        first=0
    done
    args+=(')' -prune)
    find -P "$root" -mindepth 1 -maxdepth "$MAX_DEPTH" "${args[@]}" 2>/dev/null
}

# Candidate paths are physical (roots go through real_dir), so each pattern is matched as
# written and also with ~ expanded and the folder before its first wildcard resolved
# (a symlinked ~/code, /tmp -> /private/tmp). Compared with path_key (case on macOS).
EXCL_KEYS=()
prepare_excludes() {
    local pat p lit d
    EXCL_KEYS=()
    for pat in ${EXCLUDE[@]+"${EXCLUDE[@]}"}; do
        EXCL_KEYS+=("$(path_key "$pat")")
        p=$(expand_tilde "$pat")
        lit=${p%%[*?[]*}
        case $lit in
            /*/*)
                d=${lit%/*}
                if [ -d "$d" ]; then p="$(real_dir "$d")${p#"$d"}"; fi ;;
        esac
        EXCL_KEYS+=("$(path_key "$p")")
    done
}
is_excluded() {
    local k pat
    k=$(path_key "$1")
    for pat in ${EXCL_KEYS[@]+"${EXCL_KEYS[@]}"}; do
        # shellcheck disable=SC2254  # the pattern is a glob on purpose
        case $k in $pat) return 0 ;; esac
    done
    return 1
}

# Physical paths of the usable roots, with a warning for each one that is skipped.
SCAN_ROOTS=()
prepare_roots() {
    local root
    SCAN_ROOTS=()
    for root in ${ROOTS[@]+"${ROOTS[@]}"}; do
        root=$(expand_tilde "$root")
        if [ ! -d "$root" ]; then warn "Root not found: $root"; continue; fi
        root=$(real_dir "$root"); [ "$root" = / ] || root=${root%/}
        if is_never_scan "$root"; then warn "Root is a tool/system folder, skipped: $root"; continue; fi
        SCAN_ROOTS+=("$root")
    done
}

invoke_artifacts() {
    local root path bytes g left
    for root in ${SCAN_ROOTS[@]+"${SCAN_ROOTS[@]}"}; do
        dim "Scanning $root ..."
        while IFS= read -r -d '' path <&3; do
            is_excluded "$path" && continue
            case $path in
                *"$TAB"*|*$'\n'*) warn "Skipped (tab or line break in the path): $path"; continue ;;
            esac
            bytes=$(dir_bytes "$path")
            if written_within_days "$path" "$OLDER_THAN_DAYS"; then
                artifact_row "$bytes" "kept (used < $OLDER_THAN_DAYS d ago)" "$path"; continue
            fi
            if [ "$NO_GIT_CHECK" != 1 ]; then
                # 0 = ignored, 1 = tracked / not ignored, 128 = not a git repo
                git -C "${path%/*}" check-ignore -q -- "${path##*/}" >/dev/null 2>&1 </dev/null
                g=$?
                if [ "$g" = 1 ]; then artifact_row "$bytes" 'kept (tracked by git)' "$path"; continue; fi
                if [ "$g" != 0 ]; then artifact_row "$bytes" 'kept (not a git repo; --no-git-check)' "$path"; continue; fi
            fi
            if [ "$APPLY" != 1 ]; then artifact_row "$bytes" 'would delete' "$path"; continue; fi
            if remove_dir_safe "$path"; then
                artifact_row "$bytes" deleted "$path"
            else
                left=$(dir_bytes "$path")
                g=$(( bytes - left )); [ "$g" -ge 0 ] || g=0
                artifact_row "$g" "partly deleted ($(fmt_size "$left") in use)" "$path"
            fi
        done 3< <(find_artifacts "$root")
    done
}

# ---------------------------------------------------------------- worktrees (report only)
# Linked git worktrees that look abandoned: the folder is gone (prunable), the branch is
# already merged into the default branch, or the last commit is older than --stale-days.
# Nothing is removed: removing a worktree can lose uncommitted work.

# Common git dirs (one per line, unique) of every repo with a .git under the roots.
find_git_common_dirs() {
    local root g
    never_scan_args
    for root in ${SCAN_ROOTS[@]+"${SCAN_ROOTS[@]}"}; do
        find -P "$root" -maxdepth "$MAX_DEPTH" ${NS_ARGS[@]+"${NS_ARGS[@]}"} \
            -type d -name node_modules -prune -o -name .git -print -prune 2>/dev/null
    done | while IFS= read -r g; do
        git -C "${g%/*}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null </dev/null
    done | sort -u
}

# Default branch to compare against: origin/HEAD (e.g. origin/main), else local main or master.
default_branch() {
    local gd=$1 b
    if b=$(git --git-dir="$gd" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null); then
        printf '%s' "$b"; return 0
    fi
    for b in main master; do
        if git --git-dir="$gd" show-ref -q --verify "refs/heads/$b" 2>/dev/null; then printf '%s' "$b"; return 0; fi
    done
    return 1
}

# classify_worktree GITDIR DEFAULT PATH HEAD BRANCH PRUNABLE LOCKED
classify_worktree() {
    local gd=$1 def=$2 wt=$3 head=$4 branch=$5 prunable=$6 locked=$7 reasons='' ct age
    if [ -n "$prunable" ]; then
        add_row worktree 0 'report only: folder is gone (git worktree prune)' '' "$wt"; return
    fi
    [ -d "$wt" ] || return 0
    # Merged: its commit is in the default branch, which has moved on since. A branch still
    # at the default branch's tip may have been created a minute ago, so the age check decides.
    if [ -n "$def" ] && [ -n "$head" ] && [ "$branch" != "${def#origin/}" ] &&
        [ "$head" != "$(git --git-dir="$gd" rev-parse -q --verify "$def^{commit}" 2>/dev/null)" ] &&
        git --git-dir="$gd" merge-base --is-ancestor "$head" "$def" 2>/dev/null; then
        reasons="merged into $def"
    fi
    ct=$(git -C "$wt" log -1 --format=%ct 2>/dev/null </dev/null)
    if [ -n "$ct" ]; then
        age=$(( ( $(date +%s) - ct ) / 86400 ))
        [ "$age" -lt "$STALE_DAYS" ] || reasons="${reasons:+$reasons, }last commit $age d ago"
    fi
    [ -n "$reasons" ] || return 0          # in use: not reported
    if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null </dev/null | head -n 1)" ]; then
        reasons="$reasons; HAS UNCOMMITTED CHANGES"
    fi
    [ -z "$locked" ] || reasons="$reasons; locked"
    add_row worktree "$(dir_bytes "$wt")" "report only: $reasons" '' "$wt"
}

invoke_worktrees() {
    local gd def line wt head branch prunable locked n
    while IFS= read -r gd; do
        [ -n "$gd" ] || continue
        def=$(default_branch "$gd") || def=''
        n=0; wt=''
        # Porcelain blocks separated by empty lines; the first block is the main worktree.
        while IFS= read -r line; do
            case $line in
                "worktree "*) wt=${line#worktree }; head=''; branch=''; prunable=''; locked='' ;;
                "HEAD "*) head=${line#HEAD } ;;
                "branch "*) branch=${line#branch refs/heads/} ;;
                prunable|"prunable "*) prunable=1 ;;
                locked|"locked "*) locked=1 ;;
                '')
                    if [ -n "$wt" ]; then
                        n=$(( n + 1 ))
                        [ "$n" = 1 ] || classify_worktree "$gd" "$def" "$wt" "$head" "$branch" "$prunable" "$locked"
                    fi
                    wt='' ;;
            esac
        done <<EOF
$(git --git-dir="$gd" worktree list --porcelain 2>/dev/null </dev/null)

EOF
    done <<EOF
$(find_git_common_dirs)
EOF
}

# ---------------------------------------------------------------- report
print_report() {
    [ -s "$ROWS_FILE" ] || return 0
    echo
    awk -F "$TAB" '$2 > 0 || $1 == "worktree"' "$ROWS_FILE" | sort -t "$TAB" -k1,1 -k2,2nr | awk -F "$TAB" '
        function size(b) {
            if (b >= 1073741824) return sprintf("%.2f GB", b / 1073741824)
            if (b >= 1048576) return sprintf("%.0f MB", b / 1048576)
            return sprintf("%.0f KB", b / 1024)
        }
        { kind[NR] = $1; sz[NR] = size($2); st[NR] = $3
          item[NR] = ($4 != "" && $5 != "") ? $4 "  (" $5 ")" : ($4 != "" ? $4 : $5)
          if (length($3) > w) w = length($3) }
        END {
            if (NR == 0) exit
            if (w < 6) w = 6
            printf "%-9s %10s  %-" w "s  %s\n", "Kind", "Size", "Status", "Item"
            printf "%-9s %10s  %-" w "s  %s\n", "----", "----", "------", "----"
            for (i = 1; i <= NR; i++) printf "%-9s %10s  %-" w "s  %s\n", kind[i], sz[i], st[i], item[i]
        }'
    echo
    if grep -q "^worktree$TAB" "$ROWS_FILE"; then
        note 'Worktrees are only reported. Remove one with: git worktree remove <path> (it refuses when there are uncommitted changes).'
        echo
    fi
}

# print_json FREE_BEFORE FREE_AFTER: the whole report as one JSON object.
print_json() {
    awk -F "$TAB" -v ver="$BB_VERSION" -v os="$OS_NAME" -v mode="$MODE" -v apply="$APPLY" \
        -v free0="$1" -v free1="$2" -v reclaim="$(actionable_bytes)" \
        -v last="$([ -z "$LAST_RUN" ] || os_iso_time "$LAST_RUN")" '
        # Escape by copying char by char: backslashes in a gsub replacement behave
        # differently in BSD awk, gawk and mawk.
        function js(v,    o, i, c) {
            if (!ctl_ready) { for (i = 1; i < 32; i++) ctl[sprintf("%c", i)] = sprintf("\\u%04x", i); ctl_ready = 1 }
            o = ""
            for (i = 1; i <= length(v); i++) {
                c = substr(v, i, 1)
                if (c == "\\") o = o "\\\\"
                else if (c == "\"") o = o "\\\""
                else if (c == "\t") o = o "\\t"
                else if (c == "\r") o = o "\\r"
                else if (c == "\n") o = o "\\n"
                else if (c in ctl) o = o ctl[c]
                else o = o c
            }
            return "\"" o "\""
        }
        function opt(v) { return v == "" ? "null" : js(v) }
        function num(v) { return v ~ /^[0-9]+$/ ? v : "null" }
        { row[NR] = sprintf("    {\"kind\": %s, \"name\": %s, \"path\": %s, \"bytes\": %s, \"previousBytes\": %s, \"status\": %s, \"newestWrite\": %s}",
                            js($1), opt($4), opt($5), num($2), num($7), js($3), opt($6)) }
        END {
            print "{"
            printf "  \"version\": %s,\n  \"os\": %s,\n  \"mode\": %s,\n  \"apply\": %s,\n", js(ver), js(os), js(mode), (apply == 1 ? "true" : "false")
            printf "  \"freeBytes\": %s,\n  \"freeBytesAfter\": %s,\n  \"reclaimableBytes\": %s,\n", num(free0), num(free1), num(reclaim)
            printf "  \"lastRun\": %s,\n", opt(last)
            printf "  \"items\": ["
            for (i = 1; i <= NR; i++) printf "%s\n%s", (i > 1 ? "," : ""), row[i]
            print (NR ? "\n  ]" : "]")
            print "}"
        }' "$ROWS_FILE"
}

actionable_bytes() {
    awk -F "$TAB" '$3 ~ /^(would clean|would delete|cleaned|deleted|partly deleted)/ { s += $2 } END { print s + 0 }' "$ROWS_FILE"
}

# ---------------------------------------------------------------- arguments and config
usage() {
    cat <<EOF
buildbroom $BB_VERSION - safely reclaim disk space eaten by developer caches and build artifacts.

Usage: buildbroom.sh [options]

  --mode all|caches|artifacts|worktrees
                                what to clean or report (default: all; artifacts and all
                                also report stale git worktrees, worktrees reports only them)
  --roots DIR[,DIR...]          folders to scan for artifacts (repeatable; default: config file)
  --older-than-days N           keep artifacts changed within N days (default: 7)
  --max-depth N                 how deep to scan under each root (default: 8)
  --stale-days N                report worktrees whose last commit is older (default: 30)
  --exclude PATTERN             wildcard path to skip, e.g. '*/keep-me/*' (repeatable)
  --no-git-check                also clean artifacts in folders that are not git repos
  --deep                        also clear big caches that take long to download again
  --apply                       actually delete (default: dry run, nothing is deleted)
  --json                        print the report as JSON on stdout (progress goes to stderr)
  --schedule                    run weekly with the other options given here plus --apply
                                (default --mode caches; artifacts only when asked for), logging to a file
  --unschedule                  remove the weekly run
  --config FILE                 config file (default: ~/.config/buildbroom/config.json)
  -h, --help                    show this help
  --version                     show the version

Examples:
  buildbroom.sh                                        # dry run: caches (+ artifacts under configured roots)
  buildbroom.sh --mode artifacts --roots ~/code,~/work
  buildbroom.sh --mode artifacts --roots ~/code --older-than-days 14 --apply
  buildbroom.sh --mode caches --apply
EOF
}

need_uint() { case $2 in ''|*[!0-9]*) die "$1 needs a whole number, got '$2'" ;; esac; }

add_roots() {
    local parts p
    IFS=, read -r -a parts <<EOF
$1
EOF
    for p in ${parts[@]+"${parts[@]}"}; do [ -n "$p" ] && ROOTS+=("$p"); done
}

parse_args() {
    local opt val has_val
    while [ $# -gt 0 ]; do
        case $1 in
            --*=*) opt=${1%%=*}; val=${1#*=}; has_val=1 ;;
            *) opt=$1; val=; has_val=0 ;;
        esac
        case $opt in
            --mode|--roots|--root|--older-than-days|--max-depth|--stale-days|--exclude|--config)
                if [ "$has_val" = 0 ]; then
                    [ $# -ge 2 ] || die "$opt needs a value"
                    val=$2; shift
                fi ;;
            *) [ "$has_val" = 0 ] || die "$opt does not take a value" ;;
        esac
        case $opt in
            --mode)
                SET_MODE=1
                case $val in all|caches|artifacts|worktrees) MODE=$val ;; *) die "--mode must be all, caches, artifacts or worktrees" ;; esac ;;
            --roots|--root) add_roots "$val"; SET_ROOTS=1 ;;
            --older-than-days) need_uint "$opt" "$val"; OLDER_THAN_DAYS=$val; SET_OLDER=1 ;;
            --max-depth) need_uint "$opt" "$val"; MAX_DEPTH=$val; SET_DEPTH=1 ;;
            --stale-days) need_uint "$opt" "$val"; STALE_DAYS=$val; SET_STALE=1 ;;
            --exclude) EXCLUDE+=("$val"); SET_EXCLUDE=1 ;;
            --config) CONFIG=$val; SET_CONFIG=1 ;;
            --no-git-check) NO_GIT_CHECK=1 ;;
            --deep) DEEP=1 ;;
            --apply) APPLY=1 ;;
            --json) JSON=1 ;;
            --schedule) SCHEDULE=install ;;
            --unschedule) SCHEDULE=remove ;;
            -h|--help) usage; exit 0 ;;
            --version) echo "buildbroom $BB_VERSION"; exit 0 ;;
            *) die "unknown option: $1 (see --help)" ;;
        esac
        shift
    done
}

# One list from the config, one element per line. Dies when an element has a line break
# (it would turn into two paths) or the value is not a list of strings.
CFG_VALUES=''
config_list() {
    local rc
    CFG_VALUES=$(os_config_list "$CONFIG" "$1"); rc=$?
    [ "$rc" -le 1 ] || die "could not read \"$1\" in $CONFIG (a value with a line break?); nothing was cleaned"
}

# An unreadable config file stops the run: going on would lose its excludes while roots
# baked into a scheduled job still apply.
load_config() {
    local v
    [ -f "$CONFIG" ] || return 0
    os_config_valid "$CONFIG" || die "could not read config $CONFIG (not valid JSON?); fix or remove it. Nothing was cleaned."
    if [ "$SET_ROOTS" = 0 ]; then
        config_list roots
        while IFS= read -r v; do [ -n "$v" ] && ROOTS+=("$v"); done <<EOF
$CFG_VALUES
EOF
    fi
    if [ "$SET_OLDER" = 0 ] && v=$(os_config_scalar "$CONFIG" olderThanDays); then
        case $v in ''|*[!0-9]*) warn "Ignoring olderThanDays '$v' in $CONFIG" ;; *) OLDER_THAN_DAYS=$v ;; esac
    fi
    if [ "$SET_STALE" = 0 ] && v=$(os_config_scalar "$CONFIG" staleDays); then
        case $v in ''|*[!0-9]*) warn "Ignoring staleDays '$v' in $CONFIG" ;; *) STALE_DAYS=$v ;; esac
    fi
    # Excludes from the config always apply, also next to --exclude: more excludes is safer.
    config_list exclude
    while IFS= read -r v; do [ -n "$v" ] && EXCLUDE+=("$v"); done <<EOF
$CFG_VALUES
EOF
    config_list watch
    while IFS= read -r v; do [ -n "$v" ] && CFG_WATCH+=("$(expand_tilde "$v")"); done <<EOF
$CFG_VALUES
EOF
}

# ---------------------------------------------------------------- growth since the last run
# HISTORY_FILE: a "# buildbroom last run EPOCH" line, then KEY<TAB>BYTES per row, where
# KEY is kind|name|path. Rows this run cleaned are stored as 0, so the next run shows how
# much came back.
LAST_RUN=''

# Add the previous run's size to every row as field 7 (0 when the row is new).
annotate_history() {
    local tmp
    [ -f "$HISTORY_FILE" ] || return 0
    LAST_RUN=$(sed -n '1s/^# buildbroom last run //p' "$HISTORY_FILE")
    case $LAST_RUN in ''|*[!0-9]*) LAST_RUN=''; return 0 ;; esac
    tmp="$ROWS_FILE.history"
    awk -F "$TAB" -v OFS="$TAB" -v hist="$HISTORY_FILE" '
        FILENAME == hist { if (FNR > 1) prev[$1] = $2; next }
        { k = $1 "|" $4 "|" $5; $7 = (k in prev) ? prev[k] : 0; print }' \
        "$HISTORY_FILE" "$ROWS_FILE" > "$tmp" && mv -f "$tmp" "$ROWS_FILE"
}

# Kinds of rows this mode measures. A row of such a kind that is missing now (deleted by
# hand, shrunk to nothing) is dropped from the history, not carried over.
measured_kinds() {
    case $MODE in
        caches) echo 'cache watch' ;;
        artifacts) echo 'artifact worktree' ;;
        worktrees) echo 'worktree' ;;
        *) if [ "${#ROOTS[@]}" -gt 0 ]; then echo 'cache watch artifact worktree'; else echo 'cache watch'; fi ;;
    esac
}

# Write this run's sizes. Rows of a kind this run did not measure (an artifacts-only run
# does not measure caches) are carried over from the previous file.
save_history() {
    local tmp old=/dev/null
    mkdir -p "${HISTORY_FILE%/*}" 2>/dev/null || return 0
    [ -f "$HISTORY_FILE" ] && old=$HISTORY_FILE
    tmp="$HISTORY_FILE.tmp.$$"
    {
        printf '# buildbroom last run %s\n' "$(date +%s)"
        awk -F "$TAB" -v OFS="$TAB" -v hist="$old" -v measured="$(measured_kinds)" '
            BEGIN { n = split(measured, m, " "); for (i = 1; i <= n; i++) kinds[m[i]] = 1 }
            FILENAME == hist { if (FNR > 1) old[$1] = $2; next }
            { k = $1 "|" $4 "|" $5; seen[k] = 1
              print k, ($3 ~ /^(cleaned|deleted|partly deleted)/) ? 0 : $2 }
            END { for (k in old) { split(k, p, "|"); if (!(k in seen) && !(p[1] in kinds)) print k, old[k] } }' \
            "$old" "$ROWS_FILE"
    } > "$tmp" 2>/dev/null && mv -f "$tmp" "$HISTORY_FILE" || rm -f "$tmp"
}

print_growth() {
    local lines
    [ -n "$LAST_RUN" ] || return 0
    lines=$(awk -F "$TAB" -v min="$GROWTH_MIN" -v OFS="$TAB" '
        $7 != "" && $2 - $7 >= min {
            print $2 - $7, $1, ($4 != "" && $5 != "") ? $4 "  (" $5 ")" : ($4 != "" ? $4 : $5) }' "$ROWS_FILE" |
        sort -t "$TAB" -k1,1nr | head -n 5 | awk -F "$TAB" '
        function size(b) {
            if (b >= 1073741824) return sprintf("%.2f GB", b / 1073741824)
            if (b >= 1048576) return sprintf("%.0f MB", b / 1048576)
            return sprintf("%.0f KB", b / 1024)
        }
        { printf "  %10s  %-9s %s\n", "+" size($1), $2, $3 }')
    [ -n "$lines" ] || return 0
    info "Grew most since the last run ($(os_iso_time "$LAST_RUN")):"
    printf '%s\n\n' "$lines"
}

# ---------------------------------------------------------------- scheduled runs
# The scheduled run gets every option spelled out: a scheduler starts it in / with no
# terminal, so nothing may depend on the current folder. Artifacts stay opt-in: the default
# is --mode caches, and any mode that scans needs roots, resolved to absolute paths now.
SCHED_ARGS=()
schedule_args() {
    local mode=caches r p
    [ "$SET_MODE" = 0 ] || mode=$MODE
    SCHED_ARGS=(--mode "$mode")
    if [ "$mode" != caches ]; then
        prepare_roots
        [ "${#SCAN_ROOTS[@]}" -gt 0 ] ||
            die "--schedule with --mode $mode needs --roots (or roots in the config file): a scheduled run has no current folder"
        for r in "${SCAN_ROOTS[@]}"; do SCHED_ARGS+=(--roots "$r"); done
    fi
    [ "$SET_OLDER" = 0 ] || SCHED_ARGS+=(--older-than-days "$OLDER_THAN_DAYS")
    [ "$SET_DEPTH" = 0 ] || SCHED_ARGS+=(--max-depth "$MAX_DEPTH")
    [ "$SET_STALE" = 0 ] || SCHED_ARGS+=(--stale-days "$STALE_DAYS")
    if [ "$SET_EXCLUDE" = 1 ]; then for p in "${EXCLUDE[@]}"; do SCHED_ARGS+=(--exclude "$p"); done; fi
    [ "$NO_GIT_CHECK" = 0 ] || SCHED_ARGS+=(--no-git-check)
    [ "$DEEP" = 0 ] || SCHED_ARGS+=(--deep)
    # Always the config this run read: launchd and systemd do not pass XDG_CONFIG_HOME.
    p=$(expand_tilde "$CONFIG")
    case $p in /*) ;; *) p="$(pwd -P)/$p" ;; esac
    SCHED_ARGS+=(--config "$p")
    SCHED_ARGS+=(--apply)
}

schedule() {
    ROWS_FILE=/dev/null
    prepare_never_scan
    if [ "$SCHEDULE" = remove ]; then os_schedule_remove; return; fi
    schedule_args
    os_schedule_install "${SCHED_ARGS[@]}"
}

# ---------------------------------------------------------------- main
bb_main() {
    local roots_note='' free0 free1 gained v
    parse_args "$@"
    # With --json, stdout carries only the JSON; every other line goes to stderr.
    if [ "$JSON" = 1 ]; then exec 4>&1 1>&2; fi
    [ "$(id -u)" -ne 0 ] || die "refusing to run as root; run it as the user whose caches you want to clean"
    load_config
    prepare_excludes
    if [ -n "$SCHEDULE" ]; then schedule; exit $?; fi

    # No roots given or configured: an explicit --mode artifacts scans the current folder;
    # the default all mode does not, so running it from your home folder never scans everything.
    if [ "${#ROOTS[@]}" -eq 0 ]; then
        if [ "$MODE" = artifacts ] || [ "$MODE" = worktrees ]; then ROOTS=("$(pwd -P)")
        else roots_note='Artifacts skipped: no --roots given and none in the config file.'; fi
    fi

    ROWS_FILE=$(mktemp "${TMPDIR:-/tmp}/buildbroom.XXXXXX") || die "cannot create a temp file"
    trap 'rm -f "$ROWS_FILE"' EXIT
    prepare_never_scan

    free0=$(free_bytes)
    if [ "$APPLY" = 1 ]; then info "buildbroom $BB_VERSION ($OS_NAME) - APPLY"
    else info "buildbroom $BB_VERSION ($OS_NAME) - DRY RUN (nothing deleted, add --apply)"; fi
    info "Free: $(fmt_size "${free0:-0}")"

    if [ "$MODE" = all ] || [ "$MODE" = caches ]; then
        os_register_caches
        for v in ${CFG_WATCH[@]+"${CFG_WATCH[@]}"}; do add_watch '' "$v"; done
        invoke_caches
    fi
    if [ "$MODE" != caches ]; then
        if [ -n "$roots_note" ]; then
            note "$roots_note"
        else
            prepare_roots
            [ "$MODE" = worktrees ] || invoke_artifacts
            invoke_worktrees
        fi
    fi

    free1=''
    [ "$APPLY" != 1 ] || free1=$(free_bytes)
    annotate_history
    if [ "$JSON" = 1 ]; then print_json "$free0" "$free1" >&4; else print_report; print_growth; fi
    save_history
    if [ "$APPLY" = 1 ]; then
        gained=$(( ${free1:-0} - ${free0:-0} )); [ "$gained" -ge 0 ] || gained=0
        printf '%sDone. Free: %s -> %s  (+%s)%s\n' "$C_OK" "$(fmt_size "${free0:-0}")" "$(fmt_size "${free1:-0}")" "$(fmt_size "$gained")" "$C_OFF"
    else
        printf '%sReclaimable: ~%s. Run again with --apply to clean.%s\n' "$C_OK" "$(fmt_size "$(actionable_bytes)")" "$C_OFF"
    fi
    return 0
}
