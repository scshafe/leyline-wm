# Preparing a release

The official baseline is **1.0.0**. Keep the root version, resident version output,
app bundle version and generated package names consistent. Build/export tooling
must reject inconsistent versions rather than silently choosing one.

## Validate the source

Run the production build, isolated developer runner and complete checks described
in [development](development.md). Review dependency closure, unused routes,
production/test boundaries, package resources, install/update/uninstall behavior
and public documentation links. Check the artifact's actual version and signature.
A registered job is not proof of input/observation readiness.

Use the release packager's authoritative interface:

```sh
python3 scripts/release/package_release.py --help
python3 scripts/release/package_release.py --output dist --arch universal --anonymous-history
```

It refuses to run while tracked files differ from the last commit, because the
export copies working files. It prepares versioned source/app archives and integrity metadata. The package
contains `Leyline.app`, `Leyline Recovery.app` and `install.sh`, with production
resources independent of the checkout. An extracted archive must install and
operate from a path containing spaces, without Python/Command Line Tools.
The universal package must contain `arm64` and `x86_64` slices for both resident
and Recovery; inspecting those slices does not establish Intel runtime testing.

## Anonymous public source

Export tracked source only. Exclude `.git`, private history/remotes, local handoffs,
user configuration/state, unrelated untracked files, signing material, build
caches, logs and generated private artifacts. Scan text and binaries for personal
names, email addresses, home/checkout paths, private endpoints and owner labels.
Use neutral `org.leyline` identifiers. Compile release artifacts from the clean
export so compiler diagnostics or embedded paths cannot retain the private checkout.

With `--anonymous-history`, the freshly exported public folder contains exactly
one generic baseline commit, the `v1.0.0` tag and no configured remote until the
publisher attaches the public origin. The source tarball contains no `.git`
directory. The original private history remains separate.
Do not publish the private repository's history or change its remote as an
anonymization shortcut. Inspect every file and metadata in the exact
public archive rather than relying on `.gitignore` alone.

Later releases omit `--anonymous-history`. Clone the public repository, replace
its tracked tree with the new export, and add one commit per release with the same
generic author, committer and fixed date, tagged `v<version>`. Public history is
appended, never rewritten; existing tags stay valid.

The project uses the [MIT License](../LICENSE), included in source and app
packages. Version1 uses the [public source repository](https://github.com/scshafe/leyline-wm)
and [Homebrew tap](https://github.com/scshafe/homebrew-tap). Ownership under this
GitHub account is deliberately disclosed. The privacy audit permits these exact
declared project URLs and tap commands while still rejecting personal paths,
emails, credentials and arbitrary identifying text.
Pass `--repository` with the chosen GitHub HTTPS repository to bind the Homebrew
formula to its versioned release URL and actual source checksum:

```sh
python3 scripts/release/package_release.py --output release-output --arch universal --anonymous-history --repository https://github.com/scshafe/leyline-wm
```

Without it, the packager generates `leyline.rb.in` with `OWNER/REPOSITORY`
placeholders and records `homebrew_repository_required`; it does not invent a tap.
Do not distribute that template as a working formula.

## Signing and publication

The 1.2.0 archive and local source builds use ad hoc signatures. The binary
Cask must use the same signed and notarized disk image as Sparkle. Developer ID
signatures expose the certificate's publisher identity. For normal direct-download
Gatekeeper distribution, use the intended Developer ID certificate, hardened
runtime and Apple's notarization workflow; verify the accepted result and staple
the ticket where applicable. See [Apple's notarization documentation](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
Keep credentials in the publisher's secure environment, never source or artifacts.

Check `release-report.json`, `SHA256SUMS`, the actual Mach-O slices and complete
bundle signatures. State each artifact's actual architecture, signing/notarization
status and tested scope. Publish the matching checksums, license and [release notes](release-notes.md).
Do not describe a local build as notarized or a source-only formula as an available
public tap. Preparing assets does not publish them automatically.

Automated regression success is separate from physical keyboard, scanout, Space
persistence and induced-wedge recovery evidence. Report those limits honestly;
[responsiveness budgets](contracts/event-driven-responsiveness.md) remain engineering
requirements rather than achievements manufactured by packaging.

## Developer ID builds

Use Xcode → Settings → Apple Accounts → Manage Certificates to create a
**Developer ID Application** identity for the paid team. Verify its full label
or fingerprint with `security find-identity -v -p codesigning`. You can also
request a certificate in the [Apple Developer portal](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/).

For Apple Account authentication, set `APPLE_ID` to the account email and
`TEAM_ID` to the ten-character ID in Membership details. Pass both flags to
skip the API key file prompt. Enter an [app-specific password](https://support.apple.com/en-us/102654)
only at the secure password prompt.

```sh
xcrun notarytool store-credentials Leyline --apple-id "$APPLE_ID" --team-id "$TEAM_ID"
```

If using the fully interactive command instead, press Return at the API key
path prompt and enter the Team ID only when asked for the team.

Keep passwords, signing keys and the Keychain backup outside the repository.

Download [Sparkle 2.11.1](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.1)
as `Sparkle-2.11.1.tar.xz`. The packager checks its SHA-256 before extraction.
The Keychain account `org.leyline.updates` must match the public update key in
`packaging/release-policy.json`. Back up this signing key securely before
publication. Changing the pinned key requires a verified update migration.

For a local smoke test, use a fresh output directory. The preview has a separate
bundle identifier, no public update feed and no service installation.

```sh
/usr/bin/python3 scripts/release/package_release.py --preview \
  --sparkle-archive "$SDK_ARCHIVE" --output preview-output
```

Set `SDK_ARCHIVE` to the SDK archive path and `SIGNING_IDENTITY` to the
selected fingerprint. Run from a clean checkout on the signing Mac.

```sh
set -- --repository https://github.com/scshafe/leyline-wm --arch universal \
  --sparkle-archive "$SDK_ARCHIVE" --sign-identity "$SIGNING_IDENTITY" \
  --notary-profile Leyline
/usr/bin/python3 scripts/release/package_release.py "$@" --preflight
/usr/bin/python3 scripts/release/package_release.py "$@" --output release-output
(cd release-output && shasum -a 256 -c SHA256SUMS)
```

The packager scans source and the staged payload before adding the publisher
signature. It signs nested code first and requires separate Apple acceptance,
stapling, validation and Gatekeeper checks for Recovery, Leyline and the DMG.
The public contact in the unmodified upstream license is checked by file hash.
Inspect the mounted DMG, both installed signatures and the release report.
Test migration from the previous release, startup after login, clean exit during
a Sparkle replacement, relaunch, crash recovery and both privacy grants.

Publish the DMG, ZIP, source archive, recipes, signed `appcast.xml` and checksums
on the same GitHub release. The current stable release must always carry the
signed feed because clients use the latest-release URL. Verify each downloaded
asset before updating `Formula/leyline.rb` and `Casks/leyline-app.rb` in the
tap. The Cask and updater must use the exact same stapled DMG. Never publish
a preview, the local notary report or an unsigned feed.

## Local performance checks

```sh
ley resident trace --args-json '{"from_sequence":0}' | /usr/bin/python3 scripts/release/trace_summary.py
```

This reports nearest-rank percentiles by source and outcome, invalid timestamps
and dropped events. It measures controller completion. Report sample counts and
collect separate physical input and display evidence before asserting a visible
latency budget. An empty group provides no evidence about that interaction.
