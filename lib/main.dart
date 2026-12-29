import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'platform/android_file_saver.dart';
import 'platform/file_saver.dart';
import 'platform/platform_info.dart';
import 'platform/transfer_keep_alive.dart';
import 'screens/app_picker_screen.dart';
import 'screens/desktop/desktop_home_screen.dart';
import 'transfer/folder_archive_receiver.dart';
import 'transfer/folder_archive_service.dart';
import 'transfer/receiver_service.dart';
import 'transfer/sender_service.dart';
import 'transfer/transfer_models.dart';
import 'transfer/transfer_progress.dart';
import 'ui/app_theme.dart';
import 'ui/theme_controller.dart';
import 'ui/transfer_progress_panel.dart';
import 'ui/widgets.dart';
import 'utils/file_utils.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Load the saved theme before the first frame so the app never flashes the
  // wrong theme on start-up.
  final ThemeController themeController = ThemeController();
  await themeController.restore();

  runApp(ShareCareApp(themeController: themeController));
}

class ShareCareApp extends StatefulWidget {
  const ShareCareApp({super.key, this.themeController});

  /// Optional. When omitted the app creates and owns its own controller.
  final ThemeController? themeController;

  @override
  State<ShareCareApp> createState() => _ShareCareAppState();
}

class _ShareCareAppState extends State<ShareCareApp> {
  late final ThemeController _themeController;
  late final bool _ownsController;

  final ThemeData _lightTheme = AppTheme.light();
  final ThemeData _darkTheme = AppTheme.dark();

  @override
  void initState() {
    super.initState();

    _ownsController = widget.themeController == null;
    _themeController = widget.themeController ?? ThemeController();

    if (_ownsController) {
      _themeController.restore();
    }
  }

  @override
  void dispose() {
    if (_ownsController) {
      _themeController.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ThemeScope(
      controller: _themeController,
      child: ListenableBuilder(
        listenable: _themeController,
        builder: (BuildContext context, Widget? child) {
          return MaterialApp(
            title: 'ShareCare',
            debugShowCheckedModeBanner: false,
            theme: _lightTheme,
            darkTheme: _darkTheme,
            themeMode: _themeController.mode,
            builder: (BuildContext context, Widget? child) {
              // Respect the user's text size, but keep layouts from breaking
              // at the extremes.
              return MediaQuery.withClampedTextScaling(
                minScaleFactor: 0.8,
                maxScaleFactor: 1.6,
                child: child ?? const SizedBox.shrink(),
              );
            },
            home: isDesktopPlatform
                ? const DesktopHomeScreen()
                : const HomeScreen(),
          );
        },
      ),
    );
  }
}

// ===========================================================================
// Home screen
// ===========================================================================

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final List<PlatformFile> _selectedFiles = <PlatformFile>[];
  bool _isPickingFiles = false;

  int get _totalBytes {
    int total = 0;
    for (final PlatformFile file in _selectedFiles) {
      total += file.size;
    }
    return total;
  }

  String? _fileIdentity(PlatformFile file) {
    final String? path = file.path;
    if (path != null && path.isNotEmpty) {
      return 'path:$path';
    }

    final String? identifier = file.identifier;
    if (identifier != null && identifier.isNotEmpty) {
      return 'id:$identifier';
    }

    // Some providers expose neither a path nor a stable identifier. In that
    // case, don't deduplicate by name: two different files may share a name.
    return null;
  }

  Future<void> _pickFiles() async {
    if (_isPickingFiles) return;

    setState(() {
      _isPickingFiles = true;
    });

    try {
      final FilePickerResult? result = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        type: FileType.any,
        withData: false,
        withReadStream: Platform.isAndroid || Platform.isIOS,
      );

      if (result == null || !mounted) return;

      final Set<String> existing = _selectedFiles
          .map(_fileIdentity)
          .whereType<String>()
          .toSet();

      setState(() {
        for (final PlatformFile file in result.files) {
          final String? key = _fileIdentity(file);
          if (key == null || existing.add(key)) {
            _selectedFiles.add(file);
          }
        }
      });
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not select files: $error')),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isPickingFiles = false;
        });
      }
    }
  }

  Future<void> _pickFolder() async {
    if (_isPickingFiles) return;

    setState(() {
      _isPickingFiles = true;
    });

    try {
      await TransferKeepAlive.hold('package');
      final PlatformFile? archive =
          await FolderArchiveService.pickAndCreateZip();

      if (archive == null || !mounted) return;

      final String? key = _fileIdentity(archive);

      final bool alreadySelected =
          key != null &&
          _selectedFiles.any(
            (PlatformFile existing) => _fileIdentity(existing) == key,
          );

      if (!alreadySelected) {
        setState(() {
          _selectedFiles.add(archive);
        });
      }

      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(content: Text('Folder packaged: ${archive.name}')),
          );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not package folder: $error')),
        );
      }
    } finally {
      await TransferKeepAlive.release('package');
      if (mounted) {
        setState(() {
          _isPickingFiles = false;
        });
      }
    }
  }

  /// Android only: choose installed apps. Each app becomes an .apk file (or
  /// an .apks bundle for split apps) in the normal send list.
  Future<void> _pickApps() async {
    if (_isPickingFiles) return;

    final List<PlatformFile>? apps = await Navigator.of(context)
        .push<List<PlatformFile>>(
          MaterialPageRoute<List<PlatformFile>>(
            builder: (_) => const AppPickerScreen(),
          ),
        );

    if (apps == null || apps.isEmpty || !mounted) return;

    final Set<String> existing = _selectedFiles
        .map(_fileIdentity)
        .whereType<String>()
        .toSet();

    int added = 0;

    setState(() {
      for (final PlatformFile file in apps) {
        final String? key = _fileIdentity(file);
        if (key == null || existing.add(key)) {
          _selectedFiles.add(file);
          added++;
        }
      }
    });

    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text('Added ${added == 1 ? '1 app' : '$added apps'}.')),
      );
  }

  Future<void> _openSender() async {
    if (_selectedFiles.isEmpty) return;

    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            ConnectionScreen(files: List<PlatformFile>.of(_selectedFiles)),
      ),
    );
  }

  void _openReceiver() {
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => const ReceiverScreen()));
  }

  /// Asks before removing every selected file from the list. The files on the
  /// device are never touched; only the selection is cleared.
  Future<void> _confirmClearAll() async {
    if (_selectedFiles.isEmpty) return;

    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          icon: const Icon(Icons.delete_sweep_outlined),
          title: const Text('Clear all files?'),
          content: Text(
            'This removes ${fileCountLabel(_selectedFiles.length)} from '
            'your list. The files stay on your device.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Keep files'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Clear all'),
            ),
          ],
        );
      },
    );

    if (confirmed == true && mounted) {
      setState(() {
        _selectedFiles.clear();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('ShareCare'),
        actions: <Widget>[
          const ThemeToggleButton(),
          IconButton(
            tooltip: 'Receive files',
            onPressed: _openReceiver,
            icon: const Icon(Icons.download_rounded),
          ),
          const SizedBox(width: 8),
        ],
      ),
      bottomNavigationBar: _buildBottomBar(context),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
              children: <Widget>[
                FadeSlideIn(child: _buildHero(context)),
                const SizedBox(height: AppSpacing.xxl),
                FadeSlideIn(
                  delay: const Duration(milliseconds: 90),
                  child: _buildActions(context),
                ),
                const SizedBox(height: AppSpacing.lg),
                FadeSlideIn(
                  delay: const Duration(milliseconds: 180),
                  child: _buildSelectionCard(context),
                ),
                const SizedBox(height: AppSpacing.lg),
                const FadeSlideIn(
                  delay: Duration(milliseconds: 270),
                  child: _HowItWorksCard(),
                ),
                const SizedBox(height: AppSpacing.lg),
                const FadeSlideIn(
                  delay: Duration(milliseconds: 270),
                  child: InstructionCard(
                    icon: Icons.wifi,
                    title: 'Use the same network',
                    description:
                        'Connect both devices to the same Wi-Fi network, '
                        'or connect both devices through a compatible hotspot.',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Always visible at the bottom of the screen, so "Continue to connect" is
  /// reachable no matter how many files are in the list.
  Widget _buildBottomBar(BuildContext context) {
    if (_selectedFiles.isEmpty) return const SizedBox.shrink();

    return Material(
      color: context.cardSurface,
      elevation: 8,
      child: SafeArea(
        top: false,
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          fileCountLabel(_selectedFiles.length),
                          style: context.text.titleSmall,
                        ),
                        Text(
                          formatBytes(_totalBytes),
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
      ),
    );
  }

  Widget _buildHero(BuildContext context) {
    final ColorScheme scheme = context.colors;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            const BrandMark(size: 64),
            const SizedBox(width: AppSpacing.lg),
            Expanded(
              child: Semantics(
                header: true,
                child: Text(
                  'Share files. Simply.',
                  style: context.text.headlineMedium,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          'Send files directly between devices on your local network.',
          style: context.text.bodyLarge?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _buildActions(BuildContext context) {
    final ColorScheme scheme = context.colors;
    final bool hasFiles = _selectedFiles.isNotEmpty;

    final Widget sendTile = ActionTile(
      icon: Icons.upload_file_rounded,
      title: 'Send files',
      subtitle: _isPickingFiles
          ? 'Selecting files...'
          : hasFiles
          ? 'Add more files'
          : 'Choose files to share',
      onPressed: _isPickingFiles ? null : _pickFiles,
      loading: _isPickingFiles,
      background: scheme.primaryContainer,
      foreground: scheme.onPrimaryContainer,
    );

    final Widget receiveTile = ActionTile(
      icon: Icons.download_rounded,
      title: 'Receive files',
      subtitle: 'Scan the code on the sending device',
      onPressed: _openReceiver,
      background: scheme.tertiaryContainer,
      foreground: scheme.onTertiaryContainer,
    );

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        // Stack the two actions on very narrow screens or large text sizes.
        final bool stacked =
            constraints.maxWidth < 340 ||
            MediaQuery.textScalerOf(context).scale(1) > 1.3;

        if (stacked) {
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
    );
  }

  Widget _buildSelectionCard(BuildContext context) {
    final bool hasFiles = _selectedFiles.isNotEmpty;

    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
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
          if (!hasFiles)
            const EmptyState(
              icon: Icons.folder_open_outlined,
              title: 'No files selected',
              message: 'Tap Send files above to choose what you want to share.',
            )
          else ...<Widget>[
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.sm,
              children: <Widget>[
                InfoChip(
                  icon: Icons.attach_file_rounded,
                  label: '${fileCountLabel(_selectedFiles.length)} selected',
                ),
                InfoChip(
                  icon: Icons.data_usage_rounded,
                  label: 'Total size: ${formatBytes(_totalBytes)}',
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            AnimatedSize(
              duration: motionDuration(
                context,
                const Duration(milliseconds: 220),
              ),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: Column(
                children: List<Widget>.generate(_selectedFiles.length, (
                  int index,
                ) {
                  final PlatformFile file = _selectedFiles[index];

                  return Padding(
                    key: ValueKey<String>(
                      _fileIdentity(file) ?? '${file.name}:${file.size}:$index',
                    ),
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
                        onPressed: () {
                          setState(() {
                            _selectedFiles.removeAt(index);
                          });
                        },
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ),
                  );
                }),
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          if (Platform.isAndroid) ...<Widget>[
            OutlinedButton.icon(
              onPressed: _isPickingFiles ? null : _pickApps,
              icon: const Icon(Icons.apps_rounded),
              label: const Text('Send installed apps'),
            ),
            const SizedBox(height: AppSpacing.sm),
          ],
          OutlinedButton.icon(
            onPressed: _isPickingFiles ? null : _pickFolder,
            icon: const Icon(Icons.create_new_folder_outlined),
            label: Text(
              _isPickingFiles ? 'Preparing folder...' : 'Send a folder',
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
      ),
    );
  }
}

class _HowItWorksCard extends StatelessWidget {
  const _HowItWorksCard();

  @override
  Widget build(BuildContext context) {
    return const AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SectionHeader(title: 'How sharing works'),
          SizedBox(height: AppSpacing.lg),
          StepRow(
            number: 1,
            title: 'Choose your files',
            description: 'Tap Send files and pick what you want to share.',
          ),
          SizedBox(height: AppSpacing.lg),
          StepRow(
            number: 2,
            title: 'Show the QR code',
            description: 'Tap Continue to connect, then Start sharing to show a QR code.',
          ),
          SizedBox(height: AppSpacing.lg),
          StepRow(
            number: 3,
            title: 'Scan and save',
            description:
                'On the other device, tap Receive files, scan the code and '
                'choose where to save.',
          ),
        ],
      ),
    );
  }
}

// ===========================================================================
// Connection (sender) screen
// ===========================================================================

enum _SenderPhase { stopped, starting, noNetwork, waiting, connected, error }

const String _senderStoppedMessage = 'Tap Start sharing to show the QR code.';

class ConnectionScreen extends StatefulWidget {
  const ConnectionScreen({super.key, required this.files});

  final List<PlatformFile> files;

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  late final LocalSenderService _senderService;
  StreamSubscription<String>? _pairingSubscription;

  bool _isStarting = false;
  bool _isChecking = false;
  bool? _healthCheckPassed;

  String _status = _senderStoppedMessage;
  String? _pairedDeviceAddress;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();

    _senderService = LocalSenderService(files: widget.files);
    _pairingSubscription = _senderService.pairingUpdates.listen((
      String address,
    ) {
      if (!mounted) return;
      setState(() {
        _pairedDeviceAddress = address;
        _status =
            'The other device is connected and can now receive '
            'your files.';
      });
    });
  }

  @override
  void dispose() {
    _pairingSubscription?.cancel();
    _senderService.dispose();
    TransferKeepAlive.release('send');
    super.dispose();
  }

  Future<void> _startSender() async {
    if (_isStarting || _senderService.isRunning) return;

    setState(() {
      _isStarting = true;
      _errorMessage = null;
      _healthCheckPassed = null;
      _pairedDeviceAddress = null;
      _status = 'Getting ready to share your files...';
    });

    try {
      await _senderService.start();
      if (!mounted) return;
      await TransferKeepAlive.hold('send');
      if (!mounted) {
        await TransferKeepAlive.release('send');
        return;
      }

      setState(() {
        _status = _senderService.localAddress == null
            ? 'Sharing started, but no Wi-Fi or hotspot address was found. '
                  'Connect to a network, then stop and start sharing again.'
            : 'Waiting for another device to scan the QR code.';
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _errorMessage = error.toString();
        _status =
            'Sharing could not be started. Check your network and '
            'try again.';
      });
    } finally {
      if (mounted) {
        setState(() {
          _isStarting = false;
        });
      }
    }
  }

  Future<void> _stopSender() async {
    await _senderService.stop();
    await TransferKeepAlive.release('send');
    if (!mounted) return;

    setState(() {
      _status = _senderStoppedMessage;
      _healthCheckPassed = null;
      _pairedDeviceAddress = null;
      _errorMessage = null;
    });
  }

  Future<void> _testSender() async {
    if (!_senderService.isRunning || _isChecking) return;

    setState(() {
      _isChecking = true;
      _healthCheckPassed = null;
    });

    final bool result = await _senderService.checkHealth();
    if (!mounted) return;

    setState(() {
      _healthCheckPassed = result;
      _status = result
          ? 'Connection test passed. This device is ready to share.'
          : 'Connection test failed. Stop sharing, check your network, '
                'then start again.';
      _isChecking = false;
    });
  }

  _SenderPhase _phaseFor(bool running) {
    if (_errorMessage != null) return _SenderPhase.error;
    if (_isStarting) return _SenderPhase.starting;
    if (!running) return _SenderPhase.stopped;
    if (_pairedDeviceAddress != null) return _SenderPhase.connected;
    if (_senderService.localAddress == null) return _SenderPhase.noNetwork;
    return _SenderPhase.waiting;
  }

  Widget _buildStatusBanner(_SenderPhase phase) {
    if (phase == _SenderPhase.error) {
      return StatusBanner(
        tone: StatusTone.error,
        title: 'Could not start sharing',
        message: _status,
        details: 'Details: $_errorMessage',
      );
    }

    if (phase == _SenderPhase.starting) {
      return StatusBanner(
        tone: StatusTone.progress,
        title: 'Starting',
        message: _status,
      );
    }

    if (phase == _SenderPhase.noNetwork) {
      return StatusBanner(
        tone: StatusTone.warning,
        title: 'No network found',
        message: _status,
      );
    }

    if (phase == _SenderPhase.connected) {
      return StatusBanner(
        tone: StatusTone.success,
        title: 'Device connected',
        message: _status,
      );
    }

    if (phase == _SenderPhase.waiting) {
      return StatusBanner(
        tone: StatusTone.info,
        icon: Icons.qr_code_scanner,
        title: 'Ready to connect',
        message: _status,
      );
    }

    return StatusBanner(
      tone: StatusTone.info,
      icon: Icons.pause_circle_outline_rounded,
      title: 'Not sharing yet',
      message: _status,
    );
  }

  @override
  Widget build(BuildContext context) {
    final String? qrData = _senderService.pairingData;
    final bool running = _senderService.isRunning;
    final _SenderPhase phase = _phaseFor(running);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Connect device'),
        actions: const <Widget>[ThemeToggleButton(), SizedBox(width: 8)],
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
              children: <Widget>[
                _buildStatusBanner(phase),
                const SizedBox(height: AppSpacing.lg),
                _buildQrCard(context, qrData, running),
                if (running) ...<Widget>[
                  const SizedBox(height: AppSpacing.lg),
                  _buildDetailsCard(context),
                ],
                const SizedBox(height: AppSpacing.lg),
                const _ConnectStepsCard(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildQrCard(BuildContext context, String? qrData, bool running) {
    final bool? healthPassed = _healthCheckPassed;

    return AppCard(
      padding: const EdgeInsets.all(AppSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            'Connect a device',
            textAlign: TextAlign.center,
            style: context.text.headlineSmall,
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            'Start sharing, then scan the QR code using ShareCare on the '
            'receiving device.',
            textAlign: TextAlign.center,
            style: context.text.bodyLarge?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: AppSpacing.xl),
          // 254 = the 230 px QR code plus 12 px of white padding on each
          // side. Reserving it keeps the layout still when the code appears.
          SizedBox(
            height: 254,
            child: AnimatedSwitcher(
              duration: motionDuration(
                context,
                const Duration(milliseconds: 250),
              ),
              child: qrData != null && _senderService.localAddress != null
                  ? _QrTile(key: const ValueKey<String>('qr'), data: qrData)
                  : const _QrPlaceholder(key: ValueKey<String>('placeholder')),
            ),
          ),
          if (running) ...<Widget>[
            const SizedBox(height: AppSpacing.lg),
            Center(
              child: InfoChip(
                icon: Icons.insert_drive_file_outlined,
                label: '${fileCountLabel(widget.files.length)} ready to send',
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            OutlinedButton.icon(
              onPressed: qrData == null
                  ? null
                  : () async {
                      final String code = qrData;
                      await Clipboard.setData(ClipboardData(text: code));

                      if (!context.mounted) return;

                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Pairing code copied.')),
                      );
                    },
              icon: const Icon(Icons.copy_rounded),
              label: const Text('Copy pairing code'),
            ),
          ],
          const SizedBox(height: AppSpacing.xl),
          PressableScale(
            enabled: !(_isStarting || running),
            child: FilledButton.icon(
              onPressed: _isStarting || running ? null : _startSender,
              icon: _isStarting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      _errorMessage != null
                          ? Icons.refresh_rounded
                          : Icons.play_arrow,
                    ),
              label: Text(
                _isStarting
                    ? 'Starting...'
                    : _errorMessage != null
                    ? 'Try again'
                    : 'Start sharing',
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          PressableScale(
            enabled: running,
            child: OutlinedButton.icon(
              onPressed: running ? _stopSender : null,
              icon: const Icon(Icons.stop),
              label: const Text('Stop sharing'),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          PressableScale(
            enabled: running && !_isChecking,
            child: OutlinedButton.icon(
              onPressed: running && !_isChecking ? _testSender : null,
              icon: _isChecking
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.network_check),
              label: Text(_isChecking ? 'Testing...' : 'Test connection'),
            ),
          ),
          if (healthPassed != null) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            Center(
              child: Semantics(
                liveRegion: true,
                child: InfoChip(
                  tone: healthPassed ? StatusTone.success : StatusTone.error,
                  icon: healthPassed
                      ? Icons.check_circle_rounded
                      : Icons.cancel_rounded,
                  label: healthPassed
                      ? 'Connection test passed'
                      : 'Connection test failed',
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDetailsCard(BuildContext context) {
    final String? pairedAddress = _pairedDeviceAddress;
    final String? pairingData = _senderService.pairingData;
    String? sessionToken;

    if (pairingData != null) {
      try {
        final dynamic decoded = jsonDecode(pairingData);

        if (decoded is Map<String, dynamic>) {
          final dynamic value = decoded['token'];

          if (value is String && value.isNotEmpty) {
            sessionToken = value;
          }
        }
      } catch (_) {
        // Pairing data may not be available yet.
      }
    }

    return AppCard(
      padding: EdgeInsets.zero,
      child: ExpansionTile(
        shape: const Border(),
        collapsedShape: const Border(),
        tilePadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.xl,
          vertical: AppSpacing.xs,
        ),
        childrenPadding: const EdgeInsets.fromLTRB(
          AppSpacing.xl,
          0,
          AppSpacing.xl,
          AppSpacing.lg,
        ),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        expandedAlignment: Alignment.centerLeft,
        leading: const Icon(Icons.info_outline_rounded),
        title: Text('Connection details', style: context.text.titleMedium),
        subtitle: const Text('For troubleshooting'),
        children: <Widget>[
          SelectableText(
            'Sender address: '
            '${_senderService.localAddress ?? "Not found"}',
          ),
          const SizedBox(height: AppSpacing.xs),
          Text('Port: ${_senderService.port}'),
          if (sessionToken != null) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            const Text(
              'Session token',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: AppSpacing.xs),
            SelectableText(sessionToken),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: sessionToken!));

                  if (!context.mounted) return;

                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Session token copied.')),
                  );
                },
                icon: const Icon(Icons.copy_rounded),
                label: const Text('Copy session token'),
              ),
            ),
          ],
          if (pairedAddress != null) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            SelectableText('Connected device address: $pairedAddress'),
          ],
        ],
      ),
    );
  }
}

class _QrTile extends StatelessWidget {
  const _QrTile({super.key, required this.data});

  final String data;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Semantics(
        label: 'QR code for connecting another device',
        image: true,
        excludeSemantics: true,
        // The code stays black on white in both themes so cameras can
        // always read it.
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(color: context.colors.outlineVariant),
          ),
          child: QrImageView(
            data: data,
            version: QrVersions.auto,
            size: 230,
            backgroundColor: Colors.white,
          ),
        ),
      ),
    );
  }
}

class _QrPlaceholder extends StatelessWidget {
  const _QrPlaceholder({super.key});

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = context.colors;

    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ExcludeSemantics(
            child: Icon(Icons.qr_code_2, size: 72, color: scheme.outline),
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            'Start sharing to show the QR code',
            textAlign: TextAlign.center,
            style: context.text.bodyLarge?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _ConnectStepsCard extends StatelessWidget {
  const _ConnectStepsCard();

  @override
  Widget build(BuildContext context) {
    return const AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SectionHeader(title: 'How to connect'),
          SizedBox(height: AppSpacing.lg),
          StepRow(
            number: 1,
            title: 'Join the same network',
            description:
                'Connect both devices to the same Wi-Fi network or hotspot.',
          ),
          SizedBox(height: AppSpacing.lg),
          StepRow(
            number: 2,
            title: 'Open Receive files',
            description:
                'On the other device, open ShareCare and tap Receive files.',
          ),
          SizedBox(height: AppSpacing.lg),
          StepRow(
            number: 3,
            title: 'Scan this QR code',
            description:
                'Point the other device\u2019s camera at the code above.',
          ),
        ],
      ),
    );
  }
}

// ===========================================================================
// Receiver screen
// ===========================================================================

enum _RxPhase { idle, queued, downloading, saved, failed }

class _RxStatus {
  const _RxStatus(this.phase, {this.message});

  final _RxPhase phase;
  final String? message;
}

class ReceiverScreen extends StatefulWidget {
  const ReceiverScreen({super.key});

  @override
  State<ReceiverScreen> createState() => _ReceiverScreenState();
}

class _ReceiverScreenState extends State<ReceiverScreen> {
  final MobileScannerController _scannerController = MobileScannerController();

  /// Saves into one folder that the user picks once per connection.
  final AndroidFileSaver _saver = AndroidFileSaver();

  ReceiverService? _service;

  bool _isConnecting = false;
  bool _hasProcessedCode = false;
  bool _isDownloading = false;
  bool _cancelRequested = false;

  /// Changes on every connect/disconnect so a download loop that belongs to an
  /// old connection can tell it must stop touching the screen.
  int _sessionId = 0;

  String _status = 'Scan the QR code shown on the sending device.';
  String? _errorMessage;

  List<ReceivedFile> _files = <ReceivedFile>[];
  final Set<String> _selectedIds = <String>{};
  final Map<String, _RxStatus> _items = <String, _RxStatus>{};

  TransferTracker? _tracker;

  @override
  void dispose() {
    _sessionId++;
    _service?.dispose();
    _scannerController.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------------------
  // Pairing
  // -------------------------------------------------------------------------

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_isConnecting || _hasProcessedCode) return;

    String? rawValue;

    for (final Barcode barcode in capture.barcodes) {
      if (barcode.rawValue != null && barcode.rawValue!.isNotEmpty) {
        rawValue = barcode.rawValue;
        break;
      }
    }

    if (rawValue == null) return;

    setState(() {
      _isConnecting = true;
      _hasProcessedCode = true;
      _errorMessage = null;
      _status = 'Reading pairing information...';
    });

    ReceiverService? created;

    try {
      final PairingInfo pairing = PairingInfo.fromPayload(rawValue);
      final ReceiverService service = ReceiverService(
        pairing: pairing,
        fileSaver: _saver,
      );
      created = service;

      await service.pair();
      final List<ReceivedFile> files = await service.fetchFiles();

      if (!mounted) {
        service.dispose();
        return;
      }

      setState(() {
        _sessionId++;
        _service = service;
        _files = files;
        _items.clear();
        _selectedIds
          ..clear()
          ..addAll(files.map((ReceivedFile f) => f.id));
        _status = files.isEmpty
            ? 'Connected, but the sender has no files to share.'
            : 'Connected. Choose the files you want, then tap Download.';
      });
    } catch (error) {
      created?.dispose();

      if (!mounted) return;

      setState(() {
        _errorMessage = error.toString();
        _status = 'Pairing failed.';
        _hasProcessedCode = false;
      });
    } finally {
      if (mounted) {
        setState(() {
          _isConnecting = false;
        });
      }
    }
  }

  Future<void> _scanAgain() async {
    _sessionId++;
    _cancelRequested = true;
    _service?.dispose();

    setState(() {
      _service = null;
      _hasProcessedCode = false;
      _isConnecting = false;
      _isDownloading = false;
      _tracker = null;
      _files = <ReceivedFile>[];
      _selectedIds.clear();
      _items.clear();
      _errorMessage = null;
      _status = 'Scan the QR code shown on the sending device.';
    });

    await _scannerController.start();
  }

  // -------------------------------------------------------------------------
  // Destination folder
  // -------------------------------------------------------------------------

  Future<bool> _chooseFolder() async {
    try {
      final bool chosen = await _saver.chooseDestination();

      if (mounted) {
        setState(() {
          if (chosen) _errorMessage = null;
        });
      }

      return chosen;
    } catch (error) {
      if (mounted) {
        setState(() {
          _errorMessage = error.toString();
          _status = 'Could not use that folder.';
        });
      }

      return false;
    }
  }

  // -------------------------------------------------------------------------
  // Downloading
  // -------------------------------------------------------------------------

  void _toggleAll(bool selectAll) {
    setState(() {
      _selectedIds.clear();

      if (selectAll) {
        for (final ReceivedFile file in _files) {
          if (_items[file.id]?.phase != _RxPhase.saved) {
            _selectedIds.add(file.id);
          }
        }
      }
    });
  }

  void _cancelDownload() {
    if (!_isDownloading) return;

    _cancelRequested = true;
    _service?.cancelDownload();

    setState(() {
      _status = 'Cancelling...';
    });
  }

  /// Folder archives are unpacked into the chosen folder instead of being
  /// saved as a ZIP.
  Future<SaveResult> _commitFolderArchive(
    StagedFile staged,
    String safeName,
  ) async {
    final String? destination = _saver.destinationUri;

    if (destination == null) {
      throw const TransferException('Choose a destination folder first.');
    }

    final String? folder = await FolderArchiveReceiver.extractOnAndroid(
      zipPath: staged.file.path,
      suggestedFolderName: FolderArchiveReceiver.folderNameFromArchiveName(
        safeName,
      ),
      destinationUri: destination,
    );

    if (folder == null) {
      return const SaveResult.cancelled();
    }

    return SaveResult.saved(name: folder);
  }

  Future<void> _downloadSelected() async {
    final ReceiverService? service = _service;
    if (service == null || _isDownloading) return;

    final List<ReceivedFile> queue = _files
        .where(
          (ReceivedFile f) =>
              _selectedIds.contains(f.id) &&
              _items[f.id]?.phase != _RxPhase.saved,
        )
        .toList();

    if (queue.isEmpty) return;

    // The folder is asked for once. Every file in the queue (and any later
    // download in this connection) is saved there without another dialog.
    if (_saver.destinationUri == null) {
      final bool chosen = await _chooseFolder();
      if (!chosen || !mounted) return;
    }

    // The connection may have been closed while the folder picker was open.
    if (!identical(_service, service)) return;

    final int session = _sessionId;

    final TransferTracker tracker = TransferTracker(
      totalBytes: queue.fold<int>(0, (int sum, ReceivedFile f) => sum + f.size),
      totalFiles: queue.length,
    );

    setState(() {
      _isDownloading = true;
      _cancelRequested = false;
      _errorMessage = null;
      _tracker = tracker;

      for (final ReceivedFile file in queue) {
        _items[file.id] = const _RxStatus(_RxPhase.queued);
      }
    });

    int saved = 0;
    int failed = 0;
    String? lastError;
    bool cancelled = false;

    try {
      await TransferKeepAlive.hold('receive');

      for (int index = 0; index < queue.length; index++) {
        final ReceivedFile file = queue[index];

        if (_cancelRequested || !mounted || session != _sessionId) {
          cancelled = true;
          break;
        }

        setState(() {
          tracker.startFile(file.name, file.size);
          _items[file.id] = const _RxStatus(_RxPhase.downloading);
          _status =
              'Downloading ${file.name} (${index + 1} of ${queue.length})...';
        });

        try {
          final bool isArchive = FolderArchiveReceiver.isFolderArchiveName(
            file.name,
          );

          final SaveResult result = await service.receiveFile(
            file,
            onProgress: (int received, int total) {
              if (!mounted || session != _sessionId) return;

              setState(() {
                tracker.updateCurrent(received);
              });
            },
            onDownloaded: (String safeName) {
              if (!mounted || session != _sessionId) return;

              setState(() {
                _status = isArchive
                    ? 'Extracting $safeName...'
                    : 'Saving $safeName...';
              });
            },
            commitHandler: isArchive ? _commitFolderArchive : null,
          );

          tracker.finishFile();

          if (!mounted || session != _sessionId) return;

          if (result.wasSaved) {
            saved++;

            setState(() {
              _items[file.id] = _RxStatus(
                _RxPhase.saved,
                message: isArchive
                    ? 'Extracted to ${result.savedName}'
                    : result.savedName,
              );
              _selectedIds.remove(file.id);
            });
          } else {
            setState(() {
              _items[file.id] = const _RxStatus(_RxPhase.idle);
            });
          }
        } on TransferCancelledException {
          tracker.abandonFile();
          cancelled = true;

          if (mounted && session == _sessionId) {
            setState(() {
              _items[file.id] = const _RxStatus(_RxPhase.idle);
            });
          }
          break;
        } catch (error) {
          tracker.abandonFile();
          failed++;
          lastError = error.toString();

          if (!mounted || session != _sessionId) return;

          final String message = lastError;
          setState(() {
            _items[file.id] = _RxStatus(_RxPhase.failed, message: message);
          });
        }
      }
    } finally {
      await TransferKeepAlive.release('receive');
    }

    if (!mounted || session != _sessionId) return;

    setState(() {
      _isDownloading = false;
      _tracker = null;

      for (final ReceivedFile file in queue) {
        if (_items[file.id]?.phase == _RxPhase.queued) {
          _items[file.id] = const _RxStatus(_RxPhase.idle);
        }
      }

      if (cancelled) {
        _status = saved == 0
            ? 'Download cancelled.'
            : 'Download cancelled. ${fileCountLabel(saved)} saved.';
      } else if (failed > 0) {
        _errorMessage = lastError;
        _status =
            '$saved saved, $failed could not be received. '
            'See the list for details.';
      } else {
        _status =
            'Saved ${fileCountLabel(saved)} to '
            '${_saver.destinationPath ?? 'the chosen folder'}.';
      }
    });
  }

  // -------------------------------------------------------------------------
  // Build
  // -------------------------------------------------------------------------

  Widget _buildStatusBanner(bool paired) {
    final String? error = _errorMessage;

    if (error != null) {
      return StatusBanner(
        tone: StatusTone.error,
        title: paired
            ? 'Connected, but something went wrong'
            : 'Could not connect',
        message: _status,
        details: 'Details: $error',
      );
    }

    if (_isDownloading) {
      final TransferTracker? tracker = _tracker;

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          StatusBanner(
            tone: StatusTone.info,
            icon: Icons.downloading_rounded,
            title: 'Receiving files',
            message: _status,
          ),
          if (tracker != null) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            TransferProgressPanel(tracker: tracker),
          ],
        ],
      );
    }

    if (_isConnecting) {
      return StatusBanner(
        tone: StatusTone.progress,
        title: 'Connecting',
        message: _status,
      );
    }

    if (paired) {
      return StatusBanner(
        tone: StatusTone.success,
        title: 'Connected',
        message: _status,
      );
    }

    return StatusBanner(
      tone: StatusTone.info,
      icon: Icons.qr_code_scanner,
      title: 'Ready to scan',
      message: _status,
    );
  }

  Widget _buildScannerCard() {
    return AppCard(
      padding: EdgeInsets.zero,
      radius: AppRadius.xl,
      child: SizedBox(
        height: 360,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            MobileScanner(controller: _scannerController, onDetect: _onDetect),
            const IgnorePointer(child: _ScannerOverlay()),
          ],
        ),
      ),
    );
  }

  Widget _buildConnectedCard(BuildContext context) {
    final StatusColors status = context.statusColors;

    return AppCard(
      padding: const EdgeInsets.symmetric(
        vertical: AppSpacing.xl,
        horizontal: AppSpacing.lg,
      ),
      child: Column(
        children: <Widget>[
          IconBadge(
            icon: Icons.check_rounded,
            size: 72,
            circular: true,
            background: status.successContainer,
            foreground: status.onSuccessContainer,
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            'Connected to the sending device',
            textAlign: TextAlign.center,
            style: context.text.titleMedium,
          ),
        ],
      ),
    );
  }

  Widget _buildDestinationCard(BuildContext context) {
    final String? path = _saver.destinationPath;

    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const SectionHeader(title: 'Save to'),
          const SizedBox(height: AppSpacing.md),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const Icon(Icons.folder_outlined),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  path ??
                      'No folder chosen yet. You will be asked once when '
                          'you start a download.',
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              style: FilledButton.styleFrom(minimumSize: const Size(170, 44)),
              onPressed: _isDownloading ? null : _chooseFolder,
              icon: const Icon(Icons.folder_open_outlined),
              label: Text(path == null ? 'Choose folder' : 'Change folder'),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            'Every selected file is saved here without asking again. '
            'Existing files are never overwritten; a new copy is saved '
            'as "name (1)".',
            style: context.text.bodyMedium?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFilesSection(BuildContext context) {
    final ColorScheme scheme = context.colors;

    final List<ReceivedFile> selectable = _files
        .where((ReceivedFile f) => _items[f.id]?.phase != _RxPhase.saved)
        .toList();
    final bool allSelected =
        selectable.isNotEmpty &&
        selectable.every((ReceivedFile f) => _selectedIds.contains(f.id));

    int selectedBytes = 0;
    int selectedCount = 0;
    for (final ReceivedFile file in _files) {
      if (_selectedIds.contains(file.id) &&
          _items[file.id]?.phase != _RxPhase.saved) {
        selectedBytes += file.size;
        selectedCount++;
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SectionHeader(title: 'Files available (${_files.length})'),
        const SizedBox(height: AppSpacing.md),
        if (_files.isEmpty)
          const EmptyState(
            icon: Icons.folder_off_outlined,
            title: 'No files to receive',
            message: 'No files were selected on the sending device.',
          )
        else ...<Widget>[
          Row(
            children: <Widget>[
              Checkbox(
                value: allSelected,
                onChanged: _isDownloading || selectable.isEmpty
                    ? null
                    : (bool? _) => _toggleAll(!allSelected),
              ),
              Expanded(
                child: Text(
                  selectedCount == 0
                      ? 'Nothing selected'
                      : '${fileCountLabel(selectedCount)} selected, '
                            '${formatBytes(selectedBytes)}',
                  style: context.text.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          ..._files.map(
            (ReceivedFile file) => _buildReceivedFileTile(context, file),
          ),
          const SizedBox(height: AppSpacing.sm),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(200, 52)),
            onPressed: _isDownloading || selectedCount == 0
                ? null
                : _downloadSelected,
            icon: const Icon(Icons.download_rounded),
            label: Text(
              selectedCount == 0
                  ? 'Download selected'
                  : 'Download selected ($selectedCount)',
            ),
          ),
          if (_isDownloading) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(130, 48)),
              onPressed: _cancelDownload,
              icon: const Icon(Icons.stop_rounded),
              label: const Text('Cancel'),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildReceivedFileTile(BuildContext context, ReceivedFile file) {
    final ColorScheme scheme = context.colors;
    final StatusColors status = context.statusColors;

    final _RxStatus? item = _items[file.id];
    final _RxPhase phase = item?.phase ?? _RxPhase.idle;
    final String? message = item?.message;
    final bool saved = phase == _RxPhase.saved;

    Widget? statusLine;
    Widget? trailing;

    switch (phase) {
      case _RxPhase.idle:
        break;
      case _RxPhase.queued:
        statusLine = Text(
          'Waiting...',
          style: context.text.bodyMedium?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        );
        break;
      case _RxPhase.downloading:
        final double fraction = _tracker?.fileFraction ?? 0;
        statusLine = Padding(
          padding: const EdgeInsets.only(top: AppSpacing.xs),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              LinearProgressIndicator(value: fraction),
              const SizedBox(height: AppSpacing.xs),
              Text(
                'Downloading ${(fraction * 100).floor()}%',
                style: context.text.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        );
        break;
      case _RxPhase.saved:
        trailing = Icon(Icons.check_circle_rounded, color: status.success);
        statusLine = Text(
          message != null && message != file.name
              ? 'Saved as $message'
              : 'Saved',
          style: context.text.bodyMedium?.copyWith(
            color: status.success,
            fontWeight: FontWeight.w700,
          ),
        );
        break;
      case _RxPhase.failed:
        trailing = Icon(Icons.error_outline, color: scheme.error);
        statusLine = Text(
          message ?? 'Could not be received',
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: context.text.bodyMedium?.copyWith(color: scheme.error),
        );
        break;
    }

    return Padding(
      key: ValueKey<String>(file.id),
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Row(
        children: <Widget>[
          Checkbox(
            value: _selectedIds.contains(file.id),
            onChanged: _isDownloading || saved
                ? null
                : (bool? value) {
                    setState(() {
                      if (value == true) {
                        _selectedIds.add(file.id);
                      } else {
                        _selectedIds.remove(file.id);
                      }
                    });
                  },
          ),
          Expanded(
            child: FileTile(
              standalone: true,
              icon: iconForFile(file.name),
              name: file.name,
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    formatBytes(file.size),
                    style: context.text.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  ?statusLine,
                ],
              ),
              trailing: trailing,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool paired = _service != null;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Receive files'),
        actions: <Widget>[
          const ThemeToggleButton(),
          IconButton(
            tooltip: 'Switch camera',
            onPressed: paired ? null : () => _scannerController.switchCamera(),
            icon: const Icon(Icons.cameraswitch),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
              children: <Widget>[
                if (!paired)
                  _buildScannerCard()
                else
                  _buildConnectedCard(context),
                const SizedBox(height: AppSpacing.lg),
                _buildStatusBanner(paired),
                if (!paired && _hasProcessedCode && !_isConnecting) ...<Widget>[
                  const SizedBox(height: AppSpacing.md),
                  PressableScale(
                    child: FilledButton.icon(
                      onPressed: _scanAgain,
                      icon: const Icon(Icons.refresh_rounded),
                      label: const Text('Try scanning again'),
                    ),
                  ),
                ],
                if (paired) ...<Widget>[
                  const SizedBox(height: AppSpacing.sm),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      onPressed: _scanAgain,
                      icon: const Icon(Icons.link_off),
                      label: const Text('Disconnect'),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  _buildDestinationCard(context),
                  const SizedBox(height: AppSpacing.lg),
                  _buildFilesSection(context),
                ],
                if (!paired) ...<Widget>[
                  const SizedBox(height: AppSpacing.lg),
                  const InstructionCard(
                    icon: Icons.wifi,
                    title: 'Network required',
                    description:
                        'Both devices must be able to communicate over the '
                        'same local network, or connect both devices through '
                        'a compatible hotspot. Mobile data alone is not '
                        'enough.',
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Corner guides and a hint drawn over the live camera view.
///
/// Colors here are fixed on purpose: they sit on top of the camera image, not
/// on the app theme, so they must stay readable in both themes.
class _ScannerOverlay extends StatelessWidget {
  const _ScannerOverlay();

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        const CustomPaint(painter: _ScannerCornersPainter()),
        Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.lg,
                vertical: AppSpacing.sm,
              ),
              decoration: BoxDecoration(
                color: Colors.black.withAlpha(150),
                borderRadius: BorderRadius.circular(999),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(Icons.qr_code_scanner, size: 18, color: Colors.white),
                  SizedBox(width: AppSpacing.sm),
                  Flexible(
                    child: Text(
                      'Point the camera at the QR code',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ScannerCornersPainter extends CustomPainter {
  const _ScannerCornersPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final double side = size.shortestSide * 0.62;
    final Rect rect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height / 2 - 12),
      width: side,
      height: side,
    );
    final double arm = side * 0.22;

    final Paint paint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    canvas.drawPath(
      Path()
        ..moveTo(rect.left, rect.top + arm)
        ..lineTo(rect.left, rect.top)
        ..lineTo(rect.left + arm, rect.top),
      paint,
    );
    canvas.drawPath(
      Path()
        ..moveTo(rect.right - arm, rect.top)
        ..lineTo(rect.right, rect.top)
        ..lineTo(rect.right, rect.top + arm),
      paint,
    );
    canvas.drawPath(
      Path()
        ..moveTo(rect.left, rect.bottom - arm)
        ..lineTo(rect.left, rect.bottom)
        ..lineTo(rect.left + arm, rect.bottom),
      paint,
    );
    canvas.drawPath(
      Path()
        ..moveTo(rect.right - arm, rect.bottom)
        ..lineTo(rect.right, rect.bottom)
        ..lineTo(rect.right, rect.bottom - arm),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ===========================================================================
// Shared instruction card
// ===========================================================================

class InstructionCard extends StatelessWidget {
  const InstructionCard({
    super.key,
    required this.icon,
    required this.title,
    required this.description,
  });

  final IconData icon;
  final String title;
  final String description;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      child: MergeSemantics(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            IconBadge(icon: icon),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(title, style: context.text.titleSmall),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    description,
                    style: context.text.bodyMedium?.copyWith(
                      color: context.colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}