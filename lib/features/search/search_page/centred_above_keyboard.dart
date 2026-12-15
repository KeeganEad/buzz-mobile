part of '../search_page.dart';

/// Centres [child] in the part of the search body the keyboard leaves visible.
///
/// The page does not resize for the keyboard, so its body runs to the bottom
/// of the screen. Centring in all of it puts a state half behind the keyboard
/// that Search opens with. The bottom inset follows the keyboard frame by
/// frame; with it down the child is centred in the body above the bottom
/// safe area (the home indicator or navigation bar), which the page's
/// `SafeArea` leaves to the body.
///
/// A child taller than that space, on a small screen or at a large text size,
/// scrolls in place of being cut off.
///
/// Only this widget reads the inset, and [child] is the caller's instance, so
/// a keyboard frame lays the child out again without rebuilding it.
class _CentredAboveKeyboard extends StatelessWidget {
  final Widget child;

  const _CentredAboveKeyboard({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        bottom:
            MediaQuery.paddingOf(context).bottom +
            MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Center(child: SingleChildScrollView(child: child)),
    );
  }
}
