import 'package:flutter/services.dart';

/// Utility class for haptic feedback
class AppHaptics {
  /// Light impact - for subtle feedback
  static void light() {
    HapticFeedback.lightImpact();
  }
  
  /// Medium impact - for standard interactions
  static void medium() {
    HapticFeedback.mediumImpact();
  }
  
  /// Heavy impact - for important actions
  static void heavy() {
    HapticFeedback.heavyImpact();
  }
  
  /// Selection click - for picker/value changes
  static void selection() {
    HapticFeedback.selectionClick();
  }
  
  /// Error - for failed operations
  static void error() {
    HapticFeedback.heavyImpact();
  }
}
