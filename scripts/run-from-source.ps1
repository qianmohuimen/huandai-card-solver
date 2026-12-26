param(
    [switch]$TestOnly,
    [switch]$ProbeLiveScreen
)

$repoRoot = Split-Path $PSScriptRoot -Parent
$entryPs1 = Join-Path $repoRoot 'src\huandai-helper.ps1'

$psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA')
if (-not $TestOnly -and -not $ProbeLiveScreen) {
    $psArgs += @('-WindowStyle', 'Hidden')
}
$psArgs += @('-File', $entryPs1)
if ($TestOnly) { $psArgs += '-TestOnly' }
if ($ProbeLiveScreen) { $psArgs += '-ProbeLiveScreen' }

if ($TestOnly -or $ProbeLiveScreen) {
    & powershell.exe @psArgs
    exit $LASTEXITCODE
} else {
    Start-Process -FilePath 'powershell.exe' -ArgumentList $psArgs -WindowStyle Hidden
}
