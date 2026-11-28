
import 'dart:io';

/// Whether the current platform uses the desktop interface.
bool get isDesktopPlatform =>
    Platform.isWindows || Platform.isMacOS || Platform.isLinux;

/// Whether the current platform is Android.
bool get isAndroidPlatform => Platform.isAndroid;

/// Whether the current platform is iOS.
bool get isIOSPlatform => Platform.isIOS;

/// Whether the current platform is Windows.
bool get isWindowsPlatform => Platform.isWindows;

/// Whether the current platform is macOS.
bool get isMacOSPlatform => Platform.isMacOS;

/// Whether the current platform is Linux.
bool get isLinuxPlatform => Platform.isLinux;
