# Standalone checks

One-off sanity checks an operator runs by hand to answer "is this
capability working on this host?". They are not part of a cycle and
nothing in the harness calls them.

| Script | Purpose |
|---|---|
| `Invoke-TesseractOcrProbe.ps1` | OCR sanity check via Tesseract -- open source, available on every host platform |
| `Invoke-WinRtOcrProbe.ps1` | OCR sanity check via the WinRT `Windows.Media.Ocr` engine (Windows only) |

```
pwsh test/check/Invoke-TesseractOcrProbe.ps1 -ImagePath screenshot.png
pwsh test/check/Invoke-WinRtOcrProbe.ps1
```

Both print the same shape of result, so running them on one image is how
you tell an engine problem from an image problem. `Invoke-WinRtOcrProbe.ps1`
additionally demonstrates the modern-pwsh "closed access" behavior around
WinRT types -- see [Workarounds and FAQ](../../docs/workarounds.md).

The cycle's own OCR path does not go through either of these; it runs
through `Test.Tesseract.psm1` in [`../modules/`](../modules/), which
`Invoke-TesseractOcrProbe.ps1` imports so the check and the cycle exercise the
same code.

The repo-wide encoding gate is not one of these: it gates commits and releases
rather than a host capability, so it lives in
[`tools/Test-AsciiNoBom.ps1`](../../tools/Test-AsciiNoBom.ps1).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

Back to [Yuruna](../../README.md)
