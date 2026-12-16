import 'package:buzz/features/channels/composer_geometry.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS resting composer keeps its full width on wide layouts', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    // Landscape keeps the former fixed inset, and titles keep their room.
    expect(collapsedComposerWidth(874), 802);
    expect(collapsedComposerWidth(844), 772);
    expect(conversationTitleMaxWidth(874), closeTo(534.67, 0.01));
    // Portrait phones match the centered tab group.
    expect(collapsedComposerWidth(402), 362);
    expect(collapsedComposerWidth(440), 370);
    expect(conversationTitleMaxWidth(402), closeTo(241.33, 0.01));
  });
}
