<#
  Safety test for buildbroom on Windows.

  Builds a throwaway fixture tree, runs buildbroom with -Apply and checks that exactly the
  right folders are gone and everything else survives. Exits 1 on the first failure.

  Run locally:  powershell -NoProfile -ExecutionPolicy Bypass -File tests\safety.ps1
#>
$ErrorActionPreference = 'Stop'
# Run buildbroom with the same PowerShell that runs this test (5.1 or 7), so CI really covers both.
$PSExe = (Get-Process -Id $PID).Path
Write-Host "Testing with PowerShell $($PSVersionTable.PSVersion) ($PSExe)"
$script = Join-Path $PSScriptRoot '..\windows\buildbroom.ps1'
# Temp lives under AppData, which buildbroom refuses to scan, so the fixture goes elsewhere.
$F = Join-Path $env:SystemDrive ("bb-fixture-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
if ($env:BB_FIXTURE_DIR) { $F = $env:BB_FIXTURE_DIR }

$old = (Get-Date).AddDays(-30)
$failed = 0
function Set-Old([string]$p) {
    Get-ChildItem -LiteralPath $p -Recurse -Force | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        ForEach-Object { $_.LastWriteTime = $old }
    (Get-Item -LiteralPath $p).LastWriteTime = $old
}
function Assert([string]$name, [bool]$ok) {
    if ($ok) { Write-Host "  PASS  $name" -ForegroundColor Green }
    else     { Write-Host "  FAIL  $name" -ForegroundColor Red; $script:failed++ }
}
# Runs buildbroom with some environment variables changed (restored afterwards). Returns
# stdout + stderr as text, or with -Split writes them to $F\out.txt / $F\err.txt. $script:rc
# is the exit code. Caches runs use a fake USERPROFILE / LOCALAPPDATA / TEMP and a PATH with
# only Windows itself, so no tool can clean a real cache on this machine.
function Invoke-Env([hashtable]$envs, [string[]]$a, [switch]$Split) {
    $ErrorActionPreference = 'Continue'
    $saved = @{}
    foreach ($k in $envs.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $envs[$k]) }
    try {
        if ($Split) {
            $argText = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script) + $a |
                ForEach-Object { if ($_ -match '[\s"]' -or $_ -eq '') { '"' + $_ + '"' } else { $_ } }) -join ' '
            $p = Start-Process -FilePath $PSExe -ArgumentList $argText -Wait -PassThru -NoNewWindow `
                -RedirectStandardOutput "$F\out.txt" -RedirectStandardError "$F\err.txt"
            $script:rc = $p.ExitCode
            return
        }
        $out = & $PSExe -NoProfile -ExecutionPolicy Bypass -File $script @a 2>&1 | Out-String
        $script:rc = $LASTEXITCODE
        return $out
    } finally {
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
    }
}
$SafePath = "$env:windir\System32;$env:windir;$env:windir\System32\Wbem;$env:windir\System32\WindowsPowerShell\v1.0"
function Get-FakeHome([string]$h) {
    New-Item -ItemType Directory -Force -Path "$h\AppData\Local", "$h\tmp" | Out-Null
    return @{ USERPROFILE = $h; LOCALAPPDATA = "$h\AppData\Local"; TEMP = "$h\tmp"; TMP = "$h\tmp"; PATH = $SafePath
              XDG_CONFIG_HOME = "$h\xdg" }
}
function Read-Json([string]$file) {
    try { return Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
}
# Sizes saved for the next run go to the fixture, not to your real ~\.config\buildbroom.
$savedXdg = $env:XDG_CONFIG_HOME
$env:XDG_CONFIG_HOME = "$F\xdg"
$env:BB_TASK_NAME = 'buildbroom-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$fakeDaemon = $null

function Invoke-BB([string[]]$extra) {
    & $PSExe -NoProfile -ExecutionPolicy Bypass -File $script -Mode artifacts -Roots $F -Config "$F\none.json" @extra | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "buildbroom exited with $LASTEXITCODE" }
}

try {
    New-Item -ItemType Directory -Force -Path `
        "$F\repo\node_modules\lodash", "$F\repo\bin\Debug\net8", "$F\repo\obj", "$F\repo\dist", "$F\repo\build",
        "$F\shared\pkg", "$F\nogit\node_modules\x", "$F\repo\node_modules\pkg-a" | Out-Null

    Set-Content "$F\shared\pkg\index.js" 'SOURCE'
    Set-Content "$F\repo\package.json" '{}'
    Set-Content "$F\repo\app.csproj" '<Project/>'
    Set-Content "$F\repo\node_modules\lodash\a.js" ('x' * 10000)
    Set-Content "$F\repo\node_modules\pkg-a\package.json" '{}'     # a package, not a project
    Set-Content "$F\repo\obj\o.txt" 'o'
    Set-Content "$F\repo\dist\out.js" 'committed'
    Set-Content "$F\repo\bin\Debug\net8\app.dll" 'dll'
    Set-Content "$F\repo\build\script.sh" 'no marker next to this build folder'
    Set-Content "$F\repo\.gitignore" "node_modules/`nbin/`nobj/`ndist/"
    Set-Content "$F\nogit\package.json" '{}'
    Set-Content "$F\nogit\node_modules\x\i.js" 'y'
    cmd /c mklink /J "$F\repo\node_modules\shared-pkg" "$F\shared\pkg" | Out-Null

    git -C "$F\repo" init -q
    git -C "$F\repo" add -A
    git -C "$F\repo" add -f dist                               # ignored, but its files are tracked
    git -C "$F\repo" -c user.name=test -c user.email=test@example.com commit -qm init

    foreach ($p in "$F\repo\node_modules", "$F\repo\obj", "$F\repo\dist", "$F\repo\bin", "$F\nogit\node_modules") { Set-Old $p }
    (Get-Item "$F\repo\bin\Debug\net8\app.dll").LastWriteTime = Get-Date   # recent file deep inside bin

    Write-Host "`n== dry run deletes nothing"
    Invoke-BB @()
    Assert 'dry run: obj still there'          (Test-Path "$F\repo\obj")
    Assert 'dry run: node_modules still there' (Test-Path "$F\repo\node_modules")

    Write-Host "`n== -Apply (node_modules has a fresh junction, so it is kept at 7 days)"
    Invoke-BB @('-Apply')
    Assert 'old ignored obj deleted'                 (-not (Test-Path "$F\repo\obj"))
    Assert 'bin kept: recent file deep inside'       (Test-Path "$F\repo\bin\Debug\net8\app.dll")
    Assert 'tracked dist kept'                       (Test-Path "$F\repo\dist\out.js")
    Assert 'build without a marker kept'             (Test-Path "$F\repo\build\script.sh")
    Assert 'non-git node_modules kept'               (Test-Path "$F\nogit\node_modules")
    Assert 'node_modules kept (fresh junction)'      (Test-Path "$F\repo\node_modules")

    Write-Host "`n== -Apply -OlderThanDays 0, bin excluded"
    Invoke-BB @('-Apply', '-OlderThanDays', '0', '-Exclude', '*\bin')
    Assert 'node_modules deleted'                    (-not (Test-Path "$F\repo\node_modules"))
    Assert 'junction target (real source) survives'  (Test-Path "$F\shared\pkg\index.js")
    Assert 'excluded bin kept'                       (Test-Path "$F\repo\bin")
    Assert 'tracked dist still kept'                 (Test-Path "$F\repo\dist\out.js")
    Assert 'non-git node_modules still kept'         (Test-Path "$F\nogit\node_modules")

    Write-Host "`n== a root under AppData is refused"
    $out = & $PSExe -NoProfile -ExecutionPolicy Bypass -File $script -Mode artifacts -Roots $env:LOCALAPPDATA -Config "$F\none.json" 2>&1 | Out-String
    Assert 'AppData root skipped' ($out -match 'tool/system folder, skipped')

    Write-Host "`n== default mode without roots does not scan the current folder"
    Push-Location "$F\repo"
    $out = & $PSExe -NoProfile -ExecutionPolicy Bypass -File $script -Config "$F\none.json" 2>&1 | Out-String
    Pop-Location
    Assert 'artifacts skipped without roots' ($out -match 'Artifacts skipped')

    # git and the child scripts write progress to stderr: never let that stop the test.
    $ErrorActionPreference = 'Continue'

    Write-Host "`n== a Flutter SDK checkout on PATH is never scanned"
    $sdk = "$F\fl\sdk\flutter"
    New-Item -ItemType Directory -Force -Path "$sdk\bin", "$sdk\packages\flutter_tools\.dart_tool", "$F\fl\app\.dart_tool" | Out-Null
    Set-Content "$sdk\bin\flutter.bat" '@echo off'
    Set-Content "$sdk\packages\flutter_tools\pubspec.yaml" 'name: flutter_tools'
    Set-Content "$F\fl\app\pubspec.yaml" 'name: app'
    Set-Old "$F\fl"
    $null = Invoke-Env @{ PATH = "$sdk\bin;$env:PATH" } @('-Mode', 'artifacts', '-Roots', "$F\fl", '-Config', "$F\none.json",
        '-Apply', '-OlderThanDays', '0', '-NoGitCheck')
    Assert '.dart_tool inside the SDK kept'          (Test-Path "$sdk\packages\flutter_tools\.dart_tool")
    Assert '.dart_tool in an app deleted'            (-not (Test-Path "$F\fl\app\.dart_tool"))

    Write-Host "`n== a running Gradle daemon is never killed: the cache is skipped (fake home, fake daemon)"
    $gh = "$F\ghome"
    New-Item -ItemType Directory -Force -Path "$gh\.gradle\caches\modules-2", "$F\fakejava" | Out-Null
    Set-Content "$gh\.gradle\caches\modules-2\f.txt" ('x' * 5000)
    Copy-Item "$env:windir\System32\cmd.exe" "$F\fakejava\java.exe"
    $fakeDaemon = Start-Process "$F\fakejava\java.exe" -WindowStyle Hidden -PassThru `
        -ArgumentList '/c ping -n 60 127.0.0.1 >nul & rem org.gradle.launcher.daemon.bootstrap.GradleDaemon'
    Start-Sleep -Seconds 1
    $out = Invoke-Env (Get-FakeHome $gh) @('-Mode', 'caches', '-Config', "$F\none.json", '-Apply')
    Assert 'Gradle skipped while a daemon runs'      ($out -match 'skipped \(Gradle daemon running')
    Assert 'daemon not killed'                       (-not $fakeDaemon.HasExited)
    Assert 'Gradle cache kept'                       (Test-Path "$gh\.gradle\caches\modules-2\f.txt")
    Stop-Process -Id $fakeDaemon.Id -Force -ErrorAction SilentlyContinue; $fakeDaemon.WaitForExit(5000) | Out-Null
    $out = Invoke-Env (Get-FakeHome $gh) @('-Mode', 'caches', '-Config', "$F\none.json", '-Apply')
    Assert 'Gradle cache cleaned once it stopped'    (-not (Test-Path "$gh\.gradle\caches"))

    Write-Host "`n== without git on PATH, artifacts are refused, not guessed"
    New-Item -ItemType Directory -Force -Path "$F\ng\proj\node_modules\x" | Out-Null
    Set-Content "$F\ng\proj\package.json" '{}'; Set-Old "$F\ng"
    $out = Invoke-Env @{ PATH = $SafePath } @('-Mode', 'artifacts', '-Roots', "$F\ng", '-Config', "$F\none.json", '-Apply', '-OlderThanDays', '0')
    Assert 'refused without git'                     ($rc -ne 0 -and $out -match 'git is not on PATH')
    Assert 'nothing deleted without git'             (Test-Path "$F\ng\proj\node_modules\x")

    Write-Host "`n== a config with a bad value stops the run (its excludes are not lost)"
    @{ roots = @("$F\ng"); exclude = @('*\proj\*'); olderThanDays = 'a week' } | ConvertTo-Json | Set-Content "$F\badcfg.json"
    $out = Invoke-Env @{} @('-Mode', 'artifacts', '-Config', "$F\badcfg.json", '-Apply', '-NoGitCheck')
    Assert 'bad config stops the run'                ($rc -ne 0 -and $out -match 'could not read config')
    Assert 'nothing deleted with a bad config'       (Test-Path "$F\ng\proj\node_modules\x")

    Write-Host "`n== -Exclude lists with spaces, and config excludes next to -Exclude"
    foreach ($n in 'keepa', 'keepb', 'keepc', 'drop') {
        New-Item -ItemType Directory -Force -Path "$F\ex\$n\node_modules\x" | Out-Null
        Set-Content "$F\ex\$n\package.json" '{}'
    }
    Set-Old "$F\ex"
    @{ exclude = @('*\keepc\*') } | ConvertTo-Json | Set-Content "$F\excfg.json"
    $null = Invoke-Env @{} @('-Mode', 'artifacts', '-Roots', "$F\ex", '-Config', "$F\excfg.json", '-Apply', '-NoGitCheck',
        '-OlderThanDays', '0', '-Exclude', '*\keepa\*, *\keepb\*')
    Assert 'first pattern of the list kept'          (Test-Path "$F\ex\keepa\node_modules")
    Assert 'pattern after ", " kept'                 (Test-Path "$F\ex\keepb\node_modules")
    Assert 'config exclude kept next to -Exclude'    (Test-Path "$F\ex\keepc\node_modules")
    Assert 'the rest deleted'                        (-not (Test-Path "$F\ex\drop\node_modules"))

    Write-Host "`n== a junction root to AppData is refused, and other users' AppData is never scanned"
    cmd /c mklink /J "$F\lalink" "$env:LOCALAPPDATA" | Out-Null
    $out = Invoke-Env @{} @('-Mode', 'artifacts', '-Roots', "$F\lalink", '-Config', "$F\none.json")
    Assert 'junction root to AppData skipped'        ($out -match 'tool/system folder, skipped')
    cmd /c "rmdir `"$F\lalink`""
    New-Item -ItemType Directory -Force -Path "$F\Users\other\AppData\Local\app\node_modules\x", "$F\Users\other\code\node_modules\x" | Out-Null
    Set-Content "$F\Users\other\NTUSER.DAT" 'x'
    Set-Content "$F\Users\other\AppData\Local\app\package.json" '{}'; Set-Content "$F\Users\other\code\package.json" '{}'
    Set-Old "$F\Users"
    $null = Invoke-Env @{} @('-Mode', 'artifacts', '-Roots', "$F\Users", '-Config', "$F\none.json", '-Apply', '-NoGitCheck', '-OlderThanDays', '0')
    Assert "other user's AppData kept"               (Test-Path "$F\Users\other\AppData\Local\app\node_modules\x")
    Assert "other user's project cleaned"            (-not (Test-Path "$F\Users\other\code\node_modules"))

    Write-Host "`n== -Json prints only valid JSON on stdout"
    $jd = "$F\json\a b'c [x]"
    [void][IO.Directory]::CreateDirectory("$jd\node_modules\x")
    Set-Content -LiteralPath "$jd\package.json" '{}'
    Set-Old "$F\json"
    Invoke-Env @{} @('-Json', '-Mode', 'artifacts', '-Roots', "$F\json", '-NoGitCheck', '-Config', "$F\none.json") -Split
    $raw = Get-Content -LiteralPath "$F\out.txt" -Raw -Encoding UTF8
    $j = Read-Json "$F\out.txt"
    Assert 'exit code 0'                             ($rc -eq 0)
    Assert 'stdout is valid JSON'                    ($null -ne $j)
    Assert 'progress went to stderr'                 ((Get-Content -LiteralPath "$F\err.txt" -Raw) -match 'DRY RUN')
    Assert 'no table on stdout'                      ($raw -notmatch 'Reclaimable:')
    Assert 'apply is false in a dry run'             ($j.apply -eq $false)
    Assert 'odd path survives'                       ($j.items[0].path -eq "$jd\node_modules")
    Assert 'artifact status'                         ($j.items[0].status -eq 'would delete')
    Assert 'newestWrite is ISO 8601 UTC'             ($raw -match '"newestWrite":\s*"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"')
    Assert 'nothing deleted by -Json'                (Test-Path -LiteralPath "$jd\node_modules\x")

    Write-Host "`n== stale git worktrees are reported, never removed"
    $w = "$F\wt"
    New-Item -ItemType Directory -Force -Path $w | Out-Null
    function g { git -c user.name=test -c user.email=test@example.com @args }
    git init -q -b main "$w\main"
    Set-Content "$w\main\a.txt" 'a'; g -C "$w\main" add -A; g -C "$w\main" commit -qm init
    git -C "$w\main" worktree add -q -b merged-feature "$w\merged" 2>$null
    Set-Content "$w\main\m.txt" 'm'; g -C "$w\main" add -A; g -C "$w\main" commit -qm 'main moves on'
    git -C "$w\main" worktree add -q -b just-created "$w\fresh" 2>$null     # at main's tip, made just now
    git -C "$w\main" worktree add -q -b old-feature "$w\old" 2>$null
    Set-Content "$w\old\b.txt" 'b'; g -C "$w\old" add -A
    $env:GIT_COMMITTER_DATE = '2020-01-01T00:00:00'
    g -C "$w\old" commit -qm old --date '2020-01-01T00:00:00'
    Remove-Item Env:GIT_COMMITTER_DATE
    Set-Content "$w\old\wip.txt" 'wip'                                       # uncommitted work
    git -C "$w\main" worktree add -q -b gone-feature "$w\gone" 2>$null
    cmd /c "rmdir /s /q `"$w\gone`""                                          # folder deleted by hand
    git -C "$w\main" worktree add -q -b active "$w\active" 2>$null
    Set-Content "$w\active\c.txt" 'c'; g -C "$w\active" add -A; g -C "$w\active" commit -qm fresh
    Invoke-Env @{} @('-Json', '-Mode', 'worktrees', '-Roots', $w, '-Config', "$F\none.json") -Split
    $wt = @((Read-Json "$F\out.txt").items | Where-Object { $_.kind -eq 'worktree' })
    function Get-Wt([string]$p) { return $wt | Where-Object { $_.path -eq $p } | Select-Object -First 1 }
    Assert 'merged worktree reported'                ((Get-Wt "$w\merged").status -match 'merged into main')
    Assert 'old worktree reported with its age'      ((Get-Wt "$w\old").status -match 'last commit \d+ d ago; HAS UNCOMMITTED CHANGES')
    Assert 'gone worktree reported'                  ((Get-Wt "$w\gone").status -match 'folder is gone')
    Assert 'active worktree not reported'            ($null -eq (Get-Wt "$w\active"))
    Assert 'new worktree at the tip not reported'    ($null -eq (Get-Wt "$w\fresh"))
    Assert 'main worktree not reported'              ($null -eq (Get-Wt "$w\main"))
    $out = Invoke-Env @{} @('-Mode', 'worktrees', '-Roots', $w, '-Config', "$F\none.json")
    Assert 'removal hint shown'                      ($out -match 'git worktree remove <path>')
    $null = Invoke-Env @{} @('-Mode', 'artifacts', '-Roots', $w, '-Config', "$F\none.json", '-Apply', '-OlderThanDays', '0')
    Assert 'apply does not remove a worktree'        (Test-Path "$w\merged\a.txt")
    Assert 'apply keeps uncommitted work'            (Test-Path "$w\old\wip.txt")

    Write-Host "`n== config watch paths are reported, and growth since the last run is shown"
    $grow = "$F\grow dir"
    New-Item -ItemType Directory -Force -Path $grow | Out-Null
    @{ watch = @($grow) } | ConvertTo-Json | Set-Content "$F\watch.json"
    $wh = Get-FakeHome "$F\whome"
    [IO.File]::WriteAllBytes("$grow\a.bin", (New-Object byte[] (5MB)))
    $out = Invoke-Env $wh @('-Mode', 'caches', '-Config', "$F\watch.json")
    Assert 'watch path reported'                     ($out -match ('report only\s+' + [regex]::Escape($grow)))
    Assert 'no growth on the first run'              ($out -notmatch 'Grew most')
    Assert 'sizes saved for the next run'            ((Get-Content -LiteralPath "$F\whome\xdg\buildbroom\last-run.tsv" -Raw) -match [regex]::Escape("watch||$grow"))
    [IO.File]::WriteAllBytes("$grow\b.bin", (New-Object byte[] (20MB)))
    $out = Invoke-Env $wh @('-Mode', 'caches', '-Config', "$F\watch.json")
    Assert 'growth shown on the next run'            ($out -match ('\+20 MB\s+watch\s+' + [regex]::Escape($grow)))
    Invoke-Env $wh @('-Mode', 'caches', '-Config', "$F\watch.json", '-Json') -Split
    $j = Read-Json "$F\out.txt"
    $wr = $j.items | Where-Object { $_.kind -eq 'watch' -and $_.path -eq $grow } | Select-Object -First 1
    Assert 'JSON previousBytes is set'               ($wr.previousBytes -eq 26214400)
    Assert 'JSON lastRun is set'                     ($null -ne $j.lastRun)
    $out = Invoke-Env $wh @('-Mode', 'caches', '-Config', "$F\watch.json")
    Assert 'no growth when nothing changed'          ($out -notmatch 'Grew most')

    Write-Host "`n== -Schedule registers a weekly task (test task name) and runs nothing"
    Import-Module ScheduledTasks
    New-Item -ItemType Directory -Force -Path "$F\sched dir\proj\node_modules\m" | Out-Null
    Set-Content "$F\sched dir\proj\package.json" '{}'; Set-Old "$F\sched dir"
    $out = Invoke-Env @{} @('-Schedule', '-Config', "$F\none.json")
    $task = Get-ScheduledTask -TaskName $env:BB_TASK_NAME -ErrorAction SilentlyContinue
    Assert 'schedule exits 0'                        ($rc -eq 0)
    Assert 'task registered'                         ($null -ne $task)
    Assert 'test task is registered disabled'        ("$($task.State)" -eq 'Disabled')
    $targs = "$($task.Actions[0].Arguments)"
    Assert 'default is -Mode caches'                 ($targs -match '-Mode caches ')
    Assert 'scheduled run always applies, with a log' ($targs -match '-Apply -LogFile ')
    Assert 'weekly trigger'                          ($task.Triggers[0].CimClass.CimClassName -eq 'MSFT_TaskWeeklyTrigger')
    $out = Invoke-Env @{} @('-Schedule', '-Mode', 'artifacts', '-Config', "$F\none.json")
    Assert 'artifacts schedule without roots refused' ($rc -ne 0 -and $out -match 'needs -Roots')
    Push-Location $F
    $out = Invoke-Env @{} @('-Schedule', '-Mode', 'artifacts', '-Roots', 'sched dir', '-NoGitCheck', '-Config', "$F\none.json")
    Pop-Location
    $targs = "$((Get-ScheduledTask -TaskName $env:BB_TASK_NAME).Actions[0].Arguments)"
    Assert 'relative root stored as a full, quoted path' ($targs.Contains("-Roots `"$F\sched dir`""))
    Assert 'options kept'                            ($targs -match '-NoGitCheck')
    Assert 'schedule itself deleted nothing'         (Test-Path "$F\sched dir\proj\node_modules\m")
    $out = Invoke-Env @{} @('-Unschedule')
    Assert 'unschedule removes the task'             ($null -eq (Get-ScheduledTask -TaskName $env:BB_TASK_NAME -ErrorAction SilentlyContinue))
    $out = Invoke-Env @{} @('-Unschedule')
    Assert 'unschedule twice is fine'                ($out -match 'No scheduled run found')
}
finally {
    if ($fakeDaemon -and -not $fakeDaemon.HasExited) { Stop-Process -Id $fakeDaemon.Id -Force -ErrorAction SilentlyContinue }
    if (Get-ScheduledTask -TaskName $env:BB_TASK_NAME -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $env:BB_TASK_NAME -Confirm:$false
    }
    Remove-Item Env:BB_TASK_NAME -ErrorAction SilentlyContinue
    $env:XDG_CONFIG_HOME = $savedXdg
    if (Test-Path $F) { cmd /c "rmdir /s /q `"$F`"" }
}

if ($failed) { Write-Host "`n$failed check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host "`nAll checks passed" -ForegroundColor Green
exit 0
