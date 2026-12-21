import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../transfer/file_selection.dart';
import '../../transfer/folder_archive_service.dart';
import '../../ui/instruction_card.dart';
import '../../ui/ui.dart';
import '../../utils/file_utils.dart';
import 'desktop_receiver_screen.dart';
import 'desktop_sender_screen.dart';
import 'windows_folder_picker_dialog.dart';

/// Home screen for desktop platforms.
///
/// Wide and tall windows show two panes: actions on the left and the file
/// list on the right. In the right pane only the list scrolls, so the add
/// buttons stay at the top and "Continue" stays at the bottom no matter how
/// many files are selected.
///
/// Narrow or short windows stack the panes in one scrolling page. The
/// "Continue to connect" button is then pinned to the bottom of the window.
class DesktopHomeScreen extends StatefulWidget {
  const DesktopHomeScreen({super.key});

  @override
  State<DesktopHomeScreen> createState() => _DesktopHomeScreenState();
}

class _DesktopHomeScreenState extends State<DesktopHomeScreen> {
  /// Minimum window width for the two-pane layout.
  static const double _minTwoPaneWidth = 960;

  /// Minimum window height for the two-pane layout. Below this the file card
  /// would not have room for its buttons plus a usable list.
  static const double _minTwoPaneHeight = 520;

  static const double _maxContentWidth = 1240;

  final FileSelection _selection = FileSelection();
  final ScrollController _listController = ScrollController();
  bool _isPicking = false;

  @override
  void dispose() {
    _listController.dispose();
    _selection.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------
  // SELECT FILES
  // ------------------------------------------------------------

  Future<void> _pickFiles() async {
    if (_isPicking) return;

    setState(() {
      _isPicking = true;
    });

    try {
      final FilePickerResult? result = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        type: FileType.any,
        withData: false,
      );

      if (result == null || !mounted) return;
      _selection.addAll(result.files);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not select files: $error')),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isPicking = false;
        });
      }
    }
  }

  // ------------------------------------------------------------
  // SELECT FOLDER, PREVIEW ITS CONTENTS, THEN CREATE ZIP
  // ------------------------------------------------------------

  Future<void> _pickFolder() async {
    if (_isPicking) return;

    setState(() {
      _isPicking = true;
    });

    try {
      PlatformFile? folderZip;

      if (Platform.isWindows) {
        final String initialPath =
            Platform.environment['USERPROFILE'] ?? Directory.current.path;

        // This is an in-app file browser: folders can be opened, while files
        // remain visible but cannot be selected. The current directory is
        // the only selectable item.
        final String? selectedPath = await showDialog<String>(
          context: context,
          builder: (BuildContext dialogContext) =>
              WindowsFolderPickerDialog(initialPath: initialPath),
        );

        if (selectedPath == null || !mounted) return;

        folderZip = await FolderArchiveService.createZipFromDirectoryPath(
          selectedPath,
        );
      } else {
        // Keep Android, iOS, and macOS folder selection unchanged.
        folderZip = await FolderArchiveService.pickAndCreateZip();
      }

      if (folderZip == null || !mounted) return;

      _selection.addAll(<PlatformFile>[folderZip]);

      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text('Folder archive ready: ${folderZip.name}'),
          ),
        );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not select folder: $error')),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isPicking = false;
        });
      }
    }
  }

  // ------------------------------------------------------------
  // NAVIGATION
  // ------------------------------------------------------------

  void _openSender() {
    if (_selection.isEmpty) return;

    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DesktopSenderScreen(
          files: List<PlatformFile>.of(_selection.files),
        ),
      ),
    );
  }

  void _openReceiver() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const DesktopReceiverScreen(),
      ),
    );
  }

  // ------------------------------------------------------------
  // CLEAR SELECTION
  // ------------------------------------------------------------

  Future<void> _confirmClearAll() async {
    if (_selection.isEmpty) return;

    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          icon: const Icon(Icons.delete_sweep_outlined),
          title: const Text('Clear all files?'),
          content: Text(
            'This removes ${fileCountLabel(_selection.count)} from your '
            'list. The files stay on your computer.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Keep files'),
            ),
            FilledButton(
              autofocus: true,
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Clear all'),
            ),
          ],
        );
      },
    );

    if (confirmed == true && mounted) {
      _selection.clear();
    }
  }

  // ------------------------------------------------------------
  // BUILD
  // ------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyO, control: true):
            _pickFiles,
        const SingleActivator(LogicalKeyboardKey.keyR, control: true):
            _openReceiver,
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          appBar: AppBar(
            title: const Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                BrandMark(size: 32),
                SizedBox(width: AppSpacing.md),
                Text('ShareCare'),
              ],
            ),
            actions: const <Widget>[
              ThemeToggleButton(),
              SizedBox(width: 8),
            ],
          ),
          body: SafeArea(
            top: false,
            child: ListenableBuilder(
              listenable: _selection,
              builder: (BuildContext context, Widget? child) {
                return LayoutBuilder(
                  builder: (BuildContext context, BoxConstraints constraints) {
                    final bool twoPane =
                        constraints.maxWidth >= _minTwoPaneWidth &&
                            constraints.maxHeight >= _minTwoPaneHeight;

                    return twoPane
                        ? _buildTwoPane(context)
                        : _buildStacked(context);
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  /// Wide window: the left pane scrolls on its own, and the right pane is a
  /// card as tall as the window whose list scrolls inside it.
  Widget _buildTwoPane(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _maxContentWidth),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(
                flex: 5,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.only(right: AppSpacing.sm),
                  child: _buildLeftPane(context),
                ),
              ),
              const SizedBox(width: AppSpacing.xl),
              Expanded(
                flex: 6,
                child: _buildSelectionCard(context, pinned: true),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Narrow or short window: one scrolling page with a pinned bottom bar.
  Widget _buildStacked(BuildContext context) {
    return Column(
      children: <Widget>[
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: _maxContentWidth),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    _buildLeftPane(context),
                    const SizedBox(height: AppSpacing.lg),
                    _buildSelectionCard(context, pinned: false),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_selection.isNotEmpty) _buildBottomBar(context),
      ],
    );
  }

  /// Always visible at the bottom of the window in the stacked layout, so
  /// "Continue to connect" is reachable no matter how many files are listed.
  Widget _buildBottomBar(BuildContext context) {
    return Material(
      color: context.cardSurface,
      elevation: 8,
      child: Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _maxContentWidth),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 12),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        fileCountLabel(_selection.count),
                        style: context.text.titleSmall,
                      ),
                      Text(
                        formatBytes(_selection.totalBytes),
                        style: context.text.bodyMedium?.copyWith(
                          color: context.colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.md),
                FilledButton.icon(
                  onPressed: _openSender,
                  icon: const Icon(Icons.qr_code_2),
                  label: const Text('Continue to connect'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------
  // LEFT PANE
  // ------------------------------------------------------------

  Widget _buildLeftPane(BuildContext context) {
    final ColorScheme scheme = context.colors;
    final bool hasFiles = _selection.isNotEmpty;

    final Widget sendTile = ActionTile(
      icon: Icons.upload_file_rounded,
      title: 'Send files',
      subtitle: _isPicking
          ? 'Selecting files...'
          : hasFiles
              ? 'Add more files'
              : 'Choose files to share',
      onPressed: _isPicking ? null : _pickFiles,
      loading: _isPicking,
      background: scheme.primaryContainer,
      foreground: scheme.onPrimaryContainer,
    );

    final Widget receiveTile = ActionTile(
      icon: Icons.download_rounded,
      title: 'Receive files',
      subtitle: 'Connect to a sending device',
      onPressed: _openReceiver,
      background: scheme.tertiaryContainer,
      foreground: scheme.onTertiaryContainer,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Semantics(
          header: true,
          child: Text(
            'Share files. Simply.',
            style: context.text.headlineMedium,
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          'Send files directly between this computer and other devices on '
          'your local network. Nothing goes through the internet.',
          style: context.text.bodyLarge?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: AppSpacing.xl),
        LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            if (constraints.maxWidth < 420) {
              return Column(
                children: <Widget>[
                  sendTile,
                  const SizedBox(height: AppSpacing.md),
                  receiveTile,
                ],
              );
            }

            return IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Expanded(child: sendTile),
                  const SizedBox(width: AppSpacing.md),
                  Expanded(child: receiveTile),
                ],
              ),
            );
          },
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          'Shortcuts: Ctrl+O adds files, Ctrl+R opens Receive files.',
          style: context.text.bodyMedium?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: AppSpacing.lg),
        const AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              SectionHeader(title: 'How sharing works'),
              SizedBox(height: AppSpacing.lg),
              StepRow(
                number: 1,
                title: 'Choose your files',
                description: 'Add the files you want to share.',
              ),
              SizedBox(height: AppSpacing.lg),
              StepRow(
                number: 2,
                title: 'Start sharing',
                description:
                    'ShareCare shows a QR code and a pairing code for the '
                    'other device.',
              ),
              SizedBox(height: AppSpacing.lg),
              StepRow(
                number: 3,
                title: 'Connect and save',
                description:
                    'Phones and tablets can scan the QR code. Desktop receivers can '
                    'paste the pairing code and choose a save folder.',
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.lg),
        const InstructionCard(
          icon: Icons.wifi,
          title: 'Use the same network',
          description:
              'Connect both devices to the same Wi-Fi network or hotspot. '
              'Your operating system may ask permission for ShareCare to '
              'accept local-network connections. Allow it on trusted '
              'networks if prompted, and check your firewall settings if '
              'the other device cannot connect.',
        ),
      ],
    );
  }

  // ------------------------------------------------------------
  // FILE SELECTION CARD
  // ------------------------------------------------------------

  /// The "Files to send" card.
  ///
  /// With [pinned] true the card fills the height it is given: header and
  /// buttons stay at the top, the list scrolls in the middle and the Continue
  /// button stays at the bottom. With [pinned] false the card is as tall as
  /// its content and lives inside a scrolling page (the Continue button is
  /// then the pinned bottom bar of the page).
  Widget _buildSelectionCard(BuildContext context, {required bool pinned}) {
    final bool hasFiles = _selection.isNotEmpty;

    const Widget emptyState = EmptyState(
      icon: Icons.folder_open_outlined,
      title: 'No files selected',
      message: 'Choose Add files or Send a folder to pick what you want to share.',
    );

    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: pinned ? MainAxisSize.max : MainAxisSize.min,
        children: <Widget>[
          SectionHeader(
            title: 'Files to send',
            trailing: hasFiles
                ? TextButton.icon(
                    onPressed: _confirmClearAll,
                    icon: const Icon(Icons.delete_sweep_outlined),
                    label: const Text('Clear all'),
                  )
                : null,
          ),
          const SizedBox(height: AppSpacing.md),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: <Widget>[
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(160, 44),
                ),
                onPressed: _isPicking ? null : _pickFiles,
                icon: const Icon(Icons.add_rounded),
                label: const Text('Add files (Ctrl+O)'),
              ),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(160, 44),
                ),
                onPressed: _isPicking ? null : _pickFolder,
                icon: const Icon(Icons.create_new_folder_outlined),
                label: const Text('Send a folder'),
              ),
            ],
          ),
          if (_isPicking) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            const LinearProgressIndicator(),
            const SizedBox(height: AppSpacing.xs),
            Text(
              'Preparing your selection...',
              style: context.text.bodyMedium?.copyWith(
                color: context.colors.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          if (!hasFiles)
            (pinned
                ? const Expanded(
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: SingleChildScrollView(child: emptyState),
                    ),
                  )
                : emptyState)
          else ...<Widget>[
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.sm,
              children: <Widget>[
                InfoChip(
                  icon: Icons.attach_file_rounded,
                  label: '${fileCountLabel(_selection.count)} selected',
                ),
                InfoChip(
                  icon: Icons.data_usage_rounded,
                  label: 'Total size: ${formatBytes(_selection.totalBytes)}',
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            if (pinned)
              Expanded(child: _buildScrollableFileList(context))
            else
              ..._buildFileRows(context),
          ],
          if (pinned) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size(160, 48)),
              onPressed: hasFiles ? _openSender : null,
              icon: const Icon(Icons.qr_code_2),
              label: Text(
                hasFiles
                    ? 'Continue with ${fileCountLabel(_selection.count)}'
                    : 'Continue to connect',
              ),
            ),
            if (!hasFiles) ...<Widget>[
              const SizedBox(height: AppSpacing.sm),
              Text(
                'Select at least one file to continue.',
                textAlign: TextAlign.center,
                style: context.text.bodyMedium?.copyWith(
                  color: context.colors.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  /// The file list for the two-pane layout. It scrolls inside the card.
  Widget _buildScrollableFileList(BuildContext context) {
    final List<PlatformFile> files = _selection.files;

    return Scrollbar(
      controller: _listController,
      thumbVisibility: true,
      child: ListView.builder(
        controller: _listController,
        padding: const EdgeInsets.only(right: AppSpacing.md),
        itemCount: files.length,
        itemBuilder: (BuildContext context, int index) =>
            _buildFileRow(context, files, index),
      ),
    );
  }

  /// The file list for the stacked layout. It is part of the scrolling page.
  List<Widget> _buildFileRows(BuildContext context) {
    final List<PlatformFile> files = _selection.files;

    return List<Widget>.generate(
      files.length,
      (int index) => _buildFileRow(context, files, index),
    );
  }

  Widget _buildFileRow(
    BuildContext context,
    List<PlatformFile> files,
    int index,
  ) {
    final PlatformFile file = files[index];

    return Padding(
      key: ValueKey<String>(file.path ?? file.name),
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: FileTile(
        icon: iconForFile(file.name),
        name: file.name,
        subtitle: Text(
          formatBytes(file.size),
          style: context.text.bodyMedium?.copyWith(
            color: context.colors.onSurfaceVariant,
          ),
        ),
        trailing: IconButton(
          tooltip: 'Remove ${file.name}',
          onPressed: () => _selection.removeAt(index),
          icon: const Icon(Icons.close_rounded),
        ),
      ),
    );
  }
}