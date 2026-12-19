<a id="42913bde-0001"></a>

# Yuruna

A cross-platform framework for instant lab provisioning and reliable user scenario verification.

**Yuruna asserts resources are configured to verify components against anticipated workloads.** Designed to bridge the gap between fragile prototypes and hardened enterprise deployments, Yuruna automates the complex infrastructure required for deterministic testing. It enables organizations to rapidly provision isolated host environments across diverse architectures, instantly solving the bottlenecks of manual setup and dependency management. With a clean baseline established, teams can continuously execute automated workflows to guarantee that high-stakes user scenarios perform reliably under actual operational stress.

Three main capabilities: reproducible host and guest setups for development
workspaces, Kubernetes deployment across multiple clouds, and a VM-based
test harness. Architecture and conventions: [Yuruna architecture](docs/architecture.md).
See [configuration and vault files](config/README.md) for per-host settings and history.

| Directory | Use |
| --- | --- |
| [`install/`](install/README.md) | Install Yuruna and prepare a new host. |
| [`config/`](config/README.md) | Set the host configuration. |
| `vault/` | Keep credentials for the host and the lab. |
| [`operate/`](operate/README.md) | Run tests and manage labs, pools and services. |
| `data/` | Find logs in `data/log/` and the current project in `data/work/project/`. |
| [`docs/`](docs/operator.md) | Read the instructions for operators. |
| [`framework/`](docs/architecture.md) | Find the modules and tools that the commands use. |

Yuruna makes `data/` when necessary. Git ignores this directory.

<a id="42913bde-0002"></a>

## Safestart

Read the online drafts of chapters [0](https://yuruna.link/book/2026/ch00) and [1](https://yuruna.link/book/2026/ch01) of an upcoming book about the Yuruna framework.

<a id="42913bde-0003"></a>

## Quickstart

See the **Administrator Risk Warning** in the [Yuruna License](LICENSE.md).

**1 -- Install the prerequisites.** Use the
[installation command for your OS](install/README.md#remote-one-liners)
or the applicable script in `install/`.
The script installs the dependencies and clones the framework into
`~/git/yuruna`. On Windows, the directory is `%USERPROFILE%\git\yuruna`.
The script also prepares `config/current/test.config.yml`.

If the script shows `RESTART REQUIRED`, restart the host.
Run the next commands from the `yuruna` directory.

**2 -- Configure the host.**

```
pwsh install/Invoke-YurunaSetup.ps1
```

On Windows, [the setup script](install/README.md#guided-setup) starts
again one time if it does not have administrator permissions.
The new process has these permissions.
For a standalone host, the script turns off sleep and the screen lock.
It prepares storage before it builds the cache VM and the stash VM.
At the end, `Test-RunnerConfig` does a check of the configuration.

**3 -- Run your first test.**

```
pwsh operate/Start-TestRunner.ps1
```

You can see the progress at `http://localhost:8080/status/`.
For each cycle, the runner makes a new clone of the example project.
The setting `repositories.projectUrl` gives the project URL.
The runner then runs the sequences for the
[Yuruna website example](https://github.com/alissonsol/yuruna-project/tree/main/example/website).

Language selection and translation: [Languages and localization](docs/globalization.md). Portuguese (Brazil): [translated documents](docs/pt-BR/index.md).

**More info.** [Single-host operator guide](docs/operator.md) -- the full
single-machine runbook, including the dedicated test user;
[lab operator guide](docs/lab-operator.md) -- several machines as one
lab.

<a id="42913bde-0004"></a>

## Host / guest support

- [macOS UTM](framework/host/macos.utm/README.md) host
  - guests:
  [Amazon Linux 2023](framework/host/macos.utm/guest.amazon.linux.2023/README.md) -
  [macOS 26](framework/host/macos.utm/guest.macos.26/README.md) -
  [Ubuntu Server 24.04](framework/host/macos.utm/guest.ubuntu.server.24/README.md) -
  [Ubuntu Server 26.04](framework/host/macos.utm/guest.ubuntu.server.26/README.md) -
  [Windows 11](framework/host/macos.utm/guest.windows.11/README.md)
- [Windows Hyper-V](framework/host/windows.hyper-v/README.md) host
  - guests:
  [Amazon Linux 2023](framework/host/windows.hyper-v/guest.amazon.linux.2023/README.md) -
  [Ubuntu Server 24.04](framework/host/windows.hyper-v/guest.ubuntu.server.24/README.md) -
  [Ubuntu Server 26.04](framework/host/windows.hyper-v/guest.ubuntu.server.26/README.md) -
  [Windows 11](framework/host/windows.hyper-v/guest.windows.11/README.md)
- [Ubuntu KVM/libvirt](framework/host/ubuntu.kvm/README.md) host
  - guests:
  [Amazon Linux 2023](framework/host/ubuntu.kvm/guest.amazon.linux.2023/README.md) -
  [Ubuntu Server 24.04](framework/host/ubuntu.kvm/guest.ubuntu.server.24/README.md) -
  [Ubuntu Server 26.04](framework/host/ubuntu.kvm/guest.ubuntu.server.26/README.md) -
  [Windows 11](framework/host/ubuntu.kvm/guest.windows.11/README.md)

After the guest OS is up, test workloads:
  - [Amazon Linux 2023](framework/guest/amazon.linux.2023/README.md)
  - [macOS 26](framework/guest/macos.26/README.md)
  - [Ubuntu Server 24.04](framework/guest/ubuntu.server.24/README.md)
  - [Ubuntu Server 26.04](framework/guest/ubuntu.server.26/README.md)
  - [Windows 11](framework/guest/windows.11/README.md)

<a id="42913bde-0005"></a>

## Read More

- **[Yuruna documentation](docs/README.md)** -- what every doc under `docs/` covers
- [SBOM](docs/sbom/README.md) -- repository, host, and guest inventories
- [Required tools](docs/operator.md#42ad660e-0014) - [Workarounds and FAQ](docs/workarounds.md) - [Roadmap](docs/opportunities.md#roadmap)
- [Single-host operator guide](docs/operator.md) and [lab operator guide](docs/lab-operator.md)
- [Email for each failed cycle](docs/alerts.md) -- configure Grafana to email
  once per observed failed cycle
- [Contributing](.github/CONTRIBUTING.md) - [Contributors](.github/CONTRIBUTING.md#contributors) - [Contributor opportunities](docs/opportunities.md)
- [Changelog](docs/CHANGELOG.md) - [Security policy](.github/SECURITY.md) - [License](LICENSE.md)

**Cost warning**: Cloud resources incur charges. Always clean up
[Yuruna Resources ...](docs/kubernetes.md#cleaning-up-cloud-resources) you're not using.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18
