import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Licences of the native libraries built into the app. Flutter lists the Dart packages by
/// itself; these are the ones it cannot see. Texts are in assets/licenses/.
void registerNativeLicenses() {
  LicenseRegistry.addLicense(() async* {
    Future<String> text(String name) => rootBundle.loadString('assets/licenses/$name');
    // RNNoise (speech noise reduction) is in both engines.
    yield LicenseEntryWithLineBreaks(['RNNoise'], await text('rnnoise.txt'));
    if (defaultTargetPlatform == TargetPlatform.android) {
      // whisper.cpp (auto captions) and Media3 (the video engine) are Android only; iPhone
      // uses Apple's own speech recognizer and AVFoundation.
      yield LicenseEntryWithLineBreaks(['whisper.cpp'], await text('whisper.cpp.txt'));
      yield LicenseEntryWithLineBreaks(['AndroidX Media3'], await text('apache-2.0.txt'));
    }
  });
}

/// "About" dialog with the standard "View licenses" button.
void showAbout(BuildContext context) {
  showAboutDialog(
    context: context,
    applicationName: 'Lossless Studio',
    applicationLegalese: 'Made by Jemali Vashakmadze\nMIT licence · github.com/purmarili/lossless-studio',
    children: const [
      Padding(
        padding: EdgeInsets.only(top: 16),
        child: Text(
          'Everything happens on this device. The app collects no data and needs no account.',
        ),
      ),
      Padding(
        padding: EdgeInsets.only(top: 12),
        child: SelectableText(
          'Privacy policy:\ngithub.com/purmarili/lossless-studio/blob/main/mobile/PRIVACY.md',
          style: TextStyle(fontSize: 13, color: Colors.white70),
        ),
      ),
    ],
  );
}
