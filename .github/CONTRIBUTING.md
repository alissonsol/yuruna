# Yuruna Contributor Guidance

Agents must follow the [agent rules](../AGENTS.md) for workspace synchronization,
commit messages, code quality and Pester validation.

See [Yuruna Architecture](../docs/architecture.md) for project architecture and
[Test harness](../docs/test-harness.md) for the test-harness internals.

Follow [Source consistency](../docs/source-consistency.md) when changing shared
host, guest, test, or VM configuration blocks.

Looking for something to work on? Pick from
[Contributor opportunities](../docs/opportunities.md).

Use the [public](https://yuruna.com) repository for test labs and learning. For access to the [development](https://yuruna.dev)
repository, contact [contrib@yuruna.dev](mailto:contrib@yuruna.dev).

See [Languages and localization](../docs/globalization.md) when changing displayed text.

## Private repository bootstrap

Once your account has access to the private `yurunadev` repository,
use the instructions below instead of the one-liner installers in
[install/README.md](../install/README.md).

### a. Install the GitHub CLI

| Platform | One-liner |
|---|---|
| macOS (Homebrew present) | `brew install gh` |
| Ubuntu / Debian (snap path) | `sudo apt install gh` |
| Amazon Linux 2023 / Fedora / RHEL | `sudo dnf install gh` |
| Windows | `winget install --id GitHub.cli --source winget --silent` |

The non-snap apt-repo route on Ubuntu is documented at
[cli.github.com](https://github.com/cli/cli/blob/trunk/docs/install_linux.md).

To execute PowerShell scripts in Windows, verify [execution policy](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies) settings.

### b. Authenticate

  ```
  gh auth login
  ```

Pick `GitHub.com` -> `HTTPS` -> browser (recommended) or a Personal Access
Token with at minimum the `repo` scope. The token `gh` stores is the same
one accepted by `raw.githubusercontent.com` for private repo reads.

#### Personal Access Token (PAT)

Likely the best path for command-line use and environments like Linux.

- Go to GitHub -> Settings -> Developer Settings -> Personal Access Tokens -> Tokens (classic).
- Generate a token with repo, workflow, and read:org scopes.
- Linux environment
  - Edit `~/.bashrc` to add this line:
    ```
    export GH_TOKEN="ghp_YourGeneratedTokenGoesHere"
    ```
  - Or append it from the Bash shell.
    ```
    echo 'export GH_TOKEN="ghp_YourGeneratedTokenGoesHere"' >> ~/.bashrc && source ~/.bashrc
    ```

### c. Get the "dev" repositories mapped locally

  - Assuming "`git`" is your base folder.
     ```
       git% git clone https://github.com/alissonsol/yurunadev yuruna
       git% git clone https://github.com/alissonsol/yurunadev-project yuruna-project
     ```

  - With the `gh` CLI and a Personal Access Token, use `gh repo` commands.
     ```
       git% gh repo clone https://github.com/alissonsol/yurunadev yuruna
       git% gh repo clone https://github.com/alissonsol/yurunadev-project yuruna-project
     ```

  - Configure local Git variables for later commits and pushes.
    ```
    git config --global user.name "Your Name"
    git config --global user.email "Your@email.address"
    git config --global core.autocrlf input
    ```

  - Go to the `install` folder and run the script for your host platform:
    - For macOS, run under a Bash shell: `bash macos.utm.sh`
    - For Ubuntu, run under a Bash shell: `bash ubuntu.kvm.sh`
    - For Windows, run under PowerShell: `Install-YurunaHyperVHost.ps1`

  - Other scripts for convenience.
    - `operate/lab/Enable-TestAutomation.ps1`: Change host settings to avoid screen savers and other disruptions for long cycles.
    - `operate/lab/Sync-HostConfiguration.ps1`: Copy host configuration (`test.config.yml`) parameters from another host.
    - `operate/Test-CachingProxy.ps1`: Test connectivity to the caching-proxy-service.
    - `operate/Test-RunnerConfig.ps1`: Test if the host configuration has valid values.

## Workflow

### 1. **Confirm you are working on the "dev" repositories**

  - Run this under your local repository folder.
     ```
       git config --get remote.origin.url
     ```

   - Double-check your results point to the "dev" repositories:
     ```
       git/yuruna% git config --get remote.origin.url
               https://github.com/alissonsol/yurunadev
       git/yuruna-project% git config --get remote.origin.url
                       https://github.com/alissonsol/yurunadev-project
     ```

**Please do not proceed until you are working on the "dev" repositories.**

No assistance is provided for migrating changes made in the public repositories to the "dev" repositories.

### 2. **Configure for local development**

  - From the Yuruna checkout root, run `pwsh operate/Test-RunnerConfig.ps1` to create
    the gitignored `config/current/test.config.yml` if it is missing.
  - To use local project changes in tests, edit `repositories.projectUrl` in
    `config/current/test.config.yml`.

    - Example for Windows
      ```
       repositories:
         frameworkUrl: https://github.com/alissonsol/yurunadev
         projectUrl: file:///c:/git/yuruna-project
      ```

    - Example for macOS
      ```
       repositories:
         frameworkUrl: https://github.com/alissonsol/yurunadev
         projectUrl: file:///Users/[username]/git/yuruna-project
      ```

    - Example for Linux
      ```
       repositories:
         frameworkUrl: https://github.com/alissonsol/yurunadev
         projectUrl: file:///home/[username]/git/yuruna-project
      ```

<a id="repositoriesghtoken--reading-a-private-frameworkproject-repo"></a>

#### `repositories.gitHubToken` — reading a private framework/project repo

Leave `gitHubToken: ""` if both `frameworkUrl` and `projectUrl` are public. You
need it only when a guest has to read a **private** repo -- either to clone
the framework/project, or to fetch its update script from GitHub when the host
host service is unreachable.

**Use a read-only, fine-grained token scoped to exactly those two repositories.**
This token is copied onto every test VM and served by the host service on
`/control/test-config`, so anything that can reach the host on port 8080 can read
it. Its blast radius should be "read these two repos", nothing more -- the guests
only ever pull.

- GitHub -> *Settings* -> *Developer settings* -> *Personal access tokens* ->
  **Fine-grained tokens** -> *Generate new token*.
- **Resource owner:** the account that owns both repositories (e.g. `alissonsol`).
- **Repository access:** *Only select repositories* -> select **both**
  `yurunadev` **and** `yurunadev-project`.
- **Permissions** -> *Repository permissions* -> **Contents: Read-only**. That is
  the only one needed: it covers `git clone` / `fetch` / `pull` over HTTPS *and*
  the Contents API the GitHub fallback reads. (*Metadata: Read-only* is added
  automatically and cannot be removed.) Grant nothing else -- no write, no
  `workflow`, no org permissions.
- Set an **expiration** and rotate it. Re-issuing is a one-line config edit.

The result looks like `github_pat_...`:

```
 repositories:
   frameworkUrl: https://github.com/alissonsol/yurunadev
   gitHubToken: "github_pat_YourReadOnlyTokenGoesHere"
   projectUrl: https://github.com/alissonsol/yurunadev-project
```

Two constraints before you generate one:

- **A fine-grained token covers a single resource owner.** It works here because
  `frameworkUrl` and `projectUrl` live under the same account. If they ever move
  to different owners or orgs, no single fine-grained token can pull from both,
  and `repositories.gitHubToken` holds only one -- you would need the repositories under a
  common owner, or a GitHub App.
- **A classic PAT is a poor fit.** Its smallest useful scope, `repo`, is
  read-**write** and reaches *every* repository the account can see. On a
  credential that lives on disk in every guest, that is a much larger blast
  radius than this job needs. Prefer fine-grained; use classic only if you must.

The token never travels over the VM console (the host screenshots and OCRs that
into the published run log) -- guests receive it on the cloud-init seed. It also
stays out of `~/.gitconfig`, out of remote URLs, and out of the process list.
`config/current/test.config.yml` is gitignored, so the real value is never committed; only
the empty `gitHubToken: ""` in the template is.

  - If you modify files that guests fetch
   via the [fetch-and-execution contract](https://yuruna.link/42fa6f45-0002),
   commit your changes before testing
   so the VM can download them via the host service "interceptor" (see
   [Testing changes from a branch](#testing-changes-from-a-branch)).
  - In the diagnostics for any running test sequence, check the `Yuruna version` and `Project version` fields at the start of the `YURUNA PROJECT` section.

### 3. **Extensions configuration**

  - Notification credentials and
   subscriber lists are split between a checked-in template and a
   gitignored runtime file:
    - **Template (checked in):**
   `config/template/transports.yml.template`.
    - **Runtime (gitignored):**
   `config/current/transports.yml`.
    - Copy the template to the runtime location and fill in
   `transports.resend.apiKey`, `transports.resend.fromEmail`, plus the
   `subscribers["cycle.failure"]` list.
    - See
   [Test Runner -- Nerd-Level Details](../operate/read.more.md) for the full notification
   setup. Test-user credentials are managed by the
   `framework/runner/extension/authentication/` extension (the live vault.yml is at
   `vault/current/vault.yml`, gitignored;
   persists across cycles to simulate an external auth provider).

### 4. **Project work**

  - As long as your local `frameworkUrl` points to the "`yurunadev`" repository, it is business as usual with Git, with the bonus of **all committed changes** being served to your guests via the "host service interceptor".

### 5. **Running Tests**

  - If not using a local caching-proxy-service, set the address of that server --
    durably via `vmStart.cachingProxyIPAddress` in `config/current/test.config.yml` (probed
    first at cycle start), or for the session only via the fallback env var
    (consulted only when the config key is empty or unreachable):
    ```
    $env:YURUNA_CACHING_PROXY_SERVICE_IP = 'x.y.z.a'
    ```

  - Test your configuration, address the errors, and understand the warnings.
    - Test just the caching-proxy-service: `operate/Test-CachingProxy.ps1`
    - Check the configuration: `operate/Test-RunnerConfig.ps1`

#### **Ensuring local changes are used in tests**

  - If the projectUrl points to an external site (like `GitHub.com`), the "host service interceptor" doesn't serve its local commits. Why? You can clone that remote repository into multiple local folders -- which one would hold the code you want "intercepted"?
    - Solutions:
      - Serve the folder you want as a git repository using the git daemon.
        ```
        git daemon --verbose --export-all --base-path=. --enable=receive-pack
        ```
        Then change the projectUrl to point to your server
        ```
        projectUrl: git://server-name-or-ip/project-folder
        ```
        This suits a small group on a local network. Remember to commit changes!
      - For testing changes on a single machine, point directly to the local folder
        with a `file://` URL in the form your platform uses (see the per-platform
        examples above).
        ```
        projectUrl: file:///<absolute-path-to>/yuruna-project
        ```
        Remember to commit changes!

### 6. **Testing your project**

  Test steps assume a PowerShell terminal (with Administrator permissions in Windows).

  - Start the Yuruna caching-proxy-service
    - Locally: `operate/service/Start-CacheVM.ps1`
    - For a remote cache: set `vmStart.cachingProxyIPAddress` in `config/current/test.config.yml`, or the fallback env var (see step 5)
    - Test: `operate/Test-CachingProxy.ps1`
  - Single test loop: `operate/Invoke-ProjectCycle.ps1`
  - For unattended tests, see the [Test runner](../docs/runner-outer-loop.md) documentation.

### 7. **Debug a specific step**
  - `Debug-TestSequence.ps1` re-runs a
   single sequence from (or stopping at) a chosen step without VM
   re-creation:

     ```
     operate/Debug-TestSequence.ps1 -SequenceName "start.guest.ubuntu.server.24" -StartStep 5
     operate/Debug-TestSequence.ps1 -SequenceName "start.guest.ubuntu.server.24" -StartStep 3 -StopStep 7
     ```

   The script lists all steps with markers showing which will execute
   and leaves the VM running when `-StopStep` is set.

## Configuration

The link between YAML config and actions per command is explained in
[Yuruna Architecture](../docs/architecture.md). Operator tips and
workarounds collected during development live in [Yuruna Workarounds](../docs/workarounds.md).

## Guidelines

- **PowerShell** -- run [PSScriptAnalyzer](https://github.com/PowerShell/PSScriptAnalyzer)
  via `pwsh framework/tools/Invoke-Lint.ps1`. The tool scans files that Git tracks
  and new files that Git does not ignore. Git ignores the clone for each cycle
  (`data/work/project/`), runtime files (`data/runtime/`, including
  `.host-service.ps1`) and pool build output. Thus, the merge test needs no separate
  list of exclusions.

  The command `Invoke-ScriptAnalyzer -Path . -Recurse` ignores `.gitignore`.
  Thus, it can report findings for these files after a test run.
  PSScriptAnalyzer automatically reads `PSScriptAnalyzerSettings.psd1`.
  These settings include all severity levels. Before you merge, correct
  all findings, including Information-level results (missing
  comment help, undeclared output types, positional-parameter calls) and
  `PSUseBOMForUnicodeEncodedFile`. Resolve a genuine false positive with a
  scoped `[Diagnostics.CodeAnalysis.SuppressMessageAttribute(... ,
  Justification = '...')]` carrying a one-line reason, not a blanket exclusion.
- **Catch blocks that discard the error** -- `PSScriptAnalyzerSettings.psd1` loads
  `Measure-SilentCatch` through `CustomRulePath`. This rule in
  [framework/tools/Analyzer.SilentCatch.psm1](../framework/tools/Analyzer.SilentCatch.psm1)
  reports each empty `catch` block and each block that contains only `$null = $_`.
  The rule applies to all PowerShell files except `*.Tests.ps1` suites. Write the
  reason (`Write-Verbose` or
  `Write-Warning`), keep the error for a later decision, or rethrow it. The
  rule reads the parsed script, so a `catch` inside a string (C# for
  `Add-Type`, JavaScript) never counts.

  [framework/tools/silent-catch.allowance.json](../framework/tools/silent-catch.allowance.json)
  gives the maximum number of these blocks for each file. For files in `dev-only/`,
  `dev-only/tools/silent-catch.allowance.json` gives the limits. The release does not
  include these files or their list. If a list omits a file, the limit for that file is
  zero.

  Do not add an entry or increase a limit. When you correct a block,
  decrease the count in the same change. Remove the entry when the
  count is zero. If an entry differs from the actual count,
  `Test.SilentCatchRule` fails.

  PSScriptAnalyzer resolves `CustomRulePath` from the working directory.
  Run `Invoke-ScriptAnalyzer` with these settings from the repository root.
  In other directories, the command stops with "Cannot find path".
  `framework/tools/Invoke-Lint.ps1` always runs from the root.
- **Pester** -- the suites run on the 6.x line that the runner selects, and a
  commit that stages a test file needs Pester 6.x on the host. `pwsh -NoProfile -File
  framework/tools/Install-TestModule.ps1` installs the latest 6.x version. See
  [Pester install](../docs/install.md#pester-install).
- **Command names in prose** -- Each `Verb-Noun` name in Markdown or a PowerShell
  comment must identify a function, script, tool file or PowerShell command. The
  function or file must exist in a repository. For exceptions,
  `framework/tools/symbol-reference.allowlist.json` gives the name and the reason.
  Examples include a cmdlet from a module unavailable on Linux, an optional hook and
  a fictitious name in an example.

  If you rename or remove a function, update all references to it in the same change.
  `pwsh -NoProfile -Command "& ./framework/tools/Test-SymbolReference.ps1 -Root
  @('<repo>', ...)"` lists references to the old name. If any remain,
  `Test.SymbolReference` fails. `dev-only/` (designs name commands still proposed)
  and `docs/CHANGELOG.md` (history) are exempt.
- **Documentation footer** -- every Markdown document, the private
  `dev-only/` ones included, ends with its footer: a `---` rule, the
  `LICENSEURI https://yuruna.link/license` line, the copyright line, the
  `Last review:` stamp (translated in a translated document), and the
  navigation line (`Back to [Yuruna](...)`, or a row of links). Nothing
  follows it: a paragraph added at the end of the file lands under the
  license. A document opens with its region anchor (`<a id="..."></a>`) and
  then its title. `pwsh framework/tools/Test-SourceMetadata.ps1 -Markdown -Root
  <repo>` lists documents with no footer or with content after the footer. No hook
  runs this command. Agent instruction files (`AGENTS.md`, `CLAUDE.md`) carry no
  footer.
- **SBOM** -- [SBOM maintenance](../docs/sbom/README.md)
  generates repository, host, and guest inventories from the staged snapshot,
  stages changed files, and retains the preceding version as `.previous`.
  All files under `docs/sbom/` are exempt from globalization and localization,
  including the translation-surface census and documentation anchor registry.
  The commit hook still refreshes and stages the SBOMs.
- **Commit hook** -- Git tracks `framework/tools/githooks/pre-commit`. This hook runs
  `framework/tools/Test-AsciiNoBom.ps1` on bootstrap scripts that read bytes
  (`irm|iex` or `curl|bash`) and on guest scripts for the first run. If a commit adds
  a BOM or a non-ASCII byte, the hook stops the commit. The host installers enable
  the hook through `.gitconfig.yuruna`. For a manual installation, run `git config
  --local core.hooksPath framework/tools/githooks` once.
  When `VERSION`, a shared Ubuntu workflow, its generator, or a generated
  entrypoint is staged, the hook regenerates all ten Ubuntu 24/26 entrypoints
  and stages their runtime SHA-256 pins. It refuses unstaged edits to those
  inputs or entrypoints and a partial commit that needs regeneration. Python 3
  is required for this pass, including on hosts without PowerShell.
  In a checkout that carries `dev-only/`, the hook also warns, without blocking,
  when a staged file would publish the private repository's name outside the
  curated list the release publisher accepts
  (`dev-only/tools/Test-PrivateNameLeak.ps1`); the publisher refuses such a file.
  When the caching proxy seed or its zot qualification record is staged, the
  hook checks that the pinned zot release, its configuration and the probe
  list still match the last live sync on record. Most seed edits settle that
  offline in well under a second. If one of these three items changes, the hook runs
  `framework/tools/Test-ZotRelease.py`. This script downloads the specified release
  once and synchronizes actual images with the seed configuration. If synchronization
  is satisfactory, the script stages
  `framework/host/vmconfig/caching-proxy-service.zot-qualified.json`. A
  release that does not qualify blocks the commit with zot's own error and
  what to change, and so does a qualification that cannot run (no internet, or
  no Python 3.8). See
  [When a zot release cannot sync the lab's images](../docs/caching.md#when-a-zot-release-cannot-sync-the-labs-images).
  When a commit stages catalog sources, the kernel, the locale manifest,
  either generator, or a generated catalog/runtime file, it also runs
  `framework/tools/Build-MessageCatalog.ps1 -Update` and
  `framework/tools/Update-EmbeddedCatalog.ps1` (about forty seconds, more when a commit
  adds English and the translation pass runs; announced by one `WARNING`
  line). Other commits skip those generators; the release gate checks the
  complete tree. The hook stages the files the generators report as theirs --
  for a runtime they splice a generated block into, only that block, so a
  hand edit elsewhere in the file stays unstaged. In the maintainers'
  repository a pass before the catalog pass drafts translations for new
  English and stages them. A public clone has no drafter and skips that
  pass, so the catalog pass refuses a commit that adds or edits English:
  commit the English only with `git commit --no-verify` and say so in the
  change; the maintainers draft the other languages. It refuses while a
  catalog source has changes the commit does not carry, and when a
  `git commit <paths>` would need files staged. A merge or rebase step
  that commits on its own does not run the hook; one concluded with
  `git commit` after a conflict does. It is advisory -- skipped when
  `pwsh` is absent and bypassable with `git commit --no-verify` -- so the
  release script must run the same gate as a hard precondition (the
  authoritative check for the published artifact).
- **Source metadata** -- a code or manifest file in a format that takes comments
  (PowerShell, shell, Python, Go, JavaScript, C#, Rust, YAML, HCL, TOML, HTML,
  CSS, SQL and the like) opens with `LICENSEURI https://yuruna.link/license`
  directly above `Copyright (c) 2019-2026 by Alisson Sol et al.`, written in the
  language's comment syntax and placed below any first line that must stay first
  (a shebang, `<?xml?>`, `#cloud-config`). A copyright without the pointer leaves
  open which license the published repositories ship under. Directly below the
  copyright line comes a GUID line in the same syntax (`# GUID: 42...`,
  `// GUID: 42...`, `<!-- GUID: 42... -->`; bare `GUID: 42...` inside a block
  comment that holds the copyright line) whose GUID starts with `42` and is
  declared by no other file. Take the one the gate prints or mint one with the
  recipe in [docs/test-perf.md](../docs/test-perf.md): the GUID is what keeps a
  file's history joined through a rename, so a shared one merges two histories.
  PowerShell keeps all three in the `<#PSScriptInfo` block (`.LICENSEURI`,
  `.COPYRIGHT`, `.GUID`), and a sequence YAML is named by its top-level
  `sequenceGuid` instead of a GUID line. A guest sequence (one with a top-level
  `guestPrerequisites:` or `keystrokeMechanism:` key) must use `sequenceGuid`, which perf
  rows join on; an orchestration or host-action sequence, whose schema has no
  `sequenceGuid`, takes the GUID line. JSON, Markdown, lock files, images and
  `.template` skeletons (whose comments are copied into operator files) are not
  covered.

  [framework/tools/source-metadata.exemptions.json](../framework/tools/source-metadata.exemptions.json)
  specifies only three types of exceptions. Each entry must give a reason. For
  generated files, the entry and the file must name the generator. These files have
  no GUID. Files from other suppliers keep their original headers.

  Synchronized copies can share a GUID if all bytes are identical. The entry
  identifies the tool that makes the copies or the test for identical contents. For
  copies in different repositories, the entry lists the repositories in `repos`.
  Files with similar contents, such as the Ubuntu 24 and 26 variants of
  a script, keep different GUIDs. The comparison masks these identifiers.

  The gate and the tests read identities with
  [framework/tools/Source.Identity.psm1](../framework/tools/Source.Identity.psm1). This
  module supplies `Get-SourceHeaderFact`, `Hide-SourceIdentity` and `New-SourceGuid`.
  Thus, the gate and the tests use the same identity for each file.

  A new generated file therefore
  needs a reviewed entry before it passes.
  The commit hook runs `framework/tools/Test-SourceMetadata.ps1 -Staged`. It reads
  the index and stops the commit if a new gap occurs. It only reports existing gaps
  in files that you edit. An incorrect or duplicate GUID always stops the commit.

  `pwsh framework/tools/Test-SourceMetadata.ps1 -All`
  reports the whole tree (`-Root` takes several repositories, whose GUIDs must
  then be unique across all of them, and `-FailOnDebt` turns any finding into a
  failure). In each mode, `framework/tools/Invoke-CrossRepositoryGate.ps1` runs the
  `source-metadata` test with `-All -FailOnDebt` on the framework, yuruna-project,
  yuruna.link and amisad.dev. Any finding stops publication. If the workspace lacks a
  checkout, the test result is `not applicable`. The test does not compare an
  incomplete set of repositories.

  The test applies only to a project from the yuruna-project repository.
  It does not include other lab projects. The hooks in yuruna-project, yuruna.link
  and amisad.dev run the same script with `-Staged -Root <that repository>`.
  They use the adjacent framework checkout or the location in
  `YURUNA_FRAMEWORK_ROOT`. If the checkout is missing, the hooks only
  give a warning.
- **Accessibility** -- run `pwsh framework/tools/Invoke-AccessibilityCheck.ps1` when you touch a
  page, a stylesheet, or anything that generates HTML. It drives the installed
  Chrome, and Firefox where it is installed, and measures what the browser
  paints -- contrast, reflow, target size and the ARIA wiring -- at desktop
  widths and as a phone with touch, with each page's menu and unlock prompt
  open as well as closed, and exits `2` when it cannot run at all, which is not
  a pass. The static half of the same checks lives in
  `framework/runner/modules/Test.ExtensionUIChrome.Tests.ps1` and runs everywhere without a
  browser. Put new pages in the root directories that the gate examines. Add new HTML
  generators to `framework/tools/Export-GeneratedPage.ps1` so the gate can find them.
  The target, the exclusions and an operator keyboard reference are in
  [docs/accessibility.md](../docs/accessibility.md).
- **Resources** -- keep OpenTofu files simple; minimize variables.
- **Components** -- reusable components are best explained in an
  end-to-end example.
- **Workloads** -- examples should demonstrate resource + component
  wiring and work on at least `localhost` and one cloud provider.

## Testing changes from a branch

**Interceptor**

  The interceptor lets you test local commits without pushing them. If you used the "fetch-and-execute" pattern, the host service "intercepts" your requests and serves the local commits affecting the framework. Even for the development repository, you don't want to push untested changes. More details in the "[Fetch-and-execution contract](https://yuruna.link/42fa6f45-0002)" definition.

**Testing workload scripts** (self-contained):

  - Option A -- clone on the guest,
`git checkout your-branch`, run the script directly.
  - Option B -- push
the branch and use `EXEC_BASE_URL` with `fetch-and-execute.sh`. The fetcher
requires the script's SHA-256, so hash the pushed file in your checkout of the
branch and pass it as `E_SHA` (why, and when `EXEC_ALLOW_UNVERIFIED=1` is the
last resort: [Supplying the digest by hand](../framework/guest/README.md#supplying-the-digest-by-hand)):
    ```
    # in your checkout of your-branch-name:
    sha256sum framework/guest/ubuntu.server.24/ubuntu.server.24.code.sh

    # in the guest, with that digest:
    E_SHA=<digest> \
    EXEC_BASE_URL="https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/your-branch-name/" \
    /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.24/ubuntu.server.24.code.sh
    ```

**Cloud-init user-data** -- `New-GuestVM.ps1` puts URLs from the local checkout in
the seed ISO. In `framework/host/vmconfig/<guest>.base.user-data`, it replaces
`YURUNA_GITHUB_REPO` with the framework repository and `YURUNA_GITHUB_REF` with the
HEAD commit. Thus, the URLs include committed changes on your branch.

`framework/host/vmconfig/caching-proxy-service.base.user-data` uses a fixed base URL.
To test changes to the cache VM, replace `refs/heads/main` with your branch.
**Restore the original value before you open a PR.**

## Contributors

Thanks to everyone who has contributed to developing, testing, and improving Yuruna:

- [Alisson Sol](https://github.com/alissonsol)
- [Chris Hawblitzel](https://github.com/Chris-Hawblitzel)
- [Jay Lorch](https://github.com/jaylorch)
- [Jingyan Wang](https://github.com/jingyanwangms)
- [Markus Kuppe](https://github.com/lemmy)
- [Paulo Haimann Pinto](https://github.com/PSergioHP)
- [Ross Savage](https://github.com/Ross-GH)
- [Sanket Kamble](https://github.com/akrine)
- [Seth Eliot](https://github.com/setheliot)

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
