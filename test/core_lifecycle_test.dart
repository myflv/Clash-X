import 'dart:async';
import 'dart:convert';

import 'package:clashx/models/models.dart';
import 'package:clashx/models/profile_catalog.dart';
import 'package:clashx/services/key_value_store.dart';
import 'package:clashx/services/mihomo_api.dart';
import 'package:clashx/services/mihomo_stream_client.dart';
import 'package:clashx/services/platform_adapter.dart';
import 'package:clashx/state/app_controller.dart';
import 'package:clashx/state/core/android_core_session.dart';
import 'package:clashx/state/core/core_launcher.dart';
import 'package:clashx/state/core/core_lifecycle.dart';
import 'package:clashx/state/core/core_session.dart';
import 'package:clashx/state/core/desktop_proxy.dart';
import 'package:clashx/state/core/profile_transaction.dart';
import 'package:clashx/state/features/settings_store.dart';
import 'package:clashx/theme/cx_theme.dart';
import 'package:clashx/ui/app_scope.dart';
import 'package:clashx/ui/views/proxies_view.dart';
import 'package:clashx/utils/profile_yaml.dart';
import 'package:flutter/material.dart'
    show Material, MaterialApp, CircularProgressIndicator, ValueKey;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/memory_store.dart';

class _Storage implements KeyValueStore {
  Completer<void>? loading;
  bool failWrites = false;
  Completer<void>? writing;

  @override
  Future<void> load() async => loading?.future;

  @override
  String? getString(String key) => null;

  @override
  Future<void> replaceProfiles(
    String snapshot, [
    PublishStagedProfile? publish,
  ]) async {
    await publish?.call('test-catalog');
    await setString(KeyValueStore.profileLibraryKey, snapshot);
  }

  @override
  Future<void> setString(String key, String value) async {
    if (failWrites) throw StateError('write failed');
    await writing?.future;
  }
}

class _Api extends MihomoApi {
  _Api() : super(baseUrl: 'http://127.0.0.1:5555', secret: '');

  Future<String> Function() version = () async => 'vTest';
  int closes = 0;

  @override
  Future<String> getVersion() => version();

  Future<Map<String, dynamic>> Function() configs = () async => {};
  Future<void> Function(Map<String, dynamic>) patch = (_) async {};
  Future<void> Function(String) put = (_) async {};

  @override
  Future<Map<String, dynamic>> getConfigs() => configs();

  @override
  Future<void> patchConfigs(Map<String, dynamic> data) => patch(data);

  ProfileCatalog catalog = const ProfileCatalog(
    revision: '0',
    activeProfileId: '',
    profiles: [],
  );
  final writes = <ProfileChange>[];

  Completer<ProfileCatalog?>? pendingPoll;
  @override
  Future<ProfileCatalog?> getProfiles({String? revision}) async {
    if (revision != null && pendingPoll != null) return pendingPoll!.future;
    return revision == catalog.revision ? null : catalog;
  }

  @override
  Future<String> putProfile(ProfileChange change, String? payload) async {
    if (change.revision != catalog.revision) {
      throw ApiException('配置已更新', statusCode: 409);
    }
    writes.add(change);
    if (payload != null) await put(payload);
    final updated = change.profile;
    final profiles = [
      if (updated != null && !catalog.profiles.any((p) => p.id == updated.id))
        updated,
      for (final p in catalog.profiles)
        if (change.deleteId != p.id)
          updated != null && p.id == updated.id ? updated : p,
    ];
    catalog = ProfileCatalog(
      revision: '${int.parse(change.revision) + 1}',
      activeProfileId: change.activeProfileId,
      profiles: profiles,
    );
    return catalog.revision;
  }

  @override
  Future<void> putConfigsPayload(String payload) => put(payload);

  @override
  Future<String> patchRuntime(
    Map<String, dynamic> data, {
    required String revision,
  }) async {
    if (revision != catalog.revision) {
      throw ApiException('配置已更新', statusCode: 409);
    }
    await patch(data);
    catalog = ProfileCatalog(
      revision: '${int.parse(revision) + 1}',
      activeProfileId: catalog.activeProfileId,
      profiles: catalog.profiles,
    );
    return catalog.revision;
  }

  Map<String, dynamic> info = {};
  int exitChecks = 0;

  @override
  Future<Map<String, dynamic>> getCxInfo() async => info;

  final proxies = <String, dynamic>{};
  final connections = <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> getProxies() async => proxies;

  Map<String, dynamic> providerProxies = {};

  @override
  Future<Map<String, dynamic>> getProviderProxies() async => providerProxies;

  @override
  Future<Map<String, dynamic>> getConnections() async {
    polls++;
    return connections;
  }

  int polls = 0;

  @override
  Future<ExitIpInfo> checkExitIp({bool direct = false}) async {
    exitChecks++;
    return ExitIpInfo(ip: '192.0.2.1', region: 'Test');
  }

  @override
  void close() {
    closes++;
    super.close();
  }
}

class _DelayApi extends _Api {
  final slow = Completer<int?>();
  final fast = Completer<int?>();

  @override
  Future<int?> getDelay(
    String proxyName, {
    String url = '',
    int timeout = 6000,
  }) => slow.future;

  @override
  Future<int?> getProviderDelay(
    String providerName,
    String proxyName, {
    String url = '',
    int timeout = 6000,
  }) => fast.future;
}

class _Streams extends MihomoStreamClient {
  int starts = 0;
  int stops = 0;
  @override
  void stop() {
    stops++;
  }

  Uri? networkUri;
  late void Function(Map<String, dynamic> event) traffic;
  void Function(Map<String, dynamic> event)? network;

  @override
  void start({
    required String secret,
    required Uri trafficUri,
    required Uri logsUri,
    required Uri networkUri,
    required void Function(Map<String, dynamic> event) onTraffic,
    required void Function(Map<String, dynamic> event) onLog,
    required void Function(Map<String, dynamic> event) onNetwork,
  }) {
    starts++;
    this.networkUri = networkUri;
    traffic = onTraffic;
    network = onNetwork;
  }
}

class _Session extends LocalCoreSession {
  _Session({super.mixedPort = 7890, super.configuredMixedPort, _Api? api})
    : super(api ?? _Api());

  late VoidCallback exit;
  int starts = 0;
  int stops = 0;
  Completer<void>? starting;
  Completer<void>? stopping;

  @override
  Future<CoreStatus> start(VoidCallback onExit) async {
    starts++;
    exit = onExit;
    await starting?.future;
    return CoreStatus('vTest', mixedPort: mixedPort);
  }

  @override
  Future<void> stop({required bool fast}) async {
    stops++;
    await stopping?.future;
  }
}

class _Launcher implements CoreLauncher {
  _Launcher(this.sessions);
  final List<CoreSession> sessions;
  final elevations = <bool>[];
  int get attempts => elevations.length;

  @override
  Future<CoreSession> prepare({
    required CoreTarget target,
    required AppSettings settings,
    required Profile? profile,
    required bool elevated,
  }) async {
    elevations.add(elevated);
    return sessions[attempts - 1];
  }
}

AppController _webController(
  _Api api, {
  MemoryStore? storage,
  _Streams? streams,
}) {
  final controller = AppController(
    target: CoreTarget.web,
    launcher: _Launcher([WebCoreSession(api)]),
    storage: storage ?? MemoryStore(),
    streams: streams ?? _Streams(),
  );
  addTearDown(controller.dispose);
  return controller;
}

class _Harness {
  _Harness(this.target, List<CoreSession> sessions)
    : launcher = _Launcher(sessions) {
    store = SettingsStore(storage);
    core = CoreLifecycle(
      target: target,
      launcher: launcher,
      profile: () => null,
      onWebProfiles: (_) => fail('unexpected Web session'),
      settings: store,
      onChanged: () => phases.add(core.phase),
      onError: errors.add,
      writeProxy:
          ({
            required enable,
            required host,
            required port,
            fast = false,
          }) async {
            writes.add((enabled: enable, fast: fast));
            if (enable) enabledPorts.add(port);
            if (!enable && failRestore) {
              throw StateError('proxy restore failed');
            }
            if (!enable) await proxyRestore?.future;
          },
    );
    addTearDown(core.dispose);
  }

  final CoreTarget target;
  final _Launcher launcher;
  final storage = _Storage();
  late final SettingsStore store;
  late final CoreLifecycle core;
  final phases = <CorePhase>[];
  final errors = <String>[];
  final writes = <({bool enabled, bool fast})>[];
  final enabledPorts = <int>[];
  Completer<void>? proxyRestore;
  bool failRestore = false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final quit in [true, false]) {
    test(
      'early ${quit ? 'shutdown' : 'dispose'} cancels initialization',
      () async {
        final storage = _Storage()..loading = Completer();
        final launcher = _Launcher([]);
        final c = AppController(
          target: CoreTarget.desktop,
          storage: storage,
          launcher: launcher,
        );
        var notifications = 0;
        c.addListener(() => notifications++);
        final init = c.initialize();
        if (quit) await c.shutdown(fast: true);
        c.dispose();
        storage.loading!.complete();
        await init;
        expect(notifications, 0);
        expect(launcher.attempts, 0);
        expect(c.loaded, isFalse);
      },
    );
  }

  testWidgets('a late startup cannot reopen a closed lifecycle', (
    tester,
  ) async {
    final session = _Session()..starting = Completer();
    final h = _Harness(CoreTarget.desktop, [session]);
    final connecting = h.core.start();
    await tester.pump();
    expect(session.starts, 1);
    await Future.wait([h.core.shutdown(), h.core.shutdown()]);
    session.starting!.complete();
    await connecting;
    await tester.pump(const Duration(seconds: 10));
    expect(h.core.phase, CorePhase.closed);
    expect(h.core.running, isFalse);
    expect(session.stops, 1);
    expect(h.launcher.attempts, 1);
  });

  testWidgets(
    'manual reconnect waits for loss cleanup and cancels the pending retry',
    (tester) async {
      final old = _Session()..stopping = Completer();
      final replacement = _Session();
      final h = _Harness(CoreTarget.desktop, [old, replacement]);
      await h.core.start();
      old.exit();
      final reconnect = h.core.start();
      await tester.pump();
      expect(h.core.phase, CorePhase.stopping);
      expect(replacement.starts, 0);
      old.stopping!.complete();
      await reconnect;
      old.exit();
      await tester.pump(const Duration(seconds: 2));
      expect(h.launcher.attempts, 2);
      expect(h.core.api, same(replacement.api));
      expect(replacement.stops, 0);
      expect(h.core.error, isNull);
      await h.core.shutdown();
    },
  );

  testWidgets(
    'late failures cannot terminate a replacement or advance its failure counter',
    (tester) async {
      final old = _Session();
      final next = _Session();
      final h = _Harness(CoreTarget.desktop, [old, next]);
      final pending = Completer<String>();
      var checks = 0;
      (old.api as _Api).version = () async {
        if (++checks == 1) throw ApiException('first failure');
        return pending.future;
      };
      await h.core.start();
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 5));
      expect(checks, 2);
      await h.core.setTun(true);
      pending.completeError(ApiException('stale failure'));
      (next.api as _Api).version = () async =>
          throw ApiException('new failure');
      await tester.pump(const Duration(seconds: 5));
      expect(h.core.api, same(next.api));
      expect(next.stops, 0);
      expect(h.errors, isEmpty);
      await h.core.shutdown();
    },
  );

  testWidgets(
    'desktop health failures preserve proxy ownership until the process exits',
    (tester) async {
      final api = _Api();
      final live = _Session(api: api);
      final next = _Session();
      final h = _Harness(CoreTarget.desktop, [live, next]);
      await h.core.start();
      await h.core.setSystemProxy(true);
      api.version = () async => throw ApiException.timeout();
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(seconds: 5));
      }
      expect(h.core.running, isTrue);
      expect(h.launcher.attempts, 1);
      expect(h.writes.map((entry) => entry.enabled), [true]);
      expect(live.stops, 0);
      live.exit();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(h.core.api, same(next.api));
      expect(h.writes.map((entry) => entry.enabled), [true, false, true]);
      await h.core.shutdown();
    },
  );

  testWidgets(
    'rapid repeated exits back off and an explicit stop cancels the pending recovery',
    (tester) async {
      final first = _Session();
      final second = _Session();
      final h = _Harness(CoreTarget.desktop, [first, second]);
      await h.core.start();
      first.exit();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(second.starts, 1);
      second.exit();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      expect(h.launcher.attempts, 2);
      await h.core.stop();
      await tester.pump(const Duration(seconds: 10));
      expect(h.launcher.attempts, 2);
    },
  );

  test(
    'failed settings write does not prevent stop or later restarts',
    () async {
      final first = _Session();
      final next = _Session();
      final h = _Harness(CoreTarget.desktop, [first, next]);
      await h.core.start();
      await h.core.setSystemProxy(true);
      h.storage.failWrites = true;
      await h.core.stop();
      expect(first.stops, 1);
      expect(h.core.phase, CorePhase.idle);
      expect(h.errors.single, contains('write failed'));
      expect(h.writes.last.enabled, isFalse);
      await h.core.start();
      await h.core.stop();
      expect(next.stops, 1);
    },
  );

  testWidgets(
    'failed elevated startup falls back once and TUN can be retried',
    (tester) async {
      final elevated = _Session()..starting = Completer<void>();
      final fallback = _Session();
      final h = _Harness(CoreTarget.desktop, [
        _Session(),
        elevated,
        fallback,
        _Session(),
      ]);
      await h.core.start();
      final toggle = h.core.setTun(true);
      await tester.pump();
      elevated.starting!.completeError(CoreStopped('内核已退出（退出码 64）'));
      await toggle;
      expect(elevated.stops, 1);
      expect(h.launcher.elevations, [false, true, false]);
      expect(h.core.api, same(fallback.api));
      expect(h.core.running, isTrue);
      expect(h.store.value.tunEnabled, isFalse);
      expect(h.store.value.proxyEnabled, isFalse);
      expect(h.errors.single, contains('退出码 64'));
      expect(h.writes, isEmpty);
      await h.core.setTun(true);
      expect(h.launcher.elevations, [false, true, false, true]);
      expect(h.store.value.tunEnabled, isTrue);
      expect(h.core.running, isTrue);
      await h.core.shutdown();
    },
  );

  testWidgets('failed start does not commit a replacement port', (
    tester,
  ) async {
    final failed = _Session(mixedPort: 40001)..starting = Completer();
    final ready = _Session(mixedPort: 40002);
    final h = _Harness(CoreTarget.desktop, [failed, ready]);
    final start = h.core.start();
    await tester.pump();
    failed.starting!.completeError(CoreException('not ready'));
    await start;
    expect(h.core.mixedPort, isNull);
    expect(failed.stops, 1);
    await h.core.start();
    expect(h.core.mixedPort, 40002);
    expect(h.launcher.attempts, 2);
    await h.core.shutdown();
  });

  testWidgets('a ready profile port is used for system proxy but never saved', (
    tester,
  ) async {
    final session = _Session(mixedPort: 3456, configuredMixedPort: 3456);
    final h = _Harness(CoreTarget.desktop, [session]);
    expect(h.core.mixedPort, isNull);
    h.storage.failWrites = true;
    await h.core.start();
    expect(h.core.running, isTrue);
    expect(h.core.mixedPort, 3456);
    expect(h.errors, isEmpty);
    expect(h.writes, isEmpty);
    h.storage.failWrites = false;
    await h.core.setSystemProxy(true);
    expect(h.enabledPorts, [3456]);
    expect(h.store.value.toJson(), isNot(contains('mixedPort')));
    await h.core.shutdown();
    expect(h.core.mixedPort, isNull);
  });

  for (final fallback in [7890, 40002]) {
    testWidgets(
      'unavailable profile port falls back to $fallback with a clear notice',
      (tester) async {
        final session = _Session(
          mixedPort: fallback,
          configuredMixedPort: 3456,
        );
        final h = _Harness(CoreTarget.desktop, [session]);
        await h.core.start();
        expect(h.core.running, isTrue);
        expect(h.core.mixedPort, fallback);
        expect(h.errors, ['配置中的端口 3456 不可用，已自动改用 $fallback']);
        await h.core.shutdown();
      },
    );
  }

  testWidgets('occupied app port without a profile port keeps its notice', (
    tester,
  ) async {
    final session = _Session(mixedPort: 40002);
    final h = _Harness(CoreTarget.desktop, [session]);
    await h.core.start();
    expect(h.core.mixedPort, 40002);
    expect(h.errors, ['本地端口 7890 已被占用，已自动改用 40002']);
    await h.core.shutdown();
  });

  testWidgets(
    'disabling TUN waits for a slow privileged core before starting the ordinary core',
    (tester) async {
      final elevated = _Session()..stopping = Completer<void>();
      final ordinary = _Session();
      final h = _Harness(CoreTarget.desktop, [elevated, ordinary]);
      h.store.value
        ..proxyEnabled = true
        ..tunEnabled = true;
      await h.core.start();
      final stopped = h.core.toggleMaster();
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expect(h.core.phase, CorePhase.stopping);
      expect(h.launcher.elevations, [true]);
      expect(ordinary.starts, 0);
      elevated.stopping!.complete();
      await stopped;
      expect(h.launcher.elevations, [true, false]);
      expect(h.core.running, isTrue);
      expect(h.store.value.proxyEnabled, isFalse);
      expect(h.store.value.tunEnabled, isFalse);
      expect(h.core.error, isNull);
      expect(h.errors, isEmpty);
      await h.core.shutdown();
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets('failed teardown is retried without closing the client twice', (
    tester,
  ) async {
    final first = _Session()..stopping = Completer();
    final second = _Session();
    final h = _Harness(CoreTarget.desktop, [first, second]);
    await h.core.start();
    final stop = h.core.stop();
    await tester.pump();
    first.stopping!.completeError(CoreException('stop failed'));
    await stop;
    expect(h.core.error, 'stop failed');
    expect(h.core.phase, CorePhase.cleanupPending);
    first.stopping = Completer();
    final retry = h.core.start();
    await tester.pump();
    expect(first.stops, 2);
    expect((first.api as _Api).closes, 1);
    expect(second.starts, 0);
    first.stopping!.complete();
    await retry;
    expect(h.core.api, same(second.api));
    await h.core.shutdown();
  });

  testWidgets(
    'failed core close can be retried after the system proxy is restored',
    (tester) async {
      final session = _Session()..stopping = Completer();
      final h = _Harness(CoreTarget.desktop, [session]);
      await h.core.start();
      await h.core.setSystemProxy(true);
      final closing = h.core.shutdown(fast: true);
      await tester.pump();
      session.stopping!.completeError(CoreException('close timeout'));
      await expectLater(closing, throwsA(isA<CoreException>()));
      expect(h.core.systemProxyMayBeActive, isFalse);
      expect(h.store.value.systemProxyEnabled, isTrue);
      expect(h.core.phase, CorePhase.cleanupPending);
      session.stopping = null;
      await h.core.shutdown(fast: true);
      expect(session.stops, 2);
      expect((session.api as _Api).closes, 1);
      expect(h.core.phase, CorePhase.closed);
      expect(h.launcher.attempts, 1);
    },
  );

  testWidgets('disabling takeover during crash recovery clears the OS proxy', (
    tester,
  ) async {
    final first = _Session();
    final h = _Harness(CoreTarget.desktop, [first, _Session()]);
    await h.core.start();
    await h.core.toggleMaster();
    first.exit();
    await tester.pump();
    expect(h.core.running, isFalse);
    await h.core.toggleMaster();
    expect(h.writes.map((entry) => entry.enabled), [true, false]);
    await tester.pump(const Duration(seconds: 1));
    expect(h.core.running, isTrue);
    expect(h.store.value.proxyEnabled, isFalse);
    expect(h.writes, hasLength(2));
    await h.core.shutdown();
  });

  testWidgets(
    'fast Windows shutdown disables proxy before a slow change notification finishes',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final settings = SettingsStore(MemoryStore());
      settings.value = AppSettings(
        proxyEnabled: true,
        systemProxyEnabled: true,
      );
      final refresh = Completer<void>();
      final writes = <bool>[];
      final core = CoreLifecycle(
        target: CoreTarget.desktop,
        settings: settings,
        profile: () => null,
        onWebProfiles: (_) => fail('unexpected Web session'),
        onChanged: () {},
        onError: fail,
        launcher: _Launcher([_Session()]),
        writeProxy:
            ({
              required enable,
              required host,
              required port,
              fast = false,
            }) async {
              writes.add(enable);
              if (enable) await refresh.future;
            },
      );
      addTearDown(core.dispose);
      final start = core.start();
      await tester.pump();
      expect(writes, [true]);
      final exit = core.shutdown(fast: true);
      await tester.pump();
      expect(writes, [true, false]);
      expect(refresh.isCompleted, isFalse);
      await exit;
      refresh.complete();
      await start;
      expect(writes, [true, false]);
      expect(settings.value.systemProxyEnabled, isTrue);
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets('quit cannot interrupt profile application or its rollback', (
    tester,
  ) async {
    final apply = Completer<void>();
    final rollback = Completer<void>();
    final writes = <String>[];
    final api = _Api()
      ..put = (yaml) {
        writes.add(yaml);
        return yaml == 'next' ? apply.future : rollback.future;
      };
    final session = _Session(api: api);
    final h = _Harness(CoreTarget.desktop, [session]);
    await h.core.start();
    await h.core.setSystemProxy(true);
    final change = h.core.applyProfile(
      null,
      ProfileTransaction(
        candidate: () => 'next',
        previous: () => 'old',
        commit: ([publish]) async => throw StateError('disk full'),
      ),
    );
    await tester.pump();
    for (final expected in [
      ['next'],
      ['next', 'old'],
    ]) {
      expect(writes, expected);
      await expectLater(
        h.core.shutdown(fast: true),
        throwsA(isA<CoreException>()),
      );
      expect(session.closed, isFalse);
      expect(h.writes.map((w) => w.enabled), [true]);
      if (!apply.isCompleted) apply.complete();
      await tester.pump();
    }
    rollback.complete();
    await expectLater(change, throwsStateError);
    expect(h.core.phase, CorePhase.running);
    await h.core.shutdown();
    expect(session.stops, 1);
    expect(h.writes.map((w) => w.enabled), [true, false]);
  });

  testWidgets(
    'desktop dispose lets a committed runtime roll back before closing',
    (tester) async {
      final disk = Completer<void>();
      final puts = <String>[];
      final api = _Api()..put = (value) async => puts.add(value);
      final session = _Session(api: api);
      final h = _Harness(CoreTarget.desktop, [session]);
      await h.core.start();
      final saving = h.core.applyProfile(
        null,
        ProfileTransaction(
          candidate: () => 'next',
          previous: () => 'previous',
          commit: ([publish]) => disk.future,
        ),
      );
      await tester.pump();
      h.core.dispose();
      await tester.pump();
      expect(session.closed, isFalse);
      disk.completeError(StateError('disk full'));
      await expectLater(saving, throwsStateError);
      await tester.pump();
      expect(puts, ['next', 'previous']);
      expect(session.stops, 1);
      expect(h.core.closed, isTrue);
    },
  );

  testWidgets('proxy restoration is reversible and fences queued mutations', (
    tester,
  ) async {
    final session = _Session();
    final h = _Harness(CoreTarget.desktop, [session]);
    await h.core.start();
    await h.core.setSystemProxy(true);
    h.proxyRestore = Completer();
    final exit = h.core.shutdown();
    await tester.pump();
    expect(h.core.closed, isFalse);
    expect(h.core.busy, isTrue);
    expect(h.core.api, same(session.api));
    await h.core.setMode('global');
    await h.core.start();
    await expectLater(
      h.core.applyProfile(
        null,
        ProfileTransaction(
          candidate: () => fail('no new transaction during shutdown'),
          previous: () => fail('no rollback needed'),
          commit: ([publish]) async => fail('no new commit during shutdown'),
        ),
      ),
      throwsA(isA<CoreStopped>()),
    );
    h.proxyRestore!.completeError(StateError('restore refused'));
    await expectLater(exit, throwsStateError);
    expect(h.store.value.mode, 'rule');
    expect(h.core.api, same(session.api));
    expect(h.core.phase, CorePhase.running);
    expect(session.stops, 0);
    await h.core.setMode('global');
    expect(h.store.value.mode, 'global');
    h.proxyRestore = null;
    await h.core.shutdown();
    expect(h.core.closed, isTrue);
  });

  testWidgets(
    'failed shutdown proxy restore keeps the core alive for a safe retry',
    (tester) async {
      final session = _Session();
      final h = _Harness(CoreTarget.desktop, [session]);
      await h.core.start();
      await h.core.setSystemProxy(true);
      h.failRestore = true;
      await expectLater(h.core.shutdown(), throwsA(isA<StateError>()));
      expect(session.stops, 0);
      expect(h.core.running, isTrue);
      expect(h.core.phase, CorePhase.running);
      expect(h.store.value.proxyEnabled, isTrue);
      expect(h.core.systemProxyMayBeActive, isTrue);
      h.failRestore = false;
      await h.core.shutdown();
      expect(session.stops, 1);
      expect(h.writes.last.enabled, isFalse);
      expect(h.core.running, isFalse);
    },
  );

  testWidgets(
    'failed proxy disable aborts stop instead of stranding the OS proxy',
    (tester) async {
      final session = _Session();
      final h = _Harness(CoreTarget.desktop, [session]);
      await h.core.start();
      await h.core.setSystemProxy(true);
      h.failRestore = true;
      await h.core.stop();
      expect(session.stops, 0);
      expect(h.core.running, isTrue);
      expect(h.store.value.proxyEnabled, isTrue);
      expect(h.errors.last, contains('proxy restore failed'));
      h.failRestore = false;
      await h.core.stop();
      expect(session.stops, 1);
      expect(h.core.running, isFalse);
      expect(h.store.value.proxyEnabled, isFalse);
    },
  );

  test(
    'successful exit restore clears active state without changing preference',
    () async {
      final settings = AppSettings(
        systemProxyEnabled: true,
        resumeSystemProxyEnabled: true,
        proxyEnabled: true,
      );
      final writes = <bool>[];
      final proxy = DesktopProxy(
        () => settings,
        activePort: () => 7890,
        write:
            ({
              required enable,
              required host,
              required port,
              fast = false,
            }) async {
              writes.add(enable);
            },
      );
      expect(proxy.mayBeActive, isFalse);
      await proxy.restoreAfterStart();
      expect(proxy.mayBeActive, isTrue);
      await proxy.restoreOnExit(fast: true);
      expect(writes, [true, false]);
      expect(settings.systemProxyEnabled, isTrue);
      expect(proxy.mayBeActive, isFalse);
    },
  );

  test('partial proxy enable is rolled back and tracked for exit', () async {
    final settings = AppSettings();
    final writes = <bool>[];
    var failDisable = true;
    final proxy = DesktopProxy(
      () => settings,
      activePort: () => 7890,
      write:
          ({
            required enable,
            required host,
            required port,
            fast = false,
          }) async {
            writes.add(enable);
            if (enable || failDisable) throw StateError('partial write');
          },
    );
    await expectLater(proxy.setSystemProxy(true), throwsA(isA<StateError>()));
    expect(writes, [true, false]);
    expect(proxy.mayBeActive, isTrue);
    failDisable = false;
    await proxy.restoreOnExit(fast: true);
    expect(writes.last, isFalse);
    expect(proxy.mayBeActive, isFalse);
  });

  testWidgets('fast quit still waits for macOS proxy restoration', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final session = _Session();
    final h = _Harness(CoreTarget.desktop, [session]);
    await h.core.start();
    await h.core.setSystemProxy(true);
    h.proxyRestore = Completer();
    var exited = false;
    final done = h.core.shutdown(fast: true).then((_) => exited = true);
    await tester.pump(const Duration(seconds: 3));
    expect(exited, isFalse);
    expect(session.stops, 0);
    expect(h.writes.last, (enabled: false, fast: false));
    h.proxyRestore!.complete();
    await done;
    expect(session.stops, 1);
    expect(exited, isTrue);
    debugDefaultTargetPlatformOverride = null;
  });

  test('fast shutdown shortens both stage budgets only on Windows', () {
    for (final (platform, fast, proxyMs, coreMs) in [
      (TargetPlatform.windows, true, 900, 900),
      (TargetPlatform.windows, false, 4000, 3000),
      (TargetPlatform.linux, true, 4000, 3000),
      (TargetPlatform.macOS, true, 20000, 22000),
    ]) {
      final policy = ShutdownPolicy(fast: fast, platform: platform);
      expect(policy.fast, fast && platform == TargetPlatform.windows);
      expect(policy.proxyTimeout, Duration(milliseconds: proxyMs));
      expect(policy.coreTimeout, Duration(milliseconds: coreMs));
    }
  });

  testWidgets(
    'hosted loss retries automatically after the server becomes unreachable',
    (tester) async {
      final old = _Api();
      final next = _Api();
      final launcher = _Launcher([WebCoreSession(old), WebCoreSession(next)]);
      final c = AppController(
        target: CoreTarget.web,
        launcher: launcher,
        streams: _Streams(),
      );
      addTearDown(c.dispose);
      await c.connectWeb();
      old.version = () async => throw ApiException('backend offline');
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(c.coreError, isNull);
      expect(c.running, isTrue);
      expect(old.closes, 1);
      expect(launcher.attempts, 2);
      await c.shutdown();
    },
  );

  testWidgets('an old bootstrap response cannot replace a queued mode change', (
    tester,
  ) async {
    final startup = Completer<void>();
    final read = Completer<Map<String, dynamic>>();
    final write = Completer<void>();
    final session = _Session()..starting = startup;
    final api = session.api as _Api;
    final storage = MemoryStore();
    api.configs = () => read.future;
    api.patch = (data) {
      expect(data, {'mode': 'direct'});
      return write.future;
    };
    final c = AppController(
      target: CoreTarget.desktop,
      launcher: _Launcher([session]),
      storage: storage,
      streams: _Streams(),
    );
    addTearDown(c.dispose);
    final ready = c.reconnect();
    await tester.pump();
    final change = c.setMode('direct');
    startup.complete();
    await ready;
    await tester.pump();
    read.complete({'mode': 'rule'});
    await tester.pump();
    write.complete();
    await change;
    expect(c.settings.mode, 'direct');
    expect(jsonDecode(storage.values['cx_settings_v1']!)['mode'], 'direct');
    await c.shutdown();
  });

  testWidgets('unrelated saves never persist an unconfirmed mode', (
    tester,
  ) async {
    final storage = MemoryStore();
    final api = _Api();
    final write = Completer<void>();
    api.patch = (_) => write.future;
    final c = _webController(api, storage: storage);
    await c.connectWeb();
    final change = c.setMode('direct');
    await tester.pump();
    c.toggleTheme();
    await tester.pump();
    write.completeError(ApiException('mode rejected'));
    await change;
    final restored = SettingsStore(storage)..load();
    expect(restored.value.darkMode, isTrue);
    expect(restored.value.mode, 'rule');
    expect(c.settings.mode, 'rule');
    expect(c.toastNotifier.value!.message, 'mode rejected');
    await c.shutdown();
  });

  testWidgets(
    'Web TUN response synchronizes the routing mode before applying a profile',
    (tester) async {
      final api = _Api();
      final first = Completer<Map<String, dynamic>>();
      var reads = 0;
      api.configs = () async {
        if (++reads == 1) return first.future;
        return {
          'mode': 'global',
          'mixed-port': 7880,
          'tun': {'enable': true},
        };
      };
      final payloads = <String>[];
      api.put = (yaml) async => payloads.add(yaml);
      final c = _webController(api);
      await c.connectWeb();
      expect(reads, 1);
      await c.setTun(true);
      first.complete({
        'mode': 'rule',
        'tun': {'enable': false},
      });
      await tester.pump();
      expect(c.settings.mode, 'global');
      expect(c.mixedPort, 7880);
      expect(c.tunActive, isTrue);
      await c.addLocalProfile(name: 'test', content: 'rules: []');
      final applied = tryParseYamlMap(payloads.single)!;
      expect(applied['mode'], 'global');
      expect(applied['mixed-port'], 7880);
      await c.shutdown();
    },
  );

  testWidgets(
    'Web preview and reload keep a disabled mixed listener disabled',
    (tester) async {
      final api = _Api();
      api.configs = () async => {'mixed-port': 0};
      final payloads = <String>[];
      api.put = (yaml) async => payloads.add(yaml);
      final c = _webController(api);
      await c.connectWeb();
      await tester.pump();
      await c.addLocalProfile(name: 'test', content: 'rules: []');
      expect(tryParseYamlMap(payloads.single)!['mixed-port'], 0);
      c.previewProfile(c.activeProfileId);
      expect(tryParseYamlMap(c.editorSession!.initialText)!['mixed-port'], 0);
      await c.shutdown();
    },
  );

  testWidgets(
    'desktop startup follows profile delay mode until core confirms it',
    (tester) async {
      final pending = Completer<Map<String, dynamic>>();
      final api = _Api()..configs = () => pending.future;
      final session = _Session(api: api);
      final c = AppController(
        target: CoreTarget.desktop,
        launcher: _Launcher([session]),
        storage: MemoryStore(),
        streams: _Streams(),
      );
      c.profiles = [
        Profile(
          id: 'p',
          name: 'Unified',
          rawYaml: 'unified-delay: true\nrules: ["MATCH,DIRECT"]',
          updatedAt: DateTime(2026),
        ),
      ];
      c.activeProfileId = 'p';
      addTearDown(c.dispose);
      await c.reconnect();
      expect(c.running, isTrue);
      expect(c.unifiedDelay, isTrue);
      pending.complete({'mixed-port': 7890, 'unified-delay': false});
      await tester.pump();
      expect(c.unifiedDelay, isFalse);
      await c.shutdown();
      expect(c.unifiedDelay, isFalse);
    },
  );

  testWidgets(
    'active preview shows the fallback port while inactive profiles keep theirs',
    (tester) async {
      final session = _Session(mixedPort: 40002, configuredMixedPort: 3456);
      final c = AppController(
        target: CoreTarget.desktop,
        launcher: _Launcher([session]),
        storage: MemoryStore(),
        streams: _Streams(),
      );
      c.profiles = [
        Profile(
          id: 'active',
          name: 'Active',
          rawYaml: 'mixed-port: 3456\nrules: ["MATCH,DIRECT"]',
          updatedAt: DateTime(2026),
        ),
        Profile(
          id: 'other',
          name: 'Other',
          rawYaml: 'mixed-port: 3457\nrules: ["MATCH,DIRECT"]',
          updatedAt: DateTime(2026),
        ),
      ];
      c.activeProfileId = 'active';
      addTearDown(c.dispose);
      await c.reconnect();
      expect(c.mixedPort, 40002);
      expect(c.settings.toJson(), isNot(contains('mixedPort')));
      c.previewProfile('active');
      expect(
        tryParseYamlMap(c.editorSession!.initialText)!['mixed-port'],
        40002,
      );
      c.closeEditor();
      c.previewProfile('other');
      expect(
        tryParseYamlMap(c.editorSession!.initialText)!['mixed-port'],
        3457,
      );
      await c.shutdown();
    },
  );

  testWidgets('core configs drive the effective unified-delay mode', (
    tester,
  ) async {
    final api = _Api();
    api.configs = () async => {'mixed-port': 7890, 'unified-delay': true};
    final c = _webController(api);
    await c.connectWeb();
    await c.fetchConfigs();
    expect(c.unifiedDelay, isTrue);
    api.configs = () async => {'mixed-port': 7890, 'unified-delay': false};
    await c.fetchConfigs();
    expect(c.unifiedDelay, isFalse);
    api.configs = () async => {'mixed-port': 7890, 'unified-delay': true};
    await c.fetchConfigs();
    expect(c.unifiedDelay, isTrue);
    await c.shutdown();
    expect(c.unifiedDelay, isFalse);
  });

  testWidgets('Connections refreshes named outbounds on entry and while open', (
    tester,
  ) async {
    final api = _Api();
    final c = _webController(api);
    await c.connectWeb();
    await tester.pump();
    api.proxies['Office'] = {'type': 'Direct'};
    api.connections['connections'] = [
      {
        'id': '1',
        'chains': ['Office'],
      },
    ];
    c.setTab('connections');
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(c.connections.visible.single.route, ConnectionRoute.direct);
    api.proxies['Other'] = {'type': 'Reject'};
    api.connections['connections'] = [
      {
        'id': '2',
        'chains': ['Other'],
      },
    ];
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 2));
    expect(c.connections.visible, isEmpty);
    await c.shutdown();
  });

  testWidgets(
    'Web uses the server catalog and rejects stale saves without writing browser profiles',
    (tester) async {
      final storage = MemoryStore();
      final profile = Profile(
        id: 'server',
        name: 'NAS',
        url: 'https://example.invalid/sub',
        rawYaml: 'rules: []',
        updatedAt: DateTime(2026),
      );
      final api = _Api()
        ..catalog = ProfileCatalog(
          revision: '1',
          activeProfileId: 'server',
          profiles: [profile],
        );
      final c = _webController(api, storage: storage);
      await c.initialize();
      expect(c.activeProfile.name, 'NAS');
      expect(api.writes, isEmpty);
      await c.saveProfile(profileId: 'server', name: 'Renamed');
      expect(api.writes.single.apply, isFalse);
      expect(api.catalog.profiles.single.name, 'Renamed');
      await c.addLocalProfile(name: 'Local', content: 'rules: []');
      final added = c.activeProfileId;
      expect(api.catalog.activeProfileId, added);
      expect(api.catalog.profiles, hasLength(2));
      await c.selectProfile('server');
      await c.deleteProfile(added);
      expect(api.catalog.profiles.single.url, profile.url);
      expect(api.writes.last.apply, isFalse);
      expect(storage.values.containsKey('cx_profiles_v1'), isFalse);
      expect(storage.values.containsKey('cx_active_profile_v1'), isFalse);
      api.catalog = ProfileCatalog(
        revision: '9',
        activeProfileId: 'server',
        profiles: [profile],
      );
      await expectLater(
        c.saveProfile(profileId: 'server', name: 'Stale'),
        throwsA(isA<ApiException>()),
      );
      await tester.pump();
      expect(c.activeProfile.name, 'NAS');
      expect(api.catalog.profiles.single.name, 'NAS');
      c.openEditor('server');
      final draft = c.editorSession!..textChanged('rules: [draft]');
      api.catalog = const ProfileCatalog(
        revision: '10',
        activeProfileId: '',
        profiles: [],
      );
      await tester.pump(const Duration(seconds: 4));
      expect(c.profiles, isEmpty);
      expect(c.activeProfileOrNull, isNull);
      expect(c.editorSession, same(draft));
      expect(c.editingProfile?.id, 'server');
      await expectLater(
        c.saveProfile(profileId: 'server', rawYaml: 'rules: []'),
        throwsA(isA<CoreException>()),
      );
      await c.shutdown();
    },
  );

  testWidgets('Web rejection writes once, never synthesizes a rollback', (
    tester,
  ) async {
    final api = _Api();
    final payloads = <String>[];
    api.put = (yaml) async {
      payloads.add(yaml);
      throw ApiException('bad config', statusCode: 400);
    };
    final c = _webController(api);
    api.proxies['Office'] = {'type': 'Direct'};
    await c.connectWeb();
    await tester.pump();
    await expectLater(
      c.addLocalProfile(name: 'bad', content: 'rules: ["MATCH,MissingProxy"]'),
      throwsA(isA<ApiException>()),
    );
    expect(payloads.single, contains('MissingProxy'));
    expect(c.profiles, isEmpty);
    expect(c.running, isTrue);
    api.connections['connections'] = [
      {
        'id': 'after-rejection',
        'chains': ['Office'],
      },
    ];
    await c.fetchConnections();
    expect(c.connections.visible.single.route, ConnectionRoute.direct);
    await c.shutdown();
  });

  testWidgets(
    'an expired Web session closes the editor immediately and can reconnect',
    (tester) async {
      final api = _Api();
      final c = AppController(
        target: CoreTarget.web,
        launcher: _Launcher([WebCoreSession(api), WebCoreSession(_Api())]),
        storage: MemoryStore(),
        streams: _Streams(),
      );
      addTearDown(c.dispose);
      await c.connectWeb();
      await c.addLocalProfile(name: 'test', content: 'rules: []');
      c.openEditor(c.activeProfileId);
      expect(c.editorSession, isNotNull);
      final unauthorized = api.onUnauthorized!;
      unauthorized(ApiException('login', statusCode: 401));
      expect(c.supportsProfiles, isFalse);
      expect(c.profiles, isEmpty);
      expect(c.editorSession, isNull);
      await tester.pump();
      expect(c.running, isFalse);
      expect(c.webNeedsLogin, isTrue);
      await c.reconnect();
      unauthorized(ApiException('late response', statusCode: 401));
      await tester.pump();
      expect(c.supportsProfiles, isTrue);
      expect(c.webNeedsLogin, isFalse);
      await c.shutdown();
    },
  );

  testWidgets('empty core LAN list keeps the platform LAN address', (
    tester,
  ) async {
    PlatformAdapter.lanIPv4sOverride = () async => ['192.168.3.12'];
    addTearDown(() => PlatformAdapter.lanIPv4sOverride = null);
    final api = _Api()..info = {'lanIps': <String>[], 'mixedPort': 7890};
    final c = AppController(
      target: CoreTarget.desktop,
      launcher: _Launcher([_Session(api: api)]),
      storage: MemoryStore(),
      streams: _Streams(),
    );
    addTearDown(c.dispose);
    await c.startLocal();
    await tester.pump();
    expect(c.lanIp, '192.168.3.12');
    await c.shutdown();
  });

  testWidgets('Web reconnect keeps the current tab without a modal', (
    tester,
  ) async {
    final old = _Api();
    final next = _Api();
    final c = AppController(
      target: CoreTarget.web,
      launcher: _Launcher([WebCoreSession(old), WebCoreSession(next)]),
      storage: MemoryStore(),
      streams: _Streams(),
    );
    addTearDown(c.dispose);
    await c.connectWeb();
    c.setTab('logs');
    old.version = () async => throw ApiException('backend offline');
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 5));
    expect(c.running, isFalse);
    expect(c.activeTab, 'logs');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(c.running, isTrue);
    expect(c.activeTab, 'logs');
    await c.shutdown();
  });

  testWidgets('Web reconnect preserves an open editor draft', (tester) async {
    final old = _Api();
    final next = _Api();
    final c = AppController(
      target: CoreTarget.web,
      launcher: _Launcher([WebCoreSession(old), WebCoreSession(next)]),
      storage: MemoryStore(),
      streams: _Streams(),
    );
    addTearDown(c.dispose);
    old.catalog = next.catalog = ProfileCatalog(
      revision: '1',
      activeProfileId: 'test',
      profiles: [
        Profile(
          id: 'test',
          name: '示例配置',
          rawYaml: 'rules: []',
          updatedAt: DateTime(2025),
        ),
      ],
    );
    await c.connectWeb();
    c.openEditor('test');
    expect(c.editorSession, isNotNull);
    old.version = () async => throw ApiException('backend offline');
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 5));
    expect(c.running, isFalse);
    expect(c.editorSession, isNotNull);
    expect(c.activeTab, 'profiles');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(c.running, isTrue);
    expect(c.editorSession, isNotNull);
    expect(c.activeTab, 'profiles');
    await c.shutdown();
  });

  for (final mobile in [false, true]) {
    testWidgets(
      'latency cards reveal each result before batch completion (mobile=$mobile)',
      (tester) async {
        final api = _DelayApi();
        api.proxies.addAll({
          'slow': {'type': 'Vless'},
          'REJECT': {'type': 'Reject'},
          'G': {
            'type': 'Selector',
            'all': ['slow', 'fast', 'REJECT'],
            'now': 'slow',
          },
        });
        api.providerProxies = {
          'P': {
            'vehicleType': 'HTTP',
            'proxies': [
              {'name': 'fast', 'type': 'Trojan'},
            ],
          },
        };
        final c = _webController(api)..activeTab = 'proxies';
        await c.connectWeb();
        await tester.pump();
        await tester.pumpWidget(
          MaterialApp(
            theme: buildCxTheme(dark: false),
            home: AppScope(
              controller: c,
              child: Material(child: ProxiesView(isMobile: mobile)),
            ),
          ),
        );
        Finder spinner(String name) => find.descendant(
          of: find.byKey(ValueKey(name)),
          matching: find.byType(CircularProgressIndicator),
        );
        await tester.tap(find.byTooltip('一键测速'));
        await tester.pump();
        expect(spinner('fast'), findsOneWidget);
        api.fast.complete(26);
        await tester.pump();
        expect(find.text('26 ms'), findsOneWidget);
        expect(spinner('fast'), findsNothing);
        expect(spinner('slow'), findsOneWidget);
        expect(spinner('REJECT'), findsNothing);
        expect(find.byTooltip('测速中...'), findsOneWidget);
        api.slow.complete(null);
        await tester.pump();
        expect(find.text('超时'), findsOneWidget);
        expect(find.text('26 ms'), findsOneWidget);
        expect(find.byTooltip('一键测速'), findsOneWidget);
        await c.shutdown();
      },
    );
  }

  testWidgets('provider profile count waits for live proxies to load', (
    tester,
  ) async {
    final api = _Api();
    api.proxies.addAll({
      'Proxy': {
        'name': 'Proxy',
        'type': 'Selector',
        'all': [for (var i = 0; i < 8; i++) 'node$i'],
        'now': 'node0',
      },
    });
    api.providerProxies = {
      'provider': {
        'name': 'provider',
        'vehicleType': 'HTTP',
        'proxies': [
          for (var i = 0; i < 8; i++) {'name': 'node$i', 'type': 'Shadowsocks'},
        ],
      },
    };
    final profile = Profile(
      id: 'test',
      name: '订阅',
      rawYaml:
          'proxies:\n  - {name: inline, type: direct}\nproxy-providers:\n  provider: {type: http}',
      updatedAt: DateTime(2025),
    );
    final c = _webController(api);
    api.catalog = ProfileCatalog(
      revision: '1',
      activeProfileId: 'test',
      profiles: [profile],
    );
    expect(c.profileNodeSummary(profile), (nodes: null, loading: false));
    await c.connectWeb();
    expect(c.profileNodeSummary(profile), (nodes: null, loading: true));
    await tester.pump();
    await tester.pump();
    expect(c.profileNodeSummary(profile), (nodes: 8, loading: false));
    await c.shutdown();
  });

  testWidgets(
    'traffic samples update panels without notifying the entire app',
    (tester) async {
      final streams = _Streams();
      final c = _webController(_Api(), streams: streams);
      await c.connectWeb();
      await tester.pump();
      var panels = 0;
      var app = 0;
      c.traffic.addListener(() => panels++);
      c.addListener(() => app++);
      streams.traffic({'up': 0, 'down': 0});
      expect(panels, 0);
      streams.traffic({'up': 2, 'down': 5, 'upTotal': 20, 'downTotal': 60});
      streams.traffic({'up': 3, 'down': 7});
      expect(panels, 2);
      expect(app, 0);
      expect(c.downHistory.reversed.take(2), [7, 5]);
      expect(c.upSpeed, 3);
      expect(c.downTotal, 60);
      await c.shutdown();
    },
  );

  testWidgets('core network event refreshes LAN and exit IP without polling', (
    tester,
  ) async {
    final streams = _Streams();
    final api = _Api()
      ..info = {
        'lanIps': ['192.168.1.20'],
      };
    final c = _webController(api, streams: streams);
    await c.connectWeb();
    await tester.pump();
    expect(c.lanIp, '192.168.1.20');
    expect(streams.networkUri?.path, '/cx/network');
    streams.network!({'revision': 7});
    await tester.pump();
    final baselineChecks = api.exitChecks;

    api.info = {
      'lanIps': ['10.0.0.8'],
    };
    streams.network!({'revision': 8, 'reason': 'system'});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(c.lanIp, '10.0.0.8');
    expect(api.exitChecks, greaterThan(baselineChecks));
    expect(c.logs.visible.last.message, '检测到网络变化，已刷新内核网络与 DNS 缓存');
    expect(c.running, isTrue);

    api.info = {
      'lanIps': ['172.16.0.9'],
    };
    streams.network!({'revision': 1});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(c.lanIp, '172.16.0.9');
    await c.shutdown();
  });

  testWidgets('Web reconnects automatically after a failed health check', (
    tester,
  ) async {
    final unavailable = _Api()
      ..version = () async => throw ApiException('backend offline');
    final available = _Api();
    final c = AppController(
      target: CoreTarget.web,
      launcher: _Launcher([
        WebCoreSession(unavailable),
        WebCoreSession(available),
      ]),
      storage: MemoryStore(),
      streams: _Streams(),
    );
    addTearDown(c.dispose);
    await c.connectWeb();
    expect(c.running, isFalse);
    expect(c.connecting, isTrue);
    expect(c.webNeedsLogin, isFalse);
    expect(c.coreError, 'backend offline');

    await tester.pump(const Duration(milliseconds: 800));
    await tester.pump();
    await tester.pump();
    expect(c.running, isTrue);
    expect(c.connecting, isFalse);
    expect(c.coreError, isNull);
    await c.shutdown();
  });

  testWidgets(
    'a temporary 404 during Web recovery keeps the retry and the current tab',
    (tester) async {
      final first = _Api();
      final unavailable = _Api()
        ..version = () async =>
            throw ApiException('upstream restarting', statusCode: 404);
      final launcher = _Launcher([
        WebCoreSession(first),
        WebCoreSession(unavailable),
        WebCoreSession(_Api()),
      ]);
      final c = AppController(
        target: CoreTarget.web,
        launcher: launcher,
        streams: _Streams(),
        storage: MemoryStore(),
      );
      addTearDown(c.dispose);
      await c.connectWeb();
      c.setTab('logs');
      first.version = () async => throw ApiException.timeout();
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 800));
      expect(c.connecting, isTrue);
      expect(c.webNeedsLogin, isFalse);
      await tester.pump(const Duration(milliseconds: 1600));
      expect(c.running, isTrue);
      expect(c.activeTab, 'logs');
      expect(launcher.attempts, 3);
      await c.shutdown();
    },
  );

  testWidgets('Web startup timeout uses an actionable message', (tester) async {
    final never = Completer<String>();
    final api = _Api()..version = () => never.future;
    final c = _webController(api);
    final connecting = c.connectWeb();
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 10));
    await connecting;
    expect(c.connecting, isTrue);
    expect(c.running, isFalse);
    expect(c.webNeedsLogin, isFalse);
    expect(c.coreError, '连接 Clash-X 服务超时，请确认服务仍在运行且未被本机代理拦截');
    expect(c.coreError, isNot(contains('TimeoutException')));
    await c.shutdown();
  });

  for (final stable in [false, true]) {
    testWidgets(
      'rapid core exits exhaust retries even after stability: $stable',
      (tester) async {
        final sessions = List.generate(
          4,
          (i) => _Session(mixedPort: 40001 + i, configuredMixedPort: 40001 + i),
        );
        final h = _Harness(CoreTarget.desktop, sessions);
        await h.core.start();
        await h.core.setSystemProxy(true);
        for (var i = 0; i < 3; i++) {
          if (i == 2 && stable) {
            for (var probe = 0; probe < 3; probe++) {
              await tester.pump(const Duration(seconds: 5));
            }
          }
          sessions[i].exit();
          await tester.pump();
          expect(h.core.systemProxyMayBeActive, isFalse);
          await tester.pump(const Duration(seconds: 4));
        }
        // Three exits inside the time window exhaust recovery whether or
        // not the last run survived long enough to be called stable.
        expect(h.core.running, isFalse);
        expect(h.launcher.attempts, 3);
        expect(h.errors.single, contains('暂停自动重启'));
        await tester.pump(const Duration(minutes: 1));
        expect(h.launcher.attempts, 3);
        await h.core.start();
        expect(h.enabledPorts, [40001, 40002, 40003, 40004]);
        await h.core.shutdown();
      },
    );
  }

  testWidgets('stop invalidates a retry even behind a slow settings write', (
    tester,
  ) async {
    final first = _Session();
    final next = _Session();
    final h = _Harness(CoreTarget.desktop, [first, next]);
    await h.core.start();
    first.exit();
    await tester.pump();
    h.storage.writing = Completer();
    final change = h.core.setMode('global');
    await tester.pump();
    final stop = h.core.stop();
    await tester.pump(const Duration(milliseconds: 900));
    h.storage.writing!.complete();
    await Future.wait([change, stop]);
    await tester.pump(const Duration(minutes: 1));
    expect(next.starts, 0);
    expect(h.core.phase, CorePhase.idle);
    await h.core.start();
    expect(next.starts, 1);
    await h.core.shutdown();
  });

  testWidgets(
    'TUN transition rejected during proxy restore keeps previous running intent',
    (tester) async {
      final live = _Session();
      final h = _Harness(CoreTarget.desktop, [live]);
      await h.core.start();
      await h.core.setSystemProxy(true);
      h.failRestore = true;
      await h.core.setTun(true);
      expect(h.errors.single, contains('proxy restore failed'));
      expect(h.store.value.tunEnabled, isFalse);
      expect(h.store.value.resumeTunEnabled, isFalse);
      expect(h.store.value.systemProxyEnabled, isTrue);
      expect(h.core.running, isTrue);
      expect(live.stops, 0);
      expect(h.launcher.attempts, 1);
      h.failRestore = false;
      await h.core.shutdown();
    },
  );

  testWidgets(
    'repeated failed restarts leave no OS proxy pointed at the dead listener',
    (tester) async {
      final first = _Session();
      final failures = List.generate(
        3,
        (_) => _Session()..starting = Completer<void>(),
      );
      final h = _Harness(CoreTarget.desktop, [first, ...failures]);
      await h.core.start();
      await h.core.setSystemProxy(true);
      first.exit();
      await tester.pump();
      expect(h.writes.map((w) => w.enabled), [true, false]);
      for (var i = 0; i < failures.length; i++) {
        await tester.pump(Duration(milliseconds: 800 << i));
        expect(failures[i].starts, 1);
        failures[i].starting!.completeError(CoreException('offline'));
        await tester.pump();
        expect(h.core.systemProxyMayBeActive, isFalse);
      }
      await tester.pump(const Duration(minutes: 2));
      expect(h.launcher.attempts, 4);
      expect(h.store.value.systemProxyEnabled, isTrue);
      expect(h.core.running, isFalse);
      await h.core.shutdown();
    },
  );

  testWidgets(
    'terminal startup failure leaves no repeated elevation or OS takeover',
    (tester) async {
      final failed = _Session()..starting = Completer();
      final h = _Harness(CoreTarget.desktop, [failed]);
      final start = h.core.start();
      await tester.pump();
      failed.starting!.completeError(CoreStartupRejected('invalid config'));
      await start;
      await tester.pump(const Duration(minutes: 1));
      expect(h.launcher.attempts, 1);
      expect(h.core.error, 'invalid config');
      expect(h.core.systemProxyMayBeActive, isFalse);
      await h.core.shutdown();
    },
  );

  testWidgets(
    'an explicit stop clears takeover intent even for a TUN-only session',
    (tester) async {
      final h = _Harness(CoreTarget.desktop, [_Session(), _Session()]);
      h.store.value = AppSettings(
        tunEnabled: true,
        proxyEnabled: true,
        resumeTunEnabled: true,
      );
      await h.core.start();
      await h.core.stop();
      expect(h.store.value.tunEnabled, isFalse);
      expect(h.store.value.proxyEnabled, isFalse);
      expect(h.store.value.resumeTunEnabled, isTrue);
      await h.core.start();
      expect(h.launcher.elevations, [true, false]);
      await h.core.shutdown();
    },
  );

  testWidgets(
    'hidden UI drops stale frames and polls, without stopping the supervisor',
    (tester) async {
      final streams = _Streams();
      final api = _Api();
      var health = 0;
      api.version = () async {
        health++;
        return 'ok';
      };
      final c = _webController(api, streams: streams);
      await c.connectWeb();
      await tester.pump();
      final before = api.polls;
      final probes = api.exitChecks;
      final old = streams.traffic;
      c.setForeground(false);
      c.setForeground(false);
      await tester.pump(const Duration(seconds: 12));
      expect(api.polls, before);
      expect(api.exitChecks, probes);
      expect(streams.stops, 1);
      expect(health, greaterThan(1));
      expect(c.running, isTrue);
      c.setForeground(true);
      c.setForeground(true);
      await tester.pump();
      expect(streams.starts, 2);
      expect(api.polls, before + 1);
      old({'up': 999, 'down': 999});
      expect(c.upSpeed, 0);
      streams.traffic({'up': 20, 'down': 5});
      expect(c.upSpeed, 20);
      await c.shutdown();
    },
  );

  testWidgets(
    'a Web conflict queues a fresh read behind an older in-flight poll',
    (tester) async {
      final api = _Api();
      final c = _webController(api);
      await c.connectWeb();
      await tester.pump();
      final old = Completer<ProfileCatalog?>();
      api.pendingPoll = old;
      await tester.pump(const Duration(seconds: 4));
      api.catalog = const ProfileCatalog(
        revision: '1',
        activeProfileId: '',
        profiles: [],
      );
      api.configs = () async => {'mode': 'direct'};
      await c.setMode('global');
      api.pendingPoll = null;
      old.complete(null);
      await tester.pump();
      expect(c.settings.mode, 'direct');
      expect(api.catalog.revision, '1');
      await c.shutdown();
    },
  );

  testWidgets(
    'web retries a failed post-commit read and observes runtime-only changes',
    (tester) async {
      final api = _Api();
      final c = _webController(api);
      await c.connectWeb();
      await tester.pump();
      api.configs = () async => throw ApiException.timeout();
      await c.setMode('global');
      expect(api.catalog.revision, '1');
      expect(c.settings.mode, 'rule');
      api.configs = () async => {
        'mode': 'global',
        'tun': {'enable': true},
      };
      await tester.pump(const Duration(seconds: 4));
      expect(c.settings.mode, 'global');
      expect(c.tunActive, isTrue);
      api.catalog = const ProfileCatalog(
        revision: '2',
        activeProfileId: '',
        profiles: [],
      );
      api.configs = () async => {
        'mode': 'direct',
        'tun': {'enable': false},
      };
      await c.setTun(false);
      expect(c.settings.mode, 'direct');
      expect(c.tunActive, isFalse);
      expect(api.catalog.revision, '2');
      await c.shutdown();
    },
  );

  testWidgets(
    'a 401 during a TUN write ends exactly the affected Web session',
    (tester) async {
      final api = _Api();
      final c = _webController(api);
      await c.connectWeb();
      api.patch = (_) async {
        final e = ApiException('expired', statusCode: 401);
        api.onUnauthorized!(e);
        throw e;
      };
      await c.setTun(true);
      await tester.pump(const Duration(seconds: 20));
      expect(c.webNeedsLogin, isTrue);
      expect(c.running, isFalse);
      expect(c.tunActive, isFalse);
      expect(api.closes, 1);
      await c.shutdown();
    },
  );

  testWidgets(
    'unreadable local state never boots a default profile, retry reloads it',
    (tester) async {
      final store = MemoryStore();
      store.values[KeyValueStore.profileLibraryKey] = 'not readable';
      final launcher = _Launcher([_Session()]);
      final c = AppController(
        target: CoreTarget.desktop,
        launcher: launcher,
        storage: store,
        streams: _Streams(),
      );
      addTearDown(c.dispose);
      PlatformAdapter.lanIPv4sOverride = () async => [];
      addTearDown(() => PlatformAdapter.lanIPv4sOverride = null);
      await c.initialize();
      expect(c.initializationError, isNotNull);
      expect(c.loaded, isFalse);
      expect(launcher.attempts, 0);
      expect(store.values[KeyValueStore.profileLibraryKey], 'not readable');
      store.values[KeyValueStore.profileLibraryKey] =
          '{"version":2,"activeProfileId":"","profiles":[]}';
      await c.initialize();
      await tester.pump();
      expect(c.loaded, isTrue);
      expect(c.initializationError, isNull);
      expect(launcher.attempts, 1);
      await c.shutdown();
    },
  );

  group('Android', () {
    const channel = MethodChannel('com.clashx/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late bool started;
    late bool vpn;
    late List<String> calls;
    late bool rejectVpn;
    late bool rejectNextReload;
    late String nativeYaml;
    late String perAppMode;
    late List<String> packages;
    late Future<void> Function(String) modeCommand;
    Completer<bool>? permission;
    Completer<void>? establishing;
    late List<List<String>> appliedPackages;

    setUp(() {
      permission = null;
      establishing = null;
      appliedPackages = [];
      started = false;
      vpn = false;
      rejectVpn = false;
      rejectNextReload = false;
      nativeYaml = '';
      perAppMode = 'all';
      packages = [];
      modeCommand = (_) async {};
      calls = [];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.arguments['lease'] != 'test-lease') {
          throw StateError('invalid lease');
        }
        switch (call.method) {
          case 'startCore':
            started = true;
            nativeYaml = call.arguments['yaml'] as String;
            return true;
          case 'setMode':
            expect(call.arguments.containsKey('yaml'), isFalse);
            await modeCommand(call.arguments['mode'] as String);
            return true;
          case 'applyConfig':
            if (rejectNextReload) {
              rejectNextReload = false;
              throw PlatformException(code: 'config', message: 'bad config');
            }
            nativeYaml = call.arguments['yaml'] as String;
            return true;
          case 'stopVpn':
            started = false;
            vpn = false;
            return true;
          case 'getVpnState':
            return {
              'lease': 'test-lease',
              'epoch': 0,
              'perAppMode': perAppMode,
              'packages': packages,
              'running': started,
              if (started) 'controller': '127.0.0.1:5555',
              if (started) 'mixedPort': 7890,
              'started': started,
              'vpnActive': vpn,
              if (rejectVpn) 'error': 'VPN failed',
            };
          case 'prepareVpn':
            return await permission?.future ?? true;
          case 'setVpnEnabled':
          case 'refreshRules':
            appliedPackages.add(
              List<String>.from(call.arguments['packages'] as List),
            );
            await establishing?.future;
            if (rejectVpn) {
              throw PlatformException(code: 'vpn', message: 'VPN failed');
            }
            perAppMode = call.arguments['perAppMode'] as String;
            packages = List<String>.from(call.arguments['packages'] as List);
            if (call.method == 'setVpnEnabled') {
              vpn = call.arguments['enabled'] as bool;
            }
            return true;
          default:
            throw UnsupportedError(call.method);
        }
      });
    });
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    AndroidCoreSession session(_Api api, AppSettings settings) =>
        AndroidCoreSession(
          api,
          mixedPort: 7890,
          lease: 'test-lease',
          initialYaml: 'mode: rule',
          settings: settings,
        );

    testWidgets('two controller timeouts must not stop an active VPN', (
      tester,
    ) async {
      vpn = true;
      final settings = AppSettings(proxyEnabled: true);
      final api = _Api();
      final h = _Harness(CoreTarget.android, [session(api, settings)]);
      h.store.value = settings;
      await h.core.start();
      calls.clear();
      api.version = () => Completer<String>().future;
      for (final seconds in [5, 3, 2, 3]) {
        await tester.pump(Duration(seconds: seconds));
      }
      expect(calls, ['getVpnState', 'getVpnState']);
      expect(vpn, isTrue);
      expect(h.core.vpnActive, isTrue);
      expect(h.core.api, same(api));
      api.version = () async => 'recovered';
      await tester.pump(const Duration(seconds: 2));
      expect(h.core.version, 'recovered');
      expect(h.launcher.attempts, 1);
      expect(api.closes, 0);
      await h.core.shutdown();
    });

    testWidgets(
      'an Activity reattaches to a live VPN without restarting or prompting',
      (tester) async {
        started = vpn = true;
        final settings = AppSettings();
        final existing = AndroidCoreSession(
          _Api(),
          mixedPort: 7890,
          lease: 'test-lease',
          settings: settings,
          attached: true,
        );
        final h = _Harness(CoreTarget.android, [existing]);
        h.store.value = settings;
        await h.core.start();
        expect(h.core.vpnActive, isTrue);
        expect(settings.proxyEnabled, isTrue);
        h.core.dispose();
        expect(calls, ['getVpnState']);
        expect(vpn, isTrue);
      },
    );

    testWidgets(
      'discarding an Activity mid-attach cannot shut down a live VPN',
      (tester) async {
        started = vpn = true;
        final pending = Completer<String>();
        final api = _Api()..version = () => pending.future;
        final existing = AndroidCoreSession(
          api,
          mixedPort: 7890,
          lease: 'test-lease',
          settings: AppSettings(),
          attached: true,
        );
        final h = _Harness(CoreTarget.android, [existing]);
        final attach = h.core.start();
        await tester.pump();
        h.core.dispose();
        pending.complete('vTest');
        await attach;
        expect(calls, ['getVpnState']);
        expect(vpn, isTrue);
        expect(api.closes, 1);
      },
    );

    testWidgets(
      'confirmed service loss waits for foreground, then recovers once',
      (tester) async {
        final settings = AppSettings();
        final h = _Harness(CoreTarget.android, [
          session(_Api(), settings),
          session(_Api(), settings),
        ]);
        h.store.value = settings;
        await h.core.start();
        calls.clear();
        h.core.setForeground(false);
        started = false;
        await tester.pump(const Duration(seconds: 5));
        await tester.pump(const Duration(minutes: 2));
        expect(calls, ['getVpnState']);
        expect(h.core.running, isFalse);
        h.core.setForeground(true);
        h.core.setForeground(true);
        await tester.pump();
        expect(h.core.running, isTrue);
        expect(calls, ['getVpnState', 'startCore', 'getVpnState']);
        expect(h.core.vpnActive, isFalse);
        await h.core.shutdown();
      },
    );

    testWidgets('native revocation overrides a stale saved VPN preference', (
      tester,
    ) async {
      final settings = AppSettings(proxyEnabled: true);
      final h = _Harness(CoreTarget.android, [
        AndroidCoreSession(
          _Api(),
          mixedPort: 7890,
          lease: 'test-lease',
          settings: settings,
          initialYaml: 'mode: rule',
        ),
      ]);
      h.store.value = settings;
      await h.core.start();
      expect(calls, ['startCore', 'getVpnState']);
      expect(settings.proxyEnabled, isFalse);
      expect(h.core.vpnActive, isFalse);
      await h.core.shutdown();
    });

    testWidgets(
      'readiness failure detaches the UI without stopping the native service',
      (tester) async {
        final settings = AppSettings(proxyEnabled: true);
        final first = _Api()
          ..version = () async => throw CoreException('controller failed');
        final launcher = _Launcher([
          session(first, settings),
          session(_Api(), settings),
        ]);
        final c = AppController(
          target: CoreTarget.android,
          launcher: launcher,
          streams: _Streams(),
        )..settings = settings;
        addTearDown(c.dispose);
        await c.reconnect();
        expect(calls, isNot(contains('stopVpn')));
        expect(c.settings.proxyEnabled, isTrue);
        expect(c.coreError, 'controller failed');
        expect(started, isTrue);
        expect(c.proxyMasterOn, isFalse);
        await c.togglePower();
        expect(c.running, isTrue);
        expect(c.proxyMasterOn, isTrue);
        expect(calls.where((c) => c == 'startCore'), hasLength(2));
        await c.shutdown();
      },
    );

    test(
      'the service alone applies and restores a live VPN configuration',
      () async {
        vpn = true;
        final settings = AppSettings(proxyEnabled: true);
        final h = _Harness(CoreTarget.android, [session(_Api(), settings)]);
        h.store.value = settings;
        await h.core.start();
        expect(h.core.vpnActive, isTrue);
        calls.clear();
        var committed = 'mode: rule';
        Future<void> change(String yaml) => h.core.applyProfile(
          null,
          ProfileTransaction(
            candidate: () => yaml,
            previous: () => committed,
            commit: ([publish]) async {
              await publish!('test-catalog');
              committed = yaml;
            },
          ),
        );
        await change('mode: direct');
        expect(nativeYaml, 'mode: direct');
        expect(calls, ['applyConfig']);
        calls.clear();
        rejectNextReload = true;
        await expectLater(
          change('mode: global'),
          throwsA(isA<CoreException>()),
        );
        expect(nativeYaml, 'mode: direct');
        expect(committed, nativeYaml);
        expect(calls, ['applyConfig', 'getVpnState']);
        expect(h.core.vpnActive, isTrue);
        expect(h.core.phase, CorePhase.running);
        await h.core.shutdown();
      },
    );

    for (final initial in [true, false]) {
      testWidgets(
        'new per-app selections survive ${initial ? 'activation' : 'a VPN restart'}',
        (tester) async {
          final settings = AppSettings(
            perAppProxy: true,
            perAppSelected: initial ? ['a'] : [],
          );
          final c = AppController(
            target: CoreTarget.android,
            launcher: _Launcher([session(_Api(), settings)]),
            storage: MemoryStore(),
            streams: _Streams(),
          )..settings = settings;
          addTearDown(c.dispose);
          await c.reconnect();
          if (!initial) await c.togglePower();
          appliedPackages.clear();
          establishing = Completer();
          if (initial) {
            unawaited(c.togglePower());
          } else {
            await c.togglePerApp('a');
          }
          await tester.pump(const Duration(milliseconds: 460));
          expect(appliedPackages, [
            ['a'],
          ]);
          await c.togglePerApp('b');
          establishing!.complete();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(appliedPackages, [
            ['a'],
            ['a', 'b'],
          ]);
          expect(c.settings.perAppSelected, appliedPackages.last);
          expect(c.proxyMasterOn, isTrue);
          await c.shutdown();
        },
      );
    }

    test(
      'mode writes never smuggle the next profile past the native reload',
      () async {
        const previous = 'mode: rule\nrules: ["MATCH,DIRECT"]';
        final settings = AppSettings();
        final api = _Api();
        final native = AndroidCoreSession(
          api,
          mixedPort: 7890,
          lease: 'test-lease',
          initialYaml: previous,
          settings: settings,
        );
        final storage = MemoryStore();
        final c =
            AppController(
                target: CoreTarget.android,
                launcher: _Launcher([native]),
                storage: storage,
                streams: _Streams(),
              )
              ..settings = settings
              ..profiles = [
                Profile(
                  id: 'a',
                  name: 'a',
                  rawYaml: previous,
                  updatedAt: DateTime(2026),
                ),
                Profile(
                  id: 'b',
                  name: 'b',
                  rawYaml: 'rules: ["MATCH,REJECT"]',
                  updatedAt: DateTime(2026),
                ),
              ]
              ..activeProfileId = 'a';
        addTearDown(c.dispose);
        await c.reconnect();
        calls.clear();
        final applied = Completer<void>();
        final pending = Completer<void>();
        modeCommand = (mode) async {
          applied.complete();
          await pending.future;
        };
        final mode = c.setMode('global');
        final selection = c.selectProfile('b');
        await applied.future;
        expect(c.activeProfileId, 'a');
        expect(tryParseYamlMap(nativeYaml)!['rules'], ['MATCH,DIRECT']);
        pending.complete();
        await Future.wait([mode, selection]);
        final finalYaml = nativeYaml;
        expect(c.activeProfileId, 'b');
        expect(tryParseYamlMap(finalYaml)!['rules'], ['MATCH,REJECT']);
        expect(tryParseYamlMap(finalYaml)!['mode'], 'global');
        expect(calls, ['setMode', 'applyConfig']);
        modeCommand = (_) async =>
            throw PlatformException(code: 'mode', message: 'rejected');
        await c.setMode('rule');
        expect(nativeYaml, finalYaml);
        expect(c.settings.mode, 'global');

        await c.shutdown();
      },
    );

    testWidgets('detaching during VPN consent cannot enable a late VPN', (
      tester,
    ) async {
      final settings = AppSettings();
      final api = _Api();
      final h = _Harness(CoreTarget.android, [session(api, settings)]);
      h.store.value = settings;
      await h.core.start();
      permission = Completer();
      final toggle = h.core.toggleMaster();
      await tester.pump();
      expect(calls.last, 'prepareVpn');
      h.core.dispose();
      permission!.complete(true);
      await toggle;
      expect(calls, isNot(contains('setVpnEnabled')));
      expect(calls, isNot(contains('stopVpn')));
      expect(api.closes, 1);
      expect(h.core.phase, CorePhase.closed);
    });

    testWidgets('detaching an Activity leaves its existing VPN alone', (
      tester,
    ) async {
      vpn = true;
      final settings = AppSettings(proxyEnabled: true);
      final api = _Api();
      final h = _Harness(CoreTarget.android, [session(api, settings)]);
      h.store.value = settings;
      await h.core.start();
      expect(h.core.vpnActive, isTrue);
      h.core.dispose();
      final count = calls.length;
      await tester.pump(const Duration(seconds: 15));
      expect(calls, hasLength(count));
      expect(calls, isNot(contains('stopVpn')));
      expect(vpn, isTrue);
      expect(api.closes, 1);
    });

    testWidgets(
      'detaching mid native VPN switch still persists the applied state',
      (tester) async {
        final storage = MemoryStore();
        final settings = AppSettings();
        final native = session(_Api(), settings);
        final c = AppController(
          target: CoreTarget.android,
          launcher: _Launcher([native]),
          storage: storage,
          streams: _Streams(),
        )..settings = settings;
        await c.reconnect();
        expect(c.proxyMasterOn, isFalse);
        establishing = Completer();
        final switching = c.togglePower();
        await tester.pump();
        expect(calls.last, 'setVpnEnabled');
        c.dispose();
        establishing!.complete();
        await switching;
        await tester.pump();
        final saved =
            jsonDecode(storage.values['cx_settings_v1']!)
                as Map<String, dynamic>;
        expect(saved['proxyEnabled'], isTrue);
        expect(settings.proxyEnabled, isTrue);
      },
    );

    testWidgets(
      'VPN rejection leaves the recovered local core running through health checks',
      (tester) async {
        final settings = AppSettings();
        final h = _Harness(CoreTarget.android, [session(_Api(), settings)]);
        h.store.value = settings;
        await h.core.start();
        rejectVpn = true;
        await h.core.toggleMaster();
        await tester.pump(const Duration(seconds: 5));
        await tester.pump(const Duration(seconds: 5));
        expect(h.core.running, isTrue);
        expect(h.core.vpnActive, isFalse);
        expect(h.errors, ['VPN failed']);
        expect(calls, isNot(contains('stopVpn')));
        rejectVpn = false;
        await h.core.toggleMaster();
        expect(h.core.vpnActive, isTrue);
        vpn = false;
        await tester.pump(const Duration(seconds: 5));
        expect(h.core.vpnActive, isFalse);
        await h.core.shutdown();
      },
    );
  });
}
