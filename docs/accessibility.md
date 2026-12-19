<a id="42c8b468-0001"></a>

# Accessibility

Yuruna targets **WCAG 2.2 Level A and AA** on every web surface it serves, and
applies the same intent -- do not make the reader depend on sight, on a mouse,
or on holding still -- to the surfaces WCAG does not reach, such as the
terminal.

This document states the target, names what is deliberately outside it, gives
operators a keyboard reference, and tells contributors which gates to run.

<a id="42c8b468-0002"></a>

## Surfaces in scope

| Surface | Where it lives |
|---|---|
| pool control service UI (5 pages) | [`framework/runner/extension/pool-control-service/.../web/`](../framework/runner/extension/pool-control-service/server/internal/httpsrv/web/) |
| download agent UI (2 pages) | [`framework/runner/extension/download-agent-service/.../web/`](../framework/runner/extension/download-agent-service/server/internal/httpsrv/web/) |
| stash service UI | [`framework/runner/extension/stash-service/.../web/`](../framework/runner/extension/stash-service/server/internal/httpsrv/web/) |
| caching proxy UI | [`framework/runner/extension/caching-proxy-service/ui.go`](../framework/runner/extension/caching-proxy-service/ui.go) |
| Squid access log parser UI | [`framework/runner/extension/caching-proxy-parser-service/parse.go`](../framework/runner/extension/caching-proxy-parser-service/parse.go) |
| status pages (5) | [`framework/runner/status/`](../framework/runner/status/) |
| Provisioned Grafana dashboards (3) | [`framework/host/vmconfig/caching-proxy-service.base.user-data`](../framework/host/vmconfig/caching-proxy-service.base.user-data) |
| Per-cycle HTML transcript | [`framework/runner/modules/Test.Log.psm1`](../framework/runner/modules/Test.Log.psm1), [`framework/automation/Yuruna.Log.psm1`](../framework/automation/Yuruna.Log.psm1) |
| Log directory listings | [`operate/service/Start-HostService.ps1`](../operate/service/Start-HostService.ps1) |
| Cycle-failure notification email | [`framework/runner/extension/notification/default.psm1`](../framework/runner/extension/notification/default.psm1) |
| CLI output | every entry point |

The last four are **generated** -- there is no `.html` file anywhere in the tree
to open. That is not a footnote: it is why they went unaudited for so long, and
why the browser gate materializes them rather than walking the tree for files.
See [Contributor rules](#contributor-rules).

<a id="42c8b468-0003"></a>

## Known exclusions, and why

An exclusion is a decision, not an oversight. Each of these is one.

<a id="42c8b468-0004"></a>

### Grafana's own application chrome

The project provisions dashboards; it does not ship Grafana. Panel content,
titles, descriptions, color choices and value mappings are ours and are in
scope. The navigation, time picker, settings drawers and login page are
upstream's.

<a id="42c8b468-0005"></a>

### The community Zot dashboard

A third-party dashboard is downloaded from grafana.com at provision time and
installed beside the project's own. It is unmodified upstream content, it has
had no accessibility assessment, and pinning a copy into this repository would
create a standing obligation to audit content the project does not author.

It is therefore **labeled rather than pinned**. The step that installs it tags
it `community`, and the brand-stamping timer reads that tag and marks the board
as unmodified community content, so an operator can tell at a glance that it is
not one of ours and is not covered by this document. The tag is the only
reliable signal: the installer rewrites the board's uid into this project's
namespace to give it a stable identity, and Grafana names the file.

<a id="42c8b468-0006"></a>

### Canvas-rendered dashboard panels

Grafana renders timeseries panels to a `<canvas>`. There is no configuration
that makes canvas pixels readable by a screen reader -- `showValue` paints text
*into* the bitmap, which helps a sighted reader distinguish series without
relying on hue and does nothing for assistive technology.

The text equivalent is the MCP surface, not the panel. Every number a dashboard
plots is also reachable as a tool call with declared units:

| Instead of reading | Ask |
|---|---|
| the pool board | `pool_status`, `pool_stats`, `pool_extension_hosts` |
| the incident and health tiles | `pool_incidents`, `pool_health` |
| the state timeline's click destinations | `pool_cycle_links` |
| the caching proxy panels | `caching_proxy_status`, `caching_proxy_switches` |
| the "Recent 100 requests" log panel | `caching_proxy_recent_requests` |
| the stash and image tables | `stash_list`, `download_agent_images` |

**The canvas panels have a text equivalent for the present moment and none for
history.** That is a decision, not an omission. Two further tools -- a cycle
history and a proxy traffic series -- would complete the mapping, and neither
was built: no daemon here keeps a series. The aggregator holds pass/fail
counters and the current host view; the proxy daemon reads Squid's counters as
of the call. The timelines are drawn by Prometheus scraping over time, so either
tool would mean a daemon querying Prometheus -- a new dependency, and a new
failure mode for a read that today cannot fail. The trade was taken knowingly:
an agent can answer "what is happening" and "where do I open it", but not "what
happened at 3am" without going to Prometheus or Grafana directly.

One keyboard defect belongs here too. The pool state-timeline's plot wrapper
takes no focus, while the equivalent wrapper on a timeseries panel renders with
`tabindex="0"`. Same Grafana, different panel type: that element is Grafana's
own DOM and no dashboard JSON can set an attribute on it, so it falls under the
application-chrome exclusion above rather than being fixable here.

<a id="42c8b468-0007"></a>

### Operator-uploaded media in the stash viewer

The stash viewer renders files the operator uploads. Alternative text for
someone else's screenshot cannot be synthesized, and the viewer does not invent
one. The viewer chrome around the media -- controls, names, sizes, states -- is
in scope and is covered.

<a id="42c8b468-0008"></a>

### `data/work/project/poc/**` -- demonstration material

Two demo consoles, two slide decks and a React SPA. None is deployed; all of it
exists to demonstrate a workload end to end. It produced sixteen accessibility
findings, which are recorded rather than fixed. The four worth naming, because
an exclusion can be reversed and these are what a reversal would cost:

- `--amisad-terracotta` (`#e2725b`) is 3.09:1 on white and 2.84:1 on the paper
  background, used as link text, as accent text, and as a fill behind white
  button labels, across sixteen consuming sites in five files.
- Both slide decks size every piece of type in `vh` under
  `body { overflow: hidden }`. `vh` does not respond to text-only zoom, and page
  zoom shrinks the CSS viewport proportionally so the rendered size never
  changes; anything that did grow would be clipped with no scroll path.
- The swimlane chart emits roughly 690 empty `<button>` elements that are
  `aria-hidden="true"` and still in the tab order, ahead of every real control.
  This one is an outright ARIA violation rather than a judgment call, and it
  would be worth fixing even in demo material if a deck is ever driven from a
  keyboard on stage.
- Running a step rebuilds the panel with `innerHTML`, destroying the button just
  pressed, and nothing anywhere in the demo tree restores focus.

**What the exclusion costs.** The React SPA is the only place in the repository
where a standard accessibility linter installs cleanly -- it already carries a
`package.json` and a real toolchain, so `eslint-plugin-jsx-a11y` would be a
small addition. Excluding it means no off-the-shelf linter runs anywhere, and
the project's automated coverage is entirely the two gates named below. That is
defensible where `node` is absent on the lab hosts; it is not free.

<a id="42c8b468-0009"></a>

### Two findings assessed and dropped

- **Single-key shortcuts in the slide decks.** Bare `n`, `p` and `s` are bound
  on `window` with no off switch, no remap and no focus scoping -- a 2.1.4
  failure. Both decks are `data/work/project/poc/**`, excluded above.
- **A lab-token MCP tool.** Proposed so an agent could read the rotating code,
  then declined: the code tile is already plain DOM text that a screen reader
  announces, so the tool would have added a credential to an enumerable surface
  for no accessibility gain.

<a id="42c8b468-000a"></a>

## Keyboard reference for operators

Every control in the service UIs and status pages is reachable with `Tab` and
operable with `Enter` or `Space`. The specifics worth knowing:

| Action | Keys |
|---|---|
| Open the page menu | `Tab` to the menu button, then `Enter` or `Space` |
| Close the menu, a dialog, or the unlock prompt | `Escape` |
| Sort a table | `Tab` to the column header's button, then `Enter` or `Space` |
| Pause or resume auto-refresh | `Tab` to **Pause** in the footer, then `Enter` |
| Leave the config editor with unsaved edits | `Escape`, then confirm |
| Read a duration's or a bar's details on the performance page | `Tab` to the chart's first duration; arrow keys move through the durations and bars, `Home` and `End` jump to either end, and the details show under the chart |
| Read why a value needs attention (pool hosts: control state, repository access, a re-keyed host) | `Tab` to the dotted-underlined value, or to the `?` button beside a link, then `Enter` or `Space` |

**Hover text is never the only copy.** A tooltip reaches only a mouse that
hovers; a keyboard never reaches it and a touchscreen has no hover. Where a
tooltip carries something an operator acts on -- what to fix, or what a chart
bar measured -- the same text is also reachable by focus and by a tap: a
plain value becomes a button that shows the text beside it, a link keeps its
own action and gets a `?` button, and a chart shows the details of the focused
or tapped bar in a region under it. The service pages share this through
`Y.explain` in the SDK runtime, and the status pages through `Yuruna.explain`,
which keeps the same contract.

**Auto-refresh and the pause control.** Every page that refreshes itself carries
a **Pause** button in its footer, next to the countdown. The choice is stored in
`localStorage` and persists across pages and reloads, because a reader who needs
the page to hold still needs it to hold still on the next page too. While
paused, the countdown reads `paused` rather than continuing to tick.

The two Go-served proxy pages carry their own **Pause auto-refresh** button
above the content, with the same behavior scoped to that page.

**Focus is never stolen by a refresh.** When a background refresh would repaint
a region containing the focused element, the repaint is deferred until focus
leaves. A refresh cannot move the caret out from under a keyboard user.

**The Lab token.** Control actions require a six-character code read from the
Yuruna hosts dashboard. The code is minted every 60 seconds, but the gate
accepts the current code **and its two predecessors**, so a code you have just
read stays valid for roughly three minutes. The unlock prompt says so. This
matters most for anyone transcribing a code with a magnifier or a screen
reader, who is slower than the sighted operator a 60-second window was sized
for. The code's alphabet deliberately omits `i`, `l`, `o`, `0` and `1`.

**Results appear where you acted.** At 400% zoom, a control and the top of the
page are not on screen together. Every asynchronous action writes its outcome
into the row that was acted on, as well as into the page-level status region,
so the feedback is within one viewport-height of the control that caused it.

**Live regions.** Status messages are announced without moving focus. Errors
that need interrupting use `role="alert"`; routine progress uses
`role="status"`. A refresh timestamp is deliberately *not* a live region --
announcing a clock every few seconds is noise, not information.

<a id="42c8b468-000b"></a>

## The terminal

WCAG does not reach the terminal, and the terminal is this project's primary
interface.

**Rule banners.** Section rules in command output are eight characters, not
seventy. A screen reader reads a rule character by character before reaching the
text it frames.

**Progress regions.** Roughly seventy `Write-Progress` calls paint repainting
progress regions that a screen reader cannot follow. Suppress them with:

```powershell
$ProgressPreference = 'SilentlyContinue'
```

The harness is fully usable without them -- progress regions carry no
information that is not also written to the transcript. Set it in your profile,
or per-invocation. This is independent of the log level; see
[loglevels.md](loglevels.md) for what the level itself gates.

**Lines rewritten in place.** On a console, a long wait shows one line
rewritten in place with the elapsed time and the latest step, and so does a
service VM build. Outcomes, warnings and failures are always lines of their
own. `-Verbose` adds every step as a line of its own. Redirected output uses
the verbose stream for progress details.

**The transcript is the accessible record.** Every cycle writes an HTML
transcript whose step boundaries are exposed as headings, so it can be navigated
by heading rather than scrolled. Severity is carried by a word (`ERROR`,
`WARNING`) before it is carried by a color.

<a id="42c8b468-000c"></a>

## Contributor rules

Two gates cover the shipped surfaces. Both run without network access and
neither needs `node`.

**[`framework/tools/Invoke-AccessibilityCheck.ps1`](../framework/tools/Invoke-AccessibilityCheck.ps1)**
uses the Chrome DevTools Protocol for Chrome and WebDriver BiDi for Firefox if
installed. It measures the contrast of text after composition, contrast of other
elements, reflow and target size. It finds focusable `aria-hidden` elements, missing
ARIA targets, duplicate IDs and empty accessible names.

Four of those have no answer in the source -- a token table is a
hypothesis about a color that inheritance, overlays and ancestor opacity can
still change.

```
pwsh framework/tools/Invoke-AccessibilityCheck.ps1
```

Each page is measured in both color schemes at the desktop widths 320 (the
WCAG reflow width), 768, 1024 and 1280 CSS px with a fine pointer, and as a
phone -- 360x780 upright and 844x390 on its side -- with a coarse pointer and
touch emulation, so every `(pointer: coarse)` rule is evaluated. A page is
measured as it loads and, where it has the controls for them, with its menu
open and with its unlock prompt shown; a state the page offers that does not
open is a finding. A phone view whose layout viewport is wider than the phone
(a page without a `width=device-width` viewport meta) is a finding too, in
Chrome; desktop Firefox ignores the viewport meta. The status overview and the
performance page are also measured populated, from fixture data the exporter
writes beside them. The default run measures about 1,500 page-views. Chrome and
each Firefox color scheme and pointer run side by side, each in a process of its
own, and their lines print in the order of a run that measures one at a time:
about two minutes on a 32-thread host (`-BrowserThrottleLimit 1` measures one
browser at a time, about five minutes). `-Browser`, `-Width`, `-Phone` and
`-State` narrow it.

The gate flags a target only under 24 by 24 CSS px, so a control a stylesheet
sizes at 24 px passes it. `framework/runner/modules/Test.MobileSourceRules.Tests.ps1`
examines each control that a stylesheet sets below `--touch-min`. CSS rules must
increase the size to the minimum for widths below 600 px and for coarse pointers.

It exits `2` when it cannot run at all, which is never a pass. Chrome is
required; Firefox is measured where it is installed and reported `SKIPPED`
where it is not. Headless Chrome clamps its viewport to a 500 CSS px floor, so
the narrow measurements are taken through `Emulation.setDeviceMetricsOverride`
rather than `--window-size`. In `-Serve` mode an extension page's
`/assets/yuruna.core.js` is answered from the SDK's shared folder, as the
services answer it; without that the page would be measured as bare markup,
with no script to open its menu or fill its tables.

The gate's phone views measure the layout rules, not the phone engines. iOS
Safari and Android Chrome stay manual checks on a real device. When a change
touches a page, its stylesheet or the shared runtime, open the changed pages on
one phone of each and check that:

- upright and on its side, the page never scrolls sideways and its text reads
  without zooming;
- the menu opens and closes, and the unlock prompt can be filled in;
- tapping into a text field does not zoom the page;
- in landscape on a phone with a notch, no text or control sits under it;
- a dotted-underlined value or a `?` button shows its explanation when tapped.

**[`framework/tools/Export-GeneratedPage.ps1`](../framework/tools/Export-GeneratedPage.ps1)**
supplies pages that have no source file. These include two pages from Go raw strings
and a transcript from the log tee. The tool also exports a directory listing from the
host service and the HTML part of the failure email. It also
copies the status overview and the performance page into `status-populated/`
with fixture answers at the relative URLs they read (`runtime/status.json`,
`control/perf-aggregates`), so their tables, history and timelines are measured
the same way on every host. The gate runs it automatically; run it directly
when you want the pages on disk to open.

**[`framework/runner/modules/Test.ExtensionUIChrome.Tests.ps1`](../framework/runner/modules/Test.ExtensionUIChrome.Tests.ps1)**
runs static tests on all platforms without a browser. Each page must specify a
language and contain exactly one `<h1>`. The tests detect duplicate IDs, missing ARIA
targets and focusable `aria-hidden` elements. Each control must have a visible focus
style and an accessible name that includes the visible text.

When you add a page, add it to the gate's roots. When you add a surface that
generates HTML, add it to the exporter -- a gate that only walks the tree
inherits the blind spot that left five surfaces unaudited.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
