import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'chrome_controls.dart';
import 'command_menu.dart';
import 'theme_spec.dart';
import 'typography.dart';

enum SettingsCategory {
  cards('Cards'),
  window('Window'),
  route('Route'),
  alerts('Alerts'),
  updates('Updates');

  const SettingsCategory(this.label);

  final String label;
}

/// Keeps section navigation and Close reachable independently of the
/// active settings page. Update actions live on the Updates page.
class SettingsDialog extends StatefulWidget {
  const SettingsDialog({
    super.key,
    required this.onClose,
    required this.cards,
    required this.window,
    required this.route,
    required this.alerts,
    required this.updates,
    this.installedBuild,
  });

  final VoidCallback onClose;
  final Widget cards;
  final Widget window;
  final Widget route;
  final Widget alerts;
  final Widget updates;
  final String? installedBuild;

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  final _scroll = ScrollController();
  final _sectionMenuKey = GlobalKey();
  var _category = SettingsCategory.cards;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _select(SettingsCategory category) {
    if (category == _category) return;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() => _category = category);
  }

  IconData _sectionIcon(SettingsCategory category) => switch (category) {
    SettingsCategory.cards => Icons.view_agenda_outlined,
    SettingsCategory.window => Icons.desktop_windows_outlined,
    SettingsCategory.route => Icons.alt_route_rounded,
    SettingsCategory.alerts => Icons.notifications_none_rounded,
    SettingsCategory.updates => Icons.system_update_alt_rounded,
  };

  Future<void> _openSections() async {
    final target = _sectionMenuKey.currentContext?.findRenderObject();
    if (target is! RenderBox || !target.attached || !mounted) return;
    final origin = target.localToGlobal(Offset.zero);
    final choice = await showAppCommandMenu<SettingsCategory>(
      context: context,
      globalPosition: origin + Offset(0, target.size.height + 4),
      entries: [
        for (final category in SettingsCategory.values)
          AppCommandAction<SettingsCategory>(
            value: category,
            label: category.label,
            icon: _sectionIcon(category),
            tone: category == _category
                ? AppCommandTone.accent
                : AppCommandTone.neutral,
          ),
      ],
    );
    if (!mounted || choice == null) return;
    _select(choice);
  }

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);
    final content = switch (_category) {
      SettingsCategory.cards => widget.cards,
      SettingsCategory.window => widget.window,
      SettingsCategory.route => widget.route,
      SettingsCategory.alerts => widget.alerts,
      SettingsCategory.updates => widget.updates,
    };
    final build = widget.installedBuild?.trim();
    return Dialog(
      backgroundColor: chrome.scaffold,
      surfaceTintColor: const Color(0x00000000),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: chrome.border),
      ),
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680, maxHeight: 720),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 10, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Settings',
                          style: TextStyle(
                            fontSize: AppType.title,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (build != null && build.isNotEmpty)
                          Text(
                            'Build $build',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppType.caption,
                              color: chrome.muted,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                  AppChromeIconButton(
                    key: const ValueKey('settings-close'),
                    tooltip: 'Close settings',
                    icon: Icons.close_rounded,
                    color: chrome.muted,
                    onTap: widget.onClose,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final wide = constraints.maxWidth >= 400;
                    final page = Scrollbar(
                      controller: _scroll,
                      thumbVisibility: true,
                      child: ScrollConfiguration(
                        behavior: ScrollConfiguration.of(context)
                            .copyWith(scrollbars: false),
                        child: SingleChildScrollView(
                          key: const ValueKey('settings-page-scroll'),
                          controller: _scroll,
                          padding: const EdgeInsets.only(right: 10, top: 2),
                          child: KeyedSubtree(
                            key: ValueKey(_category),
                            child: content,
                          ),
                        ),
                      ),
                    );
                    if (!wide) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _compactSections(chrome),
                          const SizedBox(height: 8),
                          Expanded(child: page),
                        ],
                      );
                    }
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        DecoratedBox(
                          decoration: BoxDecoration(
                            border: Border(
                              right: BorderSide(color: chrome.border),
                            ),
                          ),
                          child: SizedBox(
                            width: 148,
                            child: Padding(
                              padding: const EdgeInsets.only(right: 10),
                              child: ScrollConfiguration(
                                behavior: ScrollConfiguration.of(context)
                                    .copyWith(scrollbars: false),
                                child: SingleChildScrollView(
                                  primary: false,
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      for (final category
                                          in SettingsCategory.values)
                                        SettingsSectionButton(
                                          key: ValueKey(
                                            'settings-category-${category.name}',
                                          ),
                                          label: category.label,
                                          selected: category == _category,
                                          onPressed: () => _select(category),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(child: page),
                      ],
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _compactSections(AppChromeTheme chrome) {
    return KeyedSubtree(
      key: _sectionMenuKey,
      child: TextButton(
        key: const ValueKey('settings-category'),
        onPressed: () => unawaited(_openSections()),
        style: TextButton.styleFrom(
          alignment: Alignment.centerLeft,
          minimumSize: const Size(0, 36),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          backgroundColor: chrome.card,
          foregroundColor: chrome.foreground,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(color: chrome.border),
          ),
          splashFactory: NoSplash.splashFactory,
          textStyle: const TextStyle(
            fontFamily: AppType.fontFamily,
            fontSize: AppType.bodySmall,
            fontWeight: FontWeight.w600,
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                _category.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Icon(Icons.expand_more_rounded, size: 16, color: chrome.muted),
          ],
        ),
      ),
    );
  }
}

/// One row in the settings section list.
class SettingsSectionButton extends StatelessWidget {
  const SettingsSectionButton({
    super.key,
    required this.label,
    required this.selected,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: TextButton(
        onPressed: onPressed,
        style: TextButton.styleFrom(
          alignment: Alignment.centerLeft,
          minimumSize: const Size(0, 32),
          padding: const EdgeInsets.fromLTRB(8, 6, 10, 6),
          backgroundColor: selected
              ? chrome.selection
              : const Color(0x00000000),
          foregroundColor: selected ? chrome.foreground : chrome.muted,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          splashFactory: NoSplash.splashFactory,
          overlayColor: chrome.foreground.withValues(alpha: 0.06),
          textStyle: TextStyle(
            fontFamily: AppType.fontFamily,
            fontSize: AppType.bodySmall,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 2,
              height: 14,
              decoration: BoxDecoration(
                color: selected ? chrome.accent : const Color(0x00000000),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ],
        ),
      ),
    );
  }
}
