#Requires -Version 5.1
#Requires -RunAsAdministrator
# SPDX-License-Identifier: MIT
param([Parameter(Mandatory)][string]$ArtifactDirectory)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$installer = Join-Path (Split-Path -Parent $PSScriptRoot) 'install-windows.ps1'
$tokens = $null
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($installer, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors -join "`n") }

$msis = @(Get-ChildItem -LiteralPath $ArtifactDirectory -Filter '*.msi' -File)
if ($msis.Count -ne 1) { throw 'Expected one native MSI in the artifact.' }
$msi = $msis[0].FullName
$digest = ((Get-Content -Raw -LiteralPath ($msi + '.sha256')).Trim() -split '\s+')[0]
& $installer -VerifyOnly -PackagePath $msi -PackageSha256 $digest
if (Get-Service -Name 'Fleet osquery' -ErrorAction SilentlyContinue) { throw 'Verification installed a service.' }
try {
    & $installer -VerifyOnly -PackagePath $msi -PackageSha256 ('0' * 64)
    throw 'Untrusted checksum accepted.'
} catch {
    if ($_.Exception.Message -ne 'MSI SHA-256 mismatch.') { throw }
}

# Run on an isolated Windows CI VM only. The loopback endpoint cannot enroll the fixture.
function Quote-Literal([string]$Value) { "'" + $Value.Replace("'", "''") + "'" }
$call = '& ' + (Quote-Literal $installer) + ' -FleetUrl https://127.0.0.1:1 -ProofTimeoutSeconds 30' +
    ' -ConfirmEnrollment { $false } -PackagePath ' + (Quote-Literal $msi) + ' -PackageSha256 ' + (Quote-Literal $digest)
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($call))
$process = [System.Diagnostics.Process]::new()
$process.StartInfo.FileName = Join-Path $PSHOME 'powershell.exe'
$process.StartInfo.Arguments = "-NoProfile -NonInteractive -EncodedCommand $encoded"
$process.StartInfo.UseShellExecute = $false
$process.StartInfo.RedirectStandardInput = $true
$process.StartInfo.RedirectStandardOutput = $true
$process.StartInfo.RedirectStandardError = $true
[void]$process.Start()
$process.StandardInput.WriteLine('synthetic-windows-enrollment-fixture')
$process.StandardInput.Close()
$stdout = $process.StandardOutput.ReadToEndAsync()
$stderr = $process.StandardError.ReadToEndAsync()
if (-not $process.WaitForExit(90000)) { throw 'Failed enrollment test hung.' }
if ($process.ExitCode -eq 0 -or $stderr.GetAwaiter().GetResult() -notmatch 'Fleet did not confirm a fresh osquery check-in') {
    throw "Expected the failed-enrollment guard. $($stderr.GetAwaiter().GetResult())"
}
[void]$stdout.GetAwaiter().GetResult()
$service = Get-Service -Name 'Fleet osquery'
if ($service.Status -ne 'Stopped' -or $service.StartType -ne 'Disabled') { throw 'Failed install did not stop and disable Orbit.' }
$key = 'HKLM:\SYSTEM\CurrentControlSet\Services\Fleet osquery'
if (Get-ItemProperty -LiteralPath $key -Name Environment -ErrorAction SilentlyContinue) {
    throw 'Temporary service configuration was not removed.'
}
$programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
if (Get-Process -Name orbit,osqueryd -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and $_.Path.StartsWith((Join-Path $programFiles 'Orbit\'), [StringComparison]::OrdinalIgnoreCase) }) {
    throw 'An Orbit or osquery process survived failed enrollment cleanup.'
}
if (Get-ChildItem -LiteralPath $programFiles -Filter 'FleetdBootstrap-*') { throw 'Credential staging was not removed.' }
if (Test-Path -LiteralPath (Join-Path $programFiles 'Orbit\secret.txt')) { throw 'An enrollment file remains in the agent root.' }
if (Get-ScheduledTask -TaskName 'FleetdBootstrap-Expiry-*' -ErrorAction SilentlyContinue) { throw 'The watchdog was not unregistered.' }
Write-Output 'PASS: MSI extraction, incorrect digest rejection, and failed enrollment cleanup.'
