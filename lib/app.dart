import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:window_manager/window_manager.dart';

import 'models/models.dart' show AppSettings;
import 'services/desktop_single_instance.dart';
import 'services/desktop_tray.dart';
import 'services/platform_adapter.dart';
import 'state/app_controller.dart';
import 'theme/cx_theme.dart';
import 'ui/shells/desktop_shell.dart';
import 'ui/shells/mobile_shell.dart';
import 'ui/shells/web_shell.dart';
import 'ui/app_scope.dart';
import 'ui/widgets/app_logo.dart';
import 'ui/widgets/command_palette.dart';
import 'ui/widgets/common.dart';

bool get isDesktopNative =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.linux ||
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows);

Future<void> showDesktopWindow() async {
  try {
    if (await windowManager.isMinimized()) await windowManager.restore();
    await windowManager.show();
    await windowManager.focus();
  } catch (_) {}
}

class CxApp extends StatefulWidget {
  const CxApp({
    super.key,
    this.createController = AppController.new,
    this.initTray = DesktopTrayService.init,
  });

  final AppController Function() createController;
  final Future<DesktopTrayService?> Function({
    required Future<void> Function() onShow,
    required Future<void> Function() onQuit,
  })
  initTray;

  @override
  State<CxApp> createState() => _CxAppState();
}

class _CxAppState extends State<CxApp> with WindowListener {
  late final AppController _controller = widget.createController();
  final ValueNotifier<bool> _dark = ValueNotifier<bool>(false);
  bool _windowHookInstalled = false;
  Future<bool>? _exit;
  bool get _quitting => _exit != null;
  Future<DesktopTrayService?>? _tray;
  Future<void>? _hiding;
  Timer? _windowSizeTimer;
  late final AppLifecycleListener _lifecycle;

  void _syncTheme() {
    final dark = _controller.settings.darkMode;
    if (_dark.value != dark) _dark.value = dark;
  }

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: _windowVisible,
      onShow: _windowVisible,
      onHide: () => _controller.setForeground(false),
      onPause: () => _controller.setForeground(false),
      onExitRequested: isDesktopNative ? _onExitRequested : null,
    );
    _controller.addListener(_syncTheme);
    unawaited(
      _controller.initialize().then((_) async {
        if (!mounted || _quitting) return;
        _syncTheme();
        await _restoreWindowSize();
      }),
    );
    if (isDesktopNative) {
      _windowHookInstalled = true;
      unawaited(windowManager.setPreventClose(true));
      windowManager.addListener(this);
      _tray = widget.initTray(onShow: showDesktopWindow, onQuit: _quitApp);
    }
  }

  Future<void> _destroyTray() async {
    final pending = _tray;
    _tray = null;
    final service = await pending;
    await service?.destroy();
  }

  Future<void> _restoreWindowSize() async {
    if (!isDesktopNative) return;
    final w = _controller.settings.windowWidth.clamp(
      AppSettings.minWindowWidth,
      4096,
    );
    final h = _controller.settings.windowHeight.clamp(
      AppSettings.minWindowHeight,
      3000,
    );
    try {
      final current = await windowManager.getSize();
      if ((current.width - w).abs() > 1 || (current.height - h).abs() > 1) {
        await windowManager.setSize(Size(w.toDouble(), h.toDouble()));
      }
    } catch (_) {}
  }

  void _scheduleWindowSizeSave() {
    if (!isDesktopNative || _quitting) return;
    _windowSizeTimer?.cancel();
    _windowSizeTimer = Timer(const Duration(milliseconds: 350), () {
      unawaited(_persistWindowSize());
    });
  }

  Future<void> _persistWindowSize() async {
    try {
      final size = await windowManager.getSize();
      await _controller.saveWindowSize(size.width, size.height);
    } catch (_) {}
  }

  @override
  void onWindowResize() => _scheduleWindowSizeSave();

  @override
  void onWindowResized() => _scheduleWindowSizeSave();

  @override
  void onWindowMinimize() => _controller.setForeground(false);

  void _windowVisible() => _controller.setForeground(true);

  @override
  void onWindowRestore() => _windowVisible();

  @override
  void onWindowFocus() => _windowVisible();

  @override
  void onWindowClose() => unawaited(_closeWindow());

  Future<AppExitResponse> _onExitRequested() async {
    // Flutter can consume WM_CLOSE / delete-event before window_manager.
    // On macOS this callback is application termination (e.g. Cmd+Q).
    if (defaultTargetPlatform != TargetPlatform.macOS && !_quitting) {
      await _closeWindow();
      return AppExitResponse.cancel;
    }
    return await _prepareExit() ? AppExitResponse.exit : AppExitResponse.cancel;
  }

  Future<void> _closeWindow() =>
      _hiding ??= _hideToTray().whenComplete(() => _hiding = null);

  Future<void> _hideToTray() async {
    if (_quitting) return;
    try {
      final tray = await _tray?.timeout(const Duration(seconds: 2));
      if (!mounted || _quitting || !await windowManager.isVisible()) return;
      if (tray != null &&
          await tray.canHide().timeout(const Duration(seconds: 1))) {
        if (!mounted || _quitting) return;
        await windowManager.hide();
        _controller.setForeground(false);
        return;
      }
    } catch (error) {
      debugPrint('无法隐藏到托盘：$error');
    }
    if (!mounted || _quitting) return;
    try {
      await windowManager.minimize();
    } catch (error) {
      _controller.showToast('无法最小化窗口：$error');
    }
  }

  Future<bool> _prepareExit() => _exit ??= _cleanup().then((ok) {
    if (!ok) _exit = null;
    return ok;
  });

  Future<bool> _cleanup() async {
    if (_controller.editorHasChanges ||
        _controller.editorSession?.saving == true) {
      await showDesktopWindow();
      _controller.showToast('请先完成保存或关闭配置编辑器');
      return false;
    }
    _windowSizeTimer?.cancel();
    try {
      await _persistWindowSize().timeout(const Duration(milliseconds: 120));
    } catch (_) {}
    try {
      await _controller.shutdown(fast: true);
    } catch (error) {
      await showDesktopWindow();
      _controller.showToast('退出已取消，请重试：$error');
      return false;
    }
    try {
      await _destroyTray().timeout(const Duration(milliseconds: 250));
    } catch (_) {}
    try {
      await windowManager
          .setPreventClose(false)
          .timeout(const Duration(milliseconds: 120));
    } catch (_) {}
    // Never await cleanup before exit: releasing the Windows single-instance
    // file lock can block indefinitely and keep the process alive. The OS
    // releases the lock/handle when the process exits.
    unawaited(DesktopSingleInstance.dispose());
    return true;
  }

  Future<void> _quitApp() async {
    if (_quitting || !await _prepareExit()) return;
    unawaited(windowManager.destroy());
    PlatformAdapter.forceExit();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _controller.removeListener(_syncTheme);
    if (_windowHookInstalled) {
      windowManager.removeListener(this);
    }
    _windowSizeTimer?.cancel();
    unawaited(_destroyTray());
    _dark.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: _dark,
      child: NotificationListener<DesktopWindowRequest>(
        onNotification: (request) {
          if (!isDesktopNative) return false;
          if (request.quit) {
            unawaited(_quitApp());
          } else {
            onWindowClose();
          }
          return true;
        },
        child: _AppHome(controller: _controller),
      ),
      builder: (context, dark, home) => CxMaterialApp(dark: dark, home: home!),
    );
  }
}

class CxMaterialApp extends StatelessWidget {
  const CxMaterialApp({super.key, required this.dark, required this.home});

  final bool dark;
  final Widget home;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Clash-X',
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    debugShowCheckedModeBanner: false,
    theme: buildCxTheme(dark: false),
    darkTheme: buildCxTheme(dark: true),
    themeMode: dark ? ThemeMode.dark : ThemeMode.light,
    home: home,
  );
}

class _AppHome extends StatelessWidget {
  const _AppHome({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return AppScope(
      controller: controller,
      child: Builder(
        builder: (context) {
          final c = AppScope.of(context);
          final dark = Theme.of(context).brightness == Brightness.dark;
          return Material(
            type: MaterialType.transparency,
            child: ToastHost(
              controller: controller,
              child: MeshBackground(
                dark: dark,
                child: c.loaded
                    ? const AdaptiveShell()
                    : const _LoadingScreen(),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _LoadingScreen extends StatelessWidget {
  const _LoadingScreen();

  @override
  Widget build(BuildContext context) {
    final cx = context.cx;
    final controller = AppScope.of(context);
    final error = controller.initializationError;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const AppLogo(size: 44),
          const SizedBox(height: 14),
          Text(
            'Clash-X',
            style: context.text(size: 15, weight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          Text(
            error ?? '正在准备 Mihomo 内核...',
            textAlign: TextAlign.center,
            style: context.text(size: 11, color: cx.text3),
          ),
          if (error != null) ...[
            TextButton(
              onPressed: controller.initialize,
              child: const Text('重试'),
            ),
            if (controller.isDesktopNative)
              TextButton(
                onPressed: () =>
                    const DesktopWindowRequest.quit().dispatch(context),
                child: const Text('退出 Clash-X'),
              ),
          ],
        ],
      ),
    );
  }
}

class AdaptiveShell extends StatefulWidget {
  const AdaptiveShell({super.key});

  @override
  State<AdaptiveShell> createState() => _AdaptiveShellState();
}

class _AdaptiveShellState extends State<AdaptiveShell> {
  final FocusNode _focusNode = FocusNode(debugLabel: 'cx-shortcuts');
  bool _paletteOpen = false;

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _openCommandPalette(
    BuildContext context,
    AppController c,
  ) async {
    if (!c.supportsProfiles ||
        c.editorSession?.saving == true ||
        _paletteOpen ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    _paletteOpen = true;
    try {
      await showGlassDialog<void>(
        context: context,
        controller: c,
        maxWidth: 460,
        builder: (_) =>
            CommandPaletteDialog(controller: c, hostContext: context),
      );
    } finally {
      _paletteOpen = false;
    }
    if (context.mounted &&
        c.editorSession == null &&
        ModalRoute.of(context)?.isCurrent == true) {
      _focusNode.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = AppScope.of(context);
    final Widget shell;
    if (kIsWeb) {
      switch (c.supportsProfiles ? c.previewShell : null) {
        case 'mobile':
          shell = const MobileShell();
        case 'macos':
          shell = const DesktopShell(style: DesktopStyle.macos);
        case 'windows':
          shell = const DesktopShell(style: DesktopStyle.windows);
        case 'linux':
          shell = const DesktopShell(style: DesktopStyle.linux);
        default:
          shell = WebShell(
            onOpenCommandPalette: () => _openCommandPalette(context, c),
          );
      }
    } else if (defaultTargetPlatform == TargetPlatform.android) {
      shell = const MobileShell();
    } else {
      shell = DesktopShell(style: DesktopShell.styleForPlatform());
    }
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
            _openCommandPalette(context, c),
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () =>
            _openCommandPalette(context, c),
      },
      child: Focus(focusNode: _focusNode, autofocus: true, child: shell),
    );
  }
}
