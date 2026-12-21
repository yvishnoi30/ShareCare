import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../transfer/installed_apps_service.dart';
import '../ui/ui.dart';
import '../utils/file_utils.dart';

/// Lets the user choose installed apps to send. Pops a list of
/// [PlatformFile]s (one per app) that join the normal send list.
class AppPickerScreen extends StatefulWidget {
  const AppPickerScreen({super.key});

  @override
  State<AppPickerScreen> createState() => _AppPickerScreenState();
}

class _AppPickerScreenState extends State<AppPickerScreen> {
  List<InstalledApp> _apps = <InstalledApp>[];
  final Set<String> _selected = <String>{};
  final TextEditingController _search = TextEditingController();

  bool _loading = true;
  bool _preparing = false;
  bool _showSystem = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final List<InstalledApp> apps = await InstalledAppsService.list();
      if (!mounted) return;
      setState(() {
        _apps = apps;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error.toString();
        _loading = false;
      });
    }
  }

  List<InstalledApp> get _visible {
    final String query = _search.text.trim().toLowerCase();
    return _apps.where((InstalledApp app) {
      if (app.isSystem && !_showSystem) return false;
      if (query.isEmpty) return true;
      return app.name.toLowerCase().contains(query) ||
          app.packageName.toLowerCase().contains(query);
    }).toList();
  }

  int get _selectedBytes {
    int total = 0;
    for (final InstalledApp app in _apps) {
      if (_selected.contains(app.packageName)) total += app.sizeBytes;
    }
    return total;
  }

  Future<void> _confirm() async {
    if (_selected.isEmpty || _preparing) return;

    setState(() => _preparing = true);

    final List<PlatformFile> files = <PlatformFile>[];

    try {
      for (final InstalledApp app in _apps) {
        if (!_selected.contains(app.packageName)) continue;
        files.add(await InstalledAppsService.prepare(app));
      }

      if (!mounted) return;
      Navigator.of(context).pop(files);
    } catch (error) {
      if (!mounted) return;
      setState(() => _preparing = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not prepare the apps: $error')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final List<InstalledApp> visible = _visible;

    return Scaffold(
      appBar: AppBar(title: const Text('Send apps')),
      body: SafeArea(
        top: false,
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
              child: TextField(
                controller: _search,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  hintText: 'Search apps',
                  prefixIcon: const Icon(Icons.search),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                  ),
                ),
              ),
            ),
            SwitchListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 20),
              title: const Text('Show system apps'),
              value: _showSystem,
              onChanged: (bool v) => setState(() => _showSystem = v),
            ),
            Expanded(child: _buildBody(visible)),
            _buildBottomBar(),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(List<InstalledApp> visible) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(20),
        child: EmptyState(
          icon: Icons.error_outline,
          title: 'Could not list apps',
          message: _error!,
        ),
      );
    }

    if (visible.isEmpty) {
      return const Padding(
        padding: EdgeInsets.all(20),
        child: EmptyState(
          icon: Icons.apps_outlined,
          title: 'No apps found',
          message: 'Try a different search.',
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
      itemCount: visible.length,
      itemBuilder: (BuildContext context, int index) {
        final InstalledApp app = visible[index];
        final bool checked = _selected.contains(app.packageName);

        return Padding(
          key: ValueKey<String>(app.packageName),
          padding: const EdgeInsets.only(bottom: AppSpacing.sm),
          child: Material(
            color: context.tileSurface,
            borderRadius: BorderRadius.circular(AppRadius.md),
            child: InkWell(
              borderRadius: BorderRadius.circular(AppRadius.md),
              onTap: _preparing
                  ? null
                  : () => setState(() {
                      if (checked) {
                        _selected.remove(app.packageName);
                      } else {
                        _selected.add(app.packageName);
                      }
                    }),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.md,
                  vertical: 10,
                ),
                child: Row(
                  children: <Widget>[
                    _AppIcon(packageName: app.packageName),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            app.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.text.bodyLarge?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '${formatBytes(app.sizeBytes)}'
                            '${app.versionName.isEmpty ? '' : '  •  v${app.versionName}'}'
                            '${app.isSplit ? '  •  split (.apks)' : ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.text.bodyMedium?.copyWith(
                              color: context.colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Checkbox(
                      value: checked,
                      onChanged: _preparing
                          ? null
                          : (bool? v) => setState(() {
                              if (v == true) {
                                _selected.add(app.packageName);
                              } else {
                                _selected.remove(app.packageName);
                              }
                            }),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildBottomBar() {
    final int count = _selected.length;

    return Material(
      color: context.cardSurface,
      elevation: 8,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                count == 0
                    ? 'No apps selected'
                    : '$count selected  •  ${formatBytes(_selectedBytes)}',
                style: context.text.titleSmall,
              ),
            ),
            const SizedBox(width: AppSpacing.md),
            FilledButton.icon(
              onPressed: count == 0 || _preparing ? null : _confirm,
              icon: _preparing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.add_rounded),
              label: Text(_preparing ? 'Preparing...' : 'Add to send list'),
            ),
          ],
        ),
      ),
    );
  }
}

class _AppIcon extends StatelessWidget {
  const _AppIcon({required this.packageName});

  final String packageName;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 44,
      height: 44,
      child: FutureBuilder<Uint8List?>(
        future: InstalledAppsService.icon(packageName),
        builder: (BuildContext context, AsyncSnapshot<Uint8List?> snapshot) {
          final Uint8List? bytes = snapshot.data;
          if (bytes == null) {
            return Icon(Icons.android_outlined, color: context.colors.outline);
          }
          return ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.memory(bytes, gaplessPlayback: true),
          );
        },
      ),
    );
  }
}
