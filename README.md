# passkeel-downloads

Release downloads for PassKeel and the Keel browser (see Releases).

- PassKeel releases are tagged `vX.Y.Z` and carry `PassKeel-X.Y.Z-setup.exe`.
- Keel releases are tagged `keel-A.B.C.D` (the Chromium version) and carry `Keel-A.B.C.D-setup.exe`.

## Microsoft Store packages (MSIX)

`.github/workflows/msix.yml` builds the Store package of either product automatically whenever a
release is published, and attaches it to that release:

| Tag | Package |
|---|---|
| `v2.1.2` | `PassKeel-2.1.2-x64.msix` |
| `keel-160.0.8180.0` | `Keel-160.0.8180.0-x64.msix` |

### How it works

The workflow does not build PassKeel or Keel (Keel takes hours to compile). It downloads the
release's `setup.exe`, checks it against the `.sha256` next to it, unpacks it with 7-Zip and takes
the files the setup installs (PassKeel: `passkeel.exe`, `passkeel-agent.exe`, the bundled Keel
engine; Keel: the browser folder with `chrome.exe`). `msix/build-msix.ps1` then adds the Store
tiles from `msix/<product>/Assets`, fills in `msix/<product>/AppxManifest.template.xml`, builds
`resources.pri` and runs `makeappx pack` from the Windows SDK on the runner. It checks the result:
makeappx validates the manifest schema, the package is unpacked again and compared with the staged
files (file count, app executable and manifest hashes, identity), and the payload must not contain
updater or installer binaries.

The package is **unsigned**: Partner Center signs packages uploaded to the Store. The workflow run's
summary shows the file name, version, identity, size and SHA-256; the `.msix` is also kept as a
workflow artifact for 30 days.

### PassKeel's data folder (no AppData virtualization)

PassKeel keeps everything in the real `%LOCALAPPDATA%\PassKeel` (shared with the setup build and
kept on uninstall). From 2.1.2 the manifest excludes that folder from MSIX write virtualization
(`virtualization:FileSystemWriteVirtualization` on Windows build 20348 and later) and turns
file-system write virtualization off on older Windows 10 (`desktop6:FileSystemWriteVirtualization`),
both under the `unvirtualizedResources` restricted capability (Partner Center asks for a
justification). Registry virtualization stays on. PassKeel 2.1.2 moves what 2.1.1 wrote to the
package's private `LocalCache\Local\PassKeel` back into the real folder at its first start
(passkeel-dev DESIGN.md D583).

### Version mapping

MSIX versions have four numeric parts (each 0-65535) and the Store requires the last one to be `0`.

| Product | Tag | MSIX version |
|---|---|---|
| PassKeel | `vX.Y.Z` | `X.Y.Z.0` (`v2.1.1` -> `2.1.1.0`) |
| Keel | `keel-MAJOR.0.BUILD.PATCH` | `MAJOR.BUILD.PATCH.0` (`keel-160.0.8180.0` -> `160.8180.0.0`) |

Chromium's second part is always 0, its major and build numbers both rise with every Chromium
release and the patch number rises within a build, so Keel's mapping always increases (for example
`160.0.8180.45` -> `160.8180.45.0` < `161.0.8250.0` -> `161.8250.0.0`). Once a version has been
submitted to the Store, every later submission must be higher. If the same Chromium version is
re-released (e.g. a Keel-only fix), re-run the workflow with **msix_version** set, e.g.
`160.8180.1.0`; tags that don't fit the pattern stop with an error asking for it.

### One-time setup: Partner Center identity

Reserve the names in Partner Center (Apps and games > New product > MSIX or PWA app), then copy
each product's values from **Product management > Product identity** into repository
**variables** (Settings > Secrets and variables > Actions > Variables tab; they are public values,
not secrets):

| Variable | Partner Center field | Example |
|---|---|---|
| `PK_MSIX_IDENTITY_NAME` | Package/Identity/Name | `12345VanguardSystems.PassKeel` |
| `PK_MSIX_PUBLISHER` | Package/Identity/Publisher | `CN=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` |
| `PK_MSIX_PUBLISHER_DISPLAY` | Package/Properties/PublisherDisplayName | `Vanguard Systems Group LLC` |
| `KEEL_MSIX_IDENTITY_NAME` | Package/Identity/Name (Keel) | `12345VanguardSystems.Keel` |
| `KEEL_MSIX_PUBLISHER` | Package/Identity/Publisher (Keel) | `CN=xxxxxxxx-...` |
| `KEEL_MSIX_PUBLISHER_DISPLAY` | Package/Properties/PublisherDisplayName (Keel) | `Vanguard Systems Group LLC` |

or with the GitHub CLI:

```
gh variable set PK_MSIX_IDENTITY_NAME -R zeroheartbeat/passkeel-downloads -b "<value>"
```

These are set (4 Dec 2026). **The publisher display name in the manifest must equal Partner
Center's publisher display name exactly** (Account settings > Legal info > Publisher display
name), or the Store rejects the upload: both must read `Vanguard Systems Group LLC`. If Partner
Center's name changes, update the two `_DISPLAY` variables to match and re-run.

The display-name variables are optional (default `Vanguard Systems Group LLC`). Until the
identity name and publisher are set, the workflow still builds the package, but with a local test
identity (`VanguardSystemsGroup.PassKeelTest` / `CN=PassKeel MSIX Test`, `KeelBrowser.LocalTest` /
`CN=Keel MSIX Test (NOT TRUSTED)`), names it `...-x64-test.msix` and says in the run summary that
the Partner Center values are missing. Partner Center rejects such a package.

### Re-running for a tag

Actions > MSIX > **Run workflow**, enter the tag (e.g. `v2.1.1` or `keel-160.0.8180.0`). Untick
**upload** to only build and keep the workflow artifact without touching the release. Or:

```
gh workflow run msix.yml -R zeroheartbeat/passkeel-downloads -f tag=v2.1.1
gh workflow run msix.yml -R zeroheartbeat/passkeel-downloads -f tag=keel-160.0.8180.0 -f upload=false
gh run watch -R zeroheartbeat/passkeel-downloads --exit-status
```

An existing `.msix` asset on the release is replaced. Note that releases created with the
workflow's own `GITHUB_TOKEN` do not trigger workflows; releases published with `gh` or the web UI
do.

### Not automated yet: Store submission

The workflow stops at the `.msix`; uploading it to a Store submission is manual. Automating it (the
`msstore` CLI, `microsoft/store-submission` action, or the Partner Center submission API) would
need:

1. A Microsoft Entra ID (Azure AD) app registration in the tenant linked to the Partner Center
   account, with a client secret.
2. That app added to Partner Center (Account settings > User management > Azure AD applications)
   with the **Manager** (or Developer) role.
3. Four values stored as repository **secrets**: tenant ID, client ID, client secret, and the seller
   ID (Partner Center > Account settings > Legal info > Developer).
4. Each app's Store ID (Product identity page) and a first submission made by hand (the API can
   only update existing apps).
