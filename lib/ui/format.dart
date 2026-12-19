import 'package:burrow_engine/burrow_engine.dart';
import 'package:material_ui/material_ui.dart';

import 'theme.dart';

String formatBytes(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var v = bytes.toDouble();
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return i == 0
      ? '$bytes B'
      : '${v.toStringAsFixed(v >= 100 ? 0 : 1)} ${units[i]}';
}

String formatDuration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

String stateLabel(VpnState s) => switch (s) {
  VpnState.disconnected => 'Disconnected',
  VpnState.connecting => 'Connecting…',
  VpnState.connected => 'Connected',
  VpnState.reconnecting => 'Reconnecting…',
  VpnState.disconnecting => 'Disconnecting…',
  VpnState.error => 'Connection failed',
};

Color stateColor(VpnState s, ColorScheme scheme) => switch (s) {
  VpnState.connected => BurrowColors.moss,
  VpnState.connecting ||
  VpnState.reconnecting ||
  VpnState.disconnecting => BurrowColors.amber,
  VpnState.error => scheme.error,
  VpnState.disconnected => scheme.outline,
};
