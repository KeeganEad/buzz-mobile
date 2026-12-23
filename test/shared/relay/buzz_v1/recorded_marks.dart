import 'package:buzz/shared/relay/buzz_v1/activity_api.dart'
    show ReadIntent, ReadIntentType;
import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart'
    show ActivityState;

class RecordedMarks extends BuzzV1ActivityNotifier {
  final marks = <ReadIntent>[];
  @override
  ActivityState? build() => null;
  @override
  bool hasRewind(String channelId, String? rootId) => marks.any(
    (m) =>
        m.type == ReadIntentType.markUnread &&
        m.channelId == channelId &&
        m.rootId == rootId,
  );
  @override
  void recordMarks(List<ReadIntent> reads) => marks.addAll(reads);
  @override
  void recordAutomaticMarks(List<ReadIntent> reads) => marks.addAll(reads);
}
