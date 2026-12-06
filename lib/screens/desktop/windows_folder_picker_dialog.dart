import 'dart:io';

import 'package:flutter/material.dart';

import '../../transfer/folder_archive_service.dart';
import '../../utils/file_utils.dart';

/// In-app Windows folder browser.
///
/// It displays both files and folders in the current directory. Files are
/// informational only and cannot be selected. Users can open folders and
/// select only the currently displayed directory.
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
  late String _homePath;

  List<FolderBrowserItem> _items = <FolderBrowserItem>[];
  bool _isLoading = true;
  String? _error;
  int _loadRequest = 0;
  int _folderCount = 0;
  int _fileCount = 0;

  @override
  void initState() {
    super.initState();
    _currentPath = widget.initialPath;
    _homePath = widget.initialPath;
    _loadDirectory(_currentPath);
  }

  Future<void> _loadDirectory(String path) async {
    final int request = ++_loadRequest;

    setState(() {
      _currentPath = path;
      _isLoading = true;
      _error = null;
      _items = <FolderBrowserItem>[];
      _folderCount = 0;
      _fileCount = 0;
    });

    const int batchSize = 96;
    final List<FolderBrowserItem> batch = <FolderBrowserItem>[];

    try {
      await for (final FolderBrowserItem item
          in FolderArchiveService.streamDirectoryContents(path)) {
        if (!mounted || request != _loadRequest) return;

        batch.add(item);
        if (item.isDirectory) {
          _folderCount++;
        } else {
          _fileCount++;
        }

        // Render incremental batches. This keeps the dialog responsive and
        // avoids thousands of setState calls when a folder has many entries.
        if (batch.length >= batchSize) {
          setState(() {
            _items.addAll(batch);
            batch.clear();
          });
        }
      }

      if (!mounted || request != _loadRequest) return;

      setState(() {
        _items.addAll(batch);
        _isLoading = false;
      });
    } catch (error) {
      if (!mounted || request != _loadRequest) return;

      setState(() {
        _items.addAll(batch);
        _error = error.toString();
        _isLoading = false;
      });
    }
  }

  Future<void> _openFolder(FolderBrowserItem item) async {
    if (!item.isDirectory) return;
    // Loading a large parent directory must not block navigation into a
    // directory that has already appeared in the streamed results.
    await _loadDirectory(item.path);
  }

  Future<void> _goUp() async {
    if (!_canGoUp) return;
    await _loadDirectory(Directory(_currentPath).parent.path);
  }

  Future<void> _goHome() async {
    if (_samePath(_currentPath, _homePath)) return;
    await _loadDirectory(_homePath);
  }

  bool get _canGoUp {
    final String parent = Directory(_currentPath).parent.path;
    return !_samePath(parent, _currentPath);
  }

  bool _samePath(String first, String second) {
    String normalize(String value) {
      String result = value.replaceAll('\\', '/');
      if (result.length > 1 && !RegExp(r'^[A-Za-z]:/$').hasMatch(result)) {
        result = result.replaceFirst(RegExp(r'/+$'), '');
      }
      return result.toLowerCase();
    }

    return normalize(first) == normalize(second);
  }

  String get _currentFolderName {
    final String normalized = _currentPath.replaceAll('\\', '/');
    final String trimmed = normalized.replaceFirst(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return _currentPath;
    if (RegExp(r'^[A-Za-z]:$').hasMatch(trimmed)) {
      return '$trimmed\\';
    }
    final int slash = trimmed.lastIndexOf('/');
    return slash < 0 ? trimmed : trimmed.substring(slash + 1);
  }

  Widget _buildEntry(FolderBrowserItem item) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;

    final Widget contents = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      child: Row(
        children: <Widget>[
          Icon(
            item.isDirectory ? Icons.folder_rounded : iconForFile(item.name),
            color: item.isDirectory ? colors.primary : colors.onSurfaceVariant,
            size: 23,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              item.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: item.isDirectory ? FontWeight.w600 : FontWeight.normal,
                color: colors.onSurface,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            item.isDirectory ? 'Folder' : 'File',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
          if (item.isDirectory) ...<Widget>[
            const SizedBox(width: 8),
            Icon(
              Icons.chevron_right_rounded,
              color: colors.onSurfaceVariant,
            ),
          ],
        ],
      ),
    );

    // Only directory rows are interactive. File rows are visible but cannot
    // be clicked or selected.
    if (!item.isDirectory) {
      return contents;
    }

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _openFolder(item),
        child: contents,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final double dialogHeight =
        (MediaQuery.sizeOf(context).height * 0.76)
            .clamp(420.0, 680.0)
            .toDouble();

    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: SizedBox(
          height: dialogHeight,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    const Icon(Icons.folder_open_rounded, size: 27),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Choose a folder to share',
                        style: theme.textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close',
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: <Widget>[
                    IconButton(
                      tooltip: 'Go up one folder',
                      onPressed: _canGoUp ? _goUp : null,
                      icon: const Icon(Icons.arrow_upward_rounded),
                    ),
                    IconButton(
                      tooltip: 'Home folder',
                      onPressed: !_samePath(_currentPath, _homePath)
                          ? _goHome
                          : null,
                      icon: const Icon(Icons.home_outlined),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: SelectableText(
                          _currentPath,
                          maxLines: 2,
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        'Name',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    Text(
                      'Type / Size',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const Divider(height: 14),
                Expanded(
                  child: _buildDirectoryContents(),
                ),
                const Divider(height: 18),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '$_folderCount folders  •  $_fileCount files',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'Files are shown for reference only. Open folders to browse; '
                  'only the current folder can be selected.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('Cancel'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      // The folder can be selected while its long file list
                      // is still streaming. Selection does not require a scan.
                      onPressed: _error != null
                          ? null
                          : () => Navigator.of(context).pop(_currentPath),
                      icon: const Icon(Icons.check_rounded),
                      label: Text('Select "$_currentFolderName"'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDirectoryContents() {
    if (_items.isEmpty && _isLoading) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            CircularProgressIndicator(),
            SizedBox(height: 12),
            Text('Reading folder contents...'),
          ],
        ),
      );
    }

    if (_items.isEmpty && _error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const Icon(Icons.folder_off_outlined, size: 36),
              const SizedBox(height: 10),
              const Text(
                'This folder could not be opened.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                _error!,
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => _loadDirectory(_currentPath),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Try again'),
              ),
            ],
          ),
        ),
      );
    }

    if (_items.isEmpty && !_isLoading) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.folder_open_outlined, size: 38),
            SizedBox(height: 10),
            Text('This folder is empty.'),
          ],
        ),
      );
    }

    return Column(
      children: <Widget>[
        if (_isLoading) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: ListView.separated(
            itemCount: _items.length,
            separatorBuilder: (_, int index) => const Divider(height: 1),
            itemBuilder: (BuildContext context, int index) =>
                _buildEntry(_items[index]),
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'Some entries could not be read: $_error',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.error,
                  ),
            ),
          ),
      ],
    );
  }
}
