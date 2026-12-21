# Windows Fleet provisioning

Use native 64-bit Windows PowerShell 5.1 or newer on x64 or ARM64. The
[versioned MSI assets](https://github.com/Shiftius/fleetd-bootstrap/releases/tag/fleetd-configless-windows-1.65.0)
use Fleet's Orbit 1.65.0 and osquery 5.24.1 builds.
The rebuilt MSIs are unsigned; verify their published SHA-256 using the
manifest in a reviewed checkout. Do not bypass an organization's code-signing
policy. The original Fleet configless MSI uses command-line properties; this
launcher does not pass a real enrollment credential to Windows Installer.

The launcher administratively extracts the MSI without invoking its normal
install actions, verifies the package hash, and configures the native `Fleet
osquery` Windows service. It does not register an MSI-managed product in Apps
and Features. It supports one Fleet target per Windows host and refuses to
replace an existing native Orbit service or directory. It is not a Windows
MDM or Autopilot installer. Never apply it on top of a managed Fleet agent.

## Unattended enrollment

Use a reviewed checkout and pass the secret on **redirected process stdin**
from a trusted provisioning process. Do not pass a real secret in an MSI
property, process argument, user data, environment variable, or script.

The provisioning owner supplies a trusted, short-running `ConfirmEnrollment`
callback. It receives the Fleet URL, Windows host UUID, phase (`enrollment`
or `after-scrub`), and earliest accepted check-in time in UTC. It must return
one boolean: `$true` only when the controller verifies fresh **osquery** data
or a query result from that exact host on that Fleet server. An Orbit key or
an active service by itself is not proof. Keep the Fleet API identity on the
controller; don't copy it to the guest or substitute a hostname-only match.

```powershell
# This wrapper inherits a redirected process stdin from the trusted launcher.
# Invoke-ControllerEnrollmentProof is implemented by the provisioning owner.
& .\install-windows.ps1 -FleetUrl $target.url `
    -EnableScripts:$target.enable_scripts `
    -EnableAutoUpdates:$target.enable_auto_updates `
    -ConfirmEnrollment { param($request) Invoke-ControllerEnrollmentProof $request }
```

The temporary secret file is limited to SYSTEM and Administrators. Orbit's
Windows keystore is disabled for this path. The temporary secret and staging
files are removed and the service restarted before the second confirmation.
When scripts are enabled, the installer then sends one host-detail refresh
request using the agent's device token and native PowerShell. It waits only for
Fleet to accept the request, with a five-second timeout, and does not poll for
updated details. A rejected request fails installation.
A host-side expiry task attempts to stop the service and scrub staging if the
installer is interrupted. Failed installs deliberately leave a disabled
service and agent state for inspection, without replacing an existing agent.

Scripts and signed stable auto-updates are enabled only when requested and
only after secret cleanup. Set both schema booleans explicitly in the managed
caller. For optional Fleet deployment, catch launcher errors at the caller;
for mandatory enrollment, fail provisioning. These switches do not modify
previously enrolled hosts.

## Build and validate

The Windows package workflow builds both architectures with Fleet's pinned
builder and checks the generic MSI properties, native executable architecture,
and absence of enrollment files. Native Windows jobs verify extraction,
reject a wrong digest, and test cleanup on a deliberately unreachable local
endpoint with synthetic input. For a preflight without enrollment, use
`install-windows.ps1 -VerifyOnly` with a staged local `-PackagePath` and its
trusted `-PackageSha256`.

Before rollout, verify both confirmation phases with an authorized disposable
Windows canary, then verify script execution and a signed update when those
features are enabled. No GitHub token is required once assets are published.
