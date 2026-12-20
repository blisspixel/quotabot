import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'theme_spec.dart';
import 'typography.dart';

/// Tone for a command-menu row. Neutral rows keep a muted icon. Accent,
/// caution, and warning color the whole row so the exception is obvious.
enum AppCommandTone { neutral, accent, caution, warning }

/// One line under a command-menu header.
class AppCommandLine {
  const AppCommandLine(
    this.text, {
    this.tone = AppCommandTone.neutral,
    this.maxLines = 2,
    this.muted = true,
  });

  final String text;
  final AppCommandTone tone;
  final int maxLines;

  /// Neutral lines are muted. The account line turns this off so the address
  /// stays at full text color.
  final bool muted;
}

/// Entry in a [showAppCommandMenu] panel.
sealed class AppCommandEntry<T> {
  const AppCommandEntry();
}

/// Non-interactive identity block. It is not a disabled menu row.
class AppCommandHeader<T> extends AppCommandEntry<T> {
  const AppCommandHeader({
    required this.title,
    this.meta,
    this.lines = const [],
  });

  final String title;
  final String? meta;
  final List<AppCommandLine> lines;
}

/// One activatable command.
class AppCommandAction<T> extends AppCommandEntry<T> {
  const AppCommandAction({
    required this.value,
    required this.label,
    required this.icon,
    this.detail,
    this.selected = false,
    this.tone = AppCommandTone.neutral,
    this.separated = false,
  });

  final T value;
  final String label;
  final IconData icon;
  final String? detail;
  final bool selected;
  final AppCommandTone tone;

  /// Draws a hairline above this row. Use it for the last, less common action.
  final bool separated;
}

/// Marker for the open command menu, so tests can scope a header that repeats
/// a name already on screen.
class AppCommandMenu extends StatelessWidget {
  const AppCommandMenu({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}

/// Compact desktop menu anchored at [globalPosition].
///
/// Stock popup rows are 48px material items, and a disabled item cannot carry
/// an identity header without looking broken. This panel keeps a real header,
/// 32px rows, and a hairline before a separated action.
Future<T?> showAppCommandMenu<T>({
  required BuildContext context,
  required Offset globalPosition,
  required List<AppCommandEntry<T>> entries,
}) {
  if (entries.isEmpty || !context.mounted) return Future<T?>.value();
  final navigator = Navigator.of(context, rootNavigator: true);
  final overlay = navigator.overlay?.context.findRenderObject();
  if (overlay is! RenderBox || !overlay.attached) return Future<T?>.value();
  final anchor = overlay.globalToLocal(globalPosition);
  final themes = InheritedTheme.capture(from: context, to: navigator.context);
  return navigator.push<T>(
    _AppCommandMenuRoute<T>(
      anchor: anchor,
      entries: entries,
      themes: themes,
      reduceMotion: MediaQuery.disableAnimationsOf(context),
    ),
  );
}

class _AppCommandMenuRoute<T> extends PopupRoute<T> {
  _AppCommandMenuRoute({
    required this.anchor,
    required this.entries,
    required this.themes,
    required this.reduceMotion,
  });

  final Offset anchor;
  final List<AppCommandEntry<T>> entries;
  final CapturedThemes themes;
  final bool reduceMotion;

  @override
  Duration get transitionDuration =>
      reduceMotion ? Duration.zero : const Duration(milliseconds: 90);

  @override
  Duration get reverseTransitionDuration =>
      reduceMotion ? Duration.zero : const Duration(milliseconds: 60);

  @override
  bool get barrierDismissible => true;

  @override
  Color? get barrierColor => const Color(0x00000000);

  @override
  String get barrierLabel => 'Dismiss menu';

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final motion = reduceMotion ? kAlwaysCompleteAnimation : animation;
    return CustomSingleChildLayout(
      delegate: _MenuLayout(anchor),
      child: FadeTransition(
        opacity: motion,
        child: themes.wrap(
          AppCommandMenu(child: _AppCommandPanel<T>(entries: entries)),
        ),
      ),
    );
  }
}

class _MenuLayout extends SingleChildLayoutDelegate {
  _MenuLayout(this.anchor);

  final Offset anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    double room(double extent, double fallback) {
      if (!extent.isFinite) return fallback;
      final available = extent - 16;
      return available < 0 ? 0 : available;
    }

    return BoxConstraints(
      minWidth: 0,
      maxWidth: room(constraints.maxWidth, 280),
      minHeight: 0,
      maxHeight: room(constraints.maxHeight, 480),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    var x = anchor.dx;
    var y = anchor.dy;
    if (x + childSize.width > size.width - 8) {
      x = size.width - 8 - childSize.width;
    }
    if (y + childSize.height > size.height - 8) {
      y = anchor.dy - childSize.height;
    }
    if (x < 8) x = 8;
    if (y < 8) y = 8;
    return Offset(x, y);
  }

  @override
  bool shouldRelayout(_MenuLayout oldDelegate) => oldDelegate.anchor != anchor;
}

class _AppCommandPanel<T> extends StatefulWidget {
  const _AppCommandPanel({required this.entries});

  final List<AppCommandEntry<T>> entries;

  @override
  State<_AppCommandPanel<T>> createState() => _AppCommandPanelState<T>();
}

class _AppCommandPanelState<T> extends State<_AppCommandPanel<T>> {
  late final List<FocusNode> _actions = [
    for (
      var i = 0;
      i < widget.entries.whereType<AppCommandAction<T>>().length;
      i++
    )
      FocusNode(debugLabel: 'command-$i'),
  ];

  @override
  void dispose() {
    for (final node in _actions) {
      node.dispose();
    }
    super.dispose();
  }

  late final int _initialFocus = widget.entries
      .whereType<AppCommandAction<T>>()
      .toList()
      .indexWhere((entry) => entry.selected);

  void _move(int delta) {
    if (_actions.isEmpty) return;
    final current = _actions.indexWhere((node) => node.hasFocus);
    final raw = current < 0 ? 0 : current + delta;
    final last = _actions.length - 1;
    final next = raw < 0 ? 0 : (raw > last ? last : raw);
    final node = _actions[next];
    node.requestFocus();
    final target = node.context;
    if (target != null) Scrollable.ensureVisible(target, alignment: 0.5);
  }

  Color _tone(AppChromeTheme chrome, AppCommandTone tone) => switch (tone) {
    AppCommandTone.neutral => chrome.foreground,
    AppCommandTone.accent => chrome.accent,
    AppCommandTone.caution => chrome.caution,
    AppCommandTone.warning => chrome.warning,
  };

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);
    final rows = <Widget>[];
    var actionIndex = 0;
    for (final entry in widget.entries) {
      switch (entry) {
        case AppCommandHeader<T>():
          rows.add(_header(chrome, entry));
          rows.add(
            Container(
              height: 1,
              margin: const EdgeInsets.fromLTRB(8, 2, 8, 4),
              color: chrome.border,
            ),
          );
        case AppCommandAction<T>():
          if (entry.separated && rows.isNotEmpty) {
            rows.add(
              Container(
                height: 1,
                margin: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                color: chrome.border,
              ),
            );
          }
          final index = actionIndex;
          actionIndex += 1;
          rows.add(_action(chrome, entry, index));
      }
    }
    return Semantics(
      scopesRoute: true,
      namesRoute: true,
      explicitChildNodes: true,
      label: 'Menu',
      child: Material(
        color: chrome.card,
        elevation: 8,
        shadowColor: const Color(0x59000000),
        surfaceTintColor: const Color(0x00000000),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: chrome.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 220, maxWidth: 280),
          child: CallbackShortcuts(
            bindings: <ShortcutActivator, VoidCallback>{
              const SingleActivator(LogicalKeyboardKey.home): () =>
                  _move(-_actions.length),
              const SingleActivator(LogicalKeyboardKey.end): () =>
                  _move(_actions.length),
              const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                  _move(1),
              const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                  _move(-1),
            },
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: rows,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _header(AppChromeTheme chrome, AppCommandHeader<T> header) {
    final meta = header.meta?.trim();
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  header.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.bodySmall,
                    fontWeight: FontWeight.w700,
                    color: chrome.foreground,
                  ),
                ),
              ),
              if (meta != null && meta.isNotEmpty) ...[
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 120),
                  child: Text(
                    meta,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: TextStyle(
                      fontSize: AppType.caption,
                      color: chrome.muted,
                    ),
                  ),
                ),
              ],
            ],
          ),
          for (final line in header.lines) ...[
            const SizedBox(height: 2),
            Text(
              line.text,
              maxLines: line.maxLines,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.caption,
                color: line.tone == AppCommandTone.neutral
                    ? (line.muted ? chrome.muted : chrome.foreground)
                    : _tone(chrome, line.tone),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _action(AppChromeTheme chrome, AppCommandAction<T> action, int index) {
    final color = _tone(chrome, action.tone);
    final iconColor = action.tone == AppCommandTone.neutral
        ? chrome.muted
        : color;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: TextButton(
        focusNode: _actions[index],
        autofocus: index == (_initialFocus < 0 ? 0 : _initialFocus),
        onPressed: () => Navigator.of(context).pop<T>(action.value),
        style: TextButton.styleFrom(
          alignment: Alignment.centerLeft,
          minimumSize: const Size(0, 32),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: color,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
          splashFactory: NoSplash.splashFactory,
          overlayColor: chrome.foreground.withValues(alpha: 0.08),
          textStyle: const TextStyle(
            fontFamily: AppType.fontFamily,
            fontSize: AppType.bodySmall,
            fontWeight: FontWeight.w500,
          ),
        ),
        child: Row(
          children: [
            Icon(
              action.selected ? Icons.check_rounded : action.icon,
              size: 15,
              color: iconColor,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      action.label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (action.detail case final detail?)
                      Text(
                        detail,
                        style: TextStyle(
                          color: chrome.muted,
                          fontSize: AppType.caption,
                          fontWeight: FontWeight.w400,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
