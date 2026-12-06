import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'transfer_models.dart';

/// Called (throttled) with the bytes written to disk so far and the total.
typedef DownloadProgress = void Function(int writtenBytes, int totalBytes);

/// Turns a non-success HTTP answer into an error that can be shown to the user.
typedef StatusErrorBuilder = TransferException Function(
  int statusCode,
  String body,
);

/// Serialises async work. A [RandomAccessFile] allows only one pending async
/// operation, and every write is a "seek + write" pair, so parallel workers
/// must take turns.
class _Lock {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final Completer<T> done = Completer<T>();
    final Future<void> previous = _tail;

    _tail = done.future.then<void>((_) {}, onError: (Object _) {});

    previous.then((_) async {
      try {
        done.complete(await action());
      } catch (error, stack) {
        done.completeError(error, stack);
      }
    });

    return done.future;
  }
}

/// Where the next byte of a block has to be written.
class _Cursor {
  _Cursor(this.position);

  int position;
}

/// The connection ended before the whole block arrived. Safe to retry.
class _ShortTransfer implements Exception {
  const _ShortTransfer();
}

/// Downloads one file from a ShareCare sender as fast as the network allows.
///
/// Why this is faster than a single `HttpClient` stream:
///  * Large files are split into 8 MB blocks that are fetched over several
///    connections at once (HTTP `Range`). One TCP stream on Wi-Fi rarely
///    reaches the link speed; four usually do.
///  * Bytes are collected into 512 KB buffers and written with one disk call
///    instead of one call per 16-64 KB network chunk.
///  * Progress callbacks are throttled, so the UI thread (which is also the
///    thread that reads the sockets) is not flooded with rebuilds.
///  * A dropped connection resumes from the last written byte instead of
///    failing the whole file.
///
/// It still works with an older sender that ignores `Range`: that sender
/// answers 200 with the whole file and the download falls back to one stream.
class FastDownloader {
  FastDownloader({
    required this.client,
    required this.uri,
    required this.target,
    required this.expectedSize,
    this.onProgress,
    this.statusError,
    this.maxConnections = 4,
    this.responseTimeout = const Duration(seconds: 30),
    this.idleTimeout = const Duration(seconds: 30),
  });

  /// Size of one ranged request.
  static const int blockSize = 8 * 1024 * 1024;

  /// Files smaller than this use a single connection.
  static const int parallelThreshold = 16 * 1024 * 1024;

  static const int _flushThreshold = 512 * 1024;
  static const int _maxAttempts = 4;
  static const int _reportIntervalMs = 100;

  static const String _changedMessage =
      'The file changed on the sending device after it was selected. '
      'Ask the sender to select it again.';

  final HttpClient client;
  final Uri uri;
  final File target;
  final int expectedSize;
  final DownloadProgress? onProgress;
  final StatusErrorBuilder? statusError;
  final int maxConnections;
  final Duration responseTimeout;
  final Duration idleTimeout;

  final _Lock _lock = _Lock();
  final Stopwatch _clock = Stopwatch();

  RandomAccessFile? _file;
  int _written = 0;
  int _lastReportMs = -1000;
  bool _cancelled = false;
  bool _aborted = false;
  Object? _failure;
  StackTrace? _failureStack;

  /// Stops the download. [run] then throws.
  void cancel() {
    _cancelled = true;
    _abort();
  }

  /// Downloads into [target]. Throws a [TransferException] or an I/O error;
  /// the caller removes a partial file.
  Future<void> run() async {
    _clock
      ..reset()
      ..start();

    final RandomAccessFile raf = await target.open(mode: FileMode.write);
    _file = raf;

    try {
      if (expectedSize > 0) {
        if (expectedSize < parallelThreshold || maxConnections < 2) {
          await _downloadBlock(0, expectedSize, plainFirst: true);
        } else {
          await _downloadParallel();
        }
      }

      await raf.flush();
    } finally {
      _file = null;

      try {
        await raf.close();
      } catch (_) {
        // The download result is already decided; a close error adds nothing.
      }
    }

    _report(force: true);

    final int actual = await target.length();

    if (_written != expectedSize || actual != expectedSize) {
      throw TransferException(
        'File size mismatch. Expected $expectedSize bytes, '
        'received $_written bytes.',
      );
    }
  }

  // -------------------------------------------------------------------------
  // Parallel download
  // -------------------------------------------------------------------------

  Future<void> _downloadParallel() async {
    final int blockCount = (expectedSize + blockSize - 1) ~/ blockSize;

    // The first request doubles as a probe: a 206 answer means the sender
    // understands Range; a 200 answer means it is an older sender.
    HttpClientResponse? opened;

    for (int attempt = 1;; attempt++) {
      try {
        opened = await _open(0, blockSize - 1, ranged: true);
        break;
      } catch (error) {
        if (_cancelled || !_isRetryable(error) || attempt >= _maxAttempts) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: 300 * attempt));
      }
    }

    final HttpClientResponse probe = opened;

    if (probe.statusCode == HttpStatus.ok) {
      _check(probe, 0, expectedSize - 1, ranged: false);
      final _Cursor cursor = _Cursor(0);
      await _pump(probe, cursor, expectedSize);
      return;
    }

    _check(probe, 0, blockSize - 1, ranged: true);

    int nextBlock = 1;

    Future<void> worker(HttpClientResponse? first) async {
      try {
        HttpClientResponse? preopened = first;

        while (!_aborted) {
          final int index;

          if (preopened != null) {
            index = 0;
          } else if (nextBlock < blockCount) {
            index = nextBlock++;
          } else {
            break;
          }

          final int start = index * blockSize;
          final int end = math.min(start + blockSize, expectedSize);

          await _downloadBlock(start, end, preopened: preopened);
          preopened = null;
        }
      } catch (error, stack) {
        _fail(error, stack);
      }
    }

    final int workers = math.min(maxConnections, blockCount);

    await Future.wait(<Future<void>>[
      for (int i = 0; i < workers; i++) worker(i == 0 ? probe : null),
    ]);

    final Object? failure = _failure;

    if (failure != null) {
      Error.throwWithStackTrace(failure, _failureStack ?? StackTrace.current);
    }
  }

  void _fail(Object error, StackTrace stack) {
    _failure ??= error;
    _failureStack ??= stack;
    _abort();
  }

  void _abort() {
    if (_aborted) return;
    _aborted = true;
    client.close(force: true);
  }

  // -------------------------------------------------------------------------
  // One block (with resume)
  // -------------------------------------------------------------------------

  /// Downloads bytes [start, end). With [plainFirst] the first request has no
  /// Range header, so a single-stream download works with any sender.
  Future<void> _downloadBlock(
    int start,
    int end, {
    HttpClientResponse? preopened,
    bool plainFirst = false,
  }) async {
    final _Cursor cursor = _Cursor(start);
    HttpClientResponse? response = preopened;
    bool firstRequest = true;
    int attempt = 0;
    int lastPosition = start;

    while (true) {
      attempt++;

      try {
        if (response == null) {
          final bool plain = plainFirst && firstRequest;
          firstRequest = false;

          response = await _open(cursor.position, end - 1, ranged: !plain);
          _check(response, cursor.position, end - 1, ranged: !plain);
        }

        await _pump(response, cursor, end);
        return;
      } catch (error) {
        response = null;

        if (cursor.position > lastPosition) {
          // Made progress before failing: this is a new problem, not the
          // same one repeating.
          attempt = 0;
          lastPosition = cursor.position;
        }

        if (_aborted ||
            _cancelled ||
            !_isRetryable(error) ||
            attempt >= _maxAttempts) {
          rethrow;
        }

        await Future<void>.delayed(Duration(milliseconds: 300 * attempt));
      }
    }
  }

  bool _isRetryable(Object error) {
    return error is SocketException ||
        error is HttpException ||
        error is TimeoutException ||
        error is _ShortTransfer;
  }

  // -------------------------------------------------------------------------
  // HTTP
  // -------------------------------------------------------------------------

  Future<HttpClientResponse> _open(
    int start,
    int endInclusive, {
    required bool ranged,
  }) async {
    final HttpClientRequest request = await client.getUrl(uri);

    if (ranged) {
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$endInclusive');
    }

    final HttpClientResponse response = await request.close().timeout(
      responseTimeout,
    );

    if (response.statusCode != HttpStatus.ok &&
        response.statusCode != HttpStatus.partialContent) {
      final String body = await response
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(responseTimeout);

      throw (statusError ?? defaultStatusError)(response.statusCode, body);
    }

    return response;
  }

  /// Makes sure the answer is the bytes that were asked for.
  void _check(
    HttpClientResponse response,
    int start,
    int endInclusive, {
    required bool ranged,
  }) {
    final int wanted = endInclusive - start + 1;

    if (ranged && response.statusCode != HttpStatus.partialContent) {
      throw const TransferException(
        'The sending device cannot resume a transfer. '
        'Start the transfer again.',
      );
    }

    if (!ranged && response.statusCode != HttpStatus.ok) {
      throw const TransferException(
        'The sending device sent an unexpected response.',
      );
    }

    if (response.contentLength >= 0 && response.contentLength != wanted) {
      throw const TransferException(_changedMessage);
    }

    if (ranged) {
      final String? contentRange = response.headers.value(
        HttpHeaders.contentRangeHeader,
      );
      final RegExpMatch? match = contentRange == null
          ? null
          : RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(
              contentRange.trim(),
            );

      if (match != null) {
        final int? from = int.tryParse(match.group(1)!);
        final String total = match.group(3)!;

        if (from != start ||
            (total != '*' && int.tryParse(total) != expectedSize)) {
          throw const TransferException(_changedMessage);
        }
      }
    }
  }

  // -------------------------------------------------------------------------
  // Network -> disk
  // -------------------------------------------------------------------------

  /// Copies [response] to the file starting at [cursor], up to [end].
  Future<void> _pump(
    HttpClientResponse response,
    _Cursor cursor,
    int end,
  ) async {
    final BytesBuilder buffer = BytesBuilder();

    await for (final List<int> chunk in response.timeout(idleTimeout)) {
      if (cursor.position + buffer.length + chunk.length > end) {
        throw const TransferException(
          'The sending device sent more data than expected.',
        );
      }

      buffer.add(chunk);

      if (buffer.length >= _flushThreshold) {
        await _flush(buffer, cursor);
      }
    }

    if (buffer.length > 0) {
      await _flush(buffer, cursor);
    }

    if (cursor.position != end) {
      throw const _ShortTransfer();
    }
  }

  Future<void> _flush(BytesBuilder buffer, _Cursor cursor) async {
    final RandomAccessFile? raf = _file;

    if (raf == null) {
      throw const TransferException('The transfer was stopped.');
    }

    final Uint8List data = buffer.takeBytes();
    final int at = cursor.position;

    await _lock.run<void>(() async {
      await raf.setPosition(at);
      await raf.writeFrom(data);
    });

    cursor.position += data.length;
    _written += data.length;
    _report();
  }

  void _report({bool force = false}) {
    final DownloadProgress? callback = onProgress;
    if (callback == null) return;

    final int now = _clock.elapsedMilliseconds;

    if (force || now - _lastReportMs >= _reportIntervalMs) {
      _lastReportMs = now;
      callback(_written, expectedSize);
    }
  }

  // -------------------------------------------------------------------------
  // Shared error text
  // -------------------------------------------------------------------------

  static TransferException defaultStatusError(int statusCode, String body) {
    return TransferException(describeStatus(statusCode, extractError(body)));
  }

  static String describeStatus(int statusCode, String reason) {
    if (statusCode == HttpStatus.unauthorized) {
      return 'The sending device rejected the pairing code. '
          'Start sharing again and use the new code.';
    }

    if (statusCode == HttpStatus.forbidden) {
      return 'The sending device has not accepted this connection yet. '
          'Connect again.';
    }

    return 'The sending device reported an error ($statusCode): $reason';
  }

  static String extractError(String body) {
    try {
      final dynamic decoded = jsonDecode(body);

      if (decoded is Map<String, dynamic> && decoded['error'] != null) {
        return decoded['error'].toString();
      }
    } catch (_) {
      // The response wasn't JSON.
    }

    return 'Request failed';
  }
}