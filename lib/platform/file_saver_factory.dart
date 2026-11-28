
import 'android_file_saver.dart';
import 'file_saver.dart';
import 'ios_file_saver.dart';
import 'macos_file_saver.dart';
import 'platform_info.dart';
import 'windows_file_saver.dart';

/// Chooses the correct file-saving implementation for this platform.
FileSaver createFileSaver() {
  if (isAndroidPlatform) {
    return AndroidFileSaver();
  }

  if (isIOSPlatform) {
    return IOSFileSaver();
  }

  if (isWindowsPlatform) {
    return WindowsFileSaver();
  }

  if (isMacOSPlatform) {
    return MacOSFileSaver();
  }

  throw UnsupportedError(
    'ShareCare file saving is not supported on this platform yet.',
  );
}
