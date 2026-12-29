import 'dart:io';

import 'package:flutter/material.dart';

import '../../transfer/folder_archive_service.dart';

/// Simple Windows folder picker: shortcuts, a path bar and a list of folders.
/// Pops the selected folder path, or null when cancelled.
class WindowsFolderPickerDialog extends StatefulWidget {
  const WindowsFolderPickerDialog({
    super.key,
    required this.initialPath,
  });

  final String initialPath;

  @override
  State<WindowsFolderPickerDialog> createState() =>
      _WindowsFolderPickerDialogState();
}

class _WindowsFolderPickerDialogState extends State<WindowsFolderPickerDialog> {
  late String _currentPath;
  final Map<String, String> _shortcuts = <String, String>{};
  final List<FolderBrowserItem> _folders = <FolderBrowserItem>[];
  int _fileCount = 0;
  int _loadRequest = 0;
  bool _isLoading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _currentPath = widget.initialPath;
    _loadShortcuts();
    _loadDirectory(_currentPath);
  }

  Future<void> _loadShortcuts() async {
    final String? home = Platform.environment['USERPROFILE'];
    final Map<String, String> candidates = <String, String>{
      if (home != null) ...<String, String>{
        'Home': home,
        'Desktop': '$home\\Desktop',
        'Documents': '$home\\Documents',
        'Downloads': '$home\\Downloads',
      },
      for (final String letter in 'CDEFGH'.split('')) '$letter:': '$letter:\\',
    };

    for (final MapEntry<String, String> entry in candidates.entries) {
      try {
        if (await Directory(entry.value).exists()) {
          _shortcuts[entry.key] = entry.value;
        }
      } on FileSystemException {
        // Skip drives that are not ready.
      }
    }

    if (mounted) setState(() {});
  }

  Future<void> _loadDirectory(String path) async {
    final int request = ++_loadRequest;

    setState(() {
      _currentPath = path;
      _folders.clear();
      _fileCount = 0;
      _isLoading = true;
      _failed = false;
    });

    final List<FolderBrowserItem> found = <FolderBrowserItem>[];
    int files = 0;
    bool failed = false;

    try {
      await for (final FolderBrowserItem item
          in FolderArchiveService.streamDirectoryContents(path)) {
        if (!mounted || request != _loadRequest) return;

        if (!item.isDirectory) {
          files++;
        } else if (!item.name.startsWith('.') && !item.name.startsWith(r'$')) {
          found.add(item);
        }
      }
    } catch (_) {
      failed = true;
    }

    if (!mounted || request != _loadRequest) return;

    found.sort(
      (FolderBrowserItem a, FolderBrowserItem b) =>
          a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );

    setState(() {
      _folders.addAll(found);
      _fileCount = files;
      _isLoading = false;
      _failed = failed;
    });
  }

  String get _parentPath => Directory(_currentPath).parent.path;

  bool get _canGoUp => _parentPath != _currentPath && _parentPath != '.';

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;
    final TextStyle? muted = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );

    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 560),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text('Choose a folder', style: theme.textTheme.titleLarge),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  for (final MapEntry<String, String> entry
                      in _shortcuts.entries)
                    ChoiceChip(
                      label: Text(entry.key),
                      showCheckmark: false,
                      selected: _currentPath.toLowerCase() ==
                          entry.value.toLowerCase(),
                      onSelected: (_) => _loadDirectory(entry.value),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  IconButton(
                    tooltip: 'Up one folder',
                    onPressed:
                        _canGoUp ? () => _loadDirectory(_parentPath) : null,
                    icon: const Icon(Icons.arrow_upward_rounded),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      _currentPath,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                ],
              ),
              const Divider(height: 16),
              Expanded(child: _buildList(colors)),
              const Divider(height: 16),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _isLoading || _failed
                          ? ''
                          : '$_fileCount ${_fileCount == 1 ? 'file' : 'files'} here',
                      style: muted,
                    ),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _failed
                        ? null
                        : () => Navigator.of(context).pop(_currentPath),
                    child: const Text('Select folder'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildList(ColorScheme colors) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_failed) {
      return const Center(child: Text("Can't open this folder."));
    }

    if (_folders.isEmpty) {
      return const Center(child: Text('No subfolders.'));
    }

    return Material(
      color: Colors.transparent,
      clipBehavior: Clip.hardEdge,
      child: ListView.builder(
        itemCount: _folders.length,
        itemBuilder: (BuildContext context, int index) {
          final FolderBrowserItem folder = _folders[index];

          return ListTile(
            dense: true,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
            leading: Icon(Icons.folder_rounded, color: colors.primary),
            title: Text(
              folder.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: () => _loadDirectory(folder.path),
          );
        },
      ),
    );
  }
}