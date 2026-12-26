import 'package:go_router/go_router.dart';

/// Pages with work that would be lost if they closed by themselves: a take, a
/// line being typed, a script being read in. With what to call each.
const _workPages = {
  '/rehearsal': 'A rehearsal',
  '/recording-studio': 'The recording studio',
  '/import': 'A script import',
  '/editor': 'The script editor',
  '/cast-setup': 'The cast setup',
};

/// The name of the page nearest to the top that has work open, if there is one.
String? openWorkPage(GoRouterDelegate pages) {
  for (final page in pages.currentConfiguration.matches.reversed) {
    final name = _workPages[page.matchedLocation];
    if (name != null) return name;
  }
  return null;
}
