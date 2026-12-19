/// Window and notification-area icon. Closing the window hides it (when
/// "Keep running in the notification area" is on) so a tunnel can stay up;
/// Quit in the tray menu disconnects and exits.
library;

import 'package:burrow_engine/burrow_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tray_manager/tray_manager.dart' as tray;
import 'package:window_manager/window_manager.dart' as wm;

import '../services.dart';
import '../settings.dart';

wm.Window? _window;
bool _quitting = false;

Future<void> initWindow(Settings settings) async {
  final window = _window = wm.WindowManager.instance.getCurrent();
  if (window == null) return;
  window
    ..title = 'Burrow'
    ..minimumSize = const Size(400, 560).toNative()
    ..setSize(const Size(460, 760).toNative(), false)
    ..center()
    ..show();
  window.addListener((event) {
    if (event is wm.WindowCloseRequestedEvent &&
        !_quitting &&
        settings.closeToTray) {
      event.request.cancel();
      window.hide();
    }
  });
}

void showWindow() => _window
  ?..show()
  ..focus();

class DesktopShell extends StatefulWidget {
  const DesktopShell({super.key, required this.child});
  final Widget child;

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell> {
  tray.TrayIcon? _icon;
  tray.MenuItem? _status;
  tray.MenuItem? _toggle;
  String? _shown;
  Services? _services;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_services == null) {
      _services = Services.of(context);
      _createTray();
      _services!.connection.addListener(_update);
      _services!.store.addListener(_update);
    }
  }

  @override
  void dispose() {
    _services?.connection.removeListener(_update);
    _services?.store.removeListener(_update);
    _icon?.dispose();
    super.dispose();
  }

  void _createTray() {
    try {
      final icon = _icon = tray.TrayIcon.create();
      final menu = tray.Menu.create();
      if (icon == null || menu == null) return;

      tray.MenuItem? item(String label, void Function()? onClick) {
        final i = tray.MenuItem.createWithLabelAndType(
          label,
          tray.MenuItemType.normal,
        );
        if (i != null && onClick != null) {
          i.addListener((e) {
            if (e is tray.MenuItemClickedEvent) onClick();
          });
        }
        menu.addItem(i);
        return i;
      }

      _status = item('Disconnected', null)?..isEnabled = false;
      menu.addSeparator();
      _toggle = item('Connect', _onToggle);
      item('Open Burrow', showWindow);
      menu.addSeparator();
      item('Quit Burrow', _quit);

      icon
        ..setContextMenu(menu)
        ..setContextMenuTrigger(tray.ContextMenuTrigger.rightClicked)
        ..addListener((e) {
          if (e is tray.TrayIconClickedEvent) showWindow();
        })
        ..setVisible(true);
      _update();
    } catch (_) {
      _icon = null;
    }
  }

  void _update() {
    final s = _services;
    final icon = _icon;
    if (s == null || icon == null) return;
    final c = s.connection;
    final state = c.state;
    final on = state == VpnState.connected;
    final busy =
        c.busy ||
        state == VpnState.connecting ||
        state == VpnState.reconnecting;
    final active = c.activeProfile;
    final last =
        s.store.byId(s.settings.lastProfileId) ?? s.store.profiles.firstOrNull;
    final key = '$state|$busy|${active?.name}|${last?.name}';
    if (key == _shown) return;
    _shown = key;
    icon
      ..icon = tray.ImageAsset.fromAsset(
        'assets/tray/${on ? 'tray_on' : 'tray_off'}.ico',
      )
      ..setTooltip(
        on
            ? 'Burrow: connected to ${active?.name ?? 'VPN'}'
            : 'Burrow: not connected',
      );
    _status?.label = switch (state) {
      VpnState.connected => 'Connected: ${active?.name ?? ''}',
      VpnState.connecting ||
      VpnState.reconnecting => 'Connecting: ${active?.name ?? ''}',
      VpnState.disconnecting => 'Disconnecting…',
      _ => 'Disconnected',
    };
    _toggle
      ?..label = on || busy
          ? 'Disconnect'
          : (last == null ? 'Connect' : 'Connect to ${last.name}')
      ..isEnabled = on || busy || last != null;
  }

  void _onToggle() {
    final s = _services;
    if (s == null) return;
    final c = s.connection;
    if (c.isUp || c.busy) {
      c.disconnect();
      return;
    }
    final last =
        s.store.byId(s.settings.lastProfileId) ?? s.store.profiles.firstOrNull;
    if (last == null) return showWindow();
    // Prompts (password, OTP) need the window.
    if (last.needsCredentials || last.keyEncrypted) showWindow();
    c.connect(last);
  }

  Future<void> _quit() async {
    // A tunnel left up with no UI to stop it would surprise people.
    await _services?.connection.disconnect();
    _quitting = true;
    _icon?.dispose();
    _window?.close();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
