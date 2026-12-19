import 'dart:async';
import 'dart:io';

import 'package:burrow_engine/burrow_engine.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'connection/connection_controller.dart';
import 'desktop/shell.dart';
import 'platform/dpapi.dart';
import 'platform/inbox.dart';
import 'profiles/profile_store.dart';
import 'services.dart';
import 'settings.dart';
import 'ui/dialogs.dart';
import 'ui/home_page.dart';
import 'ui/theme.dart';
import 'update/updater.dart';
import 'version.dart';

/// `--dart-define=BURROW_FAKE_ENGINE=true` runs the UI without a tunnel.
const _fakeEngine = bool.fromEnvironment('BURROW_FAKE_ENGINE');

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  final env = Platform.environment;
  final roaming = Directory(
    p.join(env['APPDATA'] ?? Directory.systemTemp.path, 'Burrow'),
  );
  final local = Directory(
    p.join(env['LOCALAPPDATA'] ?? Directory.systemTemp.path, 'Burrow'),
  );

  final settings = Settings(roaming);
  final store = ProfileStore(
    roaming,
    codec: Platform.isWindows ? const DpapiCodec() : const PlainCodec(),
  );
  await (settings.load(), store.load()).wait;

  final VpnEngine engine = _fakeEngine || !Platform.isWindows
      ? FakeVpnEngine()
      : WindowsVpnEngine();
  final connection = ConnectionController(engine, store, settings);
  await connection.init();

  // Files opened while Burrow was already running (see windows/runner).
  final incoming = StreamController<String>.broadcast();
  final inbox = Inbox(Directory(p.join(local.path, 'inbox')));
  inbox.paths.listen((path) {
    showWindow();
    incoming.add(path);
  });
  unawaited(inbox.start());

  final updater = Updater(
    current: AppVersion.tryParse(appVersion, appBuild),
    downloadDir: Directory(p.join(local.path, 'updates')),
    // Disconnect cleanly first; the installer stops OpenVPN anyway.
    beforeInstall: connection.disconnect,
  )..start();

  await initWindow(settings);

  final navigatorKey = GlobalKey<NavigatorState>();
  connection.prompter = DialogPrompter(navigatorKey);

  runApp(
    Services(
      engine: engine,
      store: store,
      settings: settings,
      connection: connection,
      updater: updater,
      child: DesktopShell(
        child: BurrowApp(
          navigatorKey: navigatorKey,
          incoming: incoming.stream,
          initialFiles: [
            for (final a in args)
              if (!a.startsWith('-')) a,
          ],
        ),
      ),
    ),
  );
}

class BurrowApp extends StatefulWidget {
  const BurrowApp({
    super.key,
    required this.navigatorKey,
    required this.incoming,
    this.initialFiles = const [],
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final Stream<String> incoming;
  final List<String> initialFiles;

  @override
  State<BurrowApp> createState() => _BurrowAppState();
}

class _BurrowAppState extends State<BurrowApp> {
  final _paths = StreamController<String>.broadcast();
  StreamSubscription<String>? _sub;

  @override
  void initState() {
    super.initState();
    // Files from the command line ("Open with Burrow" on first launch) go
    // through the same import flow as forwarded ones, once the UI is up.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.initialFiles.forEach(_paths.add);
      _sub = widget.incoming.listen(_paths.add);
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _paths.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Burrow',
    debugShowCheckedModeBanner: false,
    navigatorKey: widget.navigatorKey,
    theme: buildTheme(Brightness.light),
    home: HomePage(incomingPaths: _paths.stream),
  );
}
