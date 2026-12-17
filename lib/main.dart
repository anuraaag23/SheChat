import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app/shechat_controller.dart';
import 'ui/shechat_home_page.dart';
import 'ui/liquid_glass/liquid_glass_surface.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
      statusBarBrightness: Brightness.light,
      systemNavigationBarColor: Color(0xFFF2F2F7),
      systemNavigationBarIconBrightness: Brightness.dark,
    ),
  );
  unawaited(LiquidGlassShaderHost.ensureLoaded());
  final controller = SheChatController();
  unawaited(controller.initialize());
  runApp(SheChatApp(controller: controller));
}

class SheChatApp extends StatelessWidget {
  const SheChatApp({super.key, required this.controller});

  final SheChatController controller;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SheChat',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.light,
        scaffoldBackgroundColor: const Color(0xFFF2F2F7),
        colorScheme: const ColorScheme.light(
          primary: Color(0xFF007AFF),
          secondary: Color(0xFF34C759),
          surface: Colors.white,
        ),
        useMaterial3: true,
      ),
      home: SheChatHomePage(controller: controller),
    );
  }
}
