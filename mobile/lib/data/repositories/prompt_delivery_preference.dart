import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// One choice for all machines and open chats, including sessions already open.
class PromptDeliveryPreference {
  static const _key = 'chat.interruptOnSend';
  final SharedPreferences _prefs;
  final RxBool interrupt;

  PromptDeliveryPreference(this._prefs)
    : interrupt = (_prefs.getBool(_key) ?? false).obs;

  Future<void> select(bool value) async {
    if (interrupt.value == value) return;
    interrupt.value = value;
    await _prefs.setBool(_key, value);
  }
}
