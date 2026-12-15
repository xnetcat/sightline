# Releasing Sightline

The version lives in `VERSION` (MAJOR.MINOR.PATCH). `scripts/build-app.sh` writes it into the app's
`CFBundleShortVersionString`; `CFBundleVersion` is `SIGHTLINE_BUILD_NUMBER` if set, else the git commit count.
Releases are arm64 only and need macOS 14.

| Script | What it does |
|---|---|
| `scripts/build-app.sh` (`make app`) | Builds `dist/Sightline.app`. Ad hoc signed unless `SIGHTLINE_SIGN_IDENTITY` is set. |
| `scripts/package.sh` (`make dmg`) | `dist/Sightline-<version>-arm64.dmg` (app + Applications link), signed when an identity is set, plus `<dmg>.sha256`. |
| `scripts/notarize.sh <app or dmg>` (`make notarize` = the DMG) | Submits to Apple, prints the notary log on failure, staples, checks with `spctl`, refreshes the `.sha256`. |
| `make release` | All of the above in order: signed app → notarize + staple app → DMG → notarize + staple DMG. |

## Signing

`SIGHTLINE_SIGN_IDENTITY=auto` picks the first valid "Developer ID Application" identity in your keychain; you can
also pass its SHA-1 (`security find-identity -v -p codesigning`). The scripts only ever print the SHA-1, because the
identity's name contains the account holder's name; do not paste it into committed files or CI logs.

Developer ID builds sign the bundled `libonnxruntime.1.dylib` first, then the app, both with
`--options runtime --timestamp` (no `--deep`), and the app with `Resources/Sightline.entitlements`:

| Resource the code uses | Entitlement under the hardened runtime |
|---|---|
| Camera (`AVCaptureDevice`) | `com.apple.security.device.camera` (the only one) |
| AirPods head motion (`CMHeadphoneMotionManager`) | none; TCC prompt from `NSMotionUsageDescription` |
| Cursor warping / `CGEventSource`, `NSEvent` global monitors, Carbon hot keys | none; TCC (Accessibility/Input Monitoring) if macOS asks |
| Local WebSocket listener (`NWListener`) | none; `network.server` only applies to sandboxed apps |
| Lid angle sensor (IOHID) | none |
| ONNX Runtime, CPU execution provider | none: no JIT and no unsigned executable memory, so no `cs.allow-jit` / `cs.allow-unsigned-executable-memory`; the dylib is re-signed with our Team ID, so library validation passes without `cs.disable-library-validation` |

## Local signed and notarized release

One-time: store notarization credentials in the keychain as the profile `sightline-notary` (preferred: an App Store
Connect API key with the Developer role, from App Store Connect > Users and Access > Integrations > Team Keys):

```sh
xcrun notarytool store-credentials sightline-notary \
  --key ~/path/to/AuthKey_<KEY_ID>.p8 --key-id <KEY_ID> --issuer <ISSUER_ID>
# or with an Apple ID and an app-specific password (appleid.apple.com > Sign-In and Security):
xcrun notarytool store-credentials sightline-notary --apple-id <you@example.com> --team-id <TEAM_ID>
```

Then:

```sh
make deps
make test
make release            # SIGHTLINE_SIGN_IDENTITY defaults to auto here
```

`make release` ends with `spctl` accepting both the app and the DMG (`source=Notarized Developer ID`) and with a fresh
`dist/Sightline-<version>-arm64.dmg.sha256`.

To publish that image as the GitHub release, commit and push first, run `make release` from that commit, then:

```sh
make publish            # scripts/publish-release.sh
```

It refuses to run unless the tree is clean, `HEAD` is `origin/main`, the image is newer than the commit, the checksum
matches and Gatekeeper reports the image as notarized. It creates the tag `v<version>` at `HEAD` and the release with
the DMG and its checksum. The tag also starts the release workflow, which builds and tests the tag; because the
release already exists, the workflow leaves its files alone unless it produced a notarized build itself (that needs
the signing secrets below). This route keeps the Developer ID key on your Mac.

`scripts/notarize.sh` picks credentials in this order and fails before uploading anything if none work:
1. keychain profile `NOTARY_PROFILE` (default `sightline-notary`; if you set `NOTARY_PROFILE` it must exist),
2. API key: `NOTARY_KEY_ID`, `NOTARY_KEY_PATH` (or `NOTARY_KEY_P8_BASE64`), `NOTARY_ISSUER_ID` (team keys),
3. Apple ID: `NOTARY_APPLE_ID`, `NOTARY_PASSWORD` (app-specific), `NOTARY_TEAM_ID`.

## Cutting a release

1. Bump `VERSION`, commit, and push to `main`; wait for CI to pass.
2. Either publish from your Mac (`make release && make publish`, above), or let the workflow do everything: tag and
   push with `git tag -a v$(cat VERSION) -m "Sightline $(cat VERSION)" && git push origin v$(cat VERSION)`.
3. `.github/workflows/release.yml` checks that the tag equals `v` + `VERSION`, builds, runs the tests, and signs and
   notarizes if the secrets below exist. If no release exists for the tag it creates one with the DMG and its
   `.sha256`; without the signing secrets that release's title and notes say "not notarized" with opening
   instructions. If a release already exists it only replaces the files when its own build is notarized.

## GitHub secrets read by the release workflow

All are optional. Settings > Secrets and variables > Actions > New repository secret (or `gh secret set NAME`).

| Secret | How to produce it |
|---|---|
| `DEVELOPER_ID_P12_BASE64` | Keychain Access > My Certificates > "Developer ID Application: …" > Export as .p12 (certificate + private key), then `base64 -i DeveloperID.p12 \| gh secret set DEVELOPER_ID_P12_BASE64`. Delete the .p12 afterwards. |
| `DEVELOPER_ID_P12_PASSWORD` | The password you chose for the .p12 export. |
| `NOTARY_KEY_P8_BASE64` | App Store Connect API key (Developer role): `base64 -i AuthKey_<KEY_ID>.p8 \| gh secret set NOTARY_KEY_P8_BASE64`. |
| `NOTARY_KEY_ID` | The key's ID (10 characters). |
| `NOTARY_ISSUER_ID` | The issuer UUID shown above the team keys list (not needed for individual keys). |
| `NOTARY_APPLE_ID`, `NOTARY_PASSWORD`, `NOTARY_TEAM_ID` | Alternative to the API key: Apple ID e-mail, an app-specific password, and the 10-character Team ID. |

The workflow imports the certificate into a temporary keychain with a random password, signs with it, and deletes
the keychain and the decoded files at the end of the job even on failure. Secrets are only passed to the steps that
need them, and the scripts never print them or the identity name. Only the publishing job has `contents: write`.

**Security note:** putting the Developer ID private key into CI secrets is optional. Anyone who can change the
workflow on a branch that runs with those secrets can sign arbitrary code as you. The alternative is to keep the key
on your Mac: run `make release` locally and upload the notarized DMG with `gh release create` (or attach it to the
release the workflow created). With no signing secrets the workflow still builds and tests every tag.

## CI

`.github/workflows/ci.yml` runs on every push to `main` and every pull request on the `xcode-27` (Apple silicon)
runner with Xcode 27.2: release build, the full test suite, the ad hoc app, and `Sightline --render` as a UI smoke
test (fails if no PNG is produced); the renders and the zipped app are uploaded as artifacts. The engine replay tests
need MPIIFaceGaze p01, which cannot be committed (CC BY-NC-SA research data); CI fetches the 200-image subset per
participant (about 110 MB) with `scripts/ci/fetch-bench-data.sh` and keeps it in the Actions cache. If that fetch
fails, the tests still pass but `scripts/ci/report-tests.sh` adds a warning annotation and a job-summary section
naming every replay test that did not run.

Lint the workflows with `actionlint -config-file .github/actionlint.yaml .github/workflows/*.yml`.
