import 'package:material_ui/material_ui.dart';

import 'ui/home_shell.dart';

void main() {
  runApp(const PocketNasApp());
}

/// Root Flutter application for AnyLAN.
class PocketNasApp extends StatelessWidget {
  const PocketNasApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AnyLAN',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF3B82F6),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const HomeShell(),
    );
  }
}
