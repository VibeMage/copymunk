# Maintaining Copymunk

Notes for the maintainer: day-to-day local installs, release packaging and the icon pipeline. For building from source, see the [README](../README.md#building-from-source).

## Running the latest build day to day

```bash
./scripts/install-local.sh   # build Release → replace /Applications/Copymunk.app → relaunch
```

It installs the direct-distribution flavor (not sandboxed), which reads your everyday history in
`~/Library/Application Support/Copyo/`, signed with your Apple Development certificate so iCloud sync works
(requires your team account in Xcode). The previous version is kept in `build.noindex/install/previous/`.
If `/Applications` holds the App Store version, the script stops first; delete that copy and run it again.
It only quits the `/Applications` copy of Copymunk and leaves other instances such as Debug builds running,
just listing them (they compete with the new install for ⇧⌘V).
Only the `/Applications` copy stays registered: builds live under `build.noindex/` (skipped by Spotlight)
and are unregistered from LaunchServices after installing, so “Open With” doesn’t fill up with dev builds.
Test App Store builds through TestFlight.

## Packaging for distribution

```bash
EXPORT_PROFILE="Copymunk Developer ID" NOTARIZE=1 ./scripts/build-release.sh
# archive → export with this Mac's Developer ID certificate and provisioning profile
# → Apple notarization → staple → produces dist/Copymunk-<version>.dmg + .zip
```

Sign-in and notarization both use the App Store Connect API key (shared with `scripts/asc.rb`, kept in `~/.appstoreconnect/`, never in the repository),
so you don't need an Apple ID signed in to Xcode or an app-specific password; the comments at the top of the script cover the options and the profile.
When uploading the versioned DMG and ZIP to Releases, also add `SHA256SUMS.txt` and a copy of the DMG named `Copymunk.dmg`. The script makes neither of them.
The copy matters because the website's download button always points at `releases/latest/download/Copymunk.dmg`.

- The script needs a Developer ID certificate and the matching provisioning profile (including the iCloud container and the push capability).
  **Without a developer certificate** (when building from source yourself, say): just build with `CODE_SIGNING_ALLOWED=NO` as described
  in the README. The result is only good for your own machine; on any other machine macOS says the app "is damaged and can't be opened"
  (Gatekeeper's boilerplate for apps with no developer identity), which one run of `xattr -cr /Applications/Copymunk.app` clears.
- The Developer ID certificate expires on 2027-02-01. Only the Account Holder can create a new one (choose the G2 intermediate),
  and the provisioning profile has to be rebuilt for it. Copies of the app that are already installed keep working.
- In a corporate environment with MDM (Jamf and friends), you can distribute it through an allowlist instead.

### Continuous integration (GitHub Actions)

Every pull request and every push to main (except documentation-only changes) runs `.github/workflows/ci.yml`: unsigned builds
of macOS Debug, macOS Release-AppStore, the iOS app for the simulator and the unreleased `CopyoKeyboard` extension, plus the `CopyoCore` unit tests.
It needs no certificates, so pull requests from forks go green too.

Official builds are not made there: the Developer ID private key stays off GitHub, so they are signed and notarized on the maintainer's Mac
with `build-release.sh` above and uploaded to Releases by hand. Pushing a tag doesn't start a build. `.github/workflows/release.yml` is kept
for manual rehearsals (Run workflow on the Actions page). The reasons, how the rehearsals work and what to change before
moving signing back to CI are in [`ci.md`](ci.md) (in Chinese).

## Icon

The icon's source lives in `art/app-icon-exploration/2026-10-15-copymunk-final/`, with the spec in
`copymunk-icon-spec.md` there. The 10 macOS sizes (16 and 32 are hand-tuned optical drafts), the iOS
light / dark / tinted variants and the two menu bar templates are all rendered straight from their own
SVGs by one script, then synced into the asset catalogs:

```bash
python3 art/app-icon-exploration/2026-10-15-copymunk-final/render.py   # re-render from the SVGs in sources/
./scripts/make-icon.sh            # copy the 15 PNGs into the three asset catalogs
./scripts/make-icon.sh --check    # only compare the asset catalogs with the source
```

`render.py` needs Pillow and resvg-py (`python3 -m pip install --user Pillow resvg-py`);
`make-icon.sh` only copies and never rescales, so small sizes and iOS variants are never blurred by downscaling.

Then rebuild to pick it up.

## README images

The screenshots in `docs/assets/readme/` are WebP copies of the store screenshots in `art/store/` (Mac, 1280 px wide)
and `art/store-ios/` (iPhone, 600 px wide), in English and Chinese. `art/store/social-preview-*.png` (1280 × 640)
is the image for GitHub's social preview, uploaded by hand under Settings → General → Social preview.
Regenerate all of them after the store screenshots change:

```bash
python3 scripts/make-readme-images.py   # needs Pillow
```

The README's hero image is `docs/assets/mac-panel-*.webp`, shared with the website and made by `scripts/make-site-shots.py`.
