import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../platform/file_saver.dart';
import '../utils/file_utils.dart';
import 'fast_downloader.dart';
import 'transfer_models.dart';

typedef TransferProgressCallback = void Function(int bytes, int totalBytes);

/// Handles pairing, listing files and downloading from a ShareCare sender.
/// Saving is delegated to the platform-specific FileSaver.
///
/// Downloads go through [FastDownloader]: large files use several parallel
/// connections, writes are batched, and a dropped connection resumes instead
/// of failing the file.
class ReceiverService {
  ReceiverService({
    required this.pairing,
    required this.fileSaver,
    this.connectTimeout = const Duration(seconds: 8),
    this.responseTimeout = const Duration(seconds: 30),
    this.idleTimeout = const Duration(seconds: 30),
    this.maxConnections = 4,
  });

  final PairingInfo pairing;
  final FileSaver fileSaver;

  final Duration connectTimeout;
  final Duration responseTimeout;
  final Duration idleTimeout;

  /// Parallel connections used for one large file.
  final int maxConnections;

  HttpClient? _downloadClient;
  FastDownloader? _downloader;
  bool _cancelRequested = false;

  bool get isDownloading => _downloadClient != null;

  Uri _uri(String path, [Map<String, String>? extra]) {
    return Uri(
      scheme: 'http',
      host: pairing.host,
      port: pairing.port,
      path: path,
      queryParameters: <String, String>{'token': pairing.token, ...?extra},
    );
  }

  /// Verifies that the sender accepts the pairing information.
  Future<void> pair() async {
    final Map<String, dynamic> result = await _getJson('/pair');

    if (result['status'] != 'paired') {
      throw const TransferException(
        'The sending device did not confirm pairing.',
      );
    }
  }

  /// Retrieves files available from the paired sender.
  Future<List<ReceivedFile>> fetchFiles() async {
    final Map<String, dynamic> result = await _getJson('/files');
    final dynamic rawFiles = result['files'];

    if (rawFiles is! List) {
      throw const TransferException(
        'The sending device returned an invalid file list.',
      );
    }

    final List<ReceivedFile> files = <ReceivedFile>[];

    for (final dynamic item in rawFiles) {
      if (item is Map<String, dynamic>) {
        try {
          files.add(ReceivedFile.fromJson(item));
        } catch (_) {
          throw const TransferException(
            'The sending device returned an invalid file list.',
          );
        }
      }
    }

    return files;
  }

  /// Downloads a file, verifies the byte count and saves it using FileSaver.
  ///
  /// [commitHandler] replaces the normal save step, for example to unpack a
  /// folder archive instead of storing the ZIP.
  Future<SaveResult> receiveFile(
    ReceivedFile file, {
    TransferProgressCallback? onProgress,
    void Function(String safeName)? onDownloaded,
    Future<SaveResult> Function(StagedFile staged, String safeName)?
        commitHandler,
  }) async {
    if (_downloadClient != null) {
      throw const TransferException('Another download is already in progress.');
    }

    _cancelRequested = false;

    final String safeName = safeReceivedFileName(file.name);

    final HttpClient client = HttpClient()
      ..connectionTimeout = connectTimeout
      // Keep connections open between blocks so each block does not pay for
      // a new TCP handshake.
      ..idleTimeout = const Duration(seconds: 60);

    _downloadClient = client;

    StagedFile? staged;

    try {
      staged = await fileSaver.createStagedFile(safeName);

      final FastDownloader downloader = FastDownloader(
        client: client,
        uri: _uri('/download', <String, String>{'id': file.id}),
        target: staged.file,
        expectedSize: file.size,
        onProgress: onProgress,
        maxConnections: maxConnections,
        responseTimeout: responseTimeout,
        idleTimeout: idleTimeout,
      );

      _downloader = downloader;

      await downloader.run();

      onDownloaded?.call(safeName);

      return await (commitHandler ?? fileSaver.commit)(staged, safeName);
    } on TransferException {
      if (_cancelRequested) {
        throw const TransferCancelledException();
      }

      rethrow;
    } catch (error) {
      if (_cancelRequested) {
        throw const TransferCancelledException();
      }

      throw _toTransferException(error);
    } finally {
      _downloader = null;
      _downloadClient = null;
      client.close(force: true);
      await staged?.discard();
    }
  }

  /// Requests cancellation of the current download.
  void cancelDownload() {
    _cancelRequested = true;
    _downloader?.cancel();
    _downloadClient?.close(force: true);
  }

  void dispose() {
    cancelDownload();
  }

  Future<Map<String, dynamic>> _getJson(String path) async {
    final HttpClient client = HttpClient()..connectionTimeout = connectTimeout;

    try {
      final HttpClientRequest request = await client.getUrl(_uri(path));

      final HttpClientResponse response = await request.close().timeout(
        responseTimeout,
      );

      final String body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(responseTimeout);

      dynamic decoded;

      try {
        decoded = jsonDecode(body);
      } on FormatException {
        decoded = null;
      }

      if (response.statusCode != HttpStatus.ok) {
        final String reason = decoded is Map<String, dynamic>
            ? (decoded['error']?.toString() ?? 'Request failed')
            : 'Request failed (${response.statusCode})';

        throw TransferException(
          FastDownloader.describeStatus(response.statusCode, reason),
        );
      }

      if (decoded is! Map<String, dynamic>) {
        throw const TransferException(
          'The sending device sent an unexpected response.',
        );
      }

      return decoded;
    } on TransferException {
      rethrow;
    } catch (error) {
      throw _toTransferException(error);
    } finally {
      client.close(force: true);
    }
  }

  TransferException _toTransferException(Object error) {
    if (error is TransferException) {
      return error;
    }

    if (error is TimeoutException) {
      return TransferException(
        'The sending device stopped responding. Check that both devices '
        'are on the same network and that sharing is still running.',
        cause: error,
      );
    }

    if (error is SocketException) {
      return TransferException(
        'Could not reach the sending device. Check the network, confirm '
        'that sharing is running, and check the device firewall permissions.',
        cause: error,
      );
    }

    if (error is HttpException) {
      return TransferException(
        'The connection was interrupted: ${error.message}',
        cause: error,
      );
    }

    if (error is FileSystemException) {
      final int? code = error.osError?.errorCode;

      if (code == 112 || code == 39 || code == 28) {
        return TransferException(
          'There is not enough free space to save this file.',
          cause: error,
        );
      }

      return TransferException(
        'Could not write the file: ${error.message}',
        cause: error,
      );
    }

    return TransferException('The transfer failed: $error', cause: error);
  }
}