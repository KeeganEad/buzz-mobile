import 'package:buzz/shared/relay/buzz_v1/activity_api.dart' show ReadIntent;
import 'package:buzz/shared/relay/buzz_v1/activity_provider.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart'
    show ActivityState;

class RecordedMarks extends BuzzV1ActivityNotifier {
  RecordedMarks({this.initial});
  final ActivityState? initial;
  final marks = <ReadIntent>[];
  @override
  ActivityState? build() => initial;
  @override
  void recordMarks(List<ReadIntent> reads) => marks.addAll(reads);
  @override
  void recordAutomaticMarks(List<ReadIntent> reads) => marks.addAll(reads);
}
