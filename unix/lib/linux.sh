# shellcheck shell=bash
# Linux (WSL included): cache locations, report-only items, folders never scanned and
# scheduled runs. Sourced after lib/common.sh; only fills in the os_* hooks. The config file
# is read by the plain-awk JSON reader in common.sh (no plutil, jq or python needed).

OS_NAME=Linux
if [ -n "${WSL_DISTRO_NAME:-}" ] || grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
    OS_NAME='Linux (WSL)'
fi
CACHE_HOME=${XDG_CACHE_HOME:-$HOME/.cache}
DATA_HOME=${XDG_DATA_HOME:-$HOME/.local/share}

# GNU (and BusyBox) stat: mtime (epoch) of the link itself, never its target.
MTIME_CMD=(stat -c %Y)
os_iso_time() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# IDE caches of a version not opened for this long are from an IDE that was upgraded.
IDE_CACHE_DAYS=90
# Your own entries in /tmp with nothing written for this long are removed.
TMP_DAYS=7
TMP_DIR=${BB_TMP_DIR:-/tmp}    # BB_TMP_DIR: for the tests only

# ---------------------------------------------------------------- never scanned
# A node_modules or build folder in here belongs to an installed program or a tool home
# (global npm, nvm Node versions, VS Code server extensions, snaps ...) and deleting it breaks it.
os_never_scan() {
    printf '%s\n' /usr /bin /sbin /lib /lib32 /lib64 /libx32 /opt /var /snap /etc /boot \
        /proc /sys /dev /run /nix /mnt/wsl /mnt/wslg \
        "$HOME/.local" "$HOME/.cache" "$HOME/.config" "$CACHE_HOME" "$DATA_HOME" "$HOME/snap" \
        "$HOME/.var" "$HOME/.vscode" "$HOME/.vscode-server" "$HOME/.vscode-insiders" \
        "$HOME/.cursor" "$HOME/.cursor-server" "$HOME/.npm" "$HOME/.nvm" "$HOME/.volta" \
        "$HOME/.bun" "$HOME/.deno" "$HOME/.yarn" "$HOME/.pnpm-store" "$HOME/.cargo" \
        "$HOME/.rustup" "$HOME/.gradle" "$HOME/.m2" "$HOME/.android" "$HOME/Android" \
        "$HOME/.nuget" "$HOME/.dotnet" "$HOME/go/pkg" "$HOME/.pub-cache" "$HOME/.rbenv" \
        "$HOME/.pyenv" "$HOME/.asdf" "$HOME/.docker" "$HOME/.swiftpm"
    if have_cmd brew; then brew --prefix 2>/dev/null; fi
}

# ---------------------------------------------------------------- cache actions
lx_npm()    { npm cache clean --force; }
lx_yarn()   { yarn cache clean; }
lx_pnpm()   { pnpm store prune; }
lx_go()     { go clean -cache; }
lx_gomod()  { go clean -modcache; }
lx_brew()   { brew cleanup; }
lx_docker() { docker builder prune -f; }
lx_nuget()  { dotnet nuget locals http-cache --clear; dotnet nuget locals plugins-cache --clear; }
lx_nuget_global() { dotnet nuget locals global-packages --clear; }
lx_pip()    { remove_dir_safe "$CACHE_HOME/pip"; }
lx_gradle() { remove_dir_safe "$HOME/.gradle/caches"; remove_dir_safe "$HOME/.gradle/daemon"; }
lx_gradle_wrapper() { remove_dir_safe "$HOME/.gradle/wrapper/dists"; }

# A Gradle daemon may be in the middle of a build started from a terminal (./gradlew),
# so it is never killed: the cache is skipped until it stops.
gradle_guard() {
    if pgrep -f GradleDaemon >/dev/null 2>&1; then
        printf 'Gradle daemon running; stop it with ./gradlew --stop'
    fi
}
docker_guard() {
    have_cmd docker || return 0
    docker info >/dev/null 2>&1 || printf 'Docker is not running'
}

# Per-version IDE cache folders (~/.cache/JetBrains/IntelliJIdea2023.2, ...) with nothing
# written for IDE_CACHE_DAYS: the IDE was upgraded and the new version has its own folder.
old_ide_caches() {
    local d
    for d in "$CACHE_HOME"/JetBrains/* "$CACHE_HOME"/Google/AndroidStudio*; do
        [ -d "$d" ] && [ ! -L "$d" ] || continue
        written_within_days "$d" "$IDE_CACHE_DAYS" || printf '%s\n' "$d"
    done
}
measure_ide_caches() {
    local total=0 d
    while IFS= read -r d; do
        [ -n "$d" ] && total=$(( total + $(dir_bytes "$d") ))
    done <<EOF
$(old_ide_caches)
EOF
    echo "$total"
}
lx_ide_caches() {
    local d
    while IFS= read -r d; do
        [ -n "$d" ] && remove_dir_safe "$d"
    done <<EOF
$(old_ide_caches)
EOF
}

# True when a file system is mounted at $1 or anywhere below it (sshfs, rclone, a USB
# stick, a bind mount): rm -rf would go into it and delete files on that file system.
has_mount_under() {
    [ -r /proc/self/mountinfo ] || return 1
    # Field 5 is the mount point; spaces in it are written as \040.
    awk -v p="$1" '{ m = $5; gsub(/\\040/, " ", m); if (m == p || index(m, p "/") == 1) { f = 1; exit } }
        END { exit !f }' /proc/self/mountinfo
}

# Your own files and folders directly in /tmp with nothing written for TMP_DAYS. Never:
# symlinks, entries holding a socket or a pipe (tmux, ssh-agent, editors, X), anything with
# a file system mounted in it, Kerberos tickets, or buildbroom's own temp files.
# tmp_entries measure|remove
tmp_entries() {
    local total=0 e d dev
    [ -d "$TMP_DIR" ] || { [ "$1" = remove ] || echo 0; return 0; }
    d=$(real_dir "$TMP_DIR")
    dev=$(stat -c %d "$d" 2>/dev/null) || dev=
    while IFS= read -r -d '' e; do
        case ${e##*/} in tmux-*|ssh-*|.X*|.ICE-unix|krb5cc*|gpg-*|buildbroom.*) continue ;; esac
        [ -n "$dev" ] && [ "$(stat -c %d "$e" 2>/dev/null)" = "$dev" ] || continue
        has_mount_under "$e" && continue
        [ -z "$(find -P "$e" -xdev \( -type s -o -type p \) -print -quit 2>/dev/null)" ] || continue
        written_within_days "$e" "$TMP_DAYS" && continue
        if [ "$1" = remove ]; then remove_dir_safe "$e"
        else total=$(( total + $(dir_bytes "$e") )); fi
    done < <(find -P "$d" -mindepth 1 -maxdepth 1 -user "$(id -u)" ! -type l -print0 2>/dev/null)
    [ "$1" = remove ] || echo "$total"
}
measure_tmp() { tmp_entries measure; }
lx_tmp() { tmp_entries remove; }

# ---------------------------------------------------------------- registration
os_register_caches() {
    local gocache="$CACHE_HOME/go-build" gomod="$HOME/go/pkg/mod" brewcache="$CACHE_HOME/Homebrew"
    if have_cmd go; then
        gocache=$(go env GOCACHE 2>/dev/null || echo "$gocache")
        gomod=$(go env GOMODCACHE 2>/dev/null || echo "$gomod")
    fi
    if have_cmd brew; then brewcache=$(brew --cache 2>/dev/null || echo "$brewcache"); fi
    local nuget="$DATA_HOME/NuGet"
    local ide_block='idea idea.sh studio studio.sh rider rider.sh pycharm pycharm.sh webstorm webstorm.sh goland goland.sh clion clion.sh'

    #         name                                       tool   block           run                measure                 guard         paths...
    add_cache 'npm cache'                                npm    ''              lx_npm             ''                      ''            "$HOME/.npm/_cacache"
    add_cache 'Yarn cache'                               yarn   ''              lx_yarn            ''                      ''            "$CACHE_HOME/yarn" "$HOME/.yarn/berry/cache"
    add_cache 'pnpm store (unreferenced only)'           pnpm   ''              lx_pnpm            ''                      ''            "$DATA_HOME/pnpm/store"
    add_cache 'Go build cache'                           go     ''              lx_go              ''                      ''            "$gocache"
    add_cache 'Gradle caches + daemon logs'              ''     "$ide_block"    lx_gradle          ''                      gradle_guard  "$HOME/.gradle/caches" "$HOME/.gradle/daemon"
    add_cache 'NuGet http + plugins cache'               dotnet 'rider rider.sh' lx_nuget          ''                      ''            "$nuget/http-cache" "$nuget/v3-cache" "$nuget/plugins-cache"
    add_cache 'pip cache'                                ''     'pip pip3'      lx_pip             ''                      ''            "$CACHE_HOME/pip"
    add_cache "JetBrains / Android Studio caches unused for $IDE_CACHE_DAYS days" \
                                                         ''     "$ide_block"    lx_ide_caches      measure_ide_caches      ''
    add_cache 'Homebrew downloads + old versions'        brew   ''              lx_brew            ''                      ''            "$brewcache"
    add_cache 'Docker build cache (images/containers/volumes untouched)' \
                                                         docker ''              lx_docker          docker_build_cache_bytes docker_guard
    add_cache "Your $TMP_DIR entries untouched for $TMP_DAYS days" \
                                                         ''     ''              lx_tmp             measure_tmp             ''
    if [ "$DEEP" = 1 ]; then
        add_cache '[deep] Go module cache'               go     ''              lx_gomod           ''                      ''            "$gomod"
        add_cache '[deep] Gradle wrapper distributions'  ''     "$ide_block"    lx_gradle_wrapper  ''                      gradle_guard  "$HOME/.gradle/wrapper/dists"
        add_cache '[deep] NuGet global packages'         dotnet 'rider rider.sh' lx_nuget_global   ''                      ''            "$HOME/.nuget/packages"
    fi

    add_watch 'Playwright browsers (npx playwright install)'  "$CACHE_HOME/ms-playwright"
    add_watch 'Android SDK'                                   "$HOME/Android/Sdk"
    add_watch 'Android emulators (AVD)'                       "$HOME/.android/avd"
    add_watch 'Trash'                                         "$DATA_HOME/Trash"
}

# ---------------------------------------------------------------- scheduled runs (systemd)
# A systemd user timer, weekly on Monday 10:00. Persistent=true runs a missed slot at the
# next boot. Output goes to the journal: journalctl --user -u buildbroom
SCHED_UNIT=buildbroom
sched_dir() { printf '%s' "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"; }

# Quote one word for a systemd command line: "..." with \ and " escaped, % as %% (unit
# specifiers) and $ as $$ (variable expansion). $2=env skips the $ rule (Environment=).
sd_quote() {
    local v=$1
    v=${v//\\/\\\\}; v=${v//\"/\\\"}; v=${v//%/%%}
    [ "${2:-}" = env ] || v=${v//\$/\$\$}
    printf '"%s"' "$v"
}

have_user_systemd() { have_cmd systemctl && systemctl --user show-environment >/dev/null 2>&1; }

os_schedule_install() {
    local dir a line bash_path
    dir=$(sched_dir)
    bash_path=${BASH:-/bin/bash}
    for a in "$BB_DIR/buildbroom.sh" "$@" "$PATH"; do
        case $a in *$'\n'*) die "cannot schedule an argument with a line break: $a" ;; esac
    done
    if ! have_user_systemd; then
        line="$(printf '%q ' "$bash_path" "$BB_DIR/buildbroom.sh" "$@")"
        die "no systemd user session found (common in WSL without systemd). Run this weekly from your own scheduler (cron, or Windows Task Scheduler: wsl.exe -e ...):
  $line"
    fi
    mkdir -p "$dir" || die "cannot create $dir"

    line="ExecStart=$(sd_quote "$bash_path") $(sd_quote "$BB_DIR/buildbroom.sh")"
    for a in "$@"; do line="$line $(sd_quote "$a")"; done
    {
        echo '[Unit]'
        echo 'Description=buildbroom: clean developer caches'
        echo
        echo '[Service]'
        echo 'Type=oneshot'
        echo "$line"
        echo "Environment=$(sd_quote "PATH=$PATH" env) \"NO_COLOR=1\""
        echo 'Nice=10'
        echo 'IOSchedulingClass=idle'
    } > "$dir/$SCHED_UNIT.service.tmp" || die "cannot write $dir/$SCHED_UNIT.service"
    {
        echo '[Unit]'
        echo 'Description=Run buildbroom weekly'
        echo
        echo '[Timer]'
        echo 'OnCalendar=Mon *-*-* 10:00:00'
        echo 'Persistent=true'
        echo
        echo '[Install]'
        echo 'WantedBy=timers.target'
    } > "$dir/$SCHED_UNIT.timer.tmp" || die "cannot write $dir/$SCHED_UNIT.timer"
    mv -f "$dir/$SCHED_UNIT.service.tmp" "$dir/$SCHED_UNIT.service"
    mv -f "$dir/$SCHED_UNIT.timer.tmp" "$dir/$SCHED_UNIT.timer"

    systemctl --user daemon-reload || die "systemctl --user daemon-reload failed"
    systemctl --user enable --now "$SCHED_UNIT.timer" >/dev/null 2>&1 ||
        die "systemctl could not enable $SCHED_UNIT.timer"

    info "Scheduled weekly (Monday 10:00, or at the next boot if missed):"
    printf '  %s' "$bash_path"; printf ' %q' "$BB_DIR/buildbroom.sh" "$@"; echo
    echo "  log:    journalctl --user -u $SCHED_UNIT"
    echo "  units:  $dir/$SCHED_UNIT.service, $SCHED_UNIT.timer"
    echo "  remove: $BB_DIR/buildbroom.sh --unschedule"
    if have_cmd loginctl && [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" != yes ]; then
        note "User timers run only while you are logged in. To run it anyway: loginctl enable-linger $(id -un)"
    fi
    echo "The script path is stored in the unit: run --schedule again if you move the repo."
}

os_schedule_remove() {
    local dir
    dir=$(sched_dir)
    if have_user_systemd; then systemctl --user disable --now "$SCHED_UNIT.timer" >/dev/null 2>&1; fi
    if [ -e "$dir/$SCHED_UNIT.timer" ] || [ -e "$dir/$SCHED_UNIT.service" ]; then
        rm -f "$dir/$SCHED_UNIT.timer" "$dir/$SCHED_UNIT.service" &&
            info "Removed the scheduled run ($dir/$SCHED_UNIT.timer)."
        if have_user_systemd; then systemctl --user daemon-reload >/dev/null 2>&1; fi
    else
        info "No scheduled run found."
    fi
}
