import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import 'tap_scale.dart';

/// Action button. Each one has its own tint (icon + soft wash + border) so
/// they are told apart at a glance; it brightens on hover and presses in.
/// With a [label] it shows icon + text; without, icon only. [primary] is the
/// filled, glowing call to action. [spinOnHover] turns the icon (settings gear).
class AppBarBtn extends StatefulWidget {
  final IconData icon;
  final String? label;
  final String tooltip;
  final bool primary;
  final Color? tint;
  final bool spinOnHover;
  final VoidCallback onTap;
  const AppBarBtn({
    super.key,
    required this.icon,
    required this.onTap,
    required this.tooltip,
    this.label,
    this.primary = false,
    this.tint,
    this.spinOnHover = false,
  });

  @override
  State<AppBarBtn> createState() => AppBarBtnState();
}

class AppBarBtnState extends State<AppBarBtn> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final col = context.col;
    final primary = widget.primary;
    final tint = primary ? AppTheme.accent : (widget.tint ?? col.textSecondary);
    final fg = primary ? Colors.black : tint;
    final hasLabel = widget.label != null;

    final decoration = primary
        ? BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Color.lerp(AppTheme.accent, Colors.white, _hover ? 0.28 : 0.16)!,
                AppTheme.accent,
              ],
            ),
            borderRadius: BorderRadius.circular(10),
            boxShadow: [
              BoxShadow(
                color: AppTheme.accent.withValues(alpha: _hover ? 0.55 : 0.32),
                blurRadius: _hover ? 14 : 8,
                offset: const Offset(0, 2),
              ),
            ],
          )
        : BoxDecoration(
            color: Color.alphaBlend(
              tint.withValues(alpha: _hover ? 0.20 : 0.09),
              col.surfaceElevated,
            ),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: tint.withValues(alpha: _hover ? 0.65 : 0.30),
            ),
          );

    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: TapScale(
          onTap: widget.onTap,
          pressedScale: 0.93,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOut,
            height: 34,
            constraints: const BoxConstraints(minWidth: 34),
            padding: EdgeInsets.symmetric(horizontal: hasLabel ? 12 : 0),
            decoration: decoration,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                AnimatedRotation(
                  turns: widget.spinOnHover && _hover ? 0.25 : 0,
                  duration: const Duration(milliseconds: 350),
                  curve: Curves.easeOutBack,
                  child: Icon(widget.icon, size: 18, color: fg),
                ),
                if (hasLabel) ...[
                  const SizedBox(width: 7),
                  Text(
                    widget.label!,
                    style: TextStyle(
                      color: primary ? Colors.black : col.textPrimary,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.1,
                    ),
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


/// App bar for the pages opened from the home screen (Settings, MIDI, Scenes):
/// same surface, height, hairline and button style as the home bar, with a
/// bordered back button, a bold title (plus optional subtitle) and [actions]
/// on the right. [bottom] is for a TabBar.
class SubPageBar extends StatelessWidget implements PreferredSizeWidget {
  final String title;
  final String? subtitle;
  final List<Widget> actions;
  final PreferredSizeWidget? bottom;

  const SubPageBar({
    super.key,
    required this.title,
    this.subtitle,
    this.actions = const [],
    this.bottom,
  });

  @override
  Size get preferredSize =>
      Size.fromHeight(65 + (bottom?.preferredSize.height ?? 0));

  @override
  Widget build(BuildContext context) {
    final col = context.col;
    return Container(
      decoration: BoxDecoration(
        color: col.surfaceVariant,
        border: Border(bottom: BorderSide(color: col.border)),
      ),
      child: SafeArea(
        bottom: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 64,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  children: [
                    AppBarBtn(
                      icon: Icons.arrow_back_rounded,
                      tooltip: 'Back',
                      onTap: () => Navigator.of(context).maybePop(),
                    ),
                    Container(
                      width: 1,
                      height: 34,
                      margin: const EdgeInsets.symmetric(horizontal: 14),
                      color: col.border,
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: col.textPrimary,
                              fontSize: 17,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.2,
                              height: 1.1,
                            ),
                          ),
                          if (subtitle != null) ...[
                            const SizedBox(height: 2),
                            Text(
                              subtitle!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: col.textSecondary,
                                fontSize: 11,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    for (var i = 0; i < actions.length; i++) ...[
                      if (i > 0) const SizedBox(width: 8),
                      actions[i],
                    ],
                  ],
                ),
              ),
            ),
            ?bottom,
          ],
        ),
      ),
    );
  }
}
