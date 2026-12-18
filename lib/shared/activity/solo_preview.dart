import 'package:hooks_riverpod/hooks_riverpod.dart';
import '../relay/relay.dart';

typedef SoloPreviewKey = ({
  String channel,
  String? target,
  bool personal,
  String? viewer,
});
typedef SoloPreview = ({
  NostrEvent original,
  String content,
  List<List<String>> tags,
});
typedef SoloPreviewSource =
    SoloPreview? Function(WidgetRef ref, SoloPreviewKey key);
