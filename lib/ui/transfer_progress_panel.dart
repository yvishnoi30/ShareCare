import 'package:flutter/material.dart';

import '../transfer/transfer_progress.dart';
import '../utils/file_utils.dart';

/// Shows the progress of a transfer queue:
///  * a cumulative bar for all files (hidden when only one file is queued),
///  * a bar for the file that is being received,
///  * the current speed and the estimated time left.
///
/// The panel reads the [tracker] each time it is built, so the owning screen
/// only has to call setState when progress changes.
class TransferProgressPanel extends StatelessWidget {
  const TransferProgressPanel({super.key, required this.tracker});

  final TransferTracker tracker;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;

    final TextStyle? detail = theme.textTheme.bodyMedium?.copyWith(
      color: colors.onSurfaceVariant,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );

    final TextStyle? heading = theme.textTheme.titleSmall?.copyWith(
      fontWeight: FontWeight.w700,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );

    final bool multiple = tracker.totalFiles > 1;

    final double speed = tracker.bytesPerSecond;
    final Duration? eta = tracker.eta;

    final String speedText =
        speed <= 0 ? 'Measuring speed...' : formatSpeed(speed);
    final String etaText =
        eta == null ? 'Estimating time...' : '${formatDuration(eta)} left';
    final String rate = '$speedText  •  $etaText';

    final Widget fileSection = _Section(
      heading: multiple
          ? 'File ${tracker.currentIndex} of ${tracker.totalFiles}'
          : 'Receiving file',
      subheading: tracker.currentName,
      fraction: tracker.fileFraction,
      left:
          '${formatBytes(tracker.currentBytes)} of ${formatBytes(tracker.currentTotal)}',
      // With one file there is no overall section, so the speed lives here.
      right: multiple ? null : rate,
      headingStyle: heading,
      detailStyle: detail,
    );

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (multiple) ...<Widget>[
            _Section(
              heading: 'All files',
              subheading:
                  '${tracker.finishedFiles} of ${tracker.totalFiles} done',
              fraction: tracker.overallFraction,
              left:
                  '${formatBytes(tracker.overallBytes)} of ${formatBytes(tracker.totalBytes)}',
              right: rate,
              headingStyle: heading,
              detailStyle: detail,
            ),
            const SizedBox(height: 16),
          ],
          fileSection,
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({
    required this.heading,
    required this.subheading,
    required this.fraction,
    required this.left,
    required this.headingStyle,
    required this.detailStyle,
    this.right,
  });

  final String heading;
  final String subheading;
  final double fraction;
  final String left;
  final String? right;
  final TextStyle? headingStyle;
  final TextStyle? detailStyle;

  @override
  Widget build(BuildContext context) {
    final int percent = (fraction * 100).floor().clamp(0, 100);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(heading, style: headingStyle),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                subheading,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: detailStyle,
              ),
            ),
            const SizedBox(width: 8),
            Text('$percent%', style: headingStyle),
          ],
        ),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: LinearProgressIndicator(value: fraction, minHeight: 8),
        ),
        const SizedBox(height: 6),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          spacing: 12,
          runSpacing: 2,
          children: <Widget>[
            Text(left, style: detailStyle),
            if (right != null) Text(right!, style: detailStyle),
          ],
        ),
      ],
    );
  }
}