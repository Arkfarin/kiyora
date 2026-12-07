import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

bool _registered = false;

/// Include the bundled font's OFL in the application's license page.
void registerObsidianFontLicense() {
  if (_registered) return;
  _registered = true;
  LicenseRegistry.addLicense(() async* {
    final text = await rootBundle.loadString(
      'packages/kiyora_ui/fonts/OFL.txt',
    );
    yield LicenseEntryWithLineBreaks(['Noto Sans'], text);
  });
}
