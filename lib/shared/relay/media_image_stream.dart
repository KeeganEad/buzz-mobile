part of 'media_image.dart';

/// Stops waiting for [provider]'s image before its first frame arrives.
///
/// Call after removing your own listener from [stream]. Until the first frame
/// the image cache holds its own listener on the load, so removing a caller's
/// listener alone leaves the download running. When no other consumer is
/// listening, evicting the pending entry drops that last listener and a
/// [MediaImageProvider] load aborts its download. When another consumer still
/// listens, the entry stays so the finished image is still cached.
void abandonPendingImage(
  ImageStream stream,
  ImageProvider<Object> provider,
  ImageConfiguration config,
) {
  final completer = stream.completer;
  if (completer is _MediaImageStreamCompleter &&
      completer._listeners.length != 1) {
    // Someone besides the cache still wants it, or it already finished.
    return;
  }
  unawaited(
    provider
        .obtainKey(config)
        .then(
          (key) => PaintingBinding.instance.imageCache.evict(
            key,
            includeLive: false,
          ),
        ),
  );
}

/// Tracks its listeners so [abandonPendingImage] can tell whether anyone
/// besides the image cache is still waiting for the load.
class _MediaImageStreamCompleter extends MultiFrameImageStreamCompleter {
  _MediaImageStreamCompleter({
    required super.codec,
    required super.scale,
    required this.onSettled,
    super.debugLabel,
  });

  /// Called once: with true when the first frame has decoded, or with false
  /// when the load fails before it. A codec can be created from bytes whose
  /// frames then fail to decode.
  void Function(bool decoded)? onSettled;

  void _settle({required bool decoded}) {
    final settled = onSettled;
    onSettled = null;
    settled?.call(decoded);
  }

  final _listeners = <ImageStreamListener>[];
  var _disposed = false;

  void _reportProgress(ImageChunkEvent event) => reportImageChunkEvent(event);
  VoidCallback? _retryUpgrade;

  /// Replaces the smaller stand-in with the requested size once [download]
  /// delivers it, decoded as the first frame was, so the image repaints
  /// sharp without reloading. That happens even with no one listening: the
  /// image cache keeps this completer and shows its latest frame next time.
  /// When the download fails, the next listener, such as the image coming
  /// back into view, tries again.
  void upgrade(
    Future<Uint8List?> Function() download,
    ImageDecoderCallback decode,
    double scale,
  ) {
    unawaited(() async {
      final bytes = await download();
      if (_disposed) return;
      if (bytes == null) {
        _retryUpgrade = () => upgrade(download, decode, scale);
        return;
      }
      final ui.Image image;
      try {
        final codec = await decode(
          await ui.ImmutableBuffer.fromUint8List(bytes),
        );
        try {
          image = (await codec.getNextFrame()).image;
        } finally {
          codec.dispose();
        }
      } on Object {
        return;
      }
      if (_disposed) {
        image.dispose();
        return;
      }
      setImage(ImageInfo(image: image, scale: scale, debugLabel: debugLabel));
    }());
  }

  @override
  void onDisposed() {
    _disposed = true;
    _retryUpgrade = null;
    super.onDisposed();
  }

  @override
  void setImage(ImageInfo image) {
    _settle(decoded: true);
    super.setImage(image);
  }

  @override
  void reportError({
    DiagnosticsNode? context,
    required Object exception,
    StackTrace? stack,
    InformationCollector? informationCollector,
    bool silent = false,
  }) {
    _settle(decoded: false);
    super.reportError(
      context: context,
      exception: exception,
      stack: stack,
      informationCollector: informationCollector,
      silent: silent,
    );
  }

  @override
  void addListener(ImageStreamListener listener) {
    _listeners.add(listener);
    super.addListener(listener);
    final retry = _retryUpgrade;
    _retryUpgrade = null;
    retry?.call();
  }

  @override
  void removeListener(ImageStreamListener listener) {
    _listeners.remove(listener);
    super.removeListener(listener);
  }
}

/// Shows animation frames that ask for 10 ms or less for 100 ms instead, as
/// browsers do (Firefox first, then Chromium and WebKit), so an animated
/// emoji plays at the same speed as on desktop. Flutter uses the delay as
/// written, so a GIF with 0 or 1 centisecond delays otherwise runs at the
/// display refresh rate.
@visibleForTesting
ui.Codec withBrowserFrameTiming(ui.Codec codec) =>
    codec.frameCount > 1 ? _BrowserFrameTimingCodec(codec) : codec;

class _BrowserFrameTimingCodec implements ui.Codec {
  _BrowserFrameTimingCodec(this._codec);

  final ui.Codec _codec;

  @override
  int get frameCount => _codec.frameCount;

  @override
  int get repetitionCount => _codec.repetitionCount;

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    final frame = await _codec.getNextFrame();
    if (frame.duration > const Duration(milliseconds: 10)) return frame;
    return _SlowedFrame(frame.image);
  }

  @override
  void dispose() => _codec.dispose();
}

class _SlowedFrame implements ui.FrameInfo {
  _SlowedFrame(this.image);

  @override
  final ui.Image image;

  @override
  Duration get duration => const Duration(milliseconds: 100);
}

/// A download of one of an image's variants, which may turn out to be the
/// original.
class _VariantDownload {
  _VariantDownload(
    Future<BoundedResponse> Function(_VariantDownload download) load, {
    required this.isOriginal,
  }) {
    response = load(this);
  }

  /// How long [waitForOriginal] waits without new bytes. Short, since the
  /// native gallery gives a photo 10 seconds in all.
  static const _idleLimit = Duration(seconds: 2);

  late final Future<BoundedResponse> response;
  final Future<bool> Function(Uint8List bytes) isOriginal;
  final _building = Completer<void>();

  /// Bytes received so far.
  final received = ValueNotifier<int>(0);

  /// [response] when it holds the original's bytes, else null, also when the
  /// download fails. Hashed at most once, and only when first asked for.
  late final Future<BoundedResponse?> original = response.then(
    (response) async => await isOriginal(response.bytes) ? response : null,
    onError: (Object _) => null,
  );

  /// Called when the relay answers that it is still building this variant.
  void markBuilding() {
    if (!_building.isCompleted) _building.complete();
  }

  /// [original], or null once it isn't worth waiting for: the relay is still
  /// building the variant, no bytes arrive for a while, or [abandoned].
  Future<BoundedResponse?> waitForOriginal(Future<void> abandoned) async {
    final idle = Completer<void>();
    var timer = Timer(_idleLimit, idle.complete);
    void restart() {
      if (idle.isCompleted) return;
      timer.cancel();
      timer = Timer(_idleLimit, idle.complete);
    }

    received.addListener(restart);
    try {
      return await Future.any([
        original,
        for (final stop in [_building.future, idle.future, abandoned])
          stop.then((_) => null),
      ]);
    } finally {
      timer.cancel();
      received.removeListener(restart);
    }
  }
}

extension ViewerDownload on MediaImageProvider {
  /// A background variant can itself supply the original. Let it finish
  /// instead of speculatively starting a second transfer.
  bool get refreshingVariant => MediaVariant.photos.any(
    (size) => MediaImageProvider._refreshing.containsKey((
      diskCache,
      relayVariantUrl(url, auth, size),
    )),
  );

  /// Observe only an existing transfer. This does not keep it alive.
  VoidCallback observeDownload(
    ValueChanged<ImageChunkEvent> report,
    VoidCallback done,
  ) {
    final fetch = MediaImageProvider._inFlight[_fetchKey];
    if (fetch == null) {
      done();
      return () {};
    }
    var listening = true;
    void update() {
      final event = fetch.progress.value;
      if (event != null) report(event);
    }

    fetch.progress.addListener(update);
    update();
    fetch.bytes.whenComplete(() {
      if (listening) done();
    }).ignore();
    return () {
      listening = false;
      fetch.progress.removeListener(update);
    };
  }
}

/// One download shared by every load of the same URL, auth scope and role
/// (direct or thumbnail fallback). It is aborted once every load waiting for
/// it has been abandoned, and a load that arrives after that starts a new
/// download.
class _SharedFetch {
  _SharedFetch(
    Future<Uint8List> Function(_SharedFetch fetch) load, {
    required this.onFinished,
  }) {
    bytes = load(this).whenComplete(() {
      // A viewer can keep completed bytes available for a later pinch.
      _done = true;
    });
    // Waiting loads handle errors; an abandoned download has none left.
    bytes.ignore();
  }

  final void Function(_SharedFetch) onFinished;
  final _abort = Completer<void>();
  late final Future<Uint8List> bytes;
  var _waiting = 0;
  var _done = false;
  bool stale = false;

  /// Completes when every load waiting for this download was abandoned.
  Future<void> get aborted => _abort.future;
  bool get isAborted => _abort.isCompleted;

  /// Downloads the requested size in the background, for a smaller saved
  /// copy standing in for it. Completes with null when that fails.
  Future<Uint8List?> Function()? sharper;

  /// The URL that supplied the bytes, from disk or the network: [url], or
  /// one of its variants.
  late String source;

  /// Run by the first load that decodes a frame: saves downloaded bytes,
  /// or refreshes stale saved ones.
  VoidCallback? onDecoded;

  /// Run when a load fails before decoding a frame: removes saved bytes.
  VoidCallback? onFailed;

  /// The download's latest progress, for loads that show it.
  final progress = ValueNotifier<ImageChunkEvent?>(null);

  void reportProgress(int received, int? total) =>
      progress.value = ImageChunkEvent(
        cumulativeBytesLoaded: received,
        expectedTotalBytes: total,
      );

  /// Runs [onDecoded] or [onFailed] once, by whether a load decoded a frame.
  void settle({required bool decoded}) {
    final pending = decoded ? onDecoded : onFailed;
    onDecoded = null;
    onFailed = null;
    pending?.call();
  }

  void join() => _waiting++;

  /// Called once per joined load, when it is abandoned or has its result.
  void leave() {
    _waiting--;
    if (_waiting == 0 && !_abort.isCompleted) {
      if (!_done) _abort.complete();
      onFinished(this);
    }
  }
}
