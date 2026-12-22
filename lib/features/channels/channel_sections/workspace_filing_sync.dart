part of 'channel_sections_manager.dart';

extension WorkspaceFilingSync on ChannelSectionsManager {
  Set<String> get pendingFilings => _pending.keys.toSet();

  String get _pendingKey => 'workspace-filings:$pubkey:$relayUrl';

  Map<String, dynamic> get _pending {
    final encrypted = _prefs.getString(_pendingKey);
    return encrypted == null
        ? {}
        : Map<String, dynamic>.from(
            jsonDecode(_crypto.decrypt(encrypted)) as Map,
          );
  }

  // Successive managers may share the same preferences during reconnect.
  // Serialize the read-modify-write and restore the cache after disk failure.
  static Future<void> _journal = Future.value();

  Future<void> _updatePending(
    void Function(Map<String, dynamic>) edit, {
    bool Function()? current,
  }) {
    final update = _journal.then((_) async {
      if (_disposed) throw StateError('Your community changed.');
      if (current?.call() == false) return;
      final moves = _pending;
      edit(moves);
      try {
        final saved = moves.isEmpty
            ? await _prefs.remove(_pendingKey)
            : await _prefs.setString(
                _pendingKey,
                _crypto.encrypt(jsonEncode(moves)),
              );
        if (!saved) {
          throw StateError(
            'Couldn’t save this workspace choice on your phone.',
          );
        }
      } catch (_) {
        await _prefs.reload();
        rethrow;
      }
      if (!_disposed) _onChanged();
    });
    _journal = update.catchError((Object _) {});
    return update;
  }

  void _resumeFilings() {
    if (_disposed || !_remoteEnabled || _workspace == null) {
      return;
    }
    _filingRetry?.cancel();
    int? earliest;
    final now = currentUnixSeconds();
    for (final entry in _pending.entries) {
      final due = entry.value['retryAt'] as int? ?? 0;
      if (due > now) {
        earliest = earliest == null ? due : min(earliest, due);
        continue;
      }
      final token = entry.value['token'] as String;
      if (!_backgroundFilings.add(token)) continue;
      unawaited(
        _submitPending(entry.key, entry.value['target'] as String?, token)
            .catchError((Object error) {
              debugPrint('[Workspace] $error');
            })
            .whenComplete(() => _backgroundFilings.remove(token)),
      );
    }
    if (earliest != null) {
      _filingRetry = Timer(Duration(seconds: earliest - now), _resumeFilings);
    }
  }

  Future<void> enqueueFiling(String id, String target) async {
    final token = _uuid.v4();
    await _rememberFiling(id, target, null, token);
    _resumeFilings();
  }

  Future<void> _rememberFiling(
    String id,
    String? target,
    String? previous,
    String token,
  ) {
    if (_disposed || !_servesThisCommunity) {
      throw StateError('Your community changed.');
    }
    filingErrors.remove(id);
    return _updatePending(
      (moves) => moves[id] = {
        'target': target,
        'previous': previous,
        'mayHavePublished': false,
        'token': token,
      },
    );
  }

  Future<void> fileSoloChat(String id, String? target, String? previous) async {
    final token = _uuid.v4();
    await _rememberFiling(id, target, previous, token);
    await _submitPending(id, target, token);
  }

  Future<void> _submitPending(String id, String? target, String token) {
    final owner = _relaySession?.liveSubscriptionOwner;
    final next = _filing.then((_) async {
      await _journal;
      bool canQuery() =>
          !_disposed &&
          _servesThisCommunity &&
          owner == _relaySession?.liveSubscriptionOwner;

      bool active() {
        if (!canQuery()) return false;
        final moves = _pending;
        return moves.containsKey(id) &&
            moves[id]['token'] == token &&
            moves[id]['target'] == target;
      }

      if (!active()) return;
      if ((_pending[id]['retryAt'] as int? ?? 0) > currentUnixSeconds()) return;
      try {
        await _saveFiling(id, target, active, canQuery: canQuery);
      } catch (error) {
        if (!active()) rethrow;
        final failures = (_pending[id]['failures'] as int? ?? 0) + 1;
        final transient =
            error is TimeoutException ||
            error is SignedEventUnacknowledged ||
            error is SocketException ||
            error is http.ClientException ||
            (error is RelayException &&
                (error.statusCode >= 500 || error.statusCode == 429));
        if (transient && failures < 4) {
          await _updatePending((moves) {
            moves[id]['failures'] = failures;
            moves[id]['retryAt'] =
                currentUnixSeconds() + (30 << (failures - 1));
          }, current: active);
          _resumeFilings();
        } else {
          filingErrors[id] =
              'Workspace change failed. Choose a workspace to retry.';
          await _updatePending((moves) => moves.remove(id), current: active);
        }
        rethrow;
      }
      await _updatePending((moves) => moves.remove(id), current: active);
    });
    _filing = next.catchError((Object _) {});
    return next;
  }

  Future<void> createSharedWorkspace(String id, String name) {
    final owner = _relaySession?.liveSubscriptionOwner;
    final next = _filing.then((_) async {
      bool active() =>
          !_disposed &&
          _remoteEnabled &&
          _relaySession != null &&
          owner == _relaySession.liveSubscriptionOwner &&
          _servesThisCommunity &&
          _workspace != null;
      if (!active()) throw StateError('Connect to save your workspace.');
      await _saveFiling(id, null, active, canQuery: active, newName: name);
    });
    _filing = next.catchError((Object _) {});
    return next;
  }

  Future<void> _saveFiling(
    String id,
    String? target,
    bool Function() active, {
    required bool Function() canQuery,
    String? newName,
  }) async {
    final session = _relaySession!;

    Future<NostrEvent?> head(String coordinate) async {
      // Check session ownership without decrypting the move journal again.
      if (!canQuery()) throw StateError('Workspace change expired.');
      final events = await session.queryRelay([
        NostrFilter(
          kinds: const [EventKind.readState],
          authors: [pubkey],
          tags: {
            '#d': [coordinate],
          },
          limit: 1,
          extensions: const {'consistency': 'strong'},
        ),
      ]);
      if (!active()) throw StateError('Workspace change expired.');
      if (events.isEmpty) return null;
      final event = events.single;
      if (event.getTagValue('d') != coordinate ||
          !isAuthenticReadStateEvent(event, viewer: pubkey)) {
        throw StateError('Could not verify your saved workspaces.');
      }
      return event;
    }

    Future<({NostrEvent event, ChannelSectionStore team, MeGroups solo})>
    snapshot({bool confirming = false}) async {
      final event = await head(workspaceCoordinate);
      if (event == null) throw StateError('Workspace layout is unavailable.');
      if (_workspaceEventId != event.id) {
        _mergeWorkspace(event);
        if (_workspaceEventId != event.id) {
          throw StateError('Workspaces changed. Try again.');
        }
        _onChanged();
      }
      var team = const ChannelSectionStore();
      var solo = const MeGroups();
      if (_workspace!.importsLegacy) {
        // Only the shared record can confirm a newly generated workspace ID.
        // Import legacy rows for moves and when building a new write.
        if (newName != null &&
            (confirming || _workspace!.resolve(null).section(id) != null)) {
          return (event: event, team: team, solo: solo);
        }
        final community = Uri.parse(relayUrl).origin;
        final legacy = await Future.wait([
          head('channel-sections'),
          head(MeGroups.coordinate(community)),
        ]);
        if (legacy.first case final teamEvent?) {
          team = ChannelSectionStore.fromJson(
            jsonDecode(_crypto.decrypt(teamEvent.content))
                as Map<String, dynamic>,
          );
        }
        if (legacy.last case final soloEvent?) {
          solo = MeGroups.decode(_crypto.decrypt(soloEvent.content), community);
        }
      }
      if (_workspaceEventId != event.id) {
        throw StateError('Workspaces changed. Try again.');
      }
      return (event: event, team: team, solo: solo);
    }

    final base = await snapshot();
    final layout = effectiveWorkspaceLayout(
      unified: _workspace,
      team: base.team,
      solo: base.solo,
    );
    final String payload;
    if (newName != null) {
      // A previous publish may have succeeded without confirmation.
      // A concurrent rename is authoritative too.
      if (layout.section(id) != null) return;
      final order = layout.sections.isEmpty
          ? 0
          : layout.sections.last.order + 1;
      payload = workspaceFilingPayload(
        _workspacePlaintext!,
        null,
        null,
        base.team,
        base.solo,
        create: WorkspaceSection(id: id, name: newName, order: order),
      );
    } else {
      final current = layout.assignments[id];
      if (current == target) return;
      final intent = _pending[id] as Map;
      // Older entries cannot distinguish an unsent move from a lost acknowledgement.
      if (intent['mayHavePublished'] != false ||
          current != intent['previous']) {
        throw StateError(
          'This chat moved or its save could not be confirmed. Choose a workspace to retry.',
        );
      }
      payload = workspaceFilingPayload(
        _workspacePlaintext!,
        id,
        target,
        base.team,
        base.solo,
      );
      await _updatePending(
        (moves) => moves[id]['mayHavePublished'] = true,
        current: active,
      );
    }
    await session.publishWorkspace(
      content: _crypto.encrypt(payload, maxBytes: 128 * 1024),
      createdAt: max(currentUnixSeconds(), base.event.createdAt + 1),
      active: () => active() && _workspaceEventId == base.event.id,
    );
    final confirmed = await snapshot(confirming: true);
    final saved = effectiveWorkspaceLayout(
      unified: _workspace,
      team: confirmed.team,
      solo: confirmed.solo,
    );
    if (newName != null
        ? saved.section(id) == null
        : saved.assignments[id] != target) {
      throw StateError('Workspace change was not confirmed. Try again.');
    }
  }
}
