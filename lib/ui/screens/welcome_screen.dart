import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/shechat_controller.dart';
import '../liquid_glass/liquid_glass_surface.dart';

class WelcomeScreen extends StatefulWidget {
  const WelcomeScreen({super.key, required this.controller});

  final SheChatController controller;

  @override
  State<WelcomeScreen> createState() => _WelcomeScreenState();
}

class _WelcomeScreenState extends State<WelcomeScreen> {
  late final TextEditingController _nickController;

  @override
  void initState() {
    super.initState();
    _nickController = TextEditingController();
  }

  @override
  void dispose() {
    _nickController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact = constraints.maxHeight < 680;
            final topPad = compact ? 16.0 : 48.0;
            final botPad = compact ? 16.0 : 28.0;
            final logoSize = compact ? 72.0 : 96.0;
            final titleGap = compact ? 14.0 : 28.0;
            final listTopGap = compact ? 18.0 : 40.0;
            final rowGap = compact ? 12.0 : 24.0;
            final footerGap = compact ? 14.0 : 28.0;

            return SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(30, topPad, 30, botPad),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: (constraints.maxHeight - topPad - botPad)
                      .clamp(0.0, double.infinity),
                ),
                child: IntrinsicHeight(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: logoSize,
                          height: logoSize,
                          decoration: BoxDecoration(
                            color: const Color(0xFF0F0D12),
                            borderRadius: BorderRadius.circular(compact ? 20 : 24),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.18),
                              width: 0.75,
                            ),
                            boxShadow: const <BoxShadow>[
                              BoxShadow(
                                color: Color(0x3D0F0D12),
                                blurRadius: 20,
                                offset: Offset(0, 8),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(compact ? 19.5 : 23.5),
                            child: Image.asset(
                              'assets/images/shechat_logo.png',
                              fit: BoxFit.cover,
                            ),
                          ),
                        ),
                      ),
                      SizedBox(height: titleGap),
                      Text(
                        'Welcome to\nSheChat',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: compact ? 28 : 34,
                          height: 1.12,
                          fontWeight: FontWeight.w700,
                          color: Colors.black,
                          letterSpacing: 0.1,
                        ),
                      ),
                      SizedBox(height: listTopGap),
                      const _FeatureRow(
                        icon: Icons.wifi_tethering_rounded,
                        title: 'Works without internet',
                        subtitle: 'Messages hop between nearby phones over Bluetooth.',
                      ),
                      SizedBox(height: rowGap),
                      const _FeatureRow(
                        icon: Icons.lock_outline_rounded,
                        title: 'Private by design',
                        subtitle: 'End-to-end encrypted. Nothing is stored on a server.',
                      ),
                      SizedBox(height: rowGap),
                      const _FeatureRow(
                        icon: Icons.person_outline_rounded,
                        title: 'No account needed',
                        subtitle: 'No email or phone number. Just choose a nickname.',
                      ),
                      const Spacer(),
                      SizedBox(height: footerGap),
                    Container(
                      height: 50,
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      decoration: BoxDecoration(
                        color: const Color(0x1F767680),
                        borderRadius: BorderRadius.circular(25),
                      ),
                      child: Center(
                        child: TextField(
                          controller: _nickController,
                          textInputAction: TextInputAction.done,
                          style: const TextStyle(
                            fontSize: 17,
                            color: Colors.black,
                            letterSpacing: -0.37,
                          ),
                          decoration: const InputDecoration(
                            isDense: true,
                            border: InputBorder.none,
                            hintText: 'Nickname',
                            hintStyle: TextStyle(
                              fontSize: 17,
                              color: Color(0x993C3C43),
                            ),
                          ),
                          onSubmitted: (_) => unawaited(
                            widget.controller.completeOnboarding(_nickController.text),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    LiquidGlassProminentButton(
                      label: 'Continue',
                      onTap: () => unawaited(
                        widget.controller.completeOnboarding(_nickController.text),
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text(
                      'Your nickname is only visible to people near you.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.35,
                        color: Color(0xBF3C3C43),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            );
          },
        ),
      ),
    );
  }
}

class _FeatureRow extends StatelessWidget {
  const _FeatureRow({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final IconData icon;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 32, color: const Color(0xFF007AFF)),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  height: 1.25,
                  color: Colors.black,
                  letterSpacing: -0.37,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: const TextStyle(
                  fontSize: 15,
                  height: 1.35,
                  color: Color(0xBF3C3C43),
                  letterSpacing: -0.24,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
