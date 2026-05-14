import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:health/health.dart';

/// Repository that handles reading Heart Rate data from Google Health Connect.
///
/// Data flow:
///   Galaxy Watch Active2 → Samsung Health → Health Connect → This class
///
/// This class is self-contained and does NOT modify any existing code.
/// It provides a [heartRateStream] for real-time polling and a
/// [getLatestHeartRate] for one-shot queries.
class HealthConnectRepository {
  // ─────────────────── Singleton ───────────────────
  static final HealthConnectRepository _instance =
      HealthConnectRepository._internal();
  factory HealthConnectRepository() => _instance;
  HealthConnectRepository._internal();

  // ─────────────────── Health Plugin ───────────────────
  final Health _health = Health();

  // ─────────────────── State ───────────────────
  bool _isConfigured = false;
  bool _isAuthorized = false;
  bool _permissionDenied = false; // true after user explicitly denies
  double _lastKnownHeartRate = 0.0; // 0 = no data yet
  Timer? _pollingTimer;
  int _consecutiveFailures = 0;

  // ─────────────────── Stream (Real-time polling) ───────────────────
  final StreamController<double> _heartRateController =
      StreamController<double>.broadcast();

  /// A broadcast stream that emits the latest heart rate value every 5 seconds.
  Stream<double> get heartRateStream => _heartRateController.stream;

  /// Returns the last known heart rate value (cached).
  double get lastKnownHeartRate => _lastKnownHeartRate;

  /// Whether Health Connect permissions have been granted.
  bool get isAuthorized => _isAuthorized;

  // ─────────────────── 0. Configure Health Plugin ───────────────────

  /// Must be called ONCE before any other method.
  /// In health plugin v11+, configure() uses Health Connect automatically on Android.
  Future<void> _ensureConfigured() async {
    if (!_isConfigured) {
      debugPrint('🫀 [HealthConnect] Configuring health plugin...');
      await _health.configure();
      _isConfigured = true;
      debugPrint('🫀 [HealthConnect] ✅ Plugin configured.');
    }
  }

  // ─────────────────── 1. Check Health Connect Status ───────────────────

  /// Checks if Health Connect is installed and available on the device.
  Future<bool> checkHealthConnectAvailable() async {
    await _ensureConfigured();
    try {
      final available = await _health.isHealthConnectAvailable();
      debugPrint('🫀 [HealthConnect] Health Connect available: $available');

      if (!available) {
        debugPrint('🫀 [HealthConnect] ❌ Health Connect NOT available.');
        debugPrint('🫀 [HealthConnect] ℹ️  User needs to install Health Connect from Play Store.');
      }

      return available;
    } catch (e) {
      debugPrint('🫀 [HealthConnect] ❌ Error checking availability: $e');
      return false;
    }
  }

  // ─────────────────── 2. Request Permissions ───────────────────

  /// Requests READ permission for Heart Rate from Health Connect.
  /// Returns `true` if permission was granted, `false` otherwise.
  Future<bool> requestPermissions() async {
    await _ensureConfigured();
    debugPrint('🫀 [HealthConnect] ── Permission Request ──');

    try {
      // Step 1: Check if Health Connect is available
      final available = await checkHealthConnectAvailable();
      if (!available) {
        debugPrint('🫀 [HealthConnect] ❌ Cannot request permissions — Health Connect not installed.');
        return false;
      }

      // Step 2: Check if we already have permission
      final types = [HealthDataType.HEART_RATE];
      final permissions = [HealthDataAccess.READ];

      final alreadyGranted = await _health.hasPermissions(types, permissions: permissions);
      debugPrint('🫀 [HealthConnect] Already has permissions: $alreadyGranted');

      if (alreadyGranted == true) {
        _isAuthorized = true;
        debugPrint('🫀 [HealthConnect] ✅ Permissions already granted — skipping request.');
        return true;
      }

      // Step 3: Request permissions
      debugPrint('🫀 [HealthConnect] Requesting HEART_RATE READ permission...');
      final granted = await _health.requestAuthorization(
        types,
        permissions: permissions,
      );

      _isAuthorized = granted;
      debugPrint('🫀 [HealthConnect] Permission result: ${granted ? "✅ GRANTED" : "❌ DENIED"}');

      if (!granted) {
        debugPrint('🫀 [HealthConnect] ℹ️  User denied permission.');
        debugPrint('🫀 [HealthConnect] ℹ️  Go to: Settings → Apps → Health Connect → Permissions → smart_trainer → Enable Heart Rate');
      }

      return granted;
    } catch (e) {
      debugPrint('🫀 [HealthConnect] ❌ Permission error: $e');
      _isAuthorized = false;
      return false;
    }
  }

  // ─────────────────── 3. Fetch Latest Heart Rate ───────────────────

  /// Queries Health Connect for the most recent Heart Rate data point
  /// from the last [lookbackMinutes] minutes.
  ///
  /// Returns the latest BPM as a [double], or 0.0 if no data found.
  Future<double> getLatestHeartRate({int lookbackMinutes = 10080}) async {  // 7 days = 10080 min
    await _ensureConfigured();
    debugPrint('🫀 ─────────────────────────────────────────');
    debugPrint('🫀 [HealthConnect] Fetching heart rate data...');
    debugPrint('🫀 [HealthConnect]   → Lookback: last $lookbackMinutes minutes');
    debugPrint('🫀 [HealthConnect]   → isAuthorized: $_isAuthorized');

    // If not authorized yet, try to request permission first (but only once).
    if (!_isAuthorized) {
      if (_permissionDenied) {
        debugPrint('🫀 [HealthConnect]   → Permission was previously denied. Skipping request.');
        return _lastKnownHeartRate;
      }
      debugPrint('🫀 [HealthConnect]   → Not authorized — requesting permissions...');
      final granted = await requestPermissions();
      if (!granted) {
        _permissionDenied = true;
        debugPrint('🫀 [HealthConnect]   → ❌ Permission denied. Will NOT retry automatically.');
        debugPrint('🫀 [HealthConnect]   → Returning cached: $_lastKnownHeartRate BPM');
        return _lastKnownHeartRate;
      }
    }

    try {
      // Define the time range: from [lookbackMinutes] ago until now.
      final now = DateTime.now();
      final start = now.subtract(Duration(minutes: lookbackMinutes));

      debugPrint('🫀 [HealthConnect]   → Time range: ${start.toIso8601String()} → ${now.toIso8601String()}');

      // Query Health Connect for HEART_RATE data.
      final dataPoints = await _health.getHealthDataFromTypes(
        types: [HealthDataType.HEART_RATE],
        startTime: start,
        endTime: now,
      );

      debugPrint('🫀 [HealthConnect]   → Raw data points: ${dataPoints.length}');

      if (dataPoints.isEmpty) {
        _consecutiveFailures++;
        debugPrint('🫀 [HealthConnect]   → ⚠️ No data found in ${lookbackMinutes}min window.');
        debugPrint('🫀 [HealthConnect]   → Consecutive empty reads: $_consecutiveFailures');
        debugPrint('🫀 [HealthConnect]   → Possible causes:');
        debugPrint('🫀 [HealthConnect]       1. Samsung Health not syncing to Health Connect');
        debugPrint('🫀 [HealthConnect]       2. Watch not connected or not worn');
        debugPrint('🫀 [HealthConnect]       3. No heart rate recorded in the last ${lookbackMinutes}min');
        debugPrint('🫀 [HealthConnect]   → Returning cached: $_lastKnownHeartRate BPM');
        return _lastKnownHeartRate;
      }

      // Remove duplicates that Health Connect may return.
      final cleanData = _health.removeDuplicates(dataPoints);
      debugPrint('🫀 [HealthConnect]   → After dedup: ${cleanData.length} unique point(s)');

      // Sort by date (most recent last).
      cleanData.sort((a, b) => a.dateFrom.compareTo(b.dateFrom));

      // Log last 5 data points for debugging
      debugPrint('🫀 [HealthConnect]   → Recent data points:');
      final startIdx = cleanData.length > 5 ? cleanData.length - 5 : 0;
      for (int i = startIdx; i < cleanData.length; i++) {
        final p = cleanData[i];
        final val = (p.value as NumericHealthValue).numericValue;
        debugPrint('🫀 [HealthConnect]       [$i] $val BPM at ${p.dateFrom} (source: ${p.sourceName})');
      }

      // Get the most recent value.
      final latestPoint = cleanData.last;
      final heartRate = (latestPoint.value as NumericHealthValue).numericValue.toDouble();

      _consecutiveFailures = 0; // reset on success
      debugPrint('🫀 [HealthConnect]   → ✅ Latest HR: $heartRate BPM');
      debugPrint('🫀 [HealthConnect]   → Source: ${latestPoint.sourceName}');
      debugPrint('🫀 [HealthConnect]   → Recorded at: ${latestPoint.dateFrom}');

      // Cache it for future fallback.
      _lastKnownHeartRate = heartRate;

      return heartRate;
    } catch (e, stackTrace) {
      _consecutiveFailures++;
      debugPrint('🫀 [HealthConnect] ❌ Query error: $e');
      debugPrint('🫀 [HealthConnect] ❌ Stack trace: $stackTrace');
      debugPrint('🫀 [HealthConnect]   → Returning cached: $_lastKnownHeartRate BPM');
      return _lastKnownHeartRate;
    }
  }

  // ─────────────────── 4. Real-time Polling ───────────────────

  /// Starts polling Health Connect every [intervalSeconds] seconds.
  void startPolling({int intervalSeconds = 5}) {
    debugPrint('🫀 [HealthConnect] ══════════════════════════════════════');
    debugPrint('🫀 [HealthConnect] Starting real-time polling (every ${intervalSeconds}s)...');
    debugPrint('🫀 [HealthConnect] ══════════════════════════════════════');

    // Stop any existing timer first.
    stopPolling();

    // Immediately fetch once.
    _fetchAndEmit();

    // Then set up periodic polling.
    _pollingTimer = Timer.periodic(
      Duration(seconds: intervalSeconds),
      (_) => _fetchAndEmit(),
    );
  }

  /// Stops the periodic polling.
  void stopPolling() {
    if (_pollingTimer != null) {
      debugPrint('🫀 [HealthConnect] Stopping real-time polling.');
      _pollingTimer?.cancel();
      _pollingTimer = null;
    }
  }

  /// Internal: fetches latest HR and pushes to stream.
  Future<void> _fetchAndEmit() async {
    final hr = await getLatestHeartRate();
    if (!_heartRateController.isClosed) {
      _heartRateController.add(hr);
      debugPrint('🫀 [HealthConnect] 📡 Emitted to stream: $hr BPM');
    }
  }

  // ─────────────────── 5. Cleanup ───────────────────

  /// Releases all resources. Call when done (e.g., app shutdown).
  void dispose() {
    stopPolling();
    _heartRateController.close();
    debugPrint('🫀 [HealthConnect] Disposed.');
  }
}
