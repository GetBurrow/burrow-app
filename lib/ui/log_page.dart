import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../services.dart';
import 'theme.dart';

class LogPage extends StatefulWidget {
  const LogPage({super.key});

  @override
  State<LogPage> createState() => _LogPageState();
}

class _LogPageState extends State<LogPage> {
  List<String> _lines = const [];
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _refresh();
    _tick = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  Future<void> _refresh() async {
    final lines = await Services.of(context).engine.recentLogs();
    if (mounted) setState(() => _lines = lines);
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Log File'),
      actions: [
        IconButton(
          tooltip: 'Copy log',
          icon: const Icon(Icons.copy_all_outlined),
          onPressed: () {
            Clipboard.setData(ClipboardData(text: _lines.join('\n')));
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Log copied to the clipboard.')),
            );
          },
        ),
      ],
    ),
    body: _lines.isEmpty
        ? const Center(
            child: Text(
              'Nothing logged yet.',
              style: TextStyle(color: BurrowColors.muted),
            ),
          )
        : Container(
            color: Colors.white,
            child: ListView.builder(
              reverse: true,
              padding: const EdgeInsets.all(14),
              itemCount: _lines.length,
              itemBuilder: (_, i) => SelectableText(
                _lines[_lines.length - 1 - i],
                style: const TextStyle(
                  fontFamily: 'Consolas',
                  fontSize: 12,
                  height: 1.4,
                ),
              ),
            ),
          ),
  );
}
