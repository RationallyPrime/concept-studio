# Building and releasing ConceptStudio

For maintainers preparing a Mac build, diagnosing a failed update or investigating an interrupted job.
Filmmakers can start with [the manual](manual/Manual.md) or the illustrated copy in Help.
For command examples see [City Lights in Terminal](../../docs/CLI.md).
The [connector](#connect-an-ai-app) exposes the saved film to a local MCP client.

## Investigate an interrupted job

Identify the exact installed build and project first. A report can describe only events that reached the
service. Check the saved receipt and provider queue before repeating any paid action.
See [account setup](manual/Manual.md#connect-accounts), [collection after closing](manual/Manual.md#before-you-close-studio)
and [safe shutdown](manual/Manual.md#before-stopping-a-rental).

For a job with an ID, check collection under the submitting account. For an unconfirmed
submission, reconcile the queue first. For training, establish which checkpoint reached
durable storage before stopping the rental. Use the [worker guide](SERVERLESS-RENDER.md)
for queues and the [pod contract](../../pod/docs/POD-SPEC.md) for the training agent.

## Connect an AI app

`ConceptStudio mcp` lets an AI app inspect, edit and export a saved film over the
[Model Context Protocol](https://modelcontextprotocol.io) on standard input and
output. The AI app starts it. It answers the 2026-07-28 protocol and the older
versions that begin with `initialize`.

| Tool | What it does |
| --- | --- |
| `list_films` | The productions in Recent projects that can be opened |
| `inspect_film`, `inspect_scene` | Scenes, then one scene's shots, takes and cut |
| `view_take` | Up to eight still frames from a take |
| `render_costs` | The same report as `production spend` |
| `read_screenplay` | The same answers as `production script` |
| `choose_take`, `trim_placement` | The same change as `choose` and `trim`, with a required revision |
| `export_movie` | A scene or the whole film into the project's `Exports` folder |

It reaches only productions opened in Studio, names them by an ID instead of a
path, and has no tool that renders or spends. The frames, names and script it
returns go to the company behind the AI app.

The installed app adds itself to Claude from Accounts & settings. For another
app, or a development build, add a local STDIO server with the app's executable
as the command and `mcp` as its argument. The file Claude installs is made from
[`app/Connector`](../Connector) by `scripts/build-app.sh`.

## Building and distribution

Build your own copy from the repository root with Xcode installed:

```sh
scripts/build-app.sh debug
# app/dist/ConceptStudio.app
CONCEPTSTUDIO_SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)' scripts/build-app.sh release
# signed and notarised, with a notarytool keychain profile stored once:
CONCEPTSTUDIO_SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
  CONCEPTSTUDIO_NOTARY_PROFILE=<profile> scripts/build-app.sh release
# then the shareable disk image (same two variables): app/dist/ConceptStudio-<version>-<date>.dmg
CONCEPTSTUDIO_SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
  CONCEPTSTUDIO_NOTARY_PROFILE=<profile> scripts/build-dmg.sh
```

Release builds use the UTC build time as `yyyymmddHHMM` for the build number. A locked counter in
`app/dist/.last-release-build` also handles two builds in one minute or a clock adjustment.
Keep that file when moving release work to a Mac whose clock might be behind the previous
build. `CFBundleShortVersionString` continues to come from `Version.txt`.

The build copies the executable and resources into `app/dist/ConceptStudio.app`. It compiles
`app/Packaging/ConceptStudio.icon` with `xcrun actool`, so Xcode is required in addition to the
command-line tools.

### Cut a beta release with updates

Use the release Mac and the same Developer ID identity as the previous release. From the
repository root, resolve the pinned SwiftPM dependency to get Sparkle's signing tools.

```sh
(cd app && swift package --traits SparkleUpdates resolve)
tools=app/.build/artifacts/sparkle/Sparkle/bin
```

**Once, with the owner present**, run the following on that Mac. The first command creates
the Ed25519 update key in the login Keychain under the ConceptStudio account. The second
exports its private half to the owner's chosen secure backup location. Keep the private
backup outside the checkout and release assets. On a replacement release Mac, the owner
can restore it with `generate_keys --account is.conceptstudio.app -f "$private_backup"`.
See [Sparkle's key setup and recovery instructions](https://sparkle-project.org/documentation/#eddsa-ed25519-signatures).

```sh
"$tools/generate_keys" --account is.conceptstudio.app
# Set private_backup to the owner's secure backup file first.
(umask 077 && "$tools/generate_keys" --account is.conceptstudio.app -x "${private_backup:?set private_backup}")
```

For each release, set the existing signing identity and notary profile, then build the app
and the first-install disk image. The public key lookup below reads the same account used
by the publishing script. The feed URL is the stable **Latest** asset in this repository.

```sh
export CONCEPTSTUDIO_SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)'
export CONCEPTSTUDIO_NOTARY_PROFILE='your-notary-profile'
export CONCEPTSTUDIO_UPDATE_FEED_URL='https://github.com/RationallyPrime/concept-studio/releases/latest/download/appcast.xml'
export CONCEPTSTUDIO_UPDATE_PUBLIC_KEY="$("$tools/generate_keys" --account is.conceptstudio.app -p)"
scripts/build-app.sh release --with-sparkle
scripts/build-dmg.sh
```

Write short HTML release notes for the build. Use a unique GitHub release tag for each
update, including rebuilds of the same marketing version. Set `tag` to that tag and
`notes` to the HTML file, then prepare the assets in a new directory. Keep the matching
app and dSYM in your release archive. The tag identifies the release URLs; preparation
can run before the tag or release exists.

```sh
prepared="app/dist/${tag:?set tag}"
scripts/publish-release.sh prepare app/dist/ConceptStudio.app "${notes:?set notes}" "$tag" "$prepared"
```

Inspect `appcast.xml`, `ConceptStudio.zip` and `ConceptStudio.html`. The appcast contains
the archive's EdDSA signature, byte length and bundle version. It also embeds the HTML
notes so the update window can display them directly. The download URL points to this
specific release tag.
[Sparkle's publishing guide](https://sparkle-project.org/documentation/publishing/)

**When ready to publish**, create a draft GitHub Release in `RationallyPrime/concept-studio`
for that tag. Attach the notarised disk image for first installs. Run the upload command
below to attach the three prepared update assets. Then publish the draft as **Latest**.
GitHub's latest-download URL requires a publicly accessible full release, even for this beta.

```sh
scripts/publish-release.sh upload "$tag" "$prepared"
```

To exercise packaging on a development Mac, run the following from the repository root.
The bundle checks sign temporary copies ad hoc. The publishing tests use temporary key
files and local fixtures, and also run in CI.

```sh
scripts/tests/test-build-app.sh
python3 -m unittest discover -s scripts/tests -p test_publish_release.py -v
```

### Illustrated Help in release builds

Use a logged-in Mac desktop session with FFmpeg, uv, GitHub CLI and Pandoc
(`mise install pandoc@3.14`). Allow the build session to capture its preview
windows. The sample project uses isolated accounts and needs no paid services.
Ordinary debug builds skip capture.

Edit [the manual](manual/Manual.md) before the build. Use bold for controls in
the walkthrough, italics for sample names and backticks for keystrokes.
`python3 scripts/manual.py` checks bold labels against the app’s English Swift
strings, including each part of a path separated by →. A label that still
exists on a different screen needs visual review.

Both release variants run the staged executable’s `production inspect` on
City Lights. SwiftPM’s preview host renders the native screens from the same
checkout. The practice ZIP includes the inspected project and the same `City Lights.fountain` used for the screenplay figures. The preview adapter library stays outside that ZIP. Pandoc builds the illustrated guide before signing. In the release
app choose Help → ConceptStudio Help → User manual.

Before publishing, open `app/dist/manual-comparison.html`. Compare new,
changed and removed figures with the instructions. A clock can change without
a UI change. The comparison reads the latest GitHub release. To use a local
copy instead, set `CONCEPTSTUDIO_PREVIOUS_APP` to the absolute path of its app
bundle. A release without figures has no comparison baseline. After any
correction, rebuild before making the disk image or update archive.

### Illustrated manual on GitHub Pages

The [manual workflow](../../.github/workflows/manual-pages.yml) uses the **latest public release**.
It takes only the Help directory from the published ConceptStudio.zip, including its illustrations
and practice project. Source changes reach the site with the next release.

To enable the site, choose **Settings → Pages → GitHub Actions** in the repository.
Run **Illustrated manual** from Actions to publish the current release. Open the deployment
URL, check the figures and download City Lights before linking the site from the README.
Subsequent full releases trigger the same job. A manual run can refresh the site after
a release asset correction.

### Build with or without beta reporting

The commands above work without either telemetry variable. To explicitly build with
reporting disabled even when your shell has a configuration, use the following command.
The existing release-signing requirements still apply.

```sh
env -u CONCEPTSTUDIO_TELEMETRY_ENDPOINT -u CONCEPTSTUDIO_TELEMETRY_TOKEN scripts/build-app.sh release
```

For a reporting-enabled release, set `CONCEPTSTUDIO_TELEMETRY_ENDPOINT` to
`https://logfire-us.pydantic.dev` and inject `CONCEPTSTUDIO_TELEMETRY_TOKEN` from the
build machine's secret store. Then run `scripts/build-app.sh release`. The script embeds
the pair before signing. The token is a project write credential and can be extracted
from a distributed app. The destination project and token still need to be supplied by
the owner. A missing half of the pair disables sending. The sender accepts only the US base URL above.

A SwiftPM debug run can read the same two variables from its environment. A bundled
debug build can also use the pair embedded by the script. To run an unconfigured
SwiftPM debug copy, from `app/` use
`env -u CONCEPTSTUDIO_TELEMETRY_ENDPOINT -u CONCEPTSTUDIO_TELEMETRY_TOKEN swift run ConceptStudio`.
The user’s own **Logfire diagnostics token** in Advanced settings configures the pod only.

Archive `app/dist/ConceptStudio.app.dSYM` beside the matching release app. To read a crash
or hang report, copy one complete JSON request body from **Show what was sent** into a file,
or the `call_stack_tree` value of the record in Logfire.
On a Mac with Xcode command-line tools run the following command.

```sh
scripts/symbolicate-stack.py app/dist/ConceptStudio.app.dSYM report.json
```

The script matches binary UUIDs and resolves image-relative offsets using the matching
architecture’s symbols. Frames from images outside that dSYM keep their UUID and offset.

### Signing and distribution

Debug builds use an available **Apple Development** identity automatically, or the identity
you supply. Without a signing identity they are unsigned and run without the sandbox.
Release builds require the named **Developer ID Application** identity in Keychain and apply
the sandbox entitlements, hardened runtime and timestamp before verifying the signature.

Store notarisation credentials once with `xcrun notarytool store-credentials <profile>` and
set `CONCEPTSTUDIO_NOTARY_PROFILE` for release distribution. The script submits the app to
Apple, waits, staples the ticket and checks it with `spctl`. Use the same signing identity
across builds to preserve a stable app identity; changing it can require new Keychain and
folder-access approvals. Building does not launch the app.

`build-dmg.sh` requires a notarised Developer ID app. It creates
`app/dist/ConceptStudio-<version>-<date>.dmg` with the app, an Applications link and the app's
volume icon, then signs, notarises and staples the image. The
[signed release and completed workflow](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/APP-STATUS.md#end-to-end-run-through-the-app-2026-10-14)
are recorded in APP-STATUS.

Run `swift test` and `swiftlint lint --strict` from `app/`.
`swiftformat Sources Tests --lint` checks formatting. The native UI conventions are in
[DESIGN.md](../DESIGN.md).

The render script builds a snapshot of the sources against the local dependency checkouts, so it
needs Sparkle, Yams and onnxruntime under `app/.build/checkouts`. Sparkle sits behind a package
trait, so a normal build does not fetch it. From the repository root, fetch the checkouts once
(this is the only network use), then render the app's screens:

```sh
swift package --package-path app resolve --enable-all-traits
scripts/render-app-preview.sh [output-folder]
# Offscreen PNGs and source/render manifests in app/dist/visual-check by default
```

`resolve` can rewrite `app/Package.resolved`; do not commit that change. The snapshot build takes
several minutes.

The render pass captures minimum and default window sizes in light and dark appearances,
using the offline demo and isolated preferences. It leaves the desktop untouched. Use the
running app to check keyboard navigation, VoiceOver, titlebars and native vibrancy. Ordinary
`swift test` skips this render pass.

`app/ConceptStudio.entitlements` declares the sandbox (`com.apple.security.app-sandbox`),
user-selected read/write access, security-scoped bookmarks, Photos library access
(`com.apple.security.personal-information.photos-library`) and network client/server access. The
bundle includes its `NSPhotoLibraryUsageDescription` usage string. Sign-in callbacks listen on
`127.0.0.1` and close on completion, cancellation or timeout. Follow
[Apple's distribution signing procedure](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac/)
when preparing a release.
