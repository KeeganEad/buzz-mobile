import 'package:buzz/shared/verified_profiles/verified_profile.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_directory.dart';

/// Keep the supplied directory stable when the cache tracks another key.
class FixedVerifiedProfiles extends VerifiedProfilesNotifier {
  FixedVerifiedProfiles(this.profiles);
  final Map<String, VerifiedProfile> profiles;

  @override
  Map<String, VerifiedProfile> build() => profiles;

  @override
  void track(Iterable<String> pubkeys) {}
}
