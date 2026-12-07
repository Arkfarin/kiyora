import 'dart:io';

import 'package:flutter/services.dart';

import 'music_data_preferences.dart';

/// Mobile-data consent is checked again at the point of a user-visible
/// lookup. A changed network is never interpreted as a durable opt-in.
class MusicNetworkPolicy {
  static const _host = MethodChannel('io.github.arkfarin.kiyora/host');

  static Future<bool> allowsExternalLookup(
    MusicDataPreferences settings, {
    bool explicitRequest = false,
  }) async {
    if (!settings.enabled && !explicitRequest) return false;
    if (!Platform.isAndroid) return true;
    try {
      return await _host.invokeMethod<bool>(
            'musicDataNetworkAllowed',
            settings.allowMobileData,
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}
