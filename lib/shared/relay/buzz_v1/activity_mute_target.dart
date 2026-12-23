part of 'activity_provider.dart';

// Activity listens to the channel list, which uses channel mutes. Give
// both sides the same account gate without reading Activity from mutes.
final activityMuteTargetProvider = Provider<ActivityMuteTarget?>((ref) {
  if (!BuzzV1ActivitySwitch.enabled) return null;
  if (ref.watch(ageSignalProvider) == AgeSignalState.restricted) return null;
  final config = ref.watch(relayConfigProvider);
  final nsec = config.nsec;
  final pubkey = pubkeyFromNsec(nsec);
  if (nsec == null || nsec.isEmpty || pubkey == null) return null;
  final base = Uri.tryParse(config.baseUrl);
  final web = base != null && (base.isScheme('https') || base.isScheme('http'));
  if (!web || base.host.isEmpty) return null;
  // Active ID resolution can still expose the old config after leave.
  bool member(AsyncValue<List<Community>> list) =>
      list.value?.any(
        (c) =>
            !c.accountSyncRemoved &&
            config.isSameCommunity(
              RelayConfig(baseUrl: c.relayUrl, nsec: c.nsec),
            ),
      ) ==
      true;
  if (!ref.watch(communityListProvider.select(member))) return null;
  return ActivityMuteTarget._(
    ref,
    config,
    pubkey,
    Uri.parse(base.origin),
    member,
  );
});

class ActivityMuteTarget {
  ActivityMuteTarget._(
    this._ref,
    this._config,
    this._pubkey,
    this._origin,
    this._member,
  );

  final Ref _ref;
  final RelayConfig _config;
  final String _pubkey;
  final Uri _origin;
  final bool Function(AsyncValue<List<Community>>) _member;
  late final _key = activityStorageKey(_pubkey, _config.baseUrl);
  late final _edits = _ref.read(activityMuteEditsProvider(_key));
  _ActivityBinding? _binding;

  void recordMute(String key, String channelId, bool muted) {
    final binding = _binding;
    if (key != _key || binding?._absent == true) return;
    // A tap before Home starts discovery is pending too.
    final known =
        binding?._store?.flagsKnown ??
        (_ref.read(buzzV1ActivityFlagsProvider)(key).load() != null);
    if (!known) return;
    _edits.record(channelId, muted, pending: binding?._checkingSupport ?? true);
  }
}
