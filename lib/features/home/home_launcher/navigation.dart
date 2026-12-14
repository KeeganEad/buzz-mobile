part of '../home_launcher.dart';

typedef HomeCommand = ({HomeDestination destination, String? query});

/// Routes deliberate voice navigation through the Home workspace.
class HomeVoiceNavigation extends NavigatorObserver {
  ValueChanged<HomeCommand>? onNavigate;
  String workspaceScreen = 'home';
  String? workspaceChannel;
  HomePhoneOpen? onPhoneOpen;
  final raised = ValueNotifier(false);
  ModalRoute<dynamic>? _top;
  ModalRoute<dynamic>? _voiceRoute;
  LocalHistoryEntry? _voiceEntry;

  ModalRoute<dynamic>? get topRoute => _top;
  String screen(WidgetRef ref) {
    final route = _top;
    if (route == null || route.isFirst) return workspaceScreen;
    final trail = ref.read(diagnosticScreenTrailProvider);
    return trail.screenOf(trail.visiblePageOf(route)).name;
  }

  void navigate(HomeCommand command) => onNavigate?.call(command);

  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    _top = topRoute is ModalRoute<dynamic> ? topRoute : null;
  }

  void interceptBack(VoidCallback onBack) {
    raised.value = true;
    final route = _top;
    if (_voiceEntry != null || route == null) return;
    final entry = LocalHistoryEntry(
      impliesAppBarDismissal: false,
      onRemove: () {
        if (_voiceEntry == null) return;
        _voiceEntry = null;
        _voiceRoute = null;
        scheduleMicrotask(onBack);
      },
    );
    _voiceEntry = entry;
    _voiceRoute = route;
    route.addLocalHistoryEntry(entry);
  }

  void releaseBack() {
    final entry = _voiceEntry;
    final route = _voiceRoute;
    _voiceEntry = null;
    _voiceRoute = null;
    if (route?.isActive == true) entry?.remove();
    raised.value = false;
  }
}
