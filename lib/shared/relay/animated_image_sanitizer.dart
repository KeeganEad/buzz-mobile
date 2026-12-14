import 'dart:typed_data';

const _pngSignature = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
const _webpMetadataFlags = 0x20 | 0x08 | 0x04;
// The relay accepts exactly one tEXt chunk with one of these keywords: the
// manifest that Buzz agent and team snapshots (`.agent.png`, `.team.png`)
// carry.
const _pngSnapshotKeywords = ['buzz_agent_snapshot', 'buzz_team_snapshot'];

// Chunk types, as their four ASCII bytes read big-endian.
const _pngIend = 0x49454e44; // 'IEND'
const _pngIccp = 0x69434350; // 'iCCP'
const _pngCicp = 0x63494350; // 'cICP'
const _pngExif = 0x65584966; // 'eXIf'
const _pngText = 0x74455874; // 'tEXt'
const _webpExif = 0x45584946; // 'EXIF'
const _webpIccp = 0x49434350; // 'ICCP'
const _webpVp8x = 0x56503858; // 'VP8X'
const _webpAnmf = 0x414e4d46; // 'ANMF'
const _webpAlph = 0x414c5048; // 'ALPH'
const _webpVp8 = 0x56503820; // 'VP8 '
const _webpVp8l = 0x5650384c; // 'VP8L'
const _webpAnim = 0x414e494d; // 'ANIM'

/// Remove metadata from an animated image without decoding its frames.
///
/// Decoding through UIKit or Android Bitmap would flatten animations. These
/// structural scrubbers retain only the chunks/extensions accepted by the
/// relay and preserve animation timing, disposal, looping, and frame data.
Uint8List sanitizeAnimatedImageForUpload(Uint8List bytes, String mimeType) {
  return switch (mimeType) {
    'image/gif' => _scrubGif(bytes),
    'image/png' => _scrubPng(bytes),
    'image/webp' => _scrubWebp(bytes),
    _ => throw FormatException('Unsupported animated image type: $mimeType'),
  };
}

/// Remove relay-forbidden metadata from an image attached as a file, keeping
/// its encoded format and pixel data.
///
/// Returns [bytes] itself when nothing needs removing. A PNG keeps its first
/// Buzz snapshot manifest. Metadata that changes how the image displays (an
/// ICC profile, a PNG cICP color space, or an EXIF orientation other than 1)
/// can't be removed without re-rendering, so it throws a [FormatException].
/// JPEG and other types are returned as they are.
Uint8List sanitizeImageFileForUpload(Uint8List bytes, String mimeType) {
  return switch (mimeType) {
    'image/gif' => _scrubGif(bytes),
    'image/png' => _scrubPng(
      bytes,
      keepSnapshotManifest: true,
      rejectColorSpace: true,
    ),
    'image/webp' => _scrubWebp(bytes),
    _ => bytes,
  };
}

/// Builds a scrubbed copy of [input] from kept input ranges.
///
/// Files can hold millions of tiny chunks, so the scrubbers must not allocate
/// per chunk. While every kept range continues the previous one, the output is
/// still a prefix of [input] and nothing is allocated. At the first gap or
/// changed byte, one buffer the size of [input] is allocated (a scrub never
/// grows its input) and later ranges are copied into it.
class _Output {
  _Output(this._input);

  final Uint8List _input;
  Uint8List? _buffer;
  int _length = 0;

  int get length => _length;

  void keep(int start, int end) {
    final buffer = _buffer;
    if (buffer == null && start == _length) {
      _length = end;
      return;
    }
    final target = buffer ?? _materialize();
    target.setRange(_length, _length + end - start, _input, start);
    _length += end - start;
  }

  void writeByte(int value) {
    final buffer = _buffer;
    if (buffer == null && _length < _input.length && _input[_length] == value) {
      _length += 1;
      return;
    }
    (buffer ?? _materialize())[_length] = value;
    _length += 1;
  }

  /// Rewrites a little-endian length field already in the output. A field
  /// changes only when a later chunk was dropped, which can also happen at the
  /// end of the input, where the output is still a prefix of it.
  void patchUint32LittleEndian(int position, int value) {
    if (_readUint32LittleEndian(_buffer ?? _input, position) == value) return;
    final buffer = _buffer ?? _materialize();
    buffer[position] = value & 0xff;
    buffer[position + 1] = value >> 8 & 0xff;
    buffer[position + 2] = value >> 16 & 0xff;
    buffer[position + 3] = value >> 24 & 0xff;
  }

  /// Removes the GIF graphic control extensions written since [from]. That
  /// region holds only 8-byte graphic controls and canonical 19-byte loop
  /// extensions, so it can be compacted in place.
  void dropGifGraphicControlsSince(int from) {
    final buffer = _buffer ?? _materialize();
    var read = from;
    var write = from;
    while (read < _length) {
      final size = buffer[read + 1] == 0xf9 ? 8 : 19;
      if (size == 19) {
        for (var index = 0; index < size; index += 1) {
          buffer[write + index] = buffer[read + index];
        }
        write += size;
      }
      read += size;
    }
    _length = write;
  }

  Uint8List result() {
    final buffer = _buffer;
    if (buffer == null) {
      return _length == _input.length
          ? _input
          : Uint8List.sublistView(_input, 0, _length);
    }
    return Uint8List.sublistView(buffer, 0, _length);
  }

  Uint8List _materialize() {
    final buffer = Uint8List(_input.length)..setRange(0, _length, _input);
    _buffer = buffer;
    return buffer;
  }
}

Uint8List _scrubPng(
  Uint8List bytes, {
  bool keepSnapshotManifest = false,
  bool rejectColorSpace = false,
}) {
  if (!_startsWith(bytes, _pngSignature)) {
    throw const FormatException('Invalid PNG signature');
  }

  final output = _Output(bytes)..keep(0, _pngSignature.length);
  var offset = _pngSignature.length;
  var keptSnapshotManifest = false;
  while (offset < bytes.length) {
    if (bytes.length - offset < 12) {
      throw const FormatException('Truncated PNG chunk');
    }
    final payloadLength = _readUint32BigEndian(bytes, offset);
    if (payloadLength > bytes.length - offset - 12) {
      throw const FormatException('Invalid PNG chunk length');
    }
    final chunkEnd = offset + payloadLength + 12;
    final type = _readUint32BigEndian(bytes, offset + 4);
    if (type == _pngIccp) {
      throw const FormatException(
        'Animated PNG ICC profile cannot be removed safely',
      );
    }
    if (rejectColorSpace && type == _pngCicp) {
      throw const FormatException(
        'PNG color space (cICP) cannot be removed safely',
      );
    }
    if (type == _pngExif) {
      final orientation = _readExifOrientation(
        bytes,
        offset + 8,
        payloadLength,
      );
      if (orientation != null && orientation >= 2 && orientation <= 8) {
        throw const FormatException(
          'Animated PNG EXIF orientation cannot be removed safely',
        );
      }
    }
    final isAncillary = bytes[offset + 4] & 0x20 != 0;
    final isKeptSnapshotManifest =
        keepSnapshotManifest &&
        !keptSnapshotManifest &&
        type == _pngText &&
        _isSnapshotManifest(bytes, offset + 8, payloadLength);
    if (!isAncillary ||
        _isAllowedPngAncillaryChunk(type) ||
        isKeptSnapshotManifest) {
      output.keep(offset, chunkEnd);
      keptSnapshotManifest |= isKeptSnapshotManifest;
    }

    offset = chunkEnd;
    if (type == _pngIend) {
      return output.result();
    }
  }

  throw const FormatException('PNG is missing IEND');
}

/// The relay's allowlist of PNG ancillary chunks that only affect rendering.
bool _isAllowedPngAncillaryChunk(int type) {
  switch (type) {
    case 0x6348524d: // 'cHRM'
    case 0x67414d41: // 'gAMA'
    case 0x73424954: // 'sBIT'
    case 0x73524742: // 'sRGB'
    case 0x624b4744: // 'bKGD'
    case 0x68495354: // 'hIST'
    case 0x74524e53: // 'tRNS'
    case 0x73504c54: // 'sPLT'
    case 0x6163544c: // 'acTL'
    case 0x6663544c: // 'fcTL'
    case 0x66644154: // 'fdAT'
      return true;
    default:
      return false;
  }
}

bool _isSnapshotManifest(Uint8List bytes, int payloadStart, int length) {
  for (final keyword in _pngSnapshotKeywords) {
    if (length > keyword.length &&
        _matchesAscii(bytes, payloadStart, keyword) &&
        bytes[payloadStart + keyword.length] == 0) {
      return true;
    }
  }
  return false;
}

Uint8List _scrubWebp(Uint8List bytes) {
  if (bytes.length < 12 ||
      !_matchesAscii(bytes, 0, 'RIFF') ||
      !_matchesAscii(bytes, 8, 'WEBP')) {
    throw const FormatException('Invalid WebP signature');
  }

  final declaredLength = _readUint32LittleEndian(bytes, 4);
  final inputEnd = declaredLength + 8;
  if (inputEnd < 12 || inputEnd > bytes.length) {
    throw const FormatException('Invalid WebP container length');
  }

  final output = _Output(bytes)..keep(0, 12);
  var offset = 12;
  while (offset < inputEnd) {
    if (inputEnd - offset < 8) {
      throw const FormatException('Truncated WebP chunk');
    }
    final type = _readUint32BigEndian(bytes, offset);
    final payloadLength = _readUint32LittleEndian(bytes, offset + 4);
    final payloadStart = offset + 8;
    final payloadEnd = payloadStart + payloadLength;
    final chunkEnd = payloadEnd + (payloadLength.isOdd ? 1 : 0);
    if (chunkEnd > inputEnd) {
      throw const FormatException('Invalid WebP chunk length');
    }

    if (type == _webpExif) {
      final orientation = _readExifOrientation(
        bytes,
        payloadStart,
        payloadLength,
      );
      if (orientation != null && orientation >= 2 && orientation <= 8) {
        throw const FormatException(
          'Animated WebP EXIF orientation cannot be removed safely',
        );
      }
    }
    if (type == _webpIccp) {
      throw const FormatException(
        'Animated WebP ICC profile cannot be removed safely',
      );
    }

    if (type == _webpVp8x) {
      if (payloadLength == 0) {
        throw const FormatException('Invalid VP8X chunk');
      }
      output
        ..keep(offset, payloadStart)
        ..writeByte(bytes[payloadStart] & ~_webpMetadataFlags)
        ..keep(payloadStart + 1, chunkEnd);
    } else if (type == _webpAnmf) {
      _scrubAnmf(bytes, output, offset, payloadEnd);
      // A valid frame's payload is always even (a 16-byte header plus padded
      // chunks), so there is no pad byte to keep here.
    } else if (type == _webpVp8 ||
        type == _webpVp8l ||
        type == _webpAlph ||
        type == _webpAnim) {
      output.keep(offset, chunkEnd);
    }
    offset = chunkEnd;
  }

  output.patchUint32LittleEndian(4, output.length - 8);
  return output.result();
}

void _scrubAnmf(Uint8List bytes, _Output output, int chunkStart, int end) {
  const frameHeaderLength = 16;
  final payloadStart = chunkStart + 8;
  if (end - payloadStart < frameHeaderLength) {
    throw const FormatException('Invalid WebP animation frame');
  }

  final chunkOutputStart = output.length;
  output.keep(chunkStart, payloadStart + frameHeaderLength);
  var offset = payloadStart + frameHeaderLength;
  var sawAlpha = false;
  var sawImage = false;

  while (offset < end) {
    if (end - offset < 8) {
      throw const FormatException('Truncated WebP animation frame chunk');
    }
    final chunkLength = _readUint32LittleEndian(bytes, offset + 4);
    final chunkEnd = offset + 8 + chunkLength + (chunkLength.isOdd ? 1 : 0);
    if (chunkEnd > end) {
      throw const FormatException('Invalid WebP animation frame chunk length');
    }
    final type = _readUint32BigEndian(bytes, offset);

    if (type == _webpAlph) {
      if (sawAlpha || sawImage) {
        throw const FormatException('Invalid WebP animation frame layout');
      }
      output.keep(offset, chunkEnd);
      sawAlpha = true;
    } else if (type == _webpVp8) {
      if (sawImage) {
        throw const FormatException('Invalid WebP animation frame layout');
      }
      output.keep(offset, chunkEnd);
      sawImage = true;
    } else if (type == _webpVp8l) {
      if (sawAlpha || sawImage) {
        throw const FormatException('Invalid WebP animation frame layout');
      }
      output.keep(offset, chunkEnd);
      sawImage = true;
    }

    offset = chunkEnd;
  }

  if (!sawImage) {
    throw const FormatException('WebP animation frame is missing image data');
  }
  output.patchUint32LittleEndian(
    chunkOutputStart + 4,
    output.length - chunkOutputStart - 8,
  );
}

int? _readExifOrientation(
  Uint8List bytes,
  int payloadStart,
  int payloadLength,
) {
  final payloadEnd = payloadStart + payloadLength;
  var tiffStart = payloadStart;
  if (payloadLength >= 6 &&
      _matchesAscii(bytes, payloadStart, 'Exif') &&
      bytes[payloadStart + 4] == 0 &&
      bytes[payloadStart + 5] == 0) {
    tiffStart += 6;
  }
  if (payloadEnd - tiffStart < 8) return null;

  final bool littleEndian;
  if (bytes[tiffStart] == 0x49 && bytes[tiffStart + 1] == 0x49) {
    littleEndian = true;
  } else if (bytes[tiffStart] == 0x4d && bytes[tiffStart + 1] == 0x4d) {
    littleEndian = false;
  } else {
    return null;
  }

  if (_exifUint16(bytes, tiffStart + 2, littleEndian) != 42) return null;
  final ifdStart = tiffStart + _exifUint32(bytes, tiffStart + 4, littleEndian);
  if (ifdStart < tiffStart || ifdStart + 2 > payloadEnd) return null;
  final entryCount = _exifUint16(bytes, ifdStart, littleEndian);

  final entriesStart = ifdStart + 2;
  for (var index = 0; index < entryCount; index += 1) {
    final entryStart = entriesStart + index * 12;
    if (entryStart + 12 > payloadEnd) return null;
    if (_exifUint16(bytes, entryStart, littleEndian) == 0x0112 &&
        _exifUint16(bytes, entryStart + 2, littleEndian) == 3 &&
        _exifUint32(bytes, entryStart + 4, littleEndian) == 1) {
      return _exifUint16(bytes, entryStart + 8, littleEndian);
    }
  }
  return null;
}

int _exifUint16(Uint8List bytes, int offset, bool littleEndian) {
  return littleEndian
      ? bytes[offset] | bytes[offset + 1] << 8
      : bytes[offset] << 8 | bytes[offset + 1];
}

int _exifUint32(Uint8List bytes, int offset, bool littleEndian) {
  return littleEndian
      ? _readUint32LittleEndian(bytes, offset)
      : _readUint32BigEndian(bytes, offset);
}

Uint8List _scrubGif(Uint8List bytes) {
  if (bytes.length < 13 ||
      (!_matchesAscii(bytes, 0, 'GIF87a') &&
          !_matchesAscii(bytes, 0, 'GIF89a'))) {
    throw const FormatException('Invalid GIF signature');
  }

  var offset = 13;
  final packed = bytes[10];
  if (packed & 0x80 != 0) {
    final tableLength = 3 << ((packed & 0x07) + 1);
    offset += tableLength;
    if (offset > bytes.length) {
      throw const FormatException('Truncated GIF color table');
    }
  }

  final output = _Output(bytes)..keep(0, offset);
  // Graphic controls written since this point still wait for their image.
  // Only they and loop extensions are written between images.
  var pendingFrom = output.length;
  var hasPendingGraphicControl = false;

  while (offset < bytes.length) {
    switch (bytes[offset]) {
      case 0x2c:
        final start = offset;
        if (bytes.length - offset < 10) {
          throw const FormatException('Truncated GIF image descriptor');
        }
        final imagePacked = bytes[offset + 9];
        offset += 10;
        if (imagePacked & 0x80 != 0) {
          offset += 3 << ((imagePacked & 0x07) + 1);
          if (offset > bytes.length) {
            throw const FormatException('Truncated GIF local color table');
          }
        }
        if (offset >= bytes.length) {
          throw const FormatException('Missing GIF LZW code size');
        }
        offset = _gifSubBlocksEnd(bytes, offset + 1);
        output.keep(start, offset);
        pendingFrom = output.length;
        hasPendingGraphicControl = false;
      case 0x21:
        final start = offset;
        if (bytes.length - offset < 2) {
          throw const FormatException('Truncated GIF extension');
        }
        final label = bytes[offset + 1];
        offset += 2;
        switch (label) {
          case 0xf9:
            if (bytes.length - offset < 6 ||
                bytes[offset] != 4 ||
                bytes[offset + 5] != 0) {
              throw const FormatException('Invalid GIF graphic control');
            }
            offset += 6;
            output.keep(start, offset);
            hasPendingGraphicControl = true;
          case 0xff:
            if (bytes.length - offset < 12 || bytes[offset] != 11) {
              throw const FormatException('Invalid GIF application extension');
            }
            final isLoopExtension =
                _matchesAscii(bytes, offset + 1, 'NETSCAPE2.0') ||
                _matchesAscii(bytes, offset + 1, 'ANIMEXTS1.0');
            final dataStart = offset + 12;
            offset = _gifSubBlocksEnd(bytes, dataStart);
            if (isLoopExtension) {
              if (bytes.length - dataStart < 5 ||
                  bytes[dataStart] != 3 ||
                  bytes[dataStart + 1] != 1) {
                throw const FormatException('Invalid GIF loop extension');
              }
              output
                ..keep(start, dataStart + 4)
                ..writeByte(0);
            }
          case 0x01:
            offset = _gifSubBlocksEnd(bytes, offset);
            if (hasPendingGraphicControl) {
              output.dropGifGraphicControlsSince(pendingFrom);
            }
            pendingFrom = output.length;
            hasPendingGraphicControl = false;
          default:
            offset = _gifSubBlocksEnd(bytes, offset);
        }
      case 0x3b:
        output.keep(offset, offset + 1);
        return output.result();
      default:
        throw const FormatException('Invalid GIF block');
    }
  }

  throw const FormatException('GIF is missing trailer');
}

int _gifSubBlocksEnd(Uint8List bytes, int offset) {
  while (offset < bytes.length) {
    final blockLength = bytes[offset];
    offset += 1;
    if (blockLength == 0) return offset;
    offset += blockLength;
    if (offset > bytes.length) {
      throw const FormatException('Truncated GIF data block');
    }
  }
  throw const FormatException('GIF data blocks are missing a terminator');
}

bool _startsWith(Uint8List bytes, List<int> prefix) {
  if (bytes.length < prefix.length) return false;
  for (var index = 0; index < prefix.length; index += 1) {
    if (bytes[index] != prefix[index]) return false;
  }
  return true;
}

bool _matchesAscii(Uint8List bytes, int offset, String value) {
  if (bytes.length - offset < value.length) return false;
  for (var index = 0; index < value.length; index += 1) {
    if (bytes[offset + index] != value.codeUnitAt(index)) return false;
  }
  return true;
}

int _readUint32BigEndian(Uint8List bytes, int offset) {
  return bytes[offset] << 24 |
      bytes[offset + 1] << 16 |
      bytes[offset + 2] << 8 |
      bytes[offset + 3];
}

int _readUint32LittleEndian(Uint8List bytes, int offset) {
  return bytes[offset] |
      bytes[offset + 1] << 8 |
      bytes[offset + 2] << 16 |
      bytes[offset + 3] << 24;
}
