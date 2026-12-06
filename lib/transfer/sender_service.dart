import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

import 'transfer_models.dart';

/// Where one file is in its transfer to the receiver.
enum SendState { started, progress, completed, failed }

/// One progress update for one file.
///
/// [fileId] is the index of the file in the list given to
/// [LocalSenderService]. It is also the `id` the receiver sees in `/files`.
class SendEvent {
  const SendEvent({
    required this.fileId,
    required this.state,
    required this.sentBytes,
    required this.totalBytes,
  });

  final int fileId;
  final SendState state;
  final int sentBytes;
  final int totalBytes;
}

/// A usable IPv4 or non-link-local IPv6 address and its adapter.
class LocalAddress {
  const LocalAddress({required this.address, required this.interfaceName});

  final String address;
  final String interfaceName;

  /// Text for the address picker, for example `192.168.1.20 (Wi-Fi)`.
  String get label => '$address ($interfaceName)';
}

class _RankedAddress {
  const _RankedAddress(this.address, this.rank, this.familyRank, this.order);

  final LocalAddress address;
  final int rank;
  final int familyRank;
  final int order;
}

/// A file that is ready to be served repeatedly over HTTP.
///
/// Pathless files from mobile document providers are copied into app-managed
/// temporary storage before the server starts. This avoids trying to reuse a
/// one-shot picker stream for a second download or a receiver retry.
class _PreparedSendFile {
  const _PreparedSendFile({
    required this.name,
    required this.file,
    required this.size,
  });

  final String name;
  final File file;
  final int size;
}

/// A parsed `Range: bytes=...` header. [endExclusive] is one past the last
/// byte to send.
class _ByteRange {
  const _ByteRange(this.start, this.endExclusive) : satisfiable = true;

  const _ByteRange.unsatisfiable()
    : start = 0,
      endExclusive = 0,
      satisfiable = false;

  final int start;
  final int endExclusive;
  final bool satisfiable;
}

/// Progress of one file, summed over every request that is serving it.
/// A receiver may download several blocks of the same file at once.
class _SendTally {
  int sent = 0;
  int active = 0;
  int lastReportMs = 0;
  int lastActivityMs = -1;
}

/// Local HTTP server that offers the selected files to one receiver.
///
/// Protocol (unchanged, plus optional ranges): every request carries
/// `?token=...`.
///   GET /health    -> {"app":"ShareCare","status":"ready"}
///   GET /pair      -> {"status":"paired",...}   (unlocks the two routes below)
///   GET /files     -> {"files":[{"id","name","size"}, ...]}
///   GET /download  -> raw bytes of file `id`. A `Range: bytes=a-b` header is
///                     answered with 206, which lets the receiver fetch large
///                     files over several connections and resume after a drop.
///                     Receivers that send no Range header get the whole file
///                     exactly as before.
class LocalSenderService {
  LocalSenderService({required List<PlatformFile> files})
    : _selectedFiles = List<PlatformFile>.unmodifiable(files);

  static const Duration _progressInterval = Duration(milliseconds: 100);

  // Size of each disk read that feeds the socket. The default File.openRead
  // reads 64 KB at a time, which is a lot of event-loop round trips per GB.
  static const int _readChunkSize = 512 * 1024;

  // Adapter names that are usually not the Wi-Fi / Ethernet the other device
  // is on (virtual switches, VPNs, mobile data). They are listed last.
  static const List<String> _virtualContains = <String>[
    'vethernet',
    'vmware',
    'virtualbox',
    'vbox',
    'hyper-v',
    'docker',
    'bluetooth',
    'tailscale',
    'zerotier',
    'vpn',
  ];

  static const List<String> _virtualPrefixes = <String>[
    'rmnet',
    'ccmni',
    'veth',
    'docker',
    'virbr',
    'br-',
    'tun',
    'tap',
    'utun',
  ];

  final List<PlatformFile> _selectedFiles;
  List<_PreparedSendFile>? _preparedFiles;
  Directory? _stagingDirectory;
  bool _filePreparationFailed = false;

  final Map<int, _SendTally> _tallies = <int, _SendTally>{};
  final Stopwatch _uptime = Stopwatch()..start();

  HttpServer? _server;
  bool _supportsIpv6Connections = false;
  String? _token;
  String? _localAddress;
  List<LocalAddress> _candidates = const <LocalAddress>[];
  bool _isPaired = false;

  final StreamController<String> _pairingController =
      StreamController<String>.broadcast();
  final StreamController<SendEvent> _sendController =
      StreamController<SendEvent>.broadcast();

  int? get port => _server?.port;
  String? get token => _token;
  String? get localAddress => _localAddress;
  bool get isRunning => _server != null;
  bool get isPaired => _isPaired;

  /// Every usable IPv4 or non-link-local IPv6 address, best guess first.
  List<LocalAddress> get candidateAddresses =>
      List<LocalAddress>.unmodifiable(_candidates);

  Stream<String> get pairingUpdates => _pairingController.stream;

  /// Progress of each file while a receiver downloads it.
  Stream<SendEvent> get sendEvents => _sendController.stream;

  /// The text shown in the QR code and copied by "Copy pairing code".
  String? get pairingData {
    final String? address = _localAddress;
    final int? serverPort = port;
    final String? currentToken = _token;

    if (address == null || serverPort == null || currentToken == null) {
      return null;
    }

    return PairingInfo(
      host: address,
      port: serverPort,
      token: currentToken,
    ).toPayload();
  }

  Future<void> start() async {
    if (isRunning) {
      return;
    }

    _isPaired = false;
    _localAddress = null;
    _candidates = const <LocalAddress>[];

    HttpServer? server;

    try {
      // Prepare pathless iOS/Android document-provider files before exposing
      // the list. The prepared copies remain available for retries and for a
      // later restart of this sender screen.
      await _prepareSelectedFiles();

      final Random random = Random.secure();
      final List<int> tokenBytes = List<int>.generate(
        32,
        (_) => random.nextInt(256),
      );
      _token = base64UrlEncode(tokenBytes).replaceAll('=', '');

      // Bind an IPv6 wildcard socket in dual-stack mode. Dart accepts both
      // IPv6 and IPv4 connections on this socket when v6Only is false. Fall
      // back to IPv4 for systems where an IPv6 listener cannot be created.
      try {
        server = await HttpServer.bind(
          InternetAddress.anyIPv6,
          0,
          v6Only: false,
        );
        _supportsIpv6Connections = true;
      } catch (_) {
        _supportsIpv6Connections = false;
        server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      }
      // Files are binary and the Content-Length is known, so gzip would only
      // burn CPU.
      server.autoCompress = false;
      _server = server;

      await _refreshCandidates();

      server.listen(
        _handleRequest,
        onError: (Object error, StackTrace stackTrace) {},
      );
    } catch (_) {
      _server = null;
      _supportsIpv6Connections = false;
      _token = null;
      _localAddress = null;
      _candidates = const <LocalAddress>[];
      await server?.close(force: true);
      rethrow;
    }
  }

  /// Converts every selected PlatformFile into a repeatable local file source.
  ///
  /// Most files already have a readable path and are used directly. Some
  /// mobile document providers expose only [PlatformFile.readStream] (or
  /// bytes), so those files are staged to a private temporary directory.
  Future<void> _prepareSelectedFiles() async {
    if (_preparedFiles != null) return;

    if (_filePreparationFailed) {
      throw StateError(
        'A previous file preparation attempt failed. Return to the home '
        'screen and select the files again before trying to share them.',
      );
    }

    Directory? stagingDirectory;
    final List<_PreparedSendFile> prepared = <_PreparedSendFile>[];

    try {
      for (int index = 0; index < _selectedFiles.length; index++) {
        final PlatformFile source = _selectedFiles[index];
        final String? sourcePath = source.path;

        if (sourcePath != null && sourcePath.isNotEmpty) {
          final File pathFile = File(sourcePath);
          try {
            if (await pathFile.exists()) {
              final int length = await pathFile.length();
              prepared.add(
                _PreparedSendFile(
                  name: source.name,
                  file: pathFile,
                  size: length,
                ),
              );
              continue;
            }
          } on FileSystemException {
            // Some provider-backed paths may no longer be directly readable.
            // Fall through to the picker stream/bytes when one was supplied.
          }
        }

        final Stream<List<int>>? readStream = source.readStream;
        final List<int>? bytes = source.bytes;
        if (readStream == null && bytes == null) {
          throw StateError(
            'ShareCare cannot read "${source.name}". The picker did not '
            'provide an accessible path or file stream. Return to the home '
            'screen and select this file again.',
          );
        }

        stagingDirectory ??= await Directory.systemTemp.createTemp(
          'sharecare_send_',
        );

        final String stagedName = '${index}_${_safeFileName(source.name)}';
        final File stagedFile = File(
          '${stagingDirectory.path}${Platform.pathSeparator}$stagedName',
        );
        final IOSink sink = stagedFile.openWrite(mode: FileMode.write);

        try {
          if (readStream != null) {
            await sink.addStream(readStream);
          } else {
            sink.add(bytes!);
          }
          await sink.flush();
          await sink.close();
        } catch (_) {
          try {
            await sink.close();
          } catch (_) {
            // Preserve the original stream/write error.
          }
          try {
            if (await stagedFile.exists()) {
              await stagedFile.delete();
            }
          } catch (_) {
            // Temporary directory cleanup below is best-effort.
          }
          rethrow;
        }

        final int stagedLength = await stagedFile.length();
        prepared.add(
          _PreparedSendFile(
            name: source.name,
            file: stagedFile,
            size: stagedLength,
          ),
        );
      }

      _stagingDirectory = stagingDirectory;
      _preparedFiles = List<_PreparedSendFile>.unmodifiable(prepared);
    } catch (error) {
      _filePreparationFailed = true;
      try {
        if (stagingDirectory != null && await stagingDirectory.exists()) {
          await stagingDirectory.delete(recursive: true);
        }
      } catch (_) {
        // Do not hide the file preparation error with a cleanup error.
      }
      throw StateError('Could not prepare files for sharing: $error');
    }
  }

  /// Looks at the network adapters again. Keeps the address the user picked
  /// if it is still there.
  Future<void> refreshAddresses() async {
    if (!isRunning) return;
    await _refreshCandidates();
  }

  /// Switches the address used in the QR code and pairing code. Returns false
  /// if [address] is not one of [candidateAddresses].
  bool selectAddress(String address) {
    if (!isRunning) return false;

    final bool known = _candidates.any(
      (LocalAddress item) => item.address == address,
    );
    if (!known) return false;

    _localAddress = address;
    return true;
  }

  Future<void> _refreshCandidates() async {
    final List<LocalAddress> found = await _discoverAddresses();

    // stop() may have run while the adapters were being listed.
    if (_server == null) return;

    _candidates = found;

    final String? current = _localAddress;
    final bool stillThere =
        current != null &&
        found.any((LocalAddress item) => item.address == current);

    if (!stillThere) {
      _localAddress = found.isEmpty ? null : found.first.address;
    }
  }

  Future<List<LocalAddress>> _discoverAddresses() async {
    final List<NetworkInterface> interfaces;

    try {
      // The default includeLinkLocal:false is intentional. A link-local IPv6
      // address needs an interface-specific zone identifier, and the sender's
      // interface name cannot safely be copied to a different receiver.
      interfaces = await NetworkInterface.list(
        includeLoopback: false,
        includeLinkLocal: false,
        type: InternetAddressType.any,
      );
    } catch (_) {
      return const <LocalAddress>[];
    }

    final List<_RankedAddress> ranked = <_RankedAddress>[];
    final Set<String> seen = <String>{};

    for (final NetworkInterface networkInterface in interfaces) {
      for (final InternetAddress address in networkInterface.addresses) {
        if ((address.type != InternetAddressType.IPv4 &&
                address.type != InternetAddressType.IPv6) ||
            (address.type == InternetAddressType.IPv6 &&
                !_supportsIpv6Connections) ||
            address.isLoopback ||
            address.isLinkLocal ||
            !seen.add(address.address)) {
          continue;
        }

        ranked.add(
          _RankedAddress(
            LocalAddress(
              address: address.address,
              interfaceName: networkInterface.name,
            ),
            _rank(address, networkInterface.name),
            address.type == InternetAddressType.IPv4 ? 0 : 1,
            ranked.length,
          ),
        );
      }
    }

    ranked.sort((_RankedAddress a, _RankedAddress b) {
      final int byRank = a.rank.compareTo(b.rank);
      if (byRank != 0) return byRank;

      // Prefer IPv4 when two addresses have the same route quality, keeping
      // the existing QR/manual pairing experience familiar where possible.
      final int byFamily = a.familyRank.compareTo(b.familyRank);
      return byFamily != 0 ? byFamily : a.order.compareTo(b.order);
    });

    return ranked
        .map((_RankedAddress item) => item.address)
        .toList(growable: false);
  }

  /// 0 = private/ULA range on a normal adapter (best), 3 = worst.
  int _rank(InternetAddress address, String interfaceName) {
    final bool privateRange = _isPrivateRange(address);
    final bool virtual = _looksVirtual(interfaceName);

    if (privateRange && !virtual) return 0;
    if (privateRange) return 1;
    if (!virtual) return 2;
    return 3;
  }

  static bool _isPrivateRange(InternetAddress address) {
    if (address.type == InternetAddressType.IPv4) {
      final String value = address.address;
      if (value.startsWith('192.168.') || value.startsWith('10.')) {
        return true;
      }

      final List<String> parts = value.split('.');
      if (parts.length != 4) return false;

      final int? first = int.tryParse(parts[0]);
      final int? second = int.tryParse(parts[1]);
      return first == 172 && second != null && second >= 16 && second <= 31;
    }

    if (address.type == InternetAddressType.IPv6) {
      final List<int> bytes = address.rawAddress;
      // Unique-local IPv6 addresses occupy fc00::/7.
      return bytes.length == 16 && (bytes[0] & 0xfe) == 0xfc;
    }

    return false;
  }

  static bool _looksVirtual(String interfaceName) {
    final String name = interfaceName.toLowerCase();

    return _virtualContains.any(name.contains) ||
        _virtualPrefixes.any(name.startsWith);
  }

  bool _tokenMatches(String? supplied) {
    final String? expected = _token;

    if (expected == null || supplied == null) return false;
    if (supplied.length != expected.length) return false;

    // Compares every character so the time taken does not reveal how much
    // of a guessed token was right.
    int difference = 0;
    for (int index = 0; index < expected.length; index++) {
      difference |= expected.codeUnitAt(index) ^ supplied.codeUnitAt(index);
    }

    return difference == 0;
  }

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      await _route(request);
    } catch (_) {
      // A broken request must never take the server down.
      try {
        request.response.statusCode = HttpStatus.internalServerError;
      } catch (_) {
        // Headers were already sent.
      }

      try {
        await request.response.close();
      } catch (_) {
        // The connection is gone.
      }
    }
  }

  Future<void> _route(HttpRequest request) async {
    if (!_tokenMatches(request.uri.queryParameters['token'])) {
      await _writeJson(request, HttpStatus.unauthorized, <String, Object>{
        'error': 'Invalid session token',
      });
      return;
    }

    final bool isGet = request.method == 'GET';
    final String path = request.uri.path;

    if (isGet && path == '/health') {
      await _writeJson(request, HttpStatus.ok, <String, Object>{
        'app': 'ShareCare',
        'status': 'ready',
      });
      return;
    }

    if (isGet && path == '/pair') {
      _isPaired = true;

      final String remoteAddress =
          request.connectionInfo?.remoteAddress.address ?? 'Unknown device';

      if (!_pairingController.isClosed) {
        _pairingController.add(remoteAddress);
      }

      await _writeJson(request, HttpStatus.ok, <String, Object>{
        'app': 'ShareCare',
        'status': 'paired',
        'message': 'Device reached the sender successfully',
      });
      return;
    }

    if (isGet && path == '/files') {
      if (!_isPaired) {
        await _writeJson(request, HttpStatus.forbidden, <String, Object>{
          'error': 'Pair this device first',
        });
        return;
      }

      final List<Map<String, Object>> files = <Map<String, Object>>[];
      final List<_PreparedSendFile> preparedFiles =
          _preparedFiles ?? const <_PreparedSendFile>[];

      for (int index = 0; index < preparedFiles.length; index++) {
        final _PreparedSendFile file = preparedFiles[index];

        files.add(<String, Object>{
          'id': '$index',
          'name': file.name,
          'size': file.size,
        });
      }

      await _writeJson(request, HttpStatus.ok, <String, Object>{
        'files': files,
      });
      return;
    }

    if (isGet && path == '/download') {
      if (!_isPaired) {
        await _writeJson(request, HttpStatus.forbidden, <String, Object>{
          'error': 'Pair this device first',
        });
        return;
      }

      final int? fileId = int.tryParse(request.uri.queryParameters['id'] ?? '');

      final int preparedFileCount = _preparedFiles?.length ?? 0;
      if (fileId == null || fileId < 0 || fileId >= preparedFileCount) {
        await _writeJson(request, HttpStatus.notFound, <String, Object>{
          'error': 'File not found',
        });
        return;
      }

      await _sendFile(request, fileId);
      return;
    }

    await _writeJson(request, HttpStatus.notFound, <String, Object>{
      'error': 'Not found',
    });
  }

  Future<void> _sendFile(HttpRequest request, int fileId) async {
    // _route has already checked that fileId is in range.
    final _PreparedSendFile selectedFile = _preparedFiles![fileId];
    final File file = selectedFile.file;

    final int length;

    try {
      length = await file.length();
    } on FileSystemException {
      await _writeJson(request, HttpStatus.notFound, <String, Object>{
        'error': 'The selected file is no longer available',
      });
      return;
    }

    final HttpResponse response = request.response;
    final _ByteRange? range = _parseRange(
      request.headers.value(HttpHeaders.rangeHeader),
      length,
    );

    if (range != null && !range.satisfiable) {
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
      await _writeJson(
        request,
        HttpStatus.requestedRangeNotSatisfiable,
        <String, Object>{'error': 'Requested range not satisfiable'},
      );
      return;
    }

    final int start = range?.start ?? 0;
    final int end = range?.endExclusive ?? length;

    response.statusCode = range == null
        ? HttpStatus.ok
        : HttpStatus.partialContent;
    response.headers.contentType = ContentType('application', 'octet-stream');
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.contentLengthHeader, end - start);
    response.headers.set(
      'Content-Disposition',
      'attachment; filename="${_safeFileName(selectedFile.name)}"',
    );
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');

    if (range != null) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${end - 1}/$length',
      );
    }

    final _SendTally tally = _tallies.putIfAbsent(fileId, _SendTally.new);
    final int beganMs = _uptime.elapsedMilliseconds;

    // A new download of this file starts when nothing is being served and the
    // last one finished or went quiet. Requests that overlap, or follow each
    // other closely, are blocks of the same download.
    if (tally.active == 0 &&
        (tally.lastActivityMs < 0 ||
            tally.sent >= length ||
            beganMs - tally.lastActivityMs > 5000)) {
      tally.sent = 0;
      tally.lastReportMs = 0;
      _emit(fileId, SendState.started, 0, length);
    }

    tally.active++;
    tally.lastActivityMs = beganMs;

    bool delivered = false;

    try {
      await response.addStream(
        _readRange(file, start, end).map((List<int> chunk) {
          final int now = _uptime.elapsedMilliseconds;

          tally.sent = min(tally.sent + chunk.length, length);
          tally.lastActivityMs = now;

          if (now - tally.lastReportMs >= _progressInterval.inMilliseconds) {
            tally.lastReportMs = now;
            _emit(fileId, SendState.progress, tally.sent, length);
          }

          return chunk;
        }),
      );
      await response.close();
      delivered = true;
    } catch (_) {
      // The receiver cancelled, the network dropped, or the file changed
      // while it was being read.
      try {
        await response.close();
      } catch (_) {
        // The connection is already gone.
      }
    } finally {
      tally.active--;
    }

    if (tally.active == 0) {
      if (delivered && tally.sent >= length) {
        _emit(fileId, SendState.completed, length, length);
      } else if (!delivered && tally.sent < length) {
        _emit(fileId, SendState.failed, tally.sent, length);
      }
    }
  }

  /// Reads bytes [start, endExclusive) of [file] in large pieces. Closing the
  /// subscription (receiver disconnected) closes the file as well.
  Stream<List<int>> _readRange(File file, int start, int endExclusive) async* {
    final RandomAccessFile reader = await file.open();

    try {
      if (start > 0) {
        await reader.setPosition(start);
      }

      int remaining = endExclusive - start;

      while (remaining > 0) {
        final Uint8List data = await reader.read(min(remaining, _readChunkSize));

        if (data.isEmpty) {
          throw FileSystemException('The file ended early', file.path);
        }

        remaining -= data.length;
        yield data;
      }
    } finally {
      await reader.close();
    }
  }

  /// Understands `bytes=a-b`, `bytes=a-` and `bytes=-n`. Returns null when
  /// there is no usable header (the whole file is sent), and an unsatisfiable
  /// range when the request lies outside the file.
  _ByteRange? _parseRange(String? header, int length) {
    if (header == null) return null;

    final RegExpMatch? match = RegExp(
      r'^\s*bytes\s*=\s*(\d*)\s*-\s*(\d*)\s*$',
    ).firstMatch(header);

    if (match == null) return null;

    final String first = match.group(1)!;
    final String second = match.group(2)!;

    if (first.isEmpty && second.isEmpty) return null;

    final int start;
    final int endInclusive;

    if (first.isEmpty) {
      final int? suffix = int.tryParse(second);
      if (suffix == null) return null;
      if (suffix == 0) return const _ByteRange.unsatisfiable();

      start = max(0, length - suffix);
      endInclusive = length - 1;
    } else {
      final int? parsedStart = int.tryParse(first);
      if (parsedStart == null) return null;

      final int? parsedEnd = second.isEmpty ? length - 1 : int.tryParse(second);
      if (parsedEnd == null) return null;

      start = parsedStart;
      endInclusive = min(parsedEnd, length - 1);
    }

    if (start >= length || start > endInclusive) {
      return const _ByteRange.unsatisfiable();
    }

    return _ByteRange(start, endInclusive + 1);
  }

  void _emit(int fileId, SendState state, int sent, int total) {
    if (_sendController.isClosed) return;

    _sendController.add(
      SendEvent(
        fileId: fileId,
        state: state,
        sentBytes: sent,
        totalBytes: total,
      ),
    );
  }

  String _safeFileName(String name) {
    return name.replaceAll(RegExp(r'[^a-zA-Z0-9._ -]'), '_');
  }

  Future<void> _writeJson(
    HttpRequest request,
    int statusCode,
    Map<String, Object> data,
  ) async {
    request.response.statusCode = statusCode;
    request.response.headers.contentType = ContentType.json;
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    request.response.write(jsonEncode(data));
    await request.response.close();
  }

  /// Asks this computer's own server whether it answers. It cannot tell
  /// whether a firewall lets other devices in.
  Future<bool> checkHealth() async {
    final HttpServer? server = _server;
    final String? currentToken = _token;

    if (server == null || currentToken == null) {
      return false;
    }

    final HttpClient client = HttpClient();

    try {
      final Uri uri = Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: server.port,
        path: '/health',
        queryParameters: <String, String>{'token': currentToken},
      );

      final HttpClientRequest request = await client.getUrl(uri);
      final HttpClientResponse response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      final String body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 5));

      if (response.statusCode != HttpStatus.ok) {
        return false;
      }

      final dynamic decoded = jsonDecode(body);

      return decoded is Map<String, dynamic> &&
          decoded['app'] == 'ShareCare' &&
          decoded['status'] == 'ready';
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> stop() async {
    final HttpServer? server = _server;

    _server = null;
    _supportsIpv6Connections = false;
    _token = null;
    _localAddress = null;
    _candidates = const <LocalAddress>[];
    _isPaired = false;
    _tallies.clear();

    if (server != null) {
      await server.close(force: true);
    }
  }

  Future<void> dispose() async {
    await stop();

    final Directory? stagingDirectory = _stagingDirectory;
    _stagingDirectory = null;
    _preparedFiles = null;

    if (stagingDirectory != null) {
      try {
        if (await stagingDirectory.exists()) {
          await stagingDirectory.delete(recursive: true);
        }
      } catch (_) {
        // The operating system can clean up any remaining temporary files.
      }
    }

    await _pairingController.close();
    await _sendController.close();
  }
}