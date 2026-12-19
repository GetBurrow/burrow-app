import 'package:burrow_engine/burrow_engine.dart';
import 'package:material_ui/material_ui.dart';

import 'connection/connection_controller.dart';
import 'profiles/profile_store.dart';
import 'settings.dart';
import 'update/updater.dart';

/// App-wide objects, created in main() and found with [Services.of].
class Services extends InheritedWidget {
  const Services({
    super.key,
    required this.engine,
    required this.store,
    required this.settings,
    required this.connection,
    required this.updater,
    required super.child,
  });

  final VpnEngine engine;
  final ProfileStore store;
  final Settings settings;
  final ConnectionController connection;
  final Updater updater;

  static Services of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<Services>()!;

  @override
  bool updateShouldNotify(Services oldWidget) => false;
}
