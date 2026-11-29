<#
.SYNOPSIS
  buildbroom - safely reclaim disk space eaten by developer caches and build artifacts.

.DESCRIPTION
  Three kinds of work:

    caches     Global, re-downloadable tool caches (npm, Gradle, NuGet, Go, Yarn, pnpm,
               Docker build cache, old Temp files, crash dumps).
    artifacts  Per-project build output (node_modules, bin/obj, target, .next, build, ...)
               found under the roots you give it. Ideal for many repos / git worktrees.
    worktrees  Linked git worktrees under the roots that look abandoned. Report only.

  Safety model:
    * Dry run by default. Nothing is deleted unless -Apply is passed.
    * An artifact folder is only a candidate when:
        - its name is on the known list AND a matching project marker sits next to it
          (node_modules needs package.json, bin/obj need a *.csproj, target needs Cargo.toml/pom.xml ...)
        - git says it is ignored (git check-ignore), so committed folders are never touched
          (use -NoGitCheck for projects that are not git repos)
        - it has not been modified for -OlderThanDays days (active worktrees are kept)
    * Deletion uses `rmdir /s /q`, which removes junctions/symlinks WITHOUT following them.
      (PowerShell 5.1 Remove-Item can follow junctions - e.g. pnpm/monorepo workspace links -
      and delete the real source. buildbroom never uses it on artifact folders.)
    * Paths are never followed through reparse points while scanning or measuring.
    * A running Gradle daemon is never killed: the Gradle cache is skipped until it stops.
    * Big items like Docker/WSL virtual disks and Android SDKs are reported, never deleted.

.EXAMPLE
  .\buildbroom.ps1                                   # report caches + artifacts (dry run)
  .\buildbroom.ps1 -Mode artifacts -Roots F:\code    # report build artifacts under F:\code
  .\buildbroom.ps1 -Mode artifacts -Roots F:\code -OlderThanDays 14 -Apply
  .\buildbroom.ps1 -Mode caches -Apply
  .\buildbroom.ps1 -Json -Roots F:\code > report.json
  .\buildbroom.ps1 -Schedule                         # weekly caches cleanup (Task Scheduler)
#>
[CmdletBinding()]
param(
    [ValidateSet('all', 'caches', 'artifacts', 'worktrees')]
    [string]$Mode = 'all',

    [string[]]$Roots,

    [int]$OlderThanDays = 7,

    [int]$TempDays = 3,

    [int]$MaxDepth = 8,

    [int]$StaleDays = 30,

    [string[]]$Exclude = @(),

    [switch]$NoGitCheck,

    [switch]$Deep,

    [switch]$Apply,

    [switch]$Json,

    [switch]$Schedule,

    [switch]$Unschedule,

    [string]$LogFile,

    [string]$Config = (Join-Path $env:USERPROFILE '.config\buildbroom\config.json')
)

$ErrorActionPreference = 'Continue'
$Version = '0.2.0'
$U  = $env:USERPROFILE
$LA = $env:LOCALAPPDATA
$Bound = $PSBoundParameters
# Sizes measured by the last run, to show what grew since then (see Save-History).
$ConfigHome = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path $U '.config' }
$HistoryFile = Join-Path $ConfigHome 'buildbroom\last-run.tsv'
$GrowthMin = 10MB
$TaskName = if ($env:BB_TASK_NAME) { $env:BB_TASK_NAME } else { 'buildbroom' }

if ($LogFile) {
    $logDir = Split-Path -Parent $LogFile
    if ($logDir -and -not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
    try { Start-Transcript -LiteralPath $LogFile -Append | Out-Null } catch { }
}

# ---------------------------------------------------------------- output
# With -Json, stdout carries only the JSON; every other line goes to stderr.
if ($Json) { try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch { } }
function Say([string]$msg, [string]$color = 'Gray') {
    if ($Json) { [Console]::Error.WriteLine($msg) } else { Write-Host $msg -ForegroundColor $color }
}
function Warn([string]$msg) {
    if ($Json) { [Console]::Error.WriteLine("WARNING: $msg") } else { Write-Warning $msg }
}
function Stop-BB([string]$msg) {
    [Console]::Error.WriteLine("buildbroom: $msg")
    exit 2
}

# ~ and %VARS% in paths from the command line or the config file.
function Expand-UserPath([string]$p) {
    if ($p -eq '~') { return $U }
    if ($p -match '^~[\\/]') { $p = Join-Path $U $p.Substring(2) }
    return [Environment]::ExpandEnvironmentVariables($p)
}
# -File passes "a,b" as one string: split comma-separated lists.
function Split-List($items) { return @($items | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }

# ---------------------------------------------------------------- config
# The whole file is read and checked first, then applied. An unreadable config stops the
# run: going on would lose its excludes while roots stored in a scheduled task still apply.
$CfgWatch = @()
if (Test-Path -LiteralPath $Config) {
    try {
        $cfg = Get-Content -LiteralPath $Config -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $c = @{
            Roots = @($cfg.roots | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
            Exclude = @($cfg.exclude | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
            Watch = @($cfg.watch | Where-Object { $null -ne $_ } | ForEach-Object { Expand-UserPath ([string]$_) })
            Older = $(if ($null -ne $cfg.olderThanDays) { [int]$cfg.olderThanDays } else { $null })
            Stale = $(if ($null -ne $cfg.staleDays) { [int]$cfg.staleDays } else { $null })
        }
    } catch { Stop-BB "could not read config $Config ($($_.Exception.Message)); fix or remove it. Nothing was cleaned." }
    if (-not $Bound.ContainsKey('Roots') -and $c.Roots.Count) { $Roots = $c.Roots }
    if (-not $Bound.ContainsKey('OlderThanDays') -and $null -ne $c.Older) { $OlderThanDays = $c.Older }
    if (-not $Bound.ContainsKey('StaleDays') -and $null -ne $c.Stale) { $StaleDays = $c.Stale }
    # Excludes from the config always apply, also next to -Exclude: more excludes is safer.
    $Exclude = @($Exclude) + $c.Exclude
    $CfgWatch = $c.Watch
}
$Roots = @(Split-List $Roots | ForEach-Object { Expand-UserPath $_ })
$Exclude = @(Split-List $Exclude | ForEach-Object { Expand-UserPath $_ })

# ---------------------------------------------------------------- helpers
function Format-Size([double]$bytes) {
    if ($bytes -ge 1GB) { return '{0:N2} GB' -f ($bytes / 1GB) }
    if ($bytes -ge 1MB) { return '{0:N0} MB' -f ($bytes / 1MB) }
    return '{0:N0} KB' -f ($bytes / 1KB)
}

function Get-FreeBytes {
    $d = Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction SilentlyContinue
    if ($d) { return [double]$d.Free } else { return 0 }
}

function Get-Epoch { return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
function ConvertTo-Iso($t) {
    if ($null -eq $t -or $t -eq [datetime]::MinValue) { return $null }
    return $t.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
}
function ConvertFrom-Epoch([int64]$s) { return [DateTimeOffset]::FromUnixTimeSeconds($s).UtcDateTime }

function Test-Reparse([IO.FileSystemInfo]$i) {
    return [bool]($i.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

# Size and newest write time of a directory tree, never following junctions/symlinks.
# A folder's own LastWriteTime only changes when its direct children change, so the
# newest time anywhere inside is the only reliable "was this used recently" signal.
function Get-DirStats([string]$path) {
    $r = [pscustomobject]@{ Bytes = [double]0; Newest = [datetime]::MinValue }
    if (-not (Test-Path -LiteralPath $path)) { return $r }
    $root = Get-Item -LiteralPath $path -Force
    $r.Newest = $root.LastWriteTime
    $stack = New-Object System.Collections.Stack
    $stack.Push($root)
    while ($stack.Count) {
        $dir = $stack.Pop()
        try { $items = $dir.GetFileSystemInfos() } catch { continue }
        foreach ($i in $items) {
            if ($i.LastWriteTime -gt $r.Newest) { $r.Newest = $i.LastWriteTime }
            if (Test-Reparse $i) { continue }
            if ($i -is [IO.DirectoryInfo]) { $stack.Push($i) } else { $r.Bytes += $i.Length }
        }
    }
    return $r
}
function Get-DirBytes([string]$path) { return (Get-DirStats $path).Bytes }

# Remove a directory without following reparse points (rmdir /s removes a junction or
# symlink itself and never enters it). Returns $true when the folder is fully gone.
function Remove-DirSafe([string]$path) {
    if (-not $Apply) { return $false }
    if (-not (Test-Path -LiteralPath $path)) { return $true }
    if ($path.Contains('%')) { Warn "Skipping path with '%' (cmd would expand it): $path"; return $false }
    cmd /c "rmdir /s /q `"$path`"" 2>$null | Out-Null
    return -not (Test-Path -LiteralPath $path)
}

function Test-Running([string[]]$names) {
    if (-not $names) { return $null }
    $p = Get-Process -Name $names -ErrorAction SilentlyContinue
    if ($p) { return ($p | Select-Object -ExpandProperty ProcessName -Unique) -join ', ' }
    return $null
}

function Test-Cmd([string]$name) { return [bool](Get-Command $name -ErrorAction SilentlyContinue) }

# One row per item. Name: cache / report-only label; Path: folder; Newest: newest write
# inside (artifacts); Prev: size in the last run (set by Add-History).
$script:Rows = New-Object System.Collections.ArrayList
function Add-Row($kind, $name, $path, $bytes, $status, $newest = $null) {
    [void]$script:Rows.Add([pscustomobject]@{
        Kind = $kind; Name = $name; Path = $path; Size = [double]$bytes; Status = $status; Newest = $newest; Prev = $null })
}
function Get-ItemText($r) {
    if ($r.Name -and $r.Path) { return "$($r.Name)  ($($r.Path))" }
    if ($r.Name) { return $r.Name }
    return $r.Path
}

# ---------------------------------------------------------------- caches
# A Gradle daemon may be in the middle of a build started from a terminal (gradlew), so it
# is never killed: the Gradle cache is skipped until it stops.
function Get-GradleGuard {
    $d = Get-CimInstance Win32_Process -Filter "Name='java.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match 'GradleDaemon' }
    if ($d) { return 'Gradle daemon running; stop it with gradlew --stop' }
    return $null
}

$CacheTargets = @(
    @{ Name = 'npm cache'; Path = "$LA\npm-cache\_cacache"; Tool = 'npm'; Block = @(); Run = {
        npm cache clean --force 2>$null | Out-Null }
    }
    @{ Name = 'Yarn cache'; Path = "$LA\Yarn\Cache"; Tool = 'yarn'; Block = @(); Run = {
        yarn cache clean 2>$null | Out-Null }
    }
    @{ Name = 'pnpm store (unreferenced only)'; Path = "$LA\pnpm"; Tool = 'pnpm'; Block = @(); Run = {
        pnpm store prune 2>$null | Out-Null }
    }
    @{ Name = 'Go build cache'; Path = "$LA\go-build"; Tool = 'go'; Block = @(); Run = {
        go clean -cache 2>$null | Out-Null }
    }
    @{ Name = 'Gradle caches + daemon logs'; Path = "$U\.gradle\caches"; Extra = @("$U\.gradle\daemon");
       Block = @('studio64', 'idea64'); Guard = { Get-GradleGuard }; Run = {
        [void](Remove-DirSafe "$U\.gradle\caches")
        [void](Remove-DirSafe "$U\.gradle\daemon") }
    }
    @{ Name = 'NuGet http + plugins cache'; Path = "$LA\NuGet\v3-cache"; Extra = @("$LA\NuGet\plugins-cache");
       Tool = 'dotnet'; Block = @('devenv', 'rider64'); Run = {
        dotnet nuget locals http-cache --clear | Out-Null
        dotnet nuget locals plugins-cache --clear | Out-Null }
    }
    @{ Name = "Temp entries untouched for $TempDays days"; Path = $null; Block = @(); Guard = { Get-TempGuard }; Measure = {
            [double]$s = 0
            foreach ($e in (Get-OldTempEntries)) { $s += $e.Bytes }
            $s }
       Run = {
            foreach ($e in (Get-OldTempEntries)) {
                if ($e.Item -is [IO.DirectoryInfo]) { [void](Remove-DirSafe $e.Item.FullName) }
                else { Remove-Item -LiteralPath $e.Item.FullName -Force -ErrorAction SilentlyContinue }
            } }
    }
    @{ Name = 'Crash dumps'; Path = "$LA\CrashDumps"; Block = @(); Run = {
        Get-ChildItem -LiteralPath "$LA\CrashDumps" -File -Force -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue }
    }
    @{ Name = 'Docker build cache (images/containers/volumes untouched)'; Path = $null; Tool = 'docker'; Block = @();
       Measure = { Get-DockerBuildCacheBytes }
       Run = { if (docker info 2>$null) { docker builder prune -f 2>$null | Out-Null } }
    }
)
if ($Deep) {
    $CacheTargets += @{ Name = '[deep] NuGet global packages'; Path = "$U\.nuget\packages"; Tool = 'dotnet';
        Block = @('devenv', 'rider64'); Run = { dotnet nuget locals global-packages --clear | Out-Null } }
    $CacheTargets += @{ Name = '[deep] Gradle wrapper distributions'; Path = "$U\.gradle\wrapper\dists";
        Block = @('studio64', 'idea64'); Guard = { Get-GradleGuard }; Run = { [void](Remove-DirSafe "$U\.gradle\wrapper\dists") } }
}

# Reclaimable Docker build cache in bytes, from `docker system df` (decimal units such as
# "1.5GB"). 0 when Docker is missing, not running or fails (seen with containerd snapshot
# issues). Reclaimable, not total: `docker builder prune` keeps cache that is in use.
function Get-DockerBuildCacheBytes {
    if (-not (Test-Cmd 'docker')) { return [double]0 }
    $lines = docker system df --format '{{.Type}}|{{.Reclaimable}}' 2>$null
    if ($LASTEXITCODE -ne 0) { return [double]0 }
    foreach ($l in @($lines)) {
        $parts = "$l".Split('|')
        if ($parts.Count -lt 2 -or $parts[0] -ne 'Build Cache') { continue }
        $m = [regex]::Match($parts[1], '^\s*([0-9.]+)\s*([kKMGT]?B)\b')
        if (-not $m.Success) { return [double]0 }
        $mult = @{ 'B' = 1; 'KB' = 1e3; 'MB' = 1e6; 'GB' = 1e9; 'TB' = 1e12 }[$m.Groups[2].Value]
        return [double]::Parse($m.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture) * $mult
    }
    return [double]0
}

# TEMP must be a temp folder: never a drive root, the profile folder or a folder above it.
function Get-TempGuard {
    $t = "$env:TEMP".TrimEnd('\')
    if (-not $t -or -not (Test-Path -LiteralPath $t)) { return 'TEMP is not set' }
    $full = (Resolve-Path -LiteralPath $t).ProviderPath.TrimEnd('\')
    if ($full.Length -le 3 -or "$U\".StartsWith("$full\", [StringComparison]::OrdinalIgnoreCase)) {
        return "TEMP is $full, not a temp folder"
    }
    return $null
}

# Top-level Temp entries with nothing inside written for -TempDays days.
function Get-OldTempEntries {
    $cut = (Get-Date).AddDays(-$TempDays)
    foreach ($i in (Get-ChildItem -LiteralPath $env:TEMP -Force -ErrorAction SilentlyContinue)) {
        if ($i -is [IO.DirectoryInfo] -and -not (Test-Reparse $i)) {
            $st = Get-DirStats $i.FullName
            if ($st.Newest -lt $cut) { [pscustomobject]@{ Item = $i; Bytes = $st.Bytes } }
        } elseif ($i.LastWriteTime -lt $cut) {
            [pscustomobject]@{ Item = $i; Bytes = $(if ($i -is [IO.FileInfo]) { $i.Length } else { 0 }) }
        }
    }
}

$WatchOnly = [ordered]@{
    'Docker Desktop data disk'  = "$LA\Docker\wsl"
    'WSL distro disks'          = "$LA\wsl"
    'Android SDK'               = "$LA\Android\Sdk"
    'Android emulators (AVD)'   = "$U\.android\avd"
    'Downloads'                 = "$U\Downloads"
}

function Get-CacheBytes($t) {
    if ($t.Measure) { return [double](& $t.Measure) }
    $b = [double]0
    foreach ($p in @($t.Path) + @($t.Extra)) { if ($p) { $b += Get-DirBytes $p } }
    return $b
}

function Invoke-Caches {
    foreach ($t in $CacheTargets) {
        $bytes = Get-CacheBytes $t
        if ($t.Tool -and -not (Test-Cmd $t.Tool)) { Add-Row 'cache' $t.Name $null $bytes "skipped ($($t.Tool) not on PATH)"; continue }
        $busy = Test-Running $t.Block
        if ($busy) { Add-Row 'cache' $t.Name $null $bytes "skipped ($busy running)"; continue }
        $reason = if ($t.Guard) { & $t.Guard } else { $null }
        if ($reason) { Add-Row 'cache' $t.Name $null $bytes "skipped ($reason)"; continue }
        if (-not $Apply) { Add-Row 'cache' $t.Name $null $bytes 'would clean'; continue }
        & $t.Run
        # Report what was really freed, not what we hoped to free.
        $after = Get-CacheBytes $t
        $freed = [math]::Max(0, $bytes - $after)
        $status = if ($after -gt 0 -and $freed -lt $bytes) { "cleaned ($(Format-Size $after) left, in use or kept by the tool)" } else { 'cleaned' }
        Add-Row 'cache' $t.Name $null $freed $status
    }
    foreach ($k in $WatchOnly.Keys) {
        $b = Get-DirBytes $WatchOnly[$k]
        if ($b -gt 0) { Add-Row 'watch' $k $WatchOnly[$k] $b 'report only' }
    }
    foreach ($p in $CfgWatch) {
        $b = Get-DirBytes $p
        if ($b -gt 0) { Add-Row 'watch' $null $p $b 'report only' }
    }
}

# ---------------------------------------------------------------- artifacts
# folder name -> markers that must exist in the parent folder
$ArtifactRules = [ordered]@{
    'node_modules'  = @('package.json')
    '.next'         = @('package.json')
    '.nuxt'         = @('package.json')
    '.svelte-kit'   = @('package.json')
    '.turbo'        = @('package.json', 'turbo.json')
    '.angular'      = @('angular.json')
    '.parcel-cache' = @('package.json')
    'dist'          = @('package.json')
    'bin'           = @('*.csproj', '*.fsproj', '*.vbproj')
    'obj'           = @('*.csproj', '*.fsproj', '*.vbproj')
    'target'        = @('Cargo.toml', 'pom.xml')
    'build'         = @('build.gradle', 'build.gradle.kts', 'settings.gradle', 'settings.gradle.kts', 'pubspec.yaml', 'CMakeLists.txt')
    '.gradle'       = @('build.gradle', 'build.gradle.kts', 'settings.gradle', 'settings.gradle.kts')
    '.dart_tool'    = @('pubspec.yaml')
    '__pycache__'   = @('*.py')
    '.pytest_cache' = @('*.py', 'pytest.ini', 'pyproject.toml')
    '.mypy_cache'   = @('*.py', 'pyproject.toml')
}
# Folder names never scanned into. node_modules is here too: when it is not itself a
# candidate, its packages (each with a package.json) must never be mistaken for projects.
$NeverDescend = @('.git', '.hg', '.svn', '.vs', '.idea', 'node_modules')

# SDKs installed as git checkouts (Flutter) are full of folders that look like projects
# (pubspec.yaml next to .dart_tool and build). They belong to the tool: never scan them.
function Get-SdkFolders {
    if ($env:FLUTTER_ROOT) { $env:FLUTTER_ROOT }
    $c = Get-Command flutter -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c -and $c.Source) {
        $sdk = Split-Path -Parent (Split-Path -Parent $c.Source)
        if ($sdk -and (Test-Path -LiteralPath (Join-Path $sdk 'packages\flutter_tools'))) { $sdk }
    }
}

# Tool and OS locations never scanned, even if a root contains them. A node_modules or
# bin folder in there belongs to an installed program (global npm, VS Code extensions,
# nvm Node versions ...) and deleting it breaks that program.
$NeverScan = @(
    @($env:APPDATA, $LA, "$U\AppData", $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:windir,
      "$U\.vscode", "$U\.vscode-insiders", "$U\.cursor", "$U\.nuget", "$U\.gradle", "$U\.android",
      "$U\.cargo", "$U\.rustup", "$U\.npm", "$U\.nvm", "$U\scoop", "$U\go\pkg", "$U\.pub-cache",
      "$U\.dotnet", "$U\.m2", "$U\.pnpm-store", "$U\.bun", "$U\.deno") + @(Get-SdkFolders)
) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }

function Test-NeverScan([string]$path) {
    # Any user's AppData (other profiles under C:\Users): its profile has an NTUSER.DAT.
    if ((Split-Path -Leaf $path) -eq 'AppData' -and (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $path) 'NTUSER.DAT'))) { return $true }
    foreach ($n in $NeverScan) {
        if ($path -eq $n -or $path.StartsWith("$n\", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Test-Marker([string]$parent, [string[]]$markers) {
    foreach ($m in $markers) {
        if ($m.Contains('*')) { if (Get-ChildItem -LiteralPath $parent -Filter $m -File -Force -ErrorAction SilentlyContinue | Select-Object -First 1) { return $true } }
        elseif (Test-Path -LiteralPath (Join-Path $parent $m)) { return $true }
    }
    return $false
}

# 0 = ignored, 1 = tracked/not ignored, 128 = not a git repo
# A git that fails to start leaves $LASTEXITCODE untouched, so it is set to 128 first.
function Get-GitIgnoreState([string]$parent, [string]$name) {
    $global:LASTEXITCODE = 128
    git -C $parent check-ignore -q -- $name 2>$null | Out-Null
    return $LASTEXITCODE
}

function Find-Artifacts([string]$root) {
    $found = New-Object System.Collections.ArrayList
    $stack = New-Object System.Collections.Stack
    $stack.Push(@((Get-Item -LiteralPath $root -Force), 0))
    while ($stack.Count) {
        $entry = $stack.Pop(); $dir = $entry[0]; $depth = $entry[1]
        try { $subs = $dir.GetDirectories() } catch { continue }
        foreach ($s in $subs) {
            if (Test-Reparse $s) { continue }
            if (Test-NeverScan $s.FullName) { continue }
            if ($ArtifactRules.Contains($s.Name) -and (Test-Marker $dir.FullName $ArtifactRules[$s.Name])) {
                [void]$found.Add($s); continue          # never descend into an artifact
            }
            if ($NeverDescend -contains $s.Name) { continue }
            if ($depth + 1 -lt $MaxDepth) { $stack.Push(@($s, ($depth + 1))) }
        }
    }
    return $found
}

# The real path of an existing folder: junctions and symlinks followed, 8.3 short names
# (C:\Users\JOHNSM~1) expanded, so the never-scan check sees the real location.
function Get-RealPath([string]$p) {
    $p = (Resolve-Path -LiteralPath $p).ProviderPath
    for ($n = 0; $n -lt 16; $n++) {
        $i = Get-Item -LiteralPath $p -Force
        if (-not (Test-Reparse $i) -or -not $i.Target) { break }
        $t = @($i.Target)[0]
        if (-not [IO.Path]::IsPathRooted($t)) { $t = Join-Path (Split-Path -Parent $p) $t }
        $p = $t -replace '^\\\\\?\\', ''
    }
    $parts = $p.TrimEnd('\').Split('\')
    $out = $parts[0]
    foreach ($seg in ($parts | Select-Object -Skip 1)) {
        if ($seg.Contains('~')) {
            $long = Get-ChildItem -LiteralPath "$out\" -Filter $seg -Force -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($long) { $seg = $long.Name }
        }
        $out = "$out\$seg"
    }
    if ($out -notmatch '\\') { $out += '\' }
    return $out
}

# Full paths of the usable roots, with a warning for each one that is skipped.
function Get-ScanRoots {
    foreach ($root in $Roots) {
        if (-not (Test-Path -LiteralPath $root)) { Warn "Root not found: $root"; continue }
        $root = Get-RealPath $root
        if ($root.Length -gt 3) { $root = $root.TrimEnd('\') }
        if (Test-NeverScan $root) { Warn "Root is a tool/system folder, skipped: $root"; continue }
        $root
    }
}

function Invoke-Artifacts([string[]]$scanRoots) {
    $cut = (Get-Date).AddDays(-$OlderThanDays)
    foreach ($root in $scanRoots) {
        Say "Scanning $root ..." DarkGray
        foreach ($a in (Find-Artifacts $root)) {
            $path = $a.FullName
            if ($Exclude | Where-Object { $path -like $_ }) { continue }
            $st = Get-DirStats $path
            $bytes = $st.Bytes
            $nw = ConvertTo-Iso $st.Newest
            if ($st.Newest -gt $cut) { Add-Row 'artifact' $null $path $bytes "kept (used < $OlderThanDays d ago)" $nw; continue }
            if (-not $NoGitCheck) {
                $g = Get-GitIgnoreState $a.Parent.FullName $a.Name
                if ($g -eq 1)  { Add-Row 'artifact' $null $path $bytes 'kept (tracked by git)' $nw; continue }
                if ($g -ne 0)  { Add-Row 'artifact' $null $path $bytes 'kept (not a git repo; -NoGitCheck)' $nw; continue }
            }
            if (-not $Apply) { Add-Row 'artifact' $null $path $bytes 'would delete' $nw; continue }
            if (Remove-DirSafe $path) { Add-Row 'artifact' $null $path $bytes 'deleted' $nw }
            else {
                $left = Get-DirBytes $path
                Add-Row 'artifact' $null $path ([math]::Max(0, $bytes - $left)) "partly deleted ($(Format-Size $left) in use)" $nw
            }
        }
    }
}

# ---------------------------------------------------------------- worktrees (report only)
# Linked git worktrees that look abandoned: the folder is gone (prunable), the branch is
# already merged into the default branch, or the last commit is older than -StaleDays.
# Nothing is removed: removing a worktree can lose uncommitted work.

# Common git dirs (unique) of every repo with a .git under the roots.
function Find-GitCommonDirs([string[]]$scanRoots) {
    $seen = @{}
    foreach ($root in $scanRoots) {
        $stack = New-Object System.Collections.Stack
        $stack.Push(@((Get-Item -LiteralPath $root -Force), 0))
        while ($stack.Count) {
            $entry = $stack.Pop(); $dir = $entry[0]; $depth = $entry[1]
            if (Test-Path -LiteralPath (Join-Path $dir.FullName '.git')) {
                $gd = git -C $dir.FullName rev-parse --path-format=absolute --git-common-dir 2>$null
                if ($LASTEXITCODE -eq 0 -and $gd) {
                    $gd = ("$gd".Trim()) -replace '/', '\'
                    if (-not $seen.ContainsKey($gd)) { $seen[$gd] = 1; $gd }
                }
            }
            if ($depth + 1 -ge $MaxDepth) { continue }
            try { $subs = $dir.GetDirectories() } catch { continue }
            foreach ($s in $subs) {
                if ((Test-Reparse $s) -or (Test-NeverScan $s.FullName) -or ($NeverDescend -contains $s.Name)) { continue }
                $stack.Push(@($s, ($depth + 1)))
            }
        }
    }
}

# Default branch to compare against: origin/HEAD (e.g. origin/main), else local main or master.
function Get-DefaultBranch([string]$gd) {
    $b = git --git-dir=$gd symbolic-ref -q --short refs/remotes/origin/HEAD 2>$null
    if ($LASTEXITCODE -eq 0 -and $b) { return "$b".Trim() }
    foreach ($b in 'main', 'master') {
        git --git-dir=$gd show-ref -q --verify "refs/heads/$b" 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { return $b }
    }
    return $null
}

function Test-Worktree($gd, $def, $w) {
    if ($w.Prunable) { Add-Row 'worktree' $null $w.Path 0 'report only: folder is gone (git worktree prune)'; return }
    if (-not (Test-Path -LiteralPath $w.Path)) { return }
    $reasons = @()
    # Merged: its commit is in the default branch, which has moved on since. A branch still
    # at the default branch's tip may have been created a minute ago, so the age check decides.
    if ($def -and $w.Head -and $w.Branch -ne ($def -replace '^origin/', '')) {
        $tip = git --git-dir=$gd rev-parse -q --verify "$def^{commit}" 2>$null
        if ("$tip".Trim() -ne $w.Head) {
            git --git-dir=$gd merge-base --is-ancestor $w.Head $def 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { $reasons += "merged into $def" }
        }
    }
    $ct = git -C $w.Path log -1 --format=%ct 2>$null
    if ($LASTEXITCODE -eq 0 -and "$ct" -match '^\d+$') {
        $age = [math]::Floor(((Get-Epoch) - [int64]"$ct") / 86400)
        if ($age -ge $StaleDays) { $reasons += "last commit $age d ago" }
    }
    if (-not $reasons) { return }          # in use: not reported
    $text = $reasons -join ', '
    $dirty = git -C $w.Path status --porcelain 2>$null | Select-Object -First 1
    if ($dirty) { $text += '; HAS UNCOMMITTED CHANGES' }
    if ($w.Locked) { $text += '; locked' }
    Add-Row 'worktree' $null $w.Path (Get-DirBytes $w.Path) "report only: $text"
}

function Invoke-Worktrees([string[]]$scanRoots) {
    foreach ($gd in @(Find-GitCommonDirs $scanRoots)) {
        $def = Get-DefaultBranch $gd
        $lines = @(git --git-dir=$gd worktree list --porcelain 2>$null) + @('')
        $n = 0; $w = $null
        # Porcelain blocks separated by empty lines; the first block is the main worktree.
        foreach ($line in $lines) {
            if ($line -like 'worktree *') {
                $w = @{ Path = ($line.Substring(9) -replace '/', '\'); Head = $null; Branch = $null; Prunable = $false; Locked = $false }
            } elseif (-not $w) { continue }
            elseif ($line -like 'HEAD *') { $w.Head = $line.Substring(5) }
            elseif ($line -like 'branch *') { $w.Branch = $line.Substring(7) -replace '^refs/heads/', '' }
            elseif ($line -eq 'prunable' -or $line -like 'prunable *') { $w.Prunable = $true }
            elseif ($line -eq 'locked' -or $line -like 'locked *') { $w.Locked = $true }
            elseif ($line -eq '') {
                $n++
                if ($n -gt 1) { Test-Worktree $gd $def $w }
                $w = $null
            }
        }
    }
}

# ---------------------------------------------------------------- growth since the last run
# HistoryFile: a "# buildbroom last run EPOCH" line, then KEY<TAB>BYTES per row, where KEY
# is kind|name|path. Rows this run cleaned are stored as 0, so the next run shows how much
# came back.
$script:LastRun = $null
function Get-RowKey($r) { return "$($r.Kind)|$($r.Name)|$($r.Path)" }
function Read-History {
    $h = @{}
    if (-not (Test-Path -LiteralPath $HistoryFile)) { return $h }
    $lines = @([IO.File]::ReadAllLines($HistoryFile))
    if (-not $lines.Count) { return $h }
    $m = [regex]::Match($lines[0], '^# buildbroom last run (\d+)$')
    if (-not $m.Success) { return $h }
    $script:LastRun = [int64]$m.Groups[1].Value
    foreach ($l in ($lines | Select-Object -Skip 1)) {
        $i = $l.LastIndexOf("`t")
        if ($i -gt 0) { $h[$l.Substring(0, $i)] = [double]$l.Substring($i + 1) }
    }
    return $h
}
$script:History = $null
function Add-History {
    $script:History = Read-History
    if ($null -eq $script:LastRun) { return }
    foreach ($r in $script:Rows) {
        $k = Get-RowKey $r
        $r.Prev = if ($script:History.ContainsKey($k)) { $script:History[$k] } else { [double]0 }
    }
}
# Rows of a kind this run did not measure (an artifacts-only run does not measure caches)
# are carried over from the previous file.
function Save-History {
    try {
        $dir = Split-Path -Parent $HistoryFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $out = New-Object System.Collections.Generic.List[string]
        $out.Add("# buildbroom last run $(Get-Epoch)")
        # Kinds this mode measures: a missing row of such a kind is dropped, not carried over.
        $kinds = @{}; $seen = @{}
        $measured = switch ($Mode) {
            'caches' { 'cache', 'watch' }
            'artifacts' { 'artifact', 'worktree' }
            'worktrees' { 'worktree' }
            default { if ($RootsNote) { 'cache', 'watch' } else { 'cache', 'watch', 'artifact', 'worktree' } }
        }
        foreach ($m in $measured) { $kinds[$m] = 1 }
        foreach ($r in $script:Rows) {
            $k = Get-RowKey $r
            $seen[$k] = 1
            $b = if ($r.Status -match '^(cleaned|deleted|partly deleted)') { 0 } else { [int64]$r.Size }
            $out.Add("$k`t$b")
        }
        if ($script:History) {
            foreach ($k in $script:History.Keys) {
                if (-not $seen.ContainsKey($k) -and -not $kinds.ContainsKey($k.Split('|')[0])) { $out.Add("$k`t$([int64]$script:History[$k])") }
            }
        }
        $tmp = "$HistoryFile.tmp"
        [IO.File]::WriteAllLines($tmp, $out.ToArray(), (New-Object System.Text.UTF8Encoding $false))
        Move-Item -LiteralPath $tmp -Destination $HistoryFile -Force
    } catch { }
}
function Write-Growth {
    if ($null -eq $script:LastRun) { return }
    $g = @($script:Rows | Where-Object { $null -ne $_.Prev -and ($_.Size - $_.Prev) -ge $GrowthMin } |
        Sort-Object @{ e = { $_.Size - $_.Prev }; Descending = $true } | Select-Object -First 5)
    if (-not $g.Count) { return }
    Write-Host ("Grew most since the last run ({0}):" -f (ConvertTo-Iso (ConvertFrom-Epoch $script:LastRun))) -ForegroundColor Cyan
    foreach ($r in $g) { Write-Host ("  {0,10}  {1,-9} {2}" -f ('+' + (Format-Size ($r.Size - $r.Prev))), $r.Kind, (Get-ItemText $r)) }
    Write-Host ''
}

# ---------------------------------------------------------------- report
function Get-ActionableBytes {
    $s = ($script:Rows | Where-Object { $_.Status -match '^(would clean|would delete|cleaned|deleted|partly deleted)' } |
        Measure-Object Size -Sum).Sum
    if ($s) { return $s } else { return 0 }
}

function Write-Report {
    $rows = @($script:Rows | Where-Object { $_.Size -gt 0 -or $_.Kind -eq 'worktree' } |
        Sort-Object Kind, @{ e = 'Size'; Descending = $true })
    if (-not $rows.Count) { return }
    $w = [math]::Max(6, ($rows | ForEach-Object { $_.Status.Length } | Measure-Object -Maximum).Maximum)
    $fmt = "{0,-9} {1,10}  {2,-$w}  {3}"
    Write-Host ''
    Write-Host ($fmt -f 'Kind', 'Size', 'Status', 'Item')
    Write-Host ($fmt -f '----', '----', '------', '----')
    foreach ($r in $rows) { Write-Host ($fmt -f $r.Kind, (Format-Size $r.Size), $r.Status, (Get-ItemText $r)) }
    Write-Host ''
    if ($rows | Where-Object { $_.Kind -eq 'worktree' }) {
        Write-Host 'Worktrees are only reported. Remove one with: git worktree remove <path> (it refuses when there are uncommitted changes).' -ForegroundColor Yellow
        Write-Host ''
    }
}

function Write-Json($free0, $free1) {
    $items = @(foreach ($r in $script:Rows) {
        [ordered]@{
            kind = $r.Kind; name = $(if ($r.Name) { $r.Name } else { $null }); path = $(if ($r.Path) { $r.Path } else { $null })
            bytes = [int64]$r.Size; previousBytes = $(if ($null -ne $r.Prev) { [int64]$r.Prev } else { $null })
            status = $r.Status; newestWrite = $r.Newest
        }
    })
    $o = [ordered]@{
        version = $Version; os = 'Windows'; mode = $Mode; apply = [bool]$Apply
        freeBytes = [int64]$free0; freeBytesAfter = $(if ($Apply) { [int64]$free1 } else { $null })
        reclaimableBytes = [int64](Get-ActionableBytes)
        lastRun = $(if ($null -ne $script:LastRun) { ConvertTo-Iso (ConvertFrom-Epoch $script:LastRun) } else { $null })
        items = $items
    }
    [Console]::Out.WriteLine(($o | ConvertTo-Json -Depth 5))
}

# ---------------------------------------------------------------- scheduled runs (Task Scheduler)
# A task for the current user, weekly on Monday 10:00; a missed run starts as soon as
# possible. The scheduled run gets every option spelled out, because it starts with no
# current folder. Artifacts stay opt-in: the default is -Mode caches, and any mode that
# scans needs roots, resolved to full paths now.
function Get-ScheduleArgs {
    $m = if ($Bound.ContainsKey('Mode')) { $Mode } else { 'caches' }
    $a = @('-Mode', $m)
    if ($m -ne 'caches') {
        $r = @(Get-ScanRoots)
        if (-not $r.Count) { Stop-BB "-Schedule with -Mode $m needs -Roots (or roots in the config file): a scheduled run has no current folder" }
        $a += @('-Roots', ($r -join ','))
    }
    foreach ($p in 'OlderThanDays', 'TempDays', 'MaxDepth', 'StaleDays') {
        if ($Bound.ContainsKey($p)) { $a += @("-$p", (Get-Variable -Name $p -ValueOnly)) }
    }
    if ($Bound.ContainsKey('Exclude')) { $a += @('-Exclude', ($Exclude -join ',')) }
    if ($NoGitCheck) { $a += '-NoGitCheck' }
    if ($Deep) { $a += '-Deep' }
    # Always the config this run read, as a full path.
    $a += @('-Config', $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Config))
    $a += '-Apply'
    return $a
}

# Quote one argument for a Windows command line.
function ConvertTo-CmdArg([string]$s) {
    if ($s -and $s -notmatch '[\s"]') { return $s }
    return '"' + (($s -replace '"', '\"') -replace '(\\+)$', '$1$1') + '"'
}

function Install-Schedule {
    Import-Module ScheduledTasks -ErrorAction SilentlyContinue
    if (-not (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) { Stop-BB 'the ScheduledTasks module is not available' }
    $exe = (Get-Process -Id $PID).Path
    $log = Join-Path $LA 'buildbroom\buildbroom.log'
    $runArgs = @(Get-ScheduleArgs) + @('-LogFile', $log)
    $argText = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $PSCommandPath) + $runArgs |
        ForEach-Object { ConvertTo-CmdArg "$_" }) -join ' '
    $action = New-ScheduledTaskAction -Execute $exe -Argument $argText
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday -At '10:00'
    # BB_TASK_NAME is only set by the tests: their task is registered disabled, so it can
    # never run even if the test is killed before it removes the task.
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Hours 2) -Disable:([bool]$env:BB_TASK_NAME)
    try {
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
            -Description 'buildbroom: clean developer caches weekly' -Force -ErrorAction Stop | Out-Null
    } catch { Stop-BB "could not register the scheduled task: $_" }
    Write-Host 'Scheduled weekly (Monday 10:00, or as soon as possible after a missed run):' -ForegroundColor Cyan
    Write-Host "  $exe $argText"
    Write-Host "  log:    $log"
    Write-Host "  task:   $TaskName (Task Scheduler)"
    Write-Host "  remove: $PSCommandPath -Unschedule"
    Write-Host 'It runs while you are logged on. The script path is stored in the task: run -Schedule again if you move the repo.'
}

function Uninstall-Schedule {
    Import-Module ScheduledTasks -ErrorAction SilentlyContinue
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "Removed the scheduled run ($TaskName)." -ForegroundColor Cyan
    } else {
        Write-Host 'No scheduled run found.' -ForegroundColor Cyan
    }
}

if ($Unschedule) { Uninstall-Schedule; exit 0 }
if ($Schedule) { Install-Schedule; exit 0 }

# ---------------------------------------------------------------- main
# No roots given or configured: an explicit -Mode artifacts / worktrees scans the current
# folder; the default all mode does not, so running it from your home folder never scans everything.
$RootsNote = $null
if (-not $Roots) {
    if ($Mode -in 'artifacts', 'worktrees') { $Roots = @((Get-Location).Path) }
    else { $RootsNote = 'Artifacts skipped: no -Roots given and none in the config file.' }
}

# Without git, tracked folders cannot be told apart: refuse instead of guessing.
if (-not (Test-Cmd 'git')) {
    if ($Mode -in 'all', 'artifacts' -and -not $RootsNote -and -not $NoGitCheck) {
        Stop-BB 'git is not on PATH: it is needed to keep folders tracked by git. Add it to PATH (or pass -NoGitCheck). Nothing was cleaned.'
    }
}

$free0 = Get-FreeBytes
$modeText = if ($Apply) { 'APPLY' } else { 'DRY RUN (nothing deleted, add -Apply)' }
Say "buildbroom $Version - $modeText" Cyan
Say ("Free on {0}: {1}" -f $env:SystemDrive, (Format-Size $free0)) Cyan

if ($Mode -in 'all', 'caches') { Invoke-Caches }
if ($Mode -ne 'caches') {
    if ($RootsNote) { Say $RootsNote Yellow }
    else {
        $scanRoots = @(Get-ScanRoots)
        if ($Mode -ne 'worktrees') { Invoke-Artifacts $scanRoots }
        if (Test-Cmd 'git') { Invoke-Worktrees $scanRoots } else { Say 'Worktrees skipped: git is not on PATH.' Yellow }
    }
}

$free1 = if ($Apply) { Get-FreeBytes } else { $null }
Add-History
if ($Json) { Write-Json $free0 $free1 } else { Write-Report; Write-Growth }
Save-History

if ($Apply) {
    Say ("Done. Free: {0} -> {1}  (+{2})" -f (Format-Size $free0), (Format-Size $free1), (Format-Size ([math]::Max(0, $free1 - $free0)))) Green
} else {
    Say ("Reclaimable: ~{0}. Run again with -Apply to clean." -f (Format-Size (Get-ActionableBytes))) Green
}
if ($LogFile) { try { Stop-Transcript | Out-Null } catch { } }

exit 0
