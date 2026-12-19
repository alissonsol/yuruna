<a id="squid-cache-vm-macos-utm"></a>

# Cache VM (macOS UTM)

Canonical documentation (setup, configuration, monitoring, credentials,
management): **[Caching](../../../../docs/caching.md)**.
Test-harness wrappers (`Start-CacheVM.ps1`,
`Test-CachingProxy.ps1`, `YURUNA_CACHING_PROXY_SERVICE_IP`):
**[Caching proxy operator guide](../../../../docs/caching.md#42f6b05f-003c)**.

Scripts and config in this folder:

- [Initialize-GuestImage.ps1](Initialize-GuestImage.ps1) -- base Ubuntu Server cloud image
  (arm64, qcow2, resized to 512 GB sparse).
- [New-GuestVM.ps1](New-GuestVM.ps1) -- assembles the UTM bundle and seeds via
  cloud-init.
- [config.plist.template](config.plist.template) -- UTM VM template
  (QEMU backend with `-vnc`, 12 GB RAM / core-count-policy vCPUs
  (min 4); dedicated cache box
  budgeted around Squid's 7 GB `cache_mem` -- 58 % of RAM).
- [framework/host/vmconfig/caching-proxy-service.base.user-data](../../vmconfig/caching-proxy-service.base.user-data) -- shared
  cloud-init base (+ per-host overlay, which adds qemu-guest-agent): Squid,
  Prometheus + Grafana + Squid exporter, snapshot-cache tuning, `offline_mode`
  enabled after cache warming through `yuruna-offline.conf`.
- [framework/host/vmconfig/caching-proxy-service.meta-data](../../vmconfig/caching-proxy-service.meta-data) -- shared
  cloud-init instance metadata.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../../README.md)
