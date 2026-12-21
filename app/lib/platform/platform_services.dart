import 'dart:io';

import '../core/auth/pkce_login.dart';
import '../core/vision/ui_elements.dart';
import 'app_paths.dart';
import 'audio_io.dart';
import 'camera.dart';
import 'clipboard_access.dart';
import 'files.dart';
import 'file_picker.dart';
import 'input_control.dart';
import 'linux/linux_platform.dart';
import 'media_grab.dart';
import 'media_viewer.dart';
import 'screen_capture.dart';
import 'screen_clip_recorder.dart';
import 'shell.dart';
import 'python_runner.dart';

bool _always() => true;

/// Every OS-specific capability the app uses. Ports (Android, macOS, iOS)
/// provide their own implementation of each interface.
class PlatformServices {
  const PlatformServices({
    required this.paths,
    required this.audio,
    required this.screen,
    this.screenClips,
    required this.input,
    this.clipboard = const SystemClipboardAccess(),
    this.filePicker = const NativeFilePicker(),
    this.showKeyboard,
    required this.shell,
    this.pythonRunner,
    required this.files,
    required this.viewer,
    this.urlOpener,
    this.authPath,
    this.autoScreenshot = _always,
    this.deviceNote = '',
    this.screenSize,
    this.isMobile = false,
    CameraService? camera,
    this.mediaGrab = const NoMediaGrabber(),
    this.elements,
  }) : _camera = camera; // ignore: prefer_initializing_formals

  final AppPaths paths;
  final AudioIO audio;
  final ScreenCapture screen;

  /// Keeps what the model saw of the screen for the chat; null where the
  /// screen is never streamed.
  final ScreenClipRecorder? screenClips;
  final InputControl input;
  final ClipboardAccess clipboard;
  final FilePicker filePicker;

  /// Requests a software keyboard without selecting a text field, when supported.
  final Future<Map<String, Object?>> Function()? showKeyboard;
  final Shell shell;
  final PythonRunner? pythonRunner;
  PythonRunner get python => pythonRunner ?? ShellPythonRunner(shell);
  final Files files;
  final MediaViewer viewer;

  /// Opens the sign-in page (null: [defaultUrlOpener], xdg-open).
  final PlatformUrlOpener? urlOpener;

  /// Where the ChatGPT login lives (null: `$CODEX_HOME` or `~/.codex/auth.json`).
  final String? authPath;

  /// Whether a screenshot is attached to each spoken turn right now (Android:
  /// only while screen share runs).
  final bool Function() autoScreenshot;

  /// Extra facts for the model about the device (empty on the desktop).
  final String deviceNote;

  /// Current size of the whole screen in pixels, or null when unknown (the
  /// app then falls back to Flutter's display size).
  final Future<(int, int)?> Function()? screenSize;

  /// Phone/tablet: no sub-windows, touch targets, single-pane layout.
  final bool isMobile;

  /// Camera ("open camera"); a no-camera stub where none is wired.
  CameraService get camera => _camera ?? (_noCamera ??= NoCameraService());
  final CameraService? _camera;
  static NoCameraService? _noCamera;

  /// Video frame / audio clip extraction for media context.
  final MediaGrabber mediaGrab;

  /// Clickable elements from the accessibility tree (AT-SPI, Android
  /// accessibility); null where none is wired. click_screen targets matched
  /// here skip the vision model.
  final ElementSource? elements;

  /// Desktop platforms. Android needs async setup:
  /// `createAndroidPlatform()` (platform/android/android_platform.dart).
  static PlatformServices forCurrentPlatform() {
    if (Platform.isLinux) return createLinuxPlatform();
    throw UnsupportedError(
      'Woi currently supports Linux only (${Platform.operatingSystem} port pending).',
    );
  }
}
