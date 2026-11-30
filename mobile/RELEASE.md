# Releasing Lossless Studio (mobile)

Nothing is published yet. Publishing is the owner's decision; these are the steps.

## Android (Google Play)

Signing is set up on the Windows PC:

* Upload keystore: `C:\Users\Varlam\keys\lossless-studio\upload-keystore.jks`. Its passwords are in
  `key.properties` next to it. **Back both files up somewhere safe** (a password manager, an
  encrypted drive). They are not in git and must never be.
* `mobile/android/key.properties` (git-ignored) is a copy of that file; the Gradle build reads it.
  On another PC, copy it there and fix the `storeFile` path. Without it, release builds are signed
  with the debug key (fine for your own phone, refused by Google Play).

Build:

```
cd mobile
flutter test
flutter build appbundle --release     # build/app/outputs/bundle/release/app-release.aab
```

Raise `version:` in `pubspec.yaml` for every upload (`1.0.0+1` → name `1.0.0`, build number `1`;
Google Play needs a higher build number each time).

In the Play Console (developer account, $25 once):

1. Create the app; enrol in Play App Signing (the keystore above is the *upload* key).
2. Upload the `.aab` to **Internal testing** first and install it from there.
3. Store listing: texts in `store/listing.md`, icon `branding/icon_square.png` (512×512 export),
   phone screenshots (take them on a real phone), feature graphic 1024×500.
4. Privacy policy URL: `https://github.com/purmarili/lossless-studio/blob/main/mobile/PRIVACY.md`.
5. Data safety form: no data collected, no data shared.
6. Content rating questionnaire; target audience 13+.
7. New personal developer accounts must run a closed test (12 testers for 14 days) before
   production access. Check the current rule in the console.

A phone that has a debug-signed build installed must uninstall it before installing a
release-signed one (different signature), which deletes that phone's projects.

## iPhone (App Store)

Needs the Apple Developer Program ($99/year). The cloud build (`.github/workflows/mobile.yml`)
compiles an unsigned app today. For TestFlight it has to sign: add the distribution certificate
and provisioning profile as GitHub secrets and a `flutter build ipa` step. Not set up yet.
Test the app on a real iPhone before that; it has never run on one.

App Store Connect: same texts and privacy policy; privacy "nutrition label": no data collected.
