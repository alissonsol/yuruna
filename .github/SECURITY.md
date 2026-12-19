# Yuruna Security Policy

Yuruna provisions VMs, deploys workloads to Kubernetes, and runs a
test harness across host/guest combinations. This policy covers how
to report vulnerabilities and the security expectations that come
with the [Yuruna License](../LICENSE.md).

## Supported versions

Yuruna uses [CalVer](https://calver.org/) (`YYYY.MM.DD`,
see [Changelog](../docs/CHANGELOG.md)). Security fixes land on `main` and
are picked up by the next tagged release; older tags are not
patched. Run the latest release before reporting.

## Reporting a vulnerability

Please **do not** open a public GitHub issue for suspected
vulnerabilities. Use one of:

- **Preferred** -- GitHub's [private vulnerability reporting](https://github.com/alissonsol/yuruna/security/advisories/new)
  on the `alissonsol/yuruna` repository.
- **Email** -- [security@yuruna.dev](mailto:security@yuruna.dev),
  or [contrib@yuruna.dev](mailto:contrib@yuruna.dev) as fallback.

Include: affected files or scripts, host/guest platform
([macOS UTM](../framework/host/macos.utm/README.md),
[Windows Hyper-V](../framework/host/windows.hyper-v/README.md),
[Ubuntu KVM/libvirt](../framework/host/ubuntu.kvm/README.md)),
reproduction steps, and relevant logs from
`framework/automation/Get-SystemDiagnostic.ps1`. Expect an initial
acknowledgment within a few working days.

## Scope

In scope:

- Scripts and modules under this repository.
- [Installer entry points](../install/README.md) executed via `curl | bash`
  / `irm | iex` from `raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/`.
- Cloud-init `user-data` and "fetch-and-execute" patterns documented
  in [Yuruna Contributor Guidance](CONTRIBUTING.md) -- these download from `main`
  at VM-creation time.
- Default configurations shipped with the
  [test harness](../operate/README.md) and
  [caching-proxy-service](../docs/caching.md).

Out of scope:

- Upstream components (Hyper-V, UTM, KVM/libvirt, Kubernetes,
  Docker, OpenTofu, container images, Linux/Windows guests).
  Report those to their own projects.
- Findings that require local administrator/root on the host running
  Yuruna -- Yuruna assumes the operator already has it.
- Anything inside an example workload under `data/work/project/` (cloned from
  [yuruna-project](https://github.com/alissonsol/yuruna-project))
  beyond what is documented as supported.

## Operator responsibilities

Yuruna's design assumes the operator controls the host. Treat the
following as your responsibility, not the project's:

- **Credentials** -- the gitignored directories `vault/current/` and
  `vault/previous/` hold vault credentials. The gitignored directories
  `config/current/` and `config/previous/` hold local settings and can contain
  credentials, including notification transport keys. Keep all four directories
  private and never commit their contents.
- **Network exposure** -- Kubernetes deployments, the host service,
  and the caching-proxy-service bind to the host. Restrict ingress before
  running outside a trusted LAN.
- **Cloud cost and blast radius** -- see the cost warning in
  [Yuruna ...](../README.md) and [Yuruna Resources Clean Up](../docs/kubernetes.md#cleaning-up-cloud-resources).
- **Verifying fetched scripts** -- installer one-liners and
  cloud-init pull from `main`. Pin to a commit SHA if you need
  reproducibility.

## Disclosure

Once a fix is merged and a release is tagged, the advisory is
published via GitHub Security Advisories. Reporters are credited
in [Contributors](CONTRIBUTING.md#contributors) on request.

## License reminder

Yuruna is provided "AS IS" under the [Yuruna License](../LICENSE.md),
without warranty of any kind. This policy describes how the
maintainers handle reports; it does not extend the warranty or
liability terms of the license.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
