import 'package:clashx/models/models.dart' show CoreStopped;
import 'package:clashx/state/core/core_session.dart' show CoreTarget;
import 'package:clashx/state/core/recovery_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('desktop exit time-window budget', () {
    late DateTime now;
    late RecoveryPolicy policy;

    setUp(() {
      now = DateTime(2026, 12, 22, 20);
      policy = RecoveryPolicy(CoreTarget.desktop, now: () => now);
      policy.requestStart();
    });

    RecoveryAction exit() => policy.failure(
      CoreStopped('内核已退出'),
      launch: false,
      cleanupPending: false,
    );

    test('stable runs do not refill the window budget', () {
      // Each run survives long enough to be called stable (~15s of healthy
      // checks) and then crashes, a minute apart.
      expect(exit(), RecoveryAction.retry);
      now = now.add(const Duration(minutes: 1));
      policy.stable();
      expect(exit(), RecoveryAction.retry);
      now = now.add(const Duration(minutes: 1));
      policy.stable();
      expect(exit(), RecoveryAction.manual);
      expect(
        policy.describe(CoreStopped('内核已退出')),
        contains('暂停自动重启'),
      );
    });

    test('exits older than the window stop counting', () {
      expect(exit(), RecoveryAction.retry);
      now = now.add(const Duration(minutes: 2));
      policy.stable();
      expect(exit(), RecoveryAction.retry);
      // The first exit is now outside the 5-minute window.
      now = now.add(const Duration(minutes: 4));
      policy.stable();
      expect(exit(), RecoveryAction.retry);
    });

    test('an explicit start clears the budget', () {
      expect(exit(), RecoveryAction.retry);
      policy.stable();
      expect(exit(), RecoveryAction.retry);
      policy.stable();
      expect(exit(), RecoveryAction.manual);
      policy.requestStart();
      expect(exit(), RecoveryAction.retry);
    });

    test('launch failures keep their own counter', () {
      for (var i = 0; i < 2; i++) {
        expect(
          policy.failure(
            CoreStopped('启动失败'),
            launch: true,
            cleanupPending: false,
          ),
          RecoveryAction.retry,
        );
      }
      expect(
        policy.failure(
          CoreStopped('启动失败'),
          launch: true,
          cleanupPending: false,
        ),
        RecoveryAction.manual,
      );
    });
  });
}
