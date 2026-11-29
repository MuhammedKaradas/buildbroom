# Roadmap

## v0.1: Windows script (done)
- PowerShell 5.1+ script, dry run by default
- Global caches + per-project artifacts with marker / git-ignore / age checks
- Junction-safe deletion

## v0.2: macOS + Linux (done)
- macOS (done, #1): `unix/buildbroom.sh` (bash 3.2+) with the same options as `--flags` and the same
  safety rules; shared logic in `unix/lib/common.sh`, platform locations in `unix/lib/macos.sh`
- Linux (done, #2): `unix/lib/linux.sh` on top of the same core: XDG cache locations, pip, old IDE caches,
  your old `/tmp` entries, a JSON config reader in plain awk, `--schedule` with a systemd user timer
- Cache locations: `~/.npm`, `~/.cache/*`, `~/Library/Caches/*`, `~/.gradle`, `~/go/pkg/mod`
  (with `-Deep` only), Xcode `DerivedData`, iOS simulators (report only), Homebrew `brew cleanup`
- Never follow symlinks (`find -P`, `rm -rf` on the link itself only)
- On every platform: JSON output (#3), stale git worktree report (#5), watch list and growth since the
  last run (#7), weekly scheduled runs (#9: Task Scheduler, launchd, systemd timer), Gradle daemons are
  never killed (#11)

## v0.3: shared rule set
- Move the cache and artifact rules into one `rules.json`, read by both scripts,
  so adding a new tool is a one-line change

## v0.4: single cross-platform command
Options, to be decided:
- **npm package** (`npx buildbroom`): easiest for JS developers, Node is already installed
- **Go or Rust binary**: no runtime needed, one file per OS, could ship via winget / scoop / Homebrew
- Keep the shell scripts as zero-dependency fallbacks

## Ideas
- Interactive mode: pick which items to delete from the report
- Docker: report reclaimable space per image/volume and compact the WSL vhdx (needs admin)
