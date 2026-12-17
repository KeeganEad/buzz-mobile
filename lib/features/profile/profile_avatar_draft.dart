import 'dart:typed_data';

import '../../shared/relay/relay.dart';

/// A prepared profile-avatar change that is uploaded only when the user saves.
sealed class ProfileAvatarDraft {
  /// Creates a prepared profile-avatar draft.
  const ProfileAvatarDraft();

  /// Returns the avatar URL for this draft using [service] when upload is
  /// required.
  ///
  /// Implementations cache successful uploads for the same service so a
  /// profile-publish retry does not create duplicate media. Failed uploads may
  /// be retried, and changing services starts a new upload for that community.
  Future<String> upload(MediaUploadService service);
}

/// A locally prepared still image awaiting upload on Save.
final class ProfileImageAvatarDraft extends ProfileAvatarDraft {
  /// Creates a still-image draft from JPEG or PNG [bytes].
  ProfileImageAvatarDraft(this.bytes);

  /// The prepared JPEG or PNG payload.
  final Uint8List bytes;
  MediaUploadService? _uploadService;
  Future<String>? _uploadedUrl;

  @override
  Future<String> upload(MediaUploadService service) async {
    if (!identical(_uploadService, service)) {
      _uploadService = service;
      _uploadedUrl = null;
    }
    final existing = _uploadedUrl;
    if (existing != null) return existing;
    final upload = service
        .uploadBytes(
          bytes,
          mimeType: detectImageMimeType(bytes),
          usage: MediaUploadUsage.avatar,
        )
        .then((descriptor) => descriptor.url);
    _uploadedUrl = upload;
    try {
      return await upload;
    } catch (_) {
      if (identical(_uploadedUrl, upload)) _uploadedUrl = null;
      rethrow;
    }
  }
}

/// Transfers only local draft data between the app and its native sheet engine.
Map<String, Object?>? encodeProfileAvatarDraft(ProfileAvatarDraft? draft) =>
    switch (draft) {
      ProfileImageAvatarDraft(:final bytes) => {
        'type': 'image',
        'bytes': bytes,
      },
      null => null,
    };

ProfileAvatarDraft? decodeProfileAvatarDraft(Map<dynamic, dynamic>? value) =>
    switch (value?['type']) {
      'image' => ProfileImageAvatarDraft(value!['bytes'] as Uint8List),
      _ => null,
    };
