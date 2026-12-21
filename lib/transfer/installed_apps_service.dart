import 'dart:io';


import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// One app installed on this Android device.
class InstalledApp {
  const InstalledApp({
    required this.packageName,
    required this.name,
    required this.versionName,
    required this.apkPaths,
    required this.sizeBytes,
    required this.isSystem,
  });

  final String packageName;
  final String name;
  final String versionName;

  /// First entry is the base APK; the rest are split APKs (if any).
  final List<String> apkPaths;
  final int sizeBytes;
  final bool isSystem;

  bool get isSplit => apkPaths.length > 1;

  /// "Name_1.2.3.apk" for one APK, "Name_1.2.3.apks" when the app has splits.
  String get fileName {
    final String base = _clean(name.isEmpty ? packageName : name);
    final String version = _clean(versionName);
    final String stem = version.isEmpty ? base : '${base}_$version';
    return '$stem${isSplit ? '.apks' : '.apk'}';
  }

  static String _clean(String value) => value
      .replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1F]'), '_')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  factory InstalledApp.fromMap(Map<dynamic, dynamic> map) {
    return InstalledApp(
      packageName: map['packageName'] as String,
      name: (map['name'] as String?) ?? '',
      versionName: (map['versionName'] as String?) ?? '',
      apkPaths: ((map['apkPaths'] as List<dynamic>?) ?? <dynamic>[])
          .cast<String>(),
      sizeBytes: (map['size'] as num?)?.toInt() ?? 0,
      isSystem: (map['isSystem'] as bool?) ?? false,
    );
  }
}

/// Lists installed apps and turns them into files ShareCare can send.
class InstalledAppsService {
  const InstalledAppsService._();

  static const MethodChannel _channel = MethodChannel(
    'sharecare/installed_apps',
  );

  static final Map<String, Future<Uint8List?>> _icons =
      <String, Future<Uint8List?>>{};

  static Future<List<InstalledApp>> list() async {
    final List<dynamic> raw =
        await _channel.invokeListMethod<dynamic>('list') ?? <dynamic>[];

    final List<InstalledApp> apps = raw
        .whereType<Map<dynamic, dynamic>>()
        .map(InstalledApp.fromMap)
        .toList();

    apps.sort(
      (InstalledApp a, InstalledApp b) =>
          a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );
    return apps;
  }

  /// Icons are loaded one at a time as rows scroll into view, then cached.
  static Future<Uint8List?> icon(String packageName) {
    return _icons.putIfAbsent(packageName, () async {
      try {
        return await _channel.invokeMethod<Uint8List>('icon', <String, String>{
          'packageName': packageName,
        });
      } catch (_) {
        return null;
      }
    });
  }

  /// Makes [app] sendable.
  ///
  /// A single-APK app is sent straight from its installed location (no copy).
  /// An app with split APKs is bundled into one ".apks" ZIP (installable with
  /// a split-APK installer such as SAI), because the base APK alone usually
  /// will not install.
  static Future<PlatformFile> prepare(InstalledApp app) async {
    if (!app.isSplit) {
      final File apk = File(app.apkPaths.first);
      return PlatformFile(
        name: app.fileName,
        path: apk.path,
        size: await apk.length(),
      );
    }

    final Directory temp = await getTemporaryDirectory();
    final Directory folder = await Directory(
      '${temp.path}${Platform.pathSeparator}sharecare_apps',
    ).create(recursive: true);

    final File zip = File(
      '${folder.path}${Platform.pathSeparator}'
      '${DateTime.now().microsecondsSinceEpoch}_${app.fileName}',
    );

    final ZipFileEncoder encoder = ZipFileEncoder();
    encoder.create(zip.path, level: ZipFileEncoder.store);

    try {
      for (final String path in app.apkPaths) {
        final String name = path.split('/').last;
        await encoder.addFile(File(path), name, ZipFileEncoder.store);
      }
      await encoder.close();
    } catch (_) {
      try {
        await encoder.close();
      } catch (_) {}
      try {
        if (await zip.exists()) await zip.delete();
      } catch (_) {}
      rethrow;
    }

    return PlatformFile(
      name: app.fileName,
      path: zip.path,
      size: await zip.length(),
    );
  }
}
