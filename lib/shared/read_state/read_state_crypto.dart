part of 'read_state_manager.dart';

/// Runs a snapshot's decrypts off the UI isolate when their total exceeds
/// [ReadStateCrypto.defaultMinOffIsolateLength]. Tests run them in place,
/// since fake time never delivers another isolate's result.
@visibleForTesting
Future<List<String?>> Function(List<String?> Function() decrypts)
debugRunReadStateDecrypts = (decrypts) => Isolate.run(decrypts);

class ReadStateCrypto {
  final Uint8List conversationKey;
  final String Function(Uint8List conversationKey, String ciphertext) _decrypt;
  final int _maxRetainedLength;
  final int _minOffIsolateLength;

  /// Plaintext by ciphertext, least recently used first. Under one NIP-44
  /// key a ciphertext always decrypts the same, and each publish and resume
  /// re-reads up to [readStateFetchLimit] of our own blobs, so repeats of the
  /// pure-Dart decrypt are served from this memo. [prefetch] fills it off the
  /// UI isolate before a snapshot merges.
  final Map<String, String> _plaintextByCiphertext = {};
  int _retainedLength = 0;

  /// Parsed blob by ciphertext, kept only while the ciphertext's plaintext is
  /// retained above, so it shares that entry's lifetime and eviction.
  /// [ReadStateBlob] is immutable.
  final Map<String, (int, ReadStateBlob?)> _blobByCiphertext = {};

  /// Upper bound on the code units the memo retains (keys and plaintexts).
  /// A slot's blob costs up to about 95,000, so this holds about 80 slots;
  /// a bound below the live slots' total would evict each entry before its
  /// next use (27 slots measured about 2.6M).
  static const defaultMaxRetainedLength = 8000000;

  /// Missing ciphertext, in code units, above which [prefetch] decrypts off
  /// the UI isolate. A full slot's ciphertext is 54,704 code units and costs
  /// about 5 ms to decrypt on a Pixel 9a, so sets up to this (two full
  /// slots, 109,408) cost at most about 15 ms in place, while a worker adds
  /// 18 to 45 ms before the merge. Three full slots (164,112) and a real
  /// account's cold start (27 slots, about 1.48M) still go off-isolate.
  static const defaultMinOffIsolateLength = 160000;

  ReadStateCrypto._(
    this.conversationKey, {
    String Function(Uint8List conversationKey, String ciphertext) decrypt =
        nip44Decrypt,
    int maxRetainedLength = defaultMaxRetainedLength,
    int minOffIsolateLength = defaultMinOffIsolateLength,
  }) : _decrypt = decrypt,
       _maxRetainedLength = maxRetainedLength,
       _minOffIsolateLength = minOffIsolateLength;

  /// Builds a crypto around a known key with a counting or bounded memo.
  @visibleForTesting
  ReadStateCrypto.forTesting(
    Uint8List conversationKey, {
    String Function(Uint8List conversationKey, String ciphertext) decrypt =
        nip44Decrypt,
    int maxRetainedLength = defaultMaxRetainedLength,
    int minOffIsolateLength = defaultMinOffIsolateLength,
  }) : this._(
         conversationKey,
         decrypt: decrypt,
         maxRetainedLength: maxRetainedLength,
         minOffIsolateLength: minOffIsolateLength,
       );

  static ReadStateCrypto? tryCreate({
    required String nsec,
    required String pubkey,
  }) {
    try {
      final privkeyHex = nostr.Nip19.decode(payload: nsec).data;
      if (privkeyHex.isEmpty || pubkey.isEmpty) {
        return null;
      }
      return ReadStateCrypto._(getConversationKey(privkeyHex, pubkey));
    } catch (e) {
      debugPrint('[ReadStateManager] crypto init failed: $e');
      return null;
    }
  }

  String encrypt(String plaintext) {
    final ciphertext = nip44Encrypt(conversationKey, plaintext);
    // The relay echoes this blob back, and the next publish fetches it.
    _remember(ciphertext, plaintext);
    return ciphertext;
  }

  /// Throws on a ciphertext that does not decrypt, every time: failures are
  /// never memoized.
  String decrypt(String ciphertext) {
    final known = _plaintextByCiphertext.remove(ciphertext);
    if (known != null) {
      // Most recently used goes last, so superseded blobs are evicted first.
      _plaintextByCiphertext[ciphertext] = known;
      return known;
    }
    final plaintext = _decrypt(conversationKey, ciphertext);
    _remember(ciphertext, plaintext);
    return plaintext;
  }

  /// Decrypts off the UI isolate each read-state ciphertext in [events] the
  /// memo lacks, when they total more than [defaultMinOffIsolateLength]
  /// (smaller sets are decrypted in place by the merge, as they come up),
  /// remembers the plaintexts, and returns the decrypt the merge of these
  /// [events] uses. It holds this snapshot's plaintexts, memo hits
  /// included, independent of memo eviction: a snapshot larger than the memo
  /// would otherwise evict them before the merge reads them, and the merge
  /// would decrypt each one again on the UI isolate. One that fails is left
  /// out, so decrypting it again still throws. If the worker cannot run, the
  /// merge decrypts the misses in place as before.
  Future<ReadStateDecrypt> prefetch(Iterable<NostrEvent> events) async {
    final known = <String, String>{};
    final missing = <String>{};
    var missingLength = 0;
    for (final event in events) {
      if (!hasValidReadStateTags(event) &&
          !hasValidUnreadStateTags(event) &&
          threadFollowsSlotOf(event) == null) {
        continue;
      }
      final ciphertext = event.content;
      if (_plaintextByCiphertext[ciphertext] case final plaintext?) {
        known[ciphertext] = plaintext;
      } else if (missing.add(ciphertext)) {
        missingLength += ciphertext.length;
      }
    }
    if (missingLength > _minOffIsolateLength) {
      final ciphertexts = missing.toList();
      try {
        final plaintexts = await _decryptOffIsolate(
          conversationKey,
          _decrypt,
          ciphertexts,
        );
        for (var i = 0; i < ciphertexts.length; i++) {
          if (plaintexts[i] case final plaintext?) {
            known[ciphertexts[i]] = plaintext;
            _remember(ciphertexts[i], plaintext);
          }
        }
      } catch (e) {
        debugPrint('[ReadStateManager] decrypt worker failed: $e');
      }
    }
    return (ciphertext) {
      final plaintext = known[ciphertext];
      if (plaintext == null) return known[ciphertext] = decrypt(ciphertext);
      // Refresh recency only if still retained; re-adding an evicted entry
      // here could evict another before this snapshot reads it.
      final retained = _plaintextByCiphertext.remove(ciphertext);
      if (retained != null) _plaintextByCiphertext[ciphertext] = retained;
      return plaintext;
    };
  }

  // Static, so the closure sent to the worker cannot capture this crypto and
  // copy its memo across.
  static Future<List<String?>> _decryptOffIsolate(
    Uint8List key,
    String Function(Uint8List conversationKey, String ciphertext) decrypt,
    List<String> ciphertexts,
  ) => debugRunReadStateDecrypts(
    () => [
      for (final ciphertext in ciphertexts)
        () {
          try {
            return decrypt(key, ciphertext);
          } catch (_) {
            return null;
          }
        }(),
    ],
  );

  ReadStateBlob? memoBlob(
    String ciphertext,
    int version,
    ReadStateBlob? Function() parse,
  ) {
    final known = _blobByCiphertext[ciphertext];
    if (known != null && known.$1 == version) return known.$2;
    final blob = parse();
    if (_plaintextByCiphertext.containsKey(ciphertext)) {
      _blobByCiphertext[ciphertext] = (version, blob);
    }
    return blob;
  }

  @visibleForTesting
  int get retainedBlobs => _blobByCiphertext.length;

  void _remember(String ciphertext, String plaintext) {
    final cost = ciphertext.length + plaintext.length;
    if (cost > _maxRetainedLength) return;
    final replaced = _plaintextByCiphertext.remove(ciphertext);
    if (replaced != null) {
      _retainedLength -= ciphertext.length + replaced.length;
    }
    _plaintextByCiphertext[ciphertext] = plaintext;
    _retainedLength += cost;
    while (_retainedLength > _maxRetainedLength) {
      final oldest = _plaintextByCiphertext.keys.first;
      final dropped = _plaintextByCiphertext.remove(oldest)!;
      _blobByCiphertext.remove(oldest);
      _retainedLength -= oldest.length + dropped.length;
    }
  }

  @visibleForTesting
  int get retainedLength => _retainedLength;
}
