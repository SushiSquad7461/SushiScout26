import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../theme/app_theme.dart';
import '../theme/team_brand.dart';

/// Counter card — rebranded, not redesigned.
///
/// The structure, the API and the field wiring are byte-for-byte the original:
/// centred label, optional helper, a centred [− value +] row with a fixed 80dp
/// value slot and 56dp buttons, and the same opt-in step control underneath.
/// Only the paint changed:
///
///  * the 10%-alpha accent wash behind the whole card is gone — the Initiative
///    uses accents to highlight an element, not to tint a surface — so the card
///    is the surface colour with the theme's 2px rule, and the accent moves to
///    the label and the buttons, which the original already coloured;
///  * the buttons are square outlines in the accent rather than 12%-alpha
///    rounded fills, which holds up in the stands;
///  * type is Sushi Sans / Mohave via the theme.
///
/// [brand] is optional and resolves from [BrandScope], so existing call sites
/// compile unchanged.
class CounterCard extends StatefulWidget {
  final String label;
  final int value;
  final Function(int) onChanged;
  final Color? accentColor;
  final String? helperText;
  final int minValue;
  final int maxValue;
  final bool showStepControl;
  final int stepSize;
  final Function(int)? onStepChanged;
  final TeamBrand? brand;

  const CounterCard({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.accentColor,
    this.helperText,
    this.minValue = 0,
    this.maxValue = 999,
    this.showStepControl = false,
    this.stepSize = 1,
    this.onStepChanged,
    this.brand,
  });

  @override
  State<CounterCard> createState() => _CounterCardState();
}

class _CounterCardState extends State<CounterCard> {
  // The value and the step after the last tap. On a slow phone, the next tap
  // can come before the redraw that brings them back from the parent. Each
  // redraw sets them again, because the parent can refuse or limit a value.
  late int _value;
  late int _step;

  void _changeValue(int change) {
    final next = (_value + change).clamp(widget.minValue, widget.maxValue);
    if (next == _value) return;
    HapticFeedback.lightImpact();
    // A parent that refuses the value does not rebuild this card.
    setState(() => _value = next);
    widget.onChanged(next);
  }

  Future<void> _changeStep(int change) async {
    if (change > 0 ? _step >= 10 : _step <= 1) return;
    HapticFeedback.lightImpact();
    _step += change;
    try {
      // The form stores the step on disk first, which can take some frames.
      await widget.onStepChanged!(_step);
    } finally {
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final CounterCard(
      :label,
      :value,
      :accentColor,
      :helperText,
      :minValue,
      :maxValue,
      :showStepControl,
      :stepSize,
      :onStepChanged,
    ) = widget;
    final b = widget.brand ?? BrandScope.of(context);
    final accent = accentColor ?? colorScheme.onSurface;
    _value = value;
    _step = stepSize;

    return Card(
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.all(AppTheme.spacingMd),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Label
            Text(
              label,
              style: AppTheme.label(b, size: 16, color: accent),
              textAlign: TextAlign.center,
            ),

            // Helper text
            if (helperText != null) ...[
              const SizedBox(height: AppTheme.spacingXs),
              Text(
                helperText,
                style: AppTheme.helper(b, color: colorScheme.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
            ],

            const SizedBox(height: AppTheme.spacingMd),

            // Counter row
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _CounterButton(
                  icon: Icons.remove,
                  semanticLabel: 'Decrease $label by $stepSize',
                  onPressed: value > minValue
                      ? () => _changeValue(-stepSize)
                      : null,
                  colorScheme: colorScheme,
                  accentColor: accentColor,
                ),

                // Value display — fixed slot so 3-digit values stay on one row.
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppTheme.spacingLg,
                  ),
                  child: SizedBox(
                    width: 80,
                    child: Semantics(
                      liveRegion: true,
                      label: '$label: $value',
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          value.toString(),
                          maxLines: 1,
                          softWrap: false,
                          style: theme.textTheme.displayMedium?.copyWith(
                            color: colorScheme.onSurface,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),

                _CounterButton(
                  icon: Icons.add,
                  semanticLabel: 'Increase $label by $stepSize',
                  onPressed: value < maxValue
                      ? () => _changeValue(stepSize)
                      : null,
                  colorScheme: colorScheme,
                  accentColor: accentColor,
                ),
              ],
            ),

            if (showStepControl && onStepChanged != null) ...[
              const SizedBox(height: AppTheme.spacingSm),
              Divider(height: AppTheme.ruleWidth, color: colorScheme.outline),
              const SizedBox(height: AppTheme.spacingSm),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    'step',
                    style: AppTheme.label(
                      b,
                      size: 14,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: AppTheme.spacingSm),
                  _StepControlButton(
                    icon: Icons.remove,
                    semanticLabel: 'Decrease step size',
                    onPressed: stepSize > 1 ? () => _changeStep(-1) : null,
                    colorScheme: colorScheme,
                    accentColor: accentColor,
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppTheme.spacingMd,
                    ),
                    child: Semantics(
                      label: 'Step size: $stepSize',
                      child: Text(
                        stepSize.toString(),
                        style: AppTheme.display(
                          b,
                          size: 19,
                          color: colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ),
                  _StepControlButton(
                    icon: Icons.add,
                    semanticLabel: 'Increase step size',
                    onPressed: stepSize < 10 ? () => _changeStep(1) : null,
                    colorScheme: colorScheme,
                    accentColor: accentColor,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 56dp square, outlined in the accent. Same size and position as before.
class _CounterButton extends StatefulWidget {
  final IconData icon;
  final VoidCallback? onPressed;
  final ColorScheme colorScheme;
  final Color? accentColor;
  final String semanticLabel;

  const _CounterButton({
    required this.icon,
    required this.onPressed,
    required this.colorScheme,
    required this.semanticLabel,
    this.accentColor,
  });

  @override
  State<_CounterButton> createState() => _CounterButtonState();
}

class _CounterButtonState extends State<_CounterButton> {
  Timer? _repeatTimer;

  // Reads `widget.onPressed` fresh on every tick rather than capturing it
  // once — the enclosing CounterCard rebuilds this widget with a new
  // onPressed closure (bound to the latest value) every time a step fires,
  // and Flutter updates `widget` on the existing State across that rebuild.
  // Capturing the callback in a local at press-start would keep calling the
  // stale, first-press value forever instead of incrementing.
  //
  // The long press also cancels the tap, so the press that starts it must
  // count on its own: step once now, then once per second while held.
  // Without the immediate step, a hold released before the first tick
  // changed nothing.
  void _startRepeating() {
    _repeatTimer?.cancel();
    widget.onPressed?.call();
    _repeatTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      widget.onPressed?.call();
    });
  }

  void _stopRepeating() {
    _repeatTimer?.cancel();
    _repeatTimer = null;
  }

  @override
  void dispose() {
    _stopRepeating();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isEnabled = widget.onPressed != null;
    final buttonColor = widget.accentColor ?? widget.colorScheme.onSurface;
    final edge = isEnabled ? buttonColor : widget.colorScheme.onSurfaceVariant;

    return Semantics(
      button: true,
      enabled: isEnabled,
      label: widget.semanticLabel,
      child: Listener(
        // Backstop for a cancelled long press: the app is backgrounded
        // mid-hold, or the gesture arena reassigns the pointer. In either
        // case onLongPressUp never fires — InkWell has no onLongPressCancel
        // — but the platform-level pointer-cancel event always does.
        onPointerCancel: (_) => _stopRepeating(),
        child: Material(
          color: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.buttonRadius),
            side: BorderSide(color: edge, width: AppTheme.ruleWidth),
          ),
          child: InkWell(
            onTap: widget.onPressed,
            onLongPress: isEnabled ? _startRepeating : null,
            // Unconditional, unlike onLongPress: a hold can push value to
            // maxValue/minValue mid-repeat, which disables the button on the
            // next rebuild and would null this out too if it were gated the
            // same way — leaving the finger's eventual release with no
            // onLongPressUp to call, and _repeatTimer ticking (harmlessly,
            // but pointlessly) until the widget disposes. Always wiring
            // _stopRepeating here means a release stops any in-flight timer
            // regardless of the button's enabled state at that moment.
            onLongPressUp: _stopRepeating,
            child: SizedBox(
              width: 56,
              height: 56,
              child: Icon(widget.icon, size: 28, color: edge),
            ),
          ),
        ),
      ),
    );
  }
}

class _StepControlButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onPressed;
  final ColorScheme colorScheme;
  final Color? accentColor;
  final String semanticLabel;

  const _StepControlButton({
    required this.icon,
    required this.onPressed,
    required this.colorScheme,
    required this.semanticLabel,
    this.accentColor,
  });

  @override
  Widget build(BuildContext context) {
    final isEnabled = onPressed != null;
    final buttonColor = accentColor ?? colorScheme.onSurface;
    final edge = isEnabled ? buttonColor : colorScheme.onSurfaceVariant;

    return Semantics(
      button: true,
      enabled: isEnabled,
      label: semanticLabel,
      child: Material(
        color: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppTheme.buttonRadius),
          side: BorderSide(color: edge, width: AppTheme.ruleWidth),
        ),
        child: InkWell(
          onTap: onPressed,
          child: SizedBox(
            width: 40,
            height: 40,
            child: Icon(icon, size: 22, color: edge),
          ),
        ),
      ),
    );
  }
}
