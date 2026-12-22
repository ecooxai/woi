import 'dart:async';

import 'package:flutter/material.dart';

/// Whether the transcript is moving, and the work that waits until it rests.
///
/// Wheel ticks begin and end a scroll at once, so "moving" lasts until
/// [delay] after the last scroll update.
class ScrollSettle {
  ScrollSettle({this.delay = const Duration(milliseconds: 150), this.perFrame = 4});

  final Duration delay;

  /// Waiting callbacks run in one frame, so that resting costs no long frame.
  final int perFrame;

  final _waiting = <VoidCallback>{};
  Timer? _timer;
  bool _disposed = false;

  bool get scrolling => _timer != null;

  @visibleForTesting
  int get waiting => _waiting.length;

  /// Call on every scroll update.
  void scrolled() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = Timer(delay, () {
      _timer = null;
      _drain();
    });
  }

  /// Runs [callback] once, after the scrolling has settled.
  void whenSettled(VoidCallback callback) => _waiting.add(callback);

  void forget(VoidCallback callback) => _waiting.remove(callback);

  void _drain() {
    if (_disposed || scrolling || _waiting.isEmpty) return;
    final batch = _waiting.take(perFrame).toList();
    _waiting.removeAll(batch);
    for (final callback in batch) {
      callback();
    }
    if (_waiting.isEmpty) return;
    WidgetsBinding.instance
      ..addPostFrameCallback((_) => _drain())
      ..ensureVisualUpdate();
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _waiting.clear();
  }
}

/// Makes a [ScrollSettle] available to the tiles below.
class ScrollSettleScope extends InheritedWidget {
  const ScrollSettleScope({super.key, required this.settle, required super.child});

  final ScrollSettle settle;

  @override
  bool updateShouldNotify(ScrollSettleScope oldWidget) => settle != oldWidget.settle;
}

/// For controls that are costly to mount (a Material button with a tooltip
/// is about 50 elements): a tile that scrolls into view starts with a
/// look-alike and gets the real controls when the scrolling has settled.
/// Outside a moving transcript [chromeReady] is true from the first build.
mixin DeferredChrome<T extends StatefulWidget> on State<T> {
  ScrollSettle? _settle;

  bool get chromeReady => _settle == null;

  @override
  void initState() {
    super.initState();
    final settle = context.getInheritedWidgetOfExactType<ScrollSettleScope>()?.settle;
    if (settle == null || !settle.scrolling) return;
    _settle = settle..whenSettled(showChrome);
  }

  /// Builds the real controls now.
  void showChrome() {
    final settle = _settle;
    if (settle == null) return;
    settle.forget(showChrome);
    setState(() => _settle = null);
  }

  @override
  void dispose() {
    _settle?.forget(showChrome);
    super.dispose();
  }
}

/// The look-alike of a 30 px [IconButton] at rest: same size, icon,
/// semantics and tap, without ink, tooltip and focus handling.
class RestingIconButton extends StatelessWidget {
  const RestingIconButton({
    super.key,
    required this.icon,
    required this.iconSize,
    required this.color,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final double iconSize;
  final Color color;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    button: true,
    enabled: true,
    tooltip: tooltip,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: SizedBox.square(
        // The real button includes its padded tap target.
        dimension: Theme.of(context).materialTapTargetSize == MaterialTapTargetSize.padded
            ? kMinInteractiveDimension
            : 30,
        child: Center(
          child: Icon(icon, size: iconSize, color: color),
        ),
      ),
    ),
  );
}
