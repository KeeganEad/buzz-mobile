#pragma once

#import <AVFoundation/AVFoundation.h>

// Even playAndReturnError: can raise an Objective-C exception. Return a
// diagnostic Swift can log on failure, or nil if the player started.
static inline NSString * _Nullable BuzzHuddleAudioNodeStartFailure(
    AVAudioPlayerNode * _Nonnull player) {
  @try {
#if defined(__IPHONE_27_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_27_0
    if (@available(iOS 27.0, *)) {
      NSError *error = nil;
      if ([player playAndReturnError:&error]) {
        return nil;
      }
      if (error == nil) {
        return @"AVAudioPlayerNode start failed without an NSError";
      }
      id reason = error.userInfo[@"Reason"] ?: error.localizedFailureReason ?: error.localizedDescription;
      return [NSString stringWithFormat:@"%@ (%ld): %@", error.domain,
          (long)error.code, reason ?: @"No reason provided"];
    }
#endif
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [player play];
#pragma clang diagnostic pop
    return player.isPlaying ? nil : @"AVAudioPlayerNode did not start playing";
  } @catch (NSException *exception) {
    return [NSString stringWithFormat:@"%@: %@", exception.name,
        exception.reason ?: @"No reason provided"];
  }
}
