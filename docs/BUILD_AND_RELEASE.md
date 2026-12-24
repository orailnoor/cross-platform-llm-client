# Cross-platform builds and releases

Use the **flint-app-all-platforms** GitHub Actions workflow for regular testing.
It runs on pushes to `main` and `nova/**`, pull requests to `main`, and manual
dispatch. Download each platform's artifact from the workflow run.

- Android APK and AAB are **debug-signed test builds only**; they are not suitable
  for store uploads or updating a release-signed installation.
- iOS IPA is unsigned and must be re-signed before installation.
- macOS app is not notarized. Windows is an executable bundle.
- Linux includes the Vulkan backend and uses a portable Haswell+ (AVX2/FMA/F16C)
  CPU baseline, rather than baking in the hosted runner's CPU. Local Linux
  builds still optimize for the current machine by default.

The build uses the repository's pinned native sources. Stable Diffusion's
native Git submodule is required on Android and iOS, not for the desktop jobs.
The workflow also runs Flutter analysis and unit tests independently of the
five platform builds, and fails if an expected artifact is missing.

## Publishing a version

The **Build and publish release** workflow publishes version tags using
`v` + valid [SemVer](https://semver.org/) (for example `v1.0.19` or
`v1.0.19-beta.1`). A tag push triggers it, or it can be dispatched manually
with an *existing tag* as the input. All platforms are built from the same
resolved commit; the tag is checked again before publication.

### Stable release (for example `v1.0.19`)

Before creating a stable release, configure these repository GitHub Actions secrets
in **Settings → Secrets and variables → Actions**:

| Secret | Value |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | Base64-encoded contents of your existing release keystore |
| `ANDROID_KEYSTORE_PASSWORD` | Keystore password |
| `ANDROID_KEY_ALIAS` | Existing signing key alias |
| `ANDROID_KEY_PASSWORD` | Existing signing key password |

Use the same signing key as existing release installations; never commit the
key or passwords. Keep a safe backup of that key. The release workflow fails
with an actionable message if any signing secret is missing, rather than
publishing an APK using a temporary debug key. Android packages are checked
for signatures before upload, and a debug certificate is rejected in stable
mode. Stable Android assets retain their names `app-release.apk` and
`app-release.aab`. For local builds, continue to use
`android/key.properties` as described in the README.

### Test prerelease (for example `v1.0.19-beta.1`)

Only a valid SemVer prerelease identifier (the hyphen-delimited part) enables
the explicit debug signing path. Build metadata alone, e.g. `v1.0.19+build.1`,
is still a stable tag and requires the persistent signing key. Invalid tags
fail before checkout.

The prerelease builds a **debug APK** and a release-variant AAB signed with
the temporary Android debug key. The Android assets are named
`app-debug-signed-test.apk` and `app-debug-signed-test.aab`; no production
signing secrets are read for them. The workflow verifies both debug signatures
and publishes with GitHub's prerelease flag and a test-only warning. The
prerelease does not replace the latest stable release.

**Install only on an isolated test device or test profile.** A debug-signed
package cannot upgrade any installed package signed with a different key,
including a previous beta signed on another runner. Back up your chats/models
before intentionally uninstalling an existing installation; a fresh installation
does not preserve its app-private data. Do not upload debug packages to Play.

A successful stable release or test prerelease requires Android APK/AAB, iOS IPA, Linux tarball/AppImage,
Windows ZIP and macOS ZIP. The release job verifies all expected files before
publishing. It does not publish to any app store and does not sign iOS or
notarize macOS. Run the normal CI workflow first if you only need test builds.
