# Standalone Fleet agent bootstrap

Enroll a Linux host into Fleet with a configless `fleetd` package. Run this helper once per target, using a different local ID for each Fleet server. It does not use Ansible, a cloud provider, an artifact registry, or any preconfigured Fleet server. It does not modify or replace a native `orbit.service`.

## Requirements

- Linux on x86-64 or ARM64, with Bash, systemd, cgroup v2, a tmpfs at `/run`, and `unshare`, `flock`, and standard Linux utilities.
- A compatible RocksDB `ldb` binary on the system path with secondary-instance support (from `rocksdb-tools` on Debian/Ubuntu). The helper fails closed if it can't confirm the osquery key using the installed reader.
- A trusted, matching-architecture configless Fleet DEB or RPM with the standard `/opt/orbit` payload. Use `dpkg-deb` for DEBs or `rpm2cpio` and `cpio` for RPMs. Do not use an installer that embeds enrollment settings.
- The package's SHA-256 from a trusted source. A digest copied from the same untrusted place as a package is not an authenticity check. Review and pin the helper source before running it as root.
- The target's HTTPS origin and an enrollment secret delivered privately at runtime. The origin must have a certificate trusted by the host. There is no option to bypass TLS verification.

See [Fleet's configless deployment guide](https://fleetdm.com/guides/config-less-fleetd-agent-deployment) and [Fleet's Orbit configuration](https://github.com/fleetdm/fleet/blob/main/orbit/cmd/orbit/orbit.go).

## Usage

Use `bash install.sh ID HTTPS_ORIGIN deb|rpm` from a reviewed checkout to
fetch the versioned [Linux release packages](https://github.com/Shiftius/fleetd-bootstrap/releases/tag/fleetd-configless-1.64.0)
after they are published. The launcher picks the package for the host CPU,
passes its approved digest and the input stream to the same enrollment helper,
and removes the downloaded archive. It does not enable Fleet remote scripts.
An unavailable release fails before enrollment. No GitHub token is needed for
the published release.

For a package already staged by your provisioner, use the helper directly.
Run from a trusted root session. This example assumes your secret provider has already written one line to a root-only file in `/run`; the helper never reads from a cloud service. Supply the real package digest in `PACKAGE_SHA256`.

```bash
./fleetd-bootstrap.sh install example https://fleet.example.com ./fleetd-configless.deb "$PACKAGE_SHA256" \
  < /run/credentials/fleet-enroll
```

The caller owns the input source. Prefer a direct pipe from a trusted secret provider, or remove your source file when done. Do not pass the enrollment secret as an argument, export it, or put it in user data, shell history, or a script. Don't enable tracing or input recording on the secret delivery path.

The helper verifies the package before extracting its agent payload (package hooks are not run). It starts an isolated service and waits for both the Orbit node key and osquery's cached TLS node key. Opening the osquery database alone does not count as enrollment. The database is read via a RocksDB secondary instance in root-only runtime storage; neither key is logged. The helper removes the runtime enrollment secret, restarts the agent, then enables the service only after the processes are running and the osquery key is still present. A systemd timer discards the runtime secret and stops unfinished enrollment if the installer is interrupted. Confirm online check-in on the Fleet server after installation. A local success status alone isn't proof of server-side connectivity.

Remote scripts are disabled by default. Pass `--enable-scripts` only if the Fleet operators are authorized to execute scripts on the host. This helper pins the supplied payload by disabling Orbit's automatic updates; operators must qualify and maintain their own upgrade path. It does not silently replace or repoint an existing installation. A failed install can leave a disabled unit and local agent state for investigation, but not the helper's enrollment input. Review the target and its state before retrying or removing it.

This is an independent Linux helper. Test your specific distro, Fleet package, and Fleet server on a disposable host before production use. No Fleet binaries or deployment configuration are distributed here.

## Development checks

The `Fleet helper checks` job runs Bash syntax checks, warning-level ShellCheck,
CLI smoke checks, release selection tests, and the delayed-enrollment regression. The
regression uses a synthetic package and a fake credential on a disposable
GitHub-hosted Linux runner; it needs no Fleet or AWS access. To run it locally,
use a disposable Debian/Ubuntu systemd VM with `rocksdb-tools` installed:
`sudo bash tests/delayed-osquery-enrollment.sh`.

Submit changes to `main` through a pull request. The synthetic regression is a
baseline; it does not replace a Fleet canary for changes to enrollment behavior.
