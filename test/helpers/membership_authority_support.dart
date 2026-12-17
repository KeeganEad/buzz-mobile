import 'package:buzz/shared/relay/relay.dart';
import 'package:hooks_riverpod/misc.dart';

/// Every relay's NIP-MA support, already known as [supported].
Override membershipAuthoritySupportOverride(bool? supported) =>
    membershipAuthoritySupportProvider.overrideWith(
      () => _KnownSupport(supported),
    );

class _KnownSupport extends MembershipAuthoritySupport {
  _KnownSupport(this.supported);
  final bool? supported;

  @override
  bool? build() => supported;
}
