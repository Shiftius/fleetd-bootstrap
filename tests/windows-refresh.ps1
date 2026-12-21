#Requires -Version 5.1
# SPDX-License-Identifier: MIT
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$installer = Join-Path (Split-Path -Parent $PSScriptRoot) 'install-windows.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($installer, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors -join "`n") }
$definition = $ast.Find({ param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Request-FleetRefresh'
}, $true)
Invoke-Expression $definition.Extent.Text

$installRoot = Join-Path ([IO.Path]::GetTempPath()) ('fleet-refresh-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $installRoot | Out-Null
$origin = 'https://fleet.example.com'
$token = '11111111-2222-4333-8444-555555555555'
$identifier = Join-Path $installRoot 'identifier'
$script:calls = 0
$script:reject = $false

function Invoke-RestMethod {
    [CmdletBinding()]
    param([string]$Method, [uri]$Uri, [int]$MaximumRedirection, [int]$TimeoutSec)
    $script:calls++
    if ($Method -ne 'Post' -or $Uri.AbsoluteUri -ne "$origin/api/v1/fleet/device/$token/refetch" -or
        $MaximumRedirection -ne 0 -or $TimeoutSec -ne 5) { throw 'Unexpected refresh request.' }
    if ($script:reject) { throw "synthetic-request-error $Uri" }
    return @{ host = @{ scripts_enabled = $false } }
}

function Start-Sleep { throw 'The refresh request must not poll.' }

function Assert-RefreshFailure {
    try {
        Request-FleetRefresh
        throw 'Expected the refresh request to fail.'
    } catch {
        if ($_.Exception.Message -ne 'Fleet did not accept the host-detail refresh request.') { throw }
    }
}

try {
    [IO.File]::WriteAllText($identifier, $token)
    $output = @(Request-FleetRefresh)
    if ($output.Count -or $script:calls -ne 1) { throw 'Expected one refresh with no response output.' }
    $script:reject = $true
    Assert-RefreshFailure
    if ($script:calls -ne 2) { throw 'A rejected request was retried.' }
    [IO.File]::WriteAllText($identifier, 'invalid-token')
    Assert-RefreshFailure
    Remove-Item -LiteralPath $identifier
    Assert-RefreshFailure
    if ($script:calls -ne 2) { throw 'A missing or invalid token reached the network.' }
    Write-Output 'PASS: native one-shot refresh, no polling, rejection, and token-safe errors.'
} finally {
    Remove-Item -LiteralPath $installRoot -Recurse -Force
}
