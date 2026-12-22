import 'package:flutter/widgets.dart';

/// Where the share sheet points to on an iPad, which refuses to open one
/// without it: the middle of the widget [context] belongs to.
Rect? shareOrigin(BuildContext context) {
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.hasSize) return null;
  return Rect.fromCenter(
    center: box.localToGlobal(box.size.center(Offset.zero)),
    width: 1,
    height: 1,
  );
}
