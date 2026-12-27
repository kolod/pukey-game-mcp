# Prepares a separate copy of the game with UE4SS and the bridge mod, then launches it
# together with the thought overlay. The Steam installation itself is not modified.
param(
    [Parameter(Mandatory = $true)][string]$SteamGame,
    [string]$Workspace = (Join-Path $PSScriptRoot 'work'),
    [ValidateRange(320, 16384)][int]$Width = 960,
    [ValidateRange(240, 16384)][int]$Height = 540,
    [switch]$Visible
)

$ErrorActionPreference = 'Stop'
$game = 'PUKEY_GODDESS_SHOT_TRICK'
$steamSource = (Resolve-Path -LiteralPath $SteamGame).Path
$workspace = [IO.Path]::GetFullPath($Workspace)
$copy = Join-Path $workspace 'pukey-mcp-game'
$mailbox = Join-Path $workspace 'pukey-mailbox'
$zip = Join-Path $workspace 'UE4SS_v4.0.0.zip'
# The archive is pinned to one official release and checked against this digest.
$releaseUrl = 'https://github.com/UE4SS-RE/RE-UE4SS/releases/download/v4.0.0/UE4SS_v4.0.0.zip'
$sha256 = '251AD0D1381A241750E036F5918CBF2B5D7EC58EBC608CB2DD09D459D0C81E45'
$gameExe = "$game.exe"

# Check every requirement before downloading or copying anything.
if (!(Get-Command -Name 'uv' -CommandType Application -ErrorAction SilentlyContinue)) {
    throw 'Install uv first: https://docs.astral.sh/uv/'
}
if (!(Test-Path -LiteralPath (Join-Path $steamSource $gameExe) -PathType Leaf)) {
    throw "Game executable is missing from $steamSource"
}
if ($copy.StartsWith($steamSource + '\', [StringComparison]::OrdinalIgnoreCase) -or
    $steamSource.StartsWith($copy + '\', [StringComparison]::OrdinalIgnoreCase) -or $steamSource -eq $copy) {
    throw 'Use a workspace separate from the Steam installation.'
}
if (Get-Process -Name "$game*" -ErrorAction SilentlyContinue) {
    throw 'Close the running game before launching the MCP copy.'
}
if (!(Get-Process -Name 'steam' -ErrorAction SilentlyContinue)) {
    throw 'Start Steam and sign in before launching the MCP copy.'
}

New-Item -ItemType Directory -Path $workspace, $mailbox -Force | Out-Null
if (!(Test-Path -LiteralPath $zip)) {
    Invoke-WebRequest -Uri $releaseUrl -OutFile $zip
}
if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $sha256) {
    throw "Unexpected UE4SS archive digest: $zip"
}

# Refresh the copy. Robocopy exit codes below 8 mean success.
robocopy $steamSource $copy /E /MT:8 /NFL /NDL /NJH /NJS /NP
if ($LASTEXITCODE -ge 8) {
    throw "Failed to copy the Steam installation. Robocopy exit code $LASTEXITCODE."
}

$loader = Join-Path $workspace 'ue4ss-stable'
$bin = Join-Path $copy "$game/Binaries/Win64"
# Antivirus often deletes the dwmapi proxy DLL right after extraction, so reuse an installed copy.
$installed = (Test-Path -LiteralPath (Join-Path $bin 'dwmapi.dll')) -and
    (Test-Path -LiteralPath (Join-Path $bin 'ue4ss/UE4SS.dll'))
if (!$installed) {
    Expand-Archive -LiteralPath $zip -DestinationPath $loader -Force
    if (!(Test-Path -LiteralPath (Join-Path $loader 'dwmapi.dll'))) {
        throw "UE4SS extraction produced no dwmapi.dll (antivirus quarantine?). Allow the file or install UE4SS manually."
    }
    Copy-Item -LiteralPath (Join-Path $loader 'dwmapi.dll') -Destination $bin -Force
    Copy-Item -LiteralPath (Join-Path $loader 'ue4ss') -Destination $bin -Recurse -Force
}

# Install the bridge as the only enabled UE4SS mod.
$mods = Join-Path $bin 'ue4ss/Mods'
$scripts = Join-Path $mods 'PukeyMcp/Scripts'
New-Item -ItemType Directory -Path $scripts -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'src/pukey_bridge.lua') -Destination (Join-Path $scripts 'main.lua') -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'src/game_texts.lua') -Destination $scripts -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'src/game_catalog.lua') -Destination $scripts -Force
Set-Content -LiteralPath (Join-Path $mods 'mods.txt') -Value @('PukeyMcp : 1') -Encoding ascii

# The bridge finds the mailbox through PUKEY_MCP_DIR. SteamAppId lets the copy start
# outside the Steam library.
$privateUserDir = Join-Path $copy 'McpUser'
$env:PUKEY_MCP_DIR = $mailbox.Replace('\', '/')
$env:SteamAppId = '4150720'
$style = if ($Visible) { 'Normal' } else { 'Hidden' }
# Now and then the game freezes on its first frames with the bridge silent. The bridge writes
# hud.json as soon as it runs, so a missing file means a frozen start, which a relaunch cures.
$hud = Join-Path $mailbox 'hud.json'
$attempts = 3
for ($attempt = 1; $attempt -le $attempts; $attempt++) {
    Remove-Item -LiteralPath $hud -Force -ErrorAction SilentlyContinue
    $process = Start-Process -FilePath (Join-Path $copy $gameExe) -WorkingDirectory $copy `
        -ArgumentList @("-UserDir=`"$privateUserDir`"", '-windowed', "-ResX=$Width", "-ResY=$Height") `
        -PassThru -WindowStyle $style
    Write-Output "Game launcher PID $($process.Id)"
    $deadline = (Get-Date).AddSeconds(30)
    while (!(Test-Path -LiteralPath $hud) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
    if (Test-Path -LiteralPath $hud) { break }
    if ($attempt -eq $attempts) {
        Write-Warning "The bridge did not respond after $attempts launches. The game was left running."
        break
    }
    Write-Warning 'The bridge did not respond within 30 seconds. Restarting the game.'
    # Only this private copy is stopped, never the original Steam game.
    Get-Process -Name 'PUKEY_GODDESS_SHOT_TRICK*' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -like "$copy\*" } | Stop-Process -Force
    Start-Sleep -Seconds 2
}
Write-Output "Local MCP mailbox $mailbox"
Write-Output "Game resolution ${Width}x${Height}"

# The thought overlay reads work\thinking.txt and tracks the game window; start one copy only.
$overlay = @(Get-CimInstance Win32_Process -Filter "Name like 'python%'" |
    Where-Object { $_.CommandLine -like '*pukey_overlay.py*' })
if ($overlay.Count -eq 0) {
    Start-Process -FilePath 'uv' -WorkingDirectory $PSScriptRoot `
        -ArgumentList @('run', '--locked', 'python', '-X', 'utf8', "`"$(Join-Path $PSScriptRoot 'src/pukey_overlay.py')`"") -WindowStyle Hidden |
        Out-Null
    Write-Output 'Thought overlay started'
} else {
    Write-Output "Thought overlay already running (PID $($overlay[0].ProcessId))"
}
