param(
    [string]$Studio = 'D:\DevEcoStudio26',
    [switch]$Install,
    [string]$Target = ''
)

# Builds the Skydive OHOS HAP with the DevEco Studio 26 toolchain (API 26,
# HarmonyOS 7). Without a signing configuration the output is an unsigned HAP;
# use DevEco Studio "Project Structure -> Signing Configs" to add a debug
# signing profile, then -Install can push the signed HAP over hdc.
# PowerShell 5.1 treats native stderr (the unsigned-HAP warning) as a
# terminating error under 'Stop', so native steps are checked explicitly.

$projectRoot = Split-Path -Parent $PSScriptRoot
$studioRoot = $Studio
$sdkRoot = Join-Path $studioRoot 'sdk'
$jbr = Join-Path $studioRoot 'jbr'
$hvigor = Join-Path $studioRoot 'tools\hvigor\bin\hvigorw.bat'
$ohpm = Join-Path $studioRoot 'tools\ohpm\bin\ohpm.bat'
$hdc = Join-Path $sdkRoot 'default\openharmony\toolchains\hdc.exe'

foreach ($required in @($hvigor, $ohpm, $hdc, $jbr)) {
    if (-not (Test-Path -LiteralPath $required)) {
        throw "Missing DevEco Studio 26 tool: $required"
    }
}

$env:DEVECO_SDK_HOME = $sdkRoot
$env:JAVA_HOME = $jbr
$env:Path = (Join-Path $jbr 'bin') + ';' + $env:Path

Push-Location $projectRoot
try {
    & $ohpm install --all
    & $hvigor --no-daemon --mode module -p product=default -p module=entry@default -p buildMode=debug assembleHap
} finally {
    Pop-Location
}

$unsigned = Join-Path $projectRoot 'entry\build\default\outputs\default\entry-default-unsigned.hap'
$signed = Join-Path $projectRoot 'entry\build\default\outputs\default\entry-default-signed.hap'
if (-not (Test-Path -LiteralPath $unsigned)) {
    throw 'hvigor assembleHap failed: unsigned HAP not produced'
}
Write-Host "Unsigned HAP: $unsigned"
if (Test-Path -LiteralPath $signed) { Write-Host "Signed HAP: $signed" }

if ($Install) {
    if (-not (Test-Path -LiteralPath $signed)) {
        throw 'No signed HAP found. Configure automatic signing in DevEco Studio (Project Structure -> Signing Configs) first.'
    }
    if ([string]::IsNullOrWhiteSpace($Target)) {
        throw 'Pass -Target <ip:port> with the phone wireless-debugging endpoint.'
    }
    & $hdc -t $Target install -r $signed
    & $hdc -t $Target shell aa force-stop com.skydive.ohos
    & $hdc -t $Target shell aa start -a EntryAbility -b com.skydive.ohos
    Write-Host "Install/start requested for $Target (check hdc output above for errors)."
}
