part of '../catch_up_page.dart';

/// Gives the feed's lower sections their first build one frame apart.
///
/// Every section mounts a card however far below the screen it starts: its
/// first card anchors the jump from the summary, and a list always builds
/// one row. A card resolves its channel's names against the whole roster
/// and starts its own relay reads, so mounting them all in the frame that
/// first shows the feed makes that frame grow with the number of sections.
class _MountTurns {
  final _waiting = <VoidCallback>[];
  var _scheduled = false;
  var _mounting = false;
  Completer<void>? _settled;

  bool get _busy => _waiting.isNotEmpty || _mounting;

  /// Completes once every section that asked for a turn has been built.
  Future<void> get settled {
    if (!_busy) return Future.value();
    _schedule();
    return (_settled ??= Completer()).future;
  }

  /// Calls [mount] after a frame, behind those already waiting. Calling the
  /// result gives the turn up.
  VoidCallback wait(VoidCallback mount) {
    _waiting.add(mount);
    _schedule();
    return () => _waiting.remove(mount);
  }

  void _schedule() {
    if (_scheduled || !_busy) return;
    _scheduled = true;
    SchedulerBinding.instance
      ..addPostFrameCallback((_) {
        _scheduled = false;
        // The section given the last turn was built in this frame.
        _mounting = false;
        if (_waiting.isEmpty) {
          _settled?.complete();
          _settled = null;
          return;
        }
        _mounting = true;
        _waiting.removeAt(0)();
        _schedule();
      })
      ..ensureVisualUpdate();
  }
}

/// Builds [sliver] at once when layout puts any of it on screen, as
/// scrolling to it does. One that first lands below the screen waits for a
/// turn from [turns], taking no room until then, and is built like any
/// other from then on.
class _SliverInTurn extends HookWidget {
  const _SliverInTurn({required this.turns, required this.sliver});
  final _MountTurns turns;
  final Widget sliver;

  @override
  Widget build(BuildContext context) {
    final built = useRef(false);
    final turn = useState(false);
    final giveUp = useRef<VoidCallback?>(null);
    useEffect(() {
      return () => giveUp.value?.call();
    }, const []);
    return SliverLayoutBuilder(
      builder: (_, constraints) {
        if (!built.value &&
            !turn.value &&
            constraints.remainingPaintExtent <= 0) {
          giveUp.value ??= turns.wait(() {
            if (context.mounted) turn.value = true;
          });
          return const SliverToBoxAdapter();
        }
        built.value = true;
        giveUp.value?.call();
        giveUp.value = null;
        return sliver;
      },
    );
  }
}
