import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/relay/relay.dart';
import '../../shared/theme/theme.dart';
import '../../shared/widgets/buzz_loading_indicator.dart';
import '../../shared/widgets/frosted_app_bar.dart';
import '../../shared/widgets/playing_avatar_image.dart';
import 'camera_disposal_barrier.dart';
import '../../shared/widgets/avatar_image_source_controls.dart';
import 'image_avatar_capture.dart';
import 'profile_avatar_crop_page.dart';
import 'profile_avatar_draft.dart';

const _previewSize = 220.0;
const Curve _entranceCurve = Curves.easeOutCubic;
const Curve _exitCurve = Curves.easeInCubic;
const double _previewBlockSize = 228;
const double _editorControlsBottom = Grid.xl + Grid.xxs;
const double _editorRailHeight = 88;
const double _previewControlGap = Grid.twelve;
// Settings' avatar center sits 96dp below its standard app bar, including its
// lower 8dp app-bar rail. The expanded editor preview is centred on screen.
const double _settingsAvatarCenterBelowAppBar = 96;

/// In-page profile avatar editor used on Android and iOS.
class ProfileAvatarEditor extends HookConsumerWidget {
  /// Creates an avatar editor backed by the current profile and draft state.
  const ProfileAvatarEditor({
    super.key,
    required this.currentAvatarUrl,
    required this.fallbackInitial,
    required this.draft,
    required this.transition,
    required this.onDraftChanged,
    required this.onImageCameraActiveChanged,
    this.onBusyChanged,
    this.imageCaptureBuilder,
    this.previewKey,
    this.previewOpacity = 1,
    this.emptyPreview,
    this.returningToEmpty = false,
    this.anchoredPreview,
  });

  /// The avatar URL shown until the user selects a new draft.
  final String? currentAvatarUrl;

  final GlobalKey? previewKey;
  final double previewOpacity;
  final Widget? emptyPreview;

  /// Crossfades a discarded setup draft to its original empty placeholder.
  final bool returningToEmpty;

  /// Keeps the onboarding avatar in place while its controls appear.
  final Rect? anchoredPreview;

  /// The text initial used when [currentAvatarUrl] has no displayable image.
  final String fallbackInitial;

  /// The unsaved avatar selection for the active editing session.
  final ProfileAvatarDraft? draft;

  /// Drives the shared preview transition into and out of editing.
  final Animation<double> transition;

  /// Called whenever the unsaved avatar selection changes.
  final ValueChanged<ProfileAvatarDraft?> onDraftChanged;

  /// Reports whether the inline still camera currently owns the image editor.
  final ValueChanged<bool> onImageCameraActiveChanged;

  /// Reports while a picked photo is being prepared, so the host can hold
  /// navigation until the editor is done pushing the crop page.
  final ValueChanged<bool>? onBusyChanged;

  /// Overrides the still-image capture surface, primarily for tests.
  final ImageAvatarCaptureBuilder? imageCaptureBuilder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sourcePreview = this.anchoredPreview;
    final initialPreviewScale =
        (sourcePreview?.width ?? _previewSize) / _previewSize;
    // Keep the editor layout full-sized while the empty native preview grows.
    final anchoredPreview = sourcePreview == null
        ? null
        : Rect.fromCenter(
            center: sourcePreview.center,
            width: _previewSize,
            height: _previewSize,
          );
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final previousAnchor = useRef(anchoredPreview);
    final anchorMoved = previousAnchor.value != anchoredPreview;
    previousAnchor.value = anchoredPreview;
    final isPickingImage = useState(false);
    final isCapturingImage = useState(false);
    final cameraDisposal = useRef(CameraDisposalBarrier());
    final error = useState<String?>(null);

    Future<void> selectGalleryImage() async {
      if (isPickingImage.value) return;
      isPickingImage.value = true;
      onBusyChanged?.call(true);
      error.value = null;
      try {
        final service = ref.read(mediaUploadServiceProvider);
        unawaited(HapticFeedback.lightImpact());
        final picked = await service.pickGalleryImage();
        if (picked == null || !context.mounted) return;
        final preparedPhoto = await service.prepareImageBytes(picked);
        if (!context.mounted) return;
        final cropped = await Navigator.of(context).push<Uint8List>(
          MaterialPageRoute(
            fullscreenDialog: true,
            builder: (_) => ProfileAvatarCropPage(
              imageBytes: Future<Uint8List?>.value(preparedPhoto),
            ),
          ),
        );
        if (cropped == null || !context.mounted) return;
        onDraftChanged(ProfileImageAvatarDraft(cropped));
      } catch (_) {
        if (context.mounted) {
          error.value = "We couldn't prepare that photo. Try again.";
        }
      } finally {
        if (context.mounted) {
          isPickingImage.value = false;
          onBusyChanged?.call(false);
        }
      }
    }

    void closeImageCamera() {
      isCapturingImage.value = false;
      onImageCameraActiveChanged(false);
    }

    void acceptCameraImage(Uint8List bytes) {
      onDraftChanged(ProfileImageAvatarDraft(bytes));
      closeImageCamera();
    }

    final fixedPreviewContent = switch (draft) {
      ProfileImageAvatarDraft(:final bytes) => CircleAvatar(
        key: const ValueKey('avatar-editor-fixed-preview'),
        radius: _previewSize / 2,
        backgroundImage: MemoryImage(bytes),
      ),
      null when currentAvatarUrl == null && emptyPreview != null =>
        SizedBox.square(dimension: _previewSize, child: emptyPreview),
      null => PlayingAvatarImage(
        key: const ValueKey('avatar-editor-fixed-preview'),
        imageUrl: currentAvatarUrl,
        radius: _previewSize / 2,
        backgroundColor: context.controlSurface,
        fallback: Text(
          fallbackInitial,
          style: context.textTheme.displayLarge?.copyWith(
            color: context.colors.onPrimaryContainer,
          ),
        ),
      ),
    };
    final fixedPreview = Stack(
      alignment: Alignment.center,
      children: [
        fixedPreviewContent,
        if (isPickingImage.value)
          Container(
            key: const ValueKey('avatar-image-loading-overlay'),
            width: _previewSize,
            height: _previewSize,
            decoration: BoxDecoration(
              color: context.colors.surface.withValues(alpha: 0.72),
              shape: BoxShape.circle,
            ),
            child: const Center(
              child: BuzzLoadingIndicator(semanticLabel: 'Preparing photo'),
            ),
          ),
      ],
    );

    final curvedEntrance = CurvedAnimation(
      parent: transition,
      curve: _entranceCurve,
      // The controller runs from 1 → 0 on exit. An ease-in value curve makes
      // that visible reverse movement ease out from expanded to collapsed.
      reverseCurve: _exitCurve,
    );
    final appBarHeight = frostedAppBarHeight(context);
    // UIKit already ends the embedded editor at the bottom safe area.
    final controlsBottom = anchoredPreview == null
        ? _editorControlsBottom
        : Grid.xxs;

    return LayoutBuilder(
      builder: (context, constraints) {
        final viewportHeight = constraints.maxHeight;
        final previewTop =
            anchoredPreview?.top ??
            (viewportHeight / 2 - _previewBlockSize / 2);
        final fixedContentTop =
            previewTop +
            (anchoredPreview?.height ?? _previewBlockSize) +
            _previewControlGap;
        final imageCameraTop =
            previewTop +
            _previewBlockSize / 2 -
            imageAvatarCameraPreviewSize / 2;
        final contentTop = isCapturingImage.value
            ? imageCameraTop
            : fixedContentTop;
        final contentHeight = max(
          0.0,
          viewportHeight - controlsBottom - contentTop,
        );
        final content = isCapturingImage.value
            ? KeyedSubtree(
                key: const ValueKey('image-camera-mode'),
                child:
                    imageCaptureBuilder?.call(
                      height: contentHeight,
                      onAccepted: acceptCameraImage,
                      onClosed: closeImageCamera,
                    ) ??
                    ImageAvatarCapture(
                      height: contentHeight,
                      initialPreview: fixedPreview,
                      onAccepted: acceptCameraImage,
                      onClosed: closeImageCamera,
                      disposalBarrier: cameraDisposal.value,
                    ),
              )
            : AvatarImageSourceControls(
                key: const ValueKey(0),
                height: contentHeight,
                isPicking: isPickingImage.value,
                onCamera: () {
                  error.value = null;
                  isCapturingImage.value = true;
                  onImageCameraActiveChanged(true);
                },
                onLibrary: () => unawaited(selectGalleryImage()),
              );
        final collapsedPreviewOffset =
            appBarHeight +
            _settingsAvatarCenterBelowAppBar -
            (previewTop + _previewBlockSize / 2);

        return Stack(
          key: const ValueKey('avatar-editor-content'),
          clipBehavior: Clip.none,
          children: [
            if (!isCapturingImage.value)
              AnimatedPositioned(
                key: const ValueKey('avatar-preview-position'),
                curve: Curves.easeOutCubic,
                left: Grid.gutter,
                right: Grid.gutter,
                top: previewTop,
                height: anchoredPreview?.height ?? _previewBlockSize,
                duration: anchoredPreview != null || anchorMoved
                    ? Duration.zero
                    : reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 150),
                child: Center(
                  child: AnimatedBuilder(
                    animation: curvedEntrance,
                    child: Opacity(
                      opacity: previewOpacity,
                      child: KeyedSubtree(
                        key: previewKey,
                        child: anchoredPreview == null
                            ? fixedPreview
                            : SizedBox.square(
                                dimension: anchoredPreview.width,
                                child: AnimatedBuilder(
                                  animation: transition,
                                  builder: (context, _) => FittedBox(
                                    child: SizedBox.square(
                                      dimension: _previewSize,
                                      child: Stack(
                                        fit: StackFit.expand,
                                        children: [
                                          if (returningToEmpty)
                                            Opacity(
                                              key: const ValueKey(
                                                'avatar-return-empty-opacity',
                                              ),
                                              opacity: 1 - transition.value,
                                              child: emptyPreview,
                                            ),
                                          Opacity(
                                            key: const ValueKey(
                                              'avatar-return-draft-opacity',
                                            ),
                                            opacity: returningToEmpty
                                                ? transition.value
                                                : 1,
                                            child: fixedPreview,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                      ),
                    ),
                    builder: (context, child) {
                      final progress = reduceMotion
                          ? 1.0
                          : curvedEntrance.value;
                      final entranceOffset = anchoredPreview == null
                          ? collapsedPreviewOffset
                          : 0.0;
                      return Transform.translate(
                        key: const ValueKey('avatar-editor-entrance-transform'),
                        offset: Offset(0, entranceOffset * (1 - progress)),
                        child: Transform.scale(
                          scale: anchoredPreview != null
                              ? initialPreviewScale +
                                    (1 - initialPreviewScale) * progress
                              : 128 / _previewSize +
                                    (1 - 128 / _previewSize) * progress,
                          child: child,
                        ),
                      );
                    },
                  ),
                ),
              ),
            Positioned(
              left: Grid.gutter,
              right: Grid.gutter,
              top: contentTop,
              height: contentHeight,
              child: FadeTransition(
                opacity: curvedEntrance,
                child: anchoredPreview == null
                    ? content
                    : ClipRect(
                        child: SingleChildScrollView(
                          child: SizedBox(
                            height: contentHeight,
                            child: content,
                          ),
                        ),
                      ),
              ),
            ),
            if (error.value != null)
              Positioned(
                left: Grid.gutter,
                right: Grid.gutter,
                bottom: controlsBottom + _editorRailHeight,
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    error.value!,
                    textAlign: TextAlign.center,
                    style: context.textTheme.bodySmall?.copyWith(
                      color: context.colors.error,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
