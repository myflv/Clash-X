import '../../models/models.dart';
import '../../services/android_vpn.dart' show AndroidSessionSuperseded;
import '../../services/mihomo_api.dart';
import '../../utils/format.dart';
import 'core_session.dart';

enum RecoveryAction { retry, waitForForeground, manual, login, superseded }

/// A failed launch, a lost process and a failed control request are different
/// events. The supervisor filters control failures before they get here.
class RecoveryPolicy {
  RecoveryPolicy(this.target, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  /// Non-launch exits inside this window exhaust automatic recovery, even if
  /// each run survived long enough to be called stable. A core that crashes
  /// every minute would otherwise restart (and re-prompt for elevation and
  /// suspend/restore the system proxy) forever.
  static const exitWindow = Duration(minutes: 5);
  static const maxExitsInWindow = 3;

  final CoreTarget target;
  final DateTime Function() _now;
  bool _connected = false;
  int _failedLaunches = 0;
  int _shortLivedExits = 0;
  final List<DateTime> _recentExits = [];
  bool _reattach = false;
  bool _foreground = true;
  bool _needsLogin = false;

  bool get needsLogin => _needsLogin;
  bool get canRetry =>
      !_needsLogin && (target != CoreTarget.android || _foreground);
  bool get waitingForService => _reattach && _foreground;

  void setForeground(bool value) => _foreground = value;
  void expireLogin() {
    _needsLogin = true;
    _connected = false;
  }

  void requestStart() {
    _needsLogin = false;
    _failedLaunches = 0;
    _shortLivedExits = 0;
    _recentExits.clear();
  }

  /// Stability resets the consecutive-exit counter and the restart backoff,
  /// but not the time-window budget: surviving ~15 seconds of health checks
  /// between crashes must not refill it.
  void stable() => _shortLivedExits = 0;

  void stop() {
    _reattach = false;
    _connected = false;
  }

  void lostService() => _reattach = true;

  void connected() {
    _connected = true;
    _failedLaunches = 0;
    _reattach = false;
  }

  bool get _exitBudgetExhausted => _recentExits.length >= maxExitsInWindow;

  RecoveryAction failure(
    Object error, {
    required bool launch,
    required bool cleanupPending,
  }) {
    if (cleanupPending) return RecoveryAction.manual;
    switch (target) {
      case CoreTarget.android:
        if (error is AndroidSessionSuperseded) return RecoveryAction.superseded;
        if (!_reattach) return RecoveryAction.manual;
        return _foreground
            ? RecoveryAction.retry
            : RecoveryAction.waitForForeground;
      case CoreTarget.desktop:
        if (launch) {
          _failedLaunches++;
        } else {
          _shortLivedExits++;
          final now = _now();
          _recentExits
            ..removeWhere((exit) => now.difference(exit) >= exitWindow)
            ..add(now);
        }
        if (error is FormatException ||
            error is CoreStartupRejected ||
            _shortLivedExits >= 3 ||
            _exitBudgetExhausted ||
            _failedLaunches >= 3) {
          return RecoveryAction.manual;
        }
        return RecoveryAction.retry;
      case CoreTarget.web:
        if (error is ApiException && error.statusCode == 401) expireLogin();
        if (needsLogin) return RecoveryAction.login;
        if (!_connected && error is ApiException && error.statusCode == 404) {
          return RecoveryAction.manual;
        }
        return RecoveryAction.retry;
    }
  }

  String describe(Object error) {
    if (target == CoreTarget.desktop &&
        (_shortLivedExits >= 3 || _exitBudgetExhausted)) {
      return '内核连续异常退出，已暂停自动重启，请检查日志后重试';
    }
    if (needsLogin) return '需要登录：请打开启动日志中的登录链接';
    if (target == CoreTarget.web && error is ApiException) {
      if (error.statusCode == 404) {
        return '未找到 Clash-X Web 后端，请启动 clashx-web 服务';
      }
      if (error.isTimeout) return '连接 Clash-X 服务超时，请确认服务仍在运行且未被本机代理拦截';
    }
    return errorText(error);
  }
}
