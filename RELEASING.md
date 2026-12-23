# Releasing Ghostype

Pushing to `main` runs `.github/workflows/build-and-release.yml`. It generates the Xcode project,
builds the production scheme as a universal macOS app, runs the release checks, signs the Sparkle
archive, and publishes `Ghostype.zip` plus `appcast.xml` to the floating `stable` release.

The app's `SUFeedURL` and `SUPublicEDKey` in `GhostypeInfo.plist` must match the repository and
Sparkle key used by the release. The corresponding private key belongs only in the GitHub Actions
secret `SPARKLE_ED25519_PRIVATE_KEY`. Never commit or print the private key.

## Version format

`VERSION` contains the three-part app version, such as `2026.2.0`. Apple and Sparkle display this
value. The release workflow labels the downloadable release `v2026.2.0.0`, matching Ghostype's
four-part release-label convention. After publishing, it advances `VERSION` to the next patch.

## Release notes

`scripts/build_release_notes.py` writes the text of the GitHub release and of the app's update window
from what landed since the previous release. Say what changed for the user in the commit message, one
plain sentence per line start:

```text
Release-note: Pressing Tab twice quickly no longer joins two words together.
```

A pull request without such a line is listed by its title. One that does not change the app can have
`[skip ci]` in its title: merging it with a merge commit then publishes no release, and the next notes
leave it out unless it has a `Release-note:` line.

## Build and verification

The workflow runs XcodeGen, SwiftLint, the Python script checks, and the macOS XCTest suite before
building the universal Release app. `GhostypeInference` is included in this repository as a local
Swift package, so the build does not depend on a machine-specific checkout. Its original MIT notice
is retained in `Ghostype/Resources/ThirdPartyLicenses/`.

To publish manually, use **Actions → Build and Release → Run workflow** on `main`. The same signing
secret and plist public key checks still apply.

For local project setup and verification commands, see [CONTRIBUTING.md](CONTRIBUTING.md).
