#Requires -Version 5.1
#Requires -RunAsAdministrator
# SPDX-License-Identifier: MIT
[CmdletBinding(DefaultParameterSetName = 'Install')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Install')][uri]$FleetUrl,
    [Parameter(Mandatory, ParameterSetName = 'Install')][scriptblock]$ConfirmEnrollment,
    [Parameter(ParameterSetName = 'Install')][switch]$EnableScripts,
    [Parameter(ParameterSetName = 'Install')][switch]$EnableAutoUpdates,
    [Parameter(ParameterSetName = 'Install')][ValidateRange(30, 600)][int]$ProofTimeoutSeconds = 180,
    [Parameter(Mandatory, ParameterSetName = 'Verify')][switch]$VerifyOnly,
    [string]$PackagePath,
    [ValidatePattern('^[a-fA-F0-9]{64}\z')][string]$PackageSha256
)

Set-PSDebug -Off
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$serviceName = 'Fleet osquery'
$programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
$installRoot = Join-Path $programFiles 'Orbit'
$system = Join-Path $env:SystemRoot 'System32'
$instance = [guid]::NewGuid().ToString('N')
$work = Join-Path $programFiles "FleetdBootstrap-$instance"
$serviceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName"
$taskName = "FleetdBootstrap-Expiry-$instance"
$nodeKey = Join-Path $installRoot 'secret-orbit-node-key.txt'
$generatedSecret = Join-Path $installRoot 'secret.txt'
$secretFile = Join-Path $work 'enroll.txt'

function New-ProtectedDirectory([string]$Directory) {
    if (Test-Path -LiteralPath $Directory) { throw 'Refusing to reuse an existing directory.' }
    New-Item -ItemType Directory -Path $Directory | Out-Null
    $admins = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $systemSid = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18')
    $acl = [System.Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner($admins)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @($admins, $systemSid)) {
        $rule = [System.Security.AccessControl.FileSystemAccessRule]::new(
            $sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Directory -AclObject $acl
}

function Request-FleetRefresh {
    try {
        $deviceToken = (Get-Content -Raw -LiteralPath (Join-Path $installRoot 'identifier')).Trim()
        if ($deviceToken -notmatch '^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\z') {
            throw 'Invalid device token.'
        }
        Invoke-RestMethod -Method Post -Uri "$origin/api/v1/fleet/device/$deviceToken/refetch" `
            -MaximumRedirection 0 -TimeoutSec 5 -ErrorAction Stop -Verbose:$false -Debug:$false | Out-Null
    } catch {
        # HTTP exceptions may contain the device token in their request URL.
        throw 'Fleet did not accept the host-detail refresh request.'
    }
}

function Set-OrbitEnvironment([string[]]$Values) {
    New-ItemProperty -LiteralPath $serviceKey -Name Environment -PropertyType MultiString `
        -Value $Values -Force | Out-Null
}

function Stop-OrbitAndWait {
    $servicePid = (Get-CimInstance Win32_Service -Filter "Name='$serviceName'").ProcessId
    $process = if ($servicePid) { Get-Process -Id $servicePid -ErrorAction SilentlyContinue }
    Stop-Service -Name $serviceName -Force
    if ($process) { [void]$process.WaitForExit(5000) }

    # The service can report Stopped while its osquery worker still holds the log
    # and enrollment environment. Only stop binaries inside the newly owned root.
    $prefix = "$installRoot\"
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        $owned = @(Get-CimInstance Win32_Process -Filter "Name='orbit.exe' OR Name='osqueryd.exe'" |
            Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
        if (-not $owned.Count) { return }
        foreach ($item in $owned) {
            $child = Get-Process -Id $item.ProcessId -ErrorAction SilentlyContinue
            if ($child -and $child.Path -and $child.Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
                Stop-Process -InputObject $child -Force -ErrorAction SilentlyContinue
                [void]$child.WaitForExit(5000)
            }
        }
    }
    if (Get-CimInstance Win32_Process -Filter "Name='orbit.exe' OR Name='osqueryd.exe'" |
        Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) }) {
        throw 'An Orbit or osquery process still holds the installation open.'
    }
}

function Get-BinaryMachine([string]$BinaryPath) {
    $reader = [IO.BinaryReader]::new([IO.File]::OpenRead($BinaryPath))
    try {
        if ($reader.ReadUInt16() -ne 0x5A4D) { throw 'Not a Windows executable.' }
        $reader.BaseStream.Position = 0x3C
        $offset = $reader.ReadUInt32()
        $reader.BaseStream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x4550) { throw 'Invalid Windows executable header.' }
        return $reader.ReadUInt16()
    } finally {
        $reader.Dispose()
    }
}

function Wait-ForFleetProof([string]$Phase, [datetime]$Since) {
    $deadline = [datetime]::UtcNow.AddSeconds($ProofTimeoutSeconds)
    $request = [pscustomobject]@{ FleetUrl = $origin; HostUuid = $uuid; Phase = $Phase; NotBeforeUtc = $Since }
    do {
        if ((Get-Service -Name $serviceName).Status -eq 'Running' -and
            (Test-Path -LiteralPath $nodeKey -PathType Leaf) -and (Get-Item -LiteralPath $nodeKey).Length -gt 0) {
            $answer = @(& $ConfirmEnrollment $request)
            if ($answer.Count -eq 1 -and $answer[0] -is [bool] -and $answer[0]) { return }
        }
        Start-Sleep -Seconds 2
    } while ([datetime]::UtcNow -lt $deadline)
    throw "Fleet did not confirm a fresh osquery check-in for phase: $Phase."
}

if (-not [Environment]::Is64BitProcess) { throw 'Use a native 64-bit PowerShell process.' }
$architectures = @(Get-CimInstance Win32_Processor | Select-Object -ExpandProperty Architecture -Unique)
if ($architectures.Count -ne 1) { throw 'Unable to determine the native CPU architecture.' }
switch ($architectures[0]) {
    9 { $arch = 'x64'; $machine = 0x8664 }
    12 { $arch = 'arm64'; $machine = 0xAA64 }
    default { throw 'Windows fleetd supports x64 and ARM64 only.' }
}

if ($PackageSha256 -and -not $PackagePath) { throw 'A supplied digest requires a trusted local MSI.' }
if (-not $VerifyOnly) {
    if ($FleetUrl.Scheme -ne 'https' -or -not $FleetUrl.Host -or $FleetUrl.AbsolutePath -ne '/' -or
        $FleetUrl.UserInfo -or $FleetUrl.Query -or $FleetUrl.Fragment) { throw 'Expected a bare HTTPS Fleet origin.' }
    if (-not [Console]::IsInputRedirected) { throw 'Pass the enrollment input on redirected process stdin.' }
    if ((Get-Service -Name $serviceName -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $installRoot)) {
        throw 'Refusing to replace an existing Fleet agent or Orbit directory.'
    }
    $uuid = (Get-CimInstance Win32_ComputerSystemProduct).UUID
    if (-not $uuid -or $uuid -eq [guid]::Empty.ToString()) { throw 'Missing Windows host UUID.' }
    $origin = $FleetUrl.GetLeftPart([UriPartial]::Authority)
}

$serviceCreated = $false
$watchdogRegistered = $false
$installed = $false
New-ProtectedDirectory $work
try {
    $msi = Join-Path $work 'fleetd.msi'
    if (-not $PackageSha256) {
        $manifest = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'windows-packages.json') | ConvertFrom-Json
        $entry = $manifest.packages.$arch
        if ($entry.name -notmatch '^fleetd-configless-windows-\d+\.\d+\.\d+-(x64|arm64)\.msi\z' -or
            $manifest.tag -notmatch '^fleetd-configless-windows-\d+\.\d+\.\d+\z' -or
            $entry.sha256 -notmatch '^[0-9a-f]{64}\z') { throw 'Invalid package manifest.' }
        $PackageSha256 = $entry.sha256
    }
    if ($PackagePath) {
        Copy-Item -LiteralPath $PackagePath -Destination $msi
    } else {
        $download = "https://github.com/Shiftius/fleetd-bootstrap/releases/download/$($manifest.tag)/$($entry.name)"
        Invoke-WebRequest -UseBasicParsing -Uri $download -OutFile $msi -MaximumRedirection 4 -TimeoutSec 120
    }
    if ((Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash -ne $PackageSha256) { throw 'MSI SHA-256 mismatch.' }

    # Administrative extraction is not a normal /i install: it runs no service setup or secret custom action.
    $stage = Join-Path $work 'stage'
    $arguments = '/a "{0}" /qn /norestart TARGETDIR="{1}"' -f $msi, $stage
    $extract = Start-Process -FilePath (Join-Path $system 'msiexec.exe') -ArgumentList $arguments -Wait -PassThru
    if ($extract.ExitCode -ne 0) { throw "MSI administrative extraction failed: $($extract.ExitCode)." }
    $orbits = @(Get-ChildItem -LiteralPath $stage -Filter orbit.exe -File -Recurse |
        Where-Object { $_.FullName -like '*\bin\orbit\orbit.exe' })
    if ($orbits.Count -ne 1) { throw 'Expected exactly one Orbit service executable.' }
    $payload = $orbits[0].Directory.Parent.Parent.FullName
    $osqueries = @(Get-ChildItem -LiteralPath $payload -Filter osqueryd.exe -File -Recurse)
    if (-not $osqueries.Count -or (Get-BinaryMachine $orbits[0].FullName) -ne $machine) {
        throw 'The MSI does not contain a matching native Orbit/osquery payload.'
    }
    foreach ($binary in $osqueries) {
        if ((Get-BinaryMachine $binary.FullName) -ne $machine) { throw 'The osquery architecture does not match the host.' }
    }
    foreach ($name in @('secret.txt', 'secret-orbit-node-key.txt', 'osquery.db')) {
        if (Test-Path -LiteralPath (Join-Path $payload $name)) { throw 'Package contains enrolled state.' }
    }
    if ($VerifyOnly) { Write-Output 'Verified and extracted configless Windows MSI without installing a service.'; return }

    New-ProtectedDirectory $installRoot
    Get-ChildItem -LiteralPath $payload -Force | Copy-Item -Destination $installRoot -Recurse
    $serviceBinary = '"{0}"' -f (Join-Path $installRoot 'bin\orbit\orbit.exe')
    New-Service -Name $serviceName -BinaryPathName $serviceBinary -StartupType Manual `
        -Description "Fleet's osquery runtime and autoupdater (Orbit)" | Out-Null
    $serviceCreated = $true

    # Stop the manual service and erase its private input if bootstrap is interrupted.
    $expire = @"
Set-Service -Name '$serviceName' -StartupType Disabled -ErrorAction SilentlyContinue
Remove-Item -LiteralPath '$secretFile' -Force -ErrorAction SilentlyContinue
Stop-Service -Name '$serviceName' -Force -ErrorAction SilentlyContinue
Get-Process -Name orbit,osqueryd -ErrorAction SilentlyContinue | Where-Object {
    `$_.Path -and `$_.Path.StartsWith('$installRoot\', [StringComparison]::OrdinalIgnoreCase)
} | Stop-Process -Force -ErrorAction SilentlyContinue
Remove-ItemProperty -LiteralPath '$serviceKey' -Name Environment -ErrorAction SilentlyContinue
Remove-Item -LiteralPath '$generatedSecret' -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath '$work' -Recurse -Force -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName '$taskName' -Confirm:`$false -ErrorAction SilentlyContinue
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($expire))
    $windowsPowerShell = Join-Path $system 'WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $windowsPowerShell -Argument "-NoProfile -NonInteractive -EncodedCommand $encoded"
    $at = (Get-Date).AddSeconds((2 * $ProofTimeoutSeconds) + 90)
    $triggers = @((New-ScheduledTaskTrigger -Once -At $at), (New-ScheduledTaskTrigger -AtStartup))
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -User 'SYSTEM' -RunLevel Highest | Out-Null
    $watchdogRegistered = $true

    $common = @("ORBIT_ROOT_DIR=$installRoot", "ORBIT_FLEET_URL=$origin", 'ORBIT_DISABLE_KEYSTORE=true',
        'ORBIT_ORBIT_CHANNEL=stable', 'ORBIT_OSQUERYD_CHANNEL=stable', 'ORBIT_UPDATE_INTERVAL=15m0s',
        'ORBIT_UPDATE_URL=https://updates.fleetdm.com')
    $secret = [Console]::ReadLine()
    if (-not $secret -or $secret.Length -gt 4096 -or $secret -match '\s' -or $secret -eq 'bootstrap-no-enrollment-credential') {
        throw 'Missing or invalid enrollment input.'
    }
    try { [IO.File]::WriteAllText($secretFile, $secret, [Text.UTF8Encoding]::new($false)) }
    finally { Remove-Variable -Name secret -ErrorAction SilentlyContinue }
    Set-OrbitEnvironment ($common + @("ORBIT_ENROLL_SECRET_PATH=$secretFile", 'ORBIT_ENABLE_SCRIPTS=false',
        'ORBIT_DISABLE_UPDATES=true', "ORBIT_LOG_FILE=$work\enrollment.log"))
    $since = [datetime]::UtcNow
    Start-Service -Name $serviceName
    Wait-ForFleetProof -Phase 'enrollment' -Since $since

    Stop-OrbitAndWait
    Remove-Item -LiteralPath $secretFile -Force
    if (Test-Path -LiteralPath $generatedSecret) { Remove-Item -LiteralPath $generatedSecret -Force }
    $scriptsFlag = ([bool]$EnableScripts).ToString().ToLowerInvariant()
    $disableUpdatesFlag = (-not $EnableAutoUpdates).ToString().ToLowerInvariant()
    Set-OrbitEnvironment ($common + @('ORBIT_ENROLL_SECRET=bootstrap-no-enrollment-credential',
        "ORBIT_ENABLE_SCRIPTS=$scriptsFlag", "ORBIT_DISABLE_UPDATES=$disableUpdatesFlag", "ORBIT_LOG_FILE=$installRoot\orbit.log"))
    $sc = Join-Path $system 'sc.exe'
    & $sc failure $serviceName 'reset=' '86400' 'actions=' 'restart/1000/restart/4000/restart/8000' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not configure Orbit service recovery.' }
    $since = [datetime]::UtcNow
    Start-Service -Name $serviceName
    Wait-ForFleetProof -Phase 'after-scrub' -Since $since
    if ($EnableScripts) { Request-FleetRefresh }
    Set-Service -Name $serviceName -StartupType Automatic
    $installed = $true
    Write-Output 'Fleet osquery verified after scrub and enabled for automatic startup.'
} finally {
    try {
        if ($serviceCreated -and -not $installed) {
            Set-Service -Name $serviceName -StartupType Disabled
            Stop-OrbitAndWait
        }
    } finally {
        if ($serviceCreated -and -not $installed) {
            Remove-ItemProperty -LiteralPath $serviceKey -Name Environment -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $generatedSecret) { Remove-Item -LiteralPath $generatedSecret -Force }
        }
        for ($attempt = 0; $attempt -lt 6 -and (Test-Path -LiteralPath $work); $attempt++) {
            try { Remove-Item -LiteralPath $work -Recurse -Force }
            catch {
                if ($attempt -eq 5) { throw }
                Start-Sleep -Milliseconds 500
            }
        }
    }
    if ($watchdogRegistered) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false }
}
