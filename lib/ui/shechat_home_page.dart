import 'dart:async';

import 'package:flutter/material.dart';

import '../app/shechat_controller.dart';
import 'liquid_glass/liquid_glass_dock.dart';
import 'screens/channels_tab.dart';
import 'screens/chat_screen.dart';
import 'screens/chats_tab.dart';
import 'screens/nearby_tab.dart';
import 'screens/welcome_screen.dart';
import 'screens/you_tab.dart';

class SheChatHomePage extends StatefulWidget {
  const SheChatHomePage({super.key, required this.controller});

  /// Material 3 expanded width breakpoint for adaptive Desktop/Tablet Split UI.
  static const double desktopSplitBreakpoint = 840.0;

  final SheChatController controller;

  @override
  State<SheChatHomePage> createState() => _SheChatHomePageState();
}

class _SheChatHomePageState extends State<SheChatHomePage>
    with WidgetsBindingObserver {
  double _dockMinimized = 0.0;
  double _lastScrollOffset = 0.0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final isResumed = state == AppLifecycleState.resumed;
    widget.controller.setAppForeground(isResumed);
    if (isResumed) {
      unawaited(widget.controller.refreshMeshOnResume());
    }
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.vertical) return false;
    final current = notification.metrics.pixels;
    final delta = current - _lastScrollOffset;
    _lastScrollOffset = current;
    if (current <= 12) {
      if (_dockMinimized != 0.0) {
        setState(() => _dockMinimized = 0.0);
      }
      return false;
    }
    if (delta > 3.0) {
      final next = (_dockMinimized + delta / 90.0).clamp(0.0, 1.0);
      if ((next - _dockMinimized).abs() > 0.02) {
        setState(() => _dockMinimized = next);
      }
    } else if (delta < -3.0) {
      final next = (_dockMinimized + delta / 70.0).clamp(0.0, 1.0);
      if ((next - _dockMinimized).abs() > 0.02) {
        setState(() => _dockMinimized = next);
      }
    }
    return false;
  }

  Widget _buildMasterPane(
    SheChatController c,
    double bottomInset,
    List<LiquidGlassDockTab> tabs,
  ) {
    return Stack(
      children: [
        NotificationListener<ScrollNotification>(
          onNotification: _onScrollNotification,
          child: IndexedStack(
            index: c.activeTabIndex,
            children: [
              NearbyTab(controller: c),
              ChatsTab(controller: c),
              ChannelsTab(controller: c),
              YouTab(controller: c),
            ],
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: (bottomInset > 0 ? bottomInset : 12) + 10,
          child: LiquidGlassDock(
            tabs: tabs,
            selectedIndex: c.activeTabIndex,
            glassStrength: c.glassTransparency,
            minimized: _dockMinimized,
            onChanged: (idx) {
              if (_dockMinimized != 0.0) {
                setState(() => _dockMinimized = 0.0);
              }
              c.setTab(idx);
            },
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;

    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        if (!c.initialized) {
          return const Scaffold(
            backgroundColor: Colors.white,
            body: Center(
              child: CircularProgressIndicator(color: Color(0xFF007AFF)),
            ),
          );
        }

        if (!c.onboardingComplete) {
          return WelcomeScreen(controller: c);
        }

        final bottomInset = MediaQuery.paddingOf(context).bottom;
        final tabs = <LiquidGlassDockTab>[
          const LiquidGlassDockTab(
            label: 'Nearby',
            icon: Icons.sensors_rounded,
          ),
          LiquidGlassDockTab(
            label: 'Chats',
            icon: Icons.chat_bubble_outline_rounded,
            badgeCount: c.chatUnreadTotal,
          ),
          LiquidGlassDockTab(
            label: 'Channels',
            icon: Icons.tag_rounded,
            badgeCount: c.channelUnreadTotal,
          ),
          const LiquidGlassDockTab(
            label: 'You',
            icon: Icons.person_outline_rounded,
          ),
        ];

        return LayoutBuilder(
          builder: (context, constraints) {
            final isDesktopSplit =
                constraints.maxWidth >= SheChatHomePage.desktopSplitBreakpoint;

            if (isDesktopSplit) {
              final sidebarWidth =
                  (constraints.maxWidth * 0.35).clamp(320.0, 410.0);
              final detailRoom = c.openChatRoomId ?? c.activeRoomId;
              return PopScope(
                canPop: c.activeTabIndex == 0,
                onPopInvokedWithResult: (didPop, _) {
                  if (!didPop && c.activeTabIndex != 0) {
                    c.setTab(0);
                  }
                },
                child: Scaffold(
                  backgroundColor: const Color(0xFFF2F2F7),
                  body: SafeArea(
                    bottom: false,
                    child: Row(
                      children: [
                        SizedBox(
                          width: sidebarWidth,
                          child: _buildMasterPane(c, bottomInset, tabs),
                        ),
                        const VerticalDivider(
                          width: 1,
                          thickness: 1,
                          color: Color(0x1F3C3C43),
                        ),
                        Expanded(
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 160),
                            switchInCurve: Curves.easeOutCubic,
                            child: ChatScreen(
                              key: ValueKey<String>(detailRoom),
                              controller: c,
                              roomId: detailRoom,
                              embeddedDesktop: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }

            final openRoom = c.openChatRoomId;
            if (openRoom != null) {
              return PopScope(
                canPop: false,
                onPopInvokedWithResult: (didPop, _) {
                  if (!didPop) c.closeChat();
                },
                child: ChatScreen(controller: c, roomId: openRoom),
              );
            }

            return PopScope(
              canPop: c.activeTabIndex == 0,
              onPopInvokedWithResult: (didPop, _) {
                if (!didPop && c.activeTabIndex != 0) {
                  c.setTab(0);
                }
              },
              child: Scaffold(
                backgroundColor: const Color(0xFFF2F2F7),
                body: SafeArea(
                  bottom: false,
                  child: _buildMasterPane(c, bottomInset, tabs),
                ),
              ),
            );
          },
        );
      },
    );
  }
}
