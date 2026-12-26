import 'package:flutter/widgets.dart';

/// The rectangle the iOS share sheet is anchored to.
///
/// iOS refuses to present the sheet without one ("sharePositionOrigin:
/// argument must be set … must be non-zero and within coordinate space of
/// source view") — on iPhone as well as iPad — and the refusal arrives as an
/// unhandled platform error, so the button simply does nothing. Every
/// `Share.share` / `Share.shareXFiles` call passes this.
///
/// Uses [context]'s own box when it has one, and otherwise a small rectangle
/// in the middle of the screen: never empty, always inside the view.
Rect shareOriginOf(BuildContext context) {
  final box = context.findRenderObject();
  if (box is RenderBox && box.hasSize && !box.size.isEmpty) {
    return box.localToGlobal(Offset.zero) & box.size;
  }
  final size = MediaQuery.maybeOf(context)?.size ?? const Size(390, 844);
  return Rect.fromCenter(
    center: size.center(Offset.zero),
    width: 80,
    height: 80,
  );
}
