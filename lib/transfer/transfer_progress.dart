import 'dart:math' as math;

class _Sample {
  const _Sample(this.ms, this.bytes);

  final int ms;
  final int bytes;
}

/// Tracks a multi-file transfer: cumulative progress, per-file progress,
/// current speed and the estimated time left.
///
/// Usage per queue:
///   final tracker = TransferTracker(totalBytes: ..., totalFiles: ...);
///   tracker.startFile(name, size);   // before each file
///   tracker.updateCurrent(bytes);    // from the download progress callback
///   tracker.finishFile();            // file downloaded
///   tracker.abandonFile();           // file failed or was cancelled
class TransferTracker {
  TransferTracker({required this.totalBytes, required this.totalFiles}) {
    _clock.start();
    _samples.add(const _Sample(0, 0));
  }

  /// Speed is measured over this sliding window, so it follows the real
  /// network speed without jumping on every chunk.
  static const int _windowMs = 5000;

  /// No ETA is shown until the transfer has run for this long.
  static const int _minEtaMs = 1500;

  final int totalFiles;

  final Stopwatch _clock = Stopwatch();
  final List<_Sample> _samples = <_Sample>[];

  int _completedBytes = 0;
  int _finishedFiles = 0;
  int _failedFiles = 0;

  bool _active = false;
  String _currentName = '';
  int _currentBytes = 0;
  int _currentTotal = 0;

  /// Bytes received since the start. Never goes backwards, even when a file
  /// fails, so the speed calculation stays correct.
  int _transferred = 0;

  // ---- Totals --------------------------------------------------------------

  /// Bytes that still have to be (or have been) transferred. Shrinks when a
  /// file is abandoned, so only this class should change it.
  int totalBytes;

  int get overallBytes => _completedBytes + (_active ? _currentBytes : 0);

  int get finishedFiles => _finishedFiles;

  int get failedFiles => _failedFiles;

  /// 1-based number of the file that is being (or will next be) received.
  int get currentIndex => math.min(_finishedFiles + 1, totalFiles);

  double get overallFraction {
    if (totalBytes > 0) {
      return (overallBytes / totalBytes).clamp(0.0, 1.0).toDouble();
    }

    return totalFiles > 0 && _finishedFiles >= totalFiles ? 1.0 : 0.0;
  }

  // ---- Current file --------------------------------------------------------

  String get currentName => _currentName;

  int get currentBytes => _currentBytes;

  int get currentTotal => _currentTotal;

  double get fileFraction {
    if (_currentTotal <= 0) return _active ? 0.0 : 1.0;

    return (_currentBytes / _currentTotal).clamp(0.0, 1.0).toDouble();
  }

  // ---- Speed and time left -------------------------------------------------

  /// Average speed over the last few seconds, in bytes per second.
  double get bytesPerSecond {
    final int now = _clock.elapsedMilliseconds;
    _prune(now);

    final _Sample first = _samples.first;
    final int elapsed = now - first.ms;

    if (elapsed < 250) return 0;

    final int delta = _transferred - first.bytes;

    return delta <= 0 ? 0 : delta * 1000 / elapsed;
  }

  /// Estimated time until every queued file is received, or null while the
  /// speed is still being measured.
  Duration? get eta {
    final int remaining = totalBytes - overallBytes;

    if (remaining <= 0) return Duration.zero;
    if (_clock.elapsedMilliseconds < _minEtaMs) return null;

    final double speed = bytesPerSecond;

    if (speed < 1) return null;

    return Duration(seconds: (remaining / speed).ceil());
  }

  // ---- Updates -------------------------------------------------------------

  void startFile(String name, int size) {
    _active = true;
    _currentName = name;
    _currentTotal = size;
    _currentBytes = 0;
    _addSample();
  }

  void updateCurrent(int bytes) {
    if (!_active) return;

    final int clamped = _currentTotal > 0 ? math.min(bytes, _currentTotal) : bytes;
    final int delta = clamped - _currentBytes;

    if (delta <= 0) return;

    _currentBytes = clamped;
    _transferred += delta;
    _addSample();
  }

  /// The current file was received completely.
  void finishFile() {
    if (!_active) return;

    final int missing = _currentTotal - _currentBytes;

    if (missing > 0) {
      _transferred += missing;
    }

    _currentBytes = _currentTotal;
    _completedBytes += _currentTotal;
    _finishedFiles++;
    _active = false;
    _addSample();
  }

  /// The current file failed or was cancelled. It no longer counts towards
  /// the total, so the overall bar and the ETA stay honest.
  void abandonFile() {
    if (!_active) return;

    totalBytes = math.max(0, totalBytes - _currentTotal);
    _finishedFiles++;
    _failedFiles++;
    _active = false;
  }

  // ---- Internals -----------------------------------------------------------

  void _addSample() {
    final int now = _clock.elapsedMilliseconds;
    _samples.add(_Sample(now, _transferred));
    _prune(now);
  }

  void _prune(int now) {
    while (_samples.length > 1 && _samples[1].ms <= now - _windowMs) {
      _samples.removeAt(0);
    }
  }
}