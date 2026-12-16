import 'package:material_ui/material_ui.dart';

import 'theme_spec.dart';
import 'typography.dart';

/// Picks [first] or [second] by contrast against [background].
Color foregroundOn(Color background, Color first, Color second) {
  double ratio(Color ink) {
    final inkL = ink.computeLuminance();
    final groundL = background.computeLuminance();
    final lighter = inkL > groundL ? inkL : groundL;
    final darker = inkL > groundL ? groundL : inkL;
    return (lighter + 0.05) / (darker + 0.05);
  }

  return ratio(first) >= ratio(second) ? first : second;
}

ButtonStyle quotabotFilledStyle(AppChromeTheme chrome) {
  final onAccent = foregroundOn(
    chrome.accent,
    chrome.scaffold,
    chrome.foreground,
  );
  return FilledButton.styleFrom(
    backgroundColor: chrome.accent,
    foregroundColor: onAccent,
    disabledBackgroundColor: chrome.gaugeTrack,
    disabledForegroundColor: chrome.muted,
    elevation: 0,
    minimumSize: const Size(0, 34),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    splashFactory: NoSplash.splashFactory,
    textStyle: const TextStyle(
      fontFamily: AppType.fontFamily,
      fontSize: AppType.bodySmall,
      fontWeight: FontWeight.w600,
    ),
  );
}

ButtonStyle quotabotOutlinedStyle(AppChromeTheme chrome) {
  return OutlinedButton.styleFrom(
    foregroundColor: chrome.foreground,
    disabledForegroundColor: chrome.muted,
    side: BorderSide(color: chrome.border),
    minimumSize: const Size(0, 34),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    splashFactory: NoSplash.splashFactory,
    overlayColor: chrome.foreground.withValues(alpha: 0.06),
    textStyle: const TextStyle(
      fontFamily: AppType.fontFamily,
      fontSize: AppType.bodySmall,
      fontWeight: FontWeight.w600,
    ),
  );
}

ButtonStyle quotabotQuietStyle(AppChromeTheme chrome) {
  return TextButton.styleFrom(
    foregroundColor: chrome.foreground,
    disabledForegroundColor: chrome.muted,
    minimumSize: const Size(0, 32),
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    splashFactory: NoSplash.splashFactory,
    overlayColor: chrome.foreground.withValues(alpha: 0.06),
    textStyle: const TextStyle(
      fontFamily: AppType.fontFamily,
      fontSize: AppType.bodySmall,
      fontWeight: FontWeight.w600,
    ),
  );
}

/// Shared control chrome for dialogs, menus, switches, and snackbars.
ThemeData applyQuotabotControlTheme(ThemeData base, AppChromeTheme chrome) {
  final onAccent = foregroundOn(
    chrome.accent,
    chrome.scaffold,
    chrome.foreground,
  );
  final menuShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(8),
    side: BorderSide(color: chrome.border),
  );
  final menuStyle = MenuStyle(
    backgroundColor: WidgetStatePropertyAll(chrome.card),
    surfaceTintColor: const WidgetStatePropertyAll(Color(0x00000000)),
    elevation: const WidgetStatePropertyAll(4),
    shadowColor: const WidgetStatePropertyAll(Color(0x47000000)),
    shape: WidgetStatePropertyAll(menuShape),
    padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 4)),
  );
  return base.copyWith(
    splashFactory: NoSplash.splashFactory,
    hoverColor: chrome.foreground.withValues(alpha: 0.06),
    highlightColor: const Color(0x00000000),
    splashColor: const Color(0x00000000),
    dialogTheme: DialogThemeData(
      backgroundColor: chrome.scaffold,
      surfaceTintColor: const Color(0x00000000),
      elevation: 8,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: chrome.border),
      ),
      titleTextStyle: TextStyle(
        fontFamily: AppType.fontFamily,
        fontSize: AppType.title,
        fontWeight: FontWeight.w700,
        color: chrome.foreground,
      ),
      contentTextStyle: TextStyle(
        fontFamily: AppType.fontFamily,
        fontSize: AppType.bodySmall,
        height: 1.35,
        color: chrome.foreground,
      ),
      actionsPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
    ),
    textButtonTheme: TextButtonThemeData(style: quotabotQuietStyle(chrome)),
    filledButtonTheme: FilledButtonThemeData(
      style: quotabotFilledStyle(chrome),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: quotabotOutlinedStyle(chrome),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: chrome.card,
      surfaceTintColor: const Color(0x00000000),
      elevation: 4,
      shadowColor: const Color(0x47000000),
      shape: menuShape,
      textStyle: TextStyle(
        fontFamily: AppType.fontFamily,
        fontSize: AppType.bodySmall,
        color: chrome.foreground,
      ),
    ),
    menuTheme: MenuThemeData(style: menuStyle),
    dropdownMenuTheme: DropdownMenuThemeData(menuStyle: menuStyle),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: chrome.card,
      behavior: SnackBarBehavior.floating,
      elevation: 4,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: chrome.border),
      ),
      contentTextStyle: TextStyle(
        fontFamily: AppType.fontFamily,
        fontSize: AppType.bodySmall,
        color: chrome.foreground,
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) return chrome.accent;
        return chrome.muted;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return chrome.accent.withValues(alpha: 0.35);
        }
        return chrome.gaugeTrack;
      }),
      trackOutlineColor: WidgetStatePropertyAll(chrome.border),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: onAccent),
    dividerTheme: DividerThemeData(
      color: chrome.border,
      thickness: 1,
      space: 1,
    ),
  );
}
