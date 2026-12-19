// ignore_for_file: experimental_member_use

import 'package:flutter_soloud/flutter_soloud.dart';

/// The fade that switches a filter on or off without a click.
const Duration filterSwitchFade = Duration(milliseconds: 30);

/// Switches SoLoud filters on and off with a fade, so that they do not click.
///
/// While a filter fades out after `deactivate(fade:)`, flutter_soloud still
/// reports it as active, and only `activate` brings it back. A filter turned
/// off and on again within the fade would otherwise be removed at the end of
/// it. This remembers which filters are fading out.
abstract final class FilterFades {
  static final Map<Object, int> _fadingOut = {};
  static int _lastToken = 0;

  static Object _keyOf(FilterBase filter) => (
    filter.soundHash,
    filter.busId,
    filter.filterType,
    filter is CustomFilterSlot ? filter.slotIndex : -1,
  );

  /// Whether [filter] is active and not fading out.
  static bool isOn(FilterBase filter) =>
      filter.isActive && !_fadingOut.containsKey(_keyOf(filter));

  /// Activates [filter], fading it in over [fade], or fades it back in when it
  /// is fading out. Returns `false` when it was already on.
  ///
  /// Throws what `FilterBase.activate` throws.
  static bool activate(FilterBase filter, {Duration fade = filterSwitchFade}) {
    final wasFadingOut = _fadingOut.remove(_keyOf(filter)) != null;
    if (filter.isActive && !wasFadingOut) return false;
    filter.activate(fade: fade);
    return true;
  }

  /// Deactivates [filter], fading it out over [fade] first. The returned
  /// future completes when the filter has been removed, or when it has been
  /// activated again during the fade.
  ///
  /// Throws what `FilterBase.deactivate` throws.
  static Future<void> deactivate(
    FilterBase filter, {
    Duration fade = filterSwitchFade,
  }) {
    final key = _keyOf(filter);
    if (!filter.isActive || _fadingOut.containsKey(key)) {
      return Future<void>.value();
    }
    if (fade <= Duration.zero) return filter.deactivate();
    final token = ++_lastToken;
    _fadingOut[key] = token;
    return filter.deactivate(fade: fade).whenComplete(() {
      if (_fadingOut[key] == token) _fadingOut.remove(key);
    });
  }
}
