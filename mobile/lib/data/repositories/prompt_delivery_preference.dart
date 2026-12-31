import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// One choice for all machines and open chats, including sessions already open.
class PromptDeliveryPreference {
  static const _key = 'chat.steerOnSend';
  final SharedPreferences _prefs;
  final RxBool steer;

  PromptDeliveryPreference(this._prefs)
    : steer =
          (_prefs.getBool(_key) ??
                  _prefs.getBool('chat.interruptOnSend') ??
                  false)
              .obs;

  Future<void> select(bool value) async {
    if (steer.value == value) return;
    steer.value = value;
    await _prefs.setBool(_key, value);
  }
}
