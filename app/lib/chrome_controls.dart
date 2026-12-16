import 'package:material_ui/material_ui.dart';

import 'theme_spec.dart';

/// Compact icon button used by the frameless desktop chrome.
///
/// Hover and keyboard focus paint a quiet wash. The 28px target matches the
/// rest of the header and stays a button, not a bare glyph.
class AppChromeIconButton extends StatefulWidget {
  final IconData icon;
  final Color color;
  final VoidCallback? onTap;
  final String tooltip;
  final FocusNode? focusNode;

  const AppChromeIconButton({
    super.key,
    required this.icon,
    required this.color,
    required this.onTap,
    required this.tooltip,
    this.focusNode,
  });

  @override
  State<AppChromeIconButton> createState() => _AppChromeIconButtonState();
}

class _AppChromeIconButtonState extends State<AppChromeIconButton> {
  var _hover = false;
  var _focus = false;

  @override
  Widget build(BuildContext context) {
    final chrome = AppChromeTheme.of(context);
    final hot = widget.onTap != null && (_hover || _focus);
    final reduce = MediaQuery.disableAnimationsOf(context);
    final button = AnimatedContainer(
      duration: reduce ? Duration.zero : const Duration(milliseconds: 80),
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: hot
            ? chrome.foreground.withValues(alpha: 0.08)
            : const Color(0x00000000),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: _focus && widget.onTap != null
              ? chrome.accent
              : const Color(0x00000000),
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: widget.onTap,
          focusNode: widget.focusNode,
          borderRadius: BorderRadius.circular(6),
          hoverColor: const Color(0x00000000),
          focusColor: const Color(0x00000000),
          splashFactory: NoSplash.splashFactory,
          onHover: (value) => setState(() => _hover = value),
          onFocusChange: (value) => setState(() => _focus = value),
          child: Center(
            child: Icon(widget.icon, size: 15, color: widget.color),
          ),
        ),
      ),
    );
    return Tooltip(
      message: widget.tooltip,
      excludeFromSemantics: true,
      waitDuration: const Duration(milliseconds: 500),
      child: Semantics(
        label: widget.tooltip,
        button: true,
        enabled: widget.onTap != null,
        child: button,
      ),
    );
  }
}
