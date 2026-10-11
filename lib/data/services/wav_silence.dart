import 'dart:io';
import 'dart:typed_data';

/// Adds or removes silence at the ends of a PCM WAV file.
///
/// Why this exists: on Android the first line of a rehearsal lost its opening
/// syllable. The audio output is asleep when playback starts — audio focus is
/// requested and the route opened microseconds before the first samples — and
/// the hardware swallows the start. Every later line is fine because the
/// output is already awake.
///
/// Rather than depend on how the player and platform negotiate that, the
/// first line after an idle period is played with a short run of silence in
/// front. Whatever the platform eats, it eats silence.
class WavSilence {
  WavSilence._();

  /// Parse enough of [bytes] to find the PCM format and the data chunk.
  /// Returns null when this isn't a WAV we understand — callers then use the
  /// original file rather than risk mangling audio.
  static _WavInfo? _parse(Uint8List bytes) {
    if (bytes.length < 44) return null;
    final data = ByteData.sublistView(bytes);
    if (String.fromCharCodes(bytes.sublist(0, 4)) != 'RIFF') return null;
    if (String.fromCharCodes(bytes.sublist(8, 12)) != 'WAVE') return null;

    var offset = 12;
    int? byteRate;
    int? dataStart;
    int? dataLength;
    while (offset + 8 <= bytes.length) {
      final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
      final size = data.getUint32(offset + 4, Endian.little);
      final body = offset + 8;
      if (id == 'fmt ' && body + 16 <= bytes.length) {
        final format = data.getUint16(body, Endian.little);
        // 1 = PCM. Anything else (float, compressed) isn't safe to pad with
        // zero bytes.
        if (format != 1) return null;
        byteRate = data.getUint32(body + 8, Endian.little);
      } else if (id == 'data') {
        dataStart = body;
        dataLength = size;
        break;
      }
      // Chunks are word-aligned: an odd size is followed by a pad byte.
      offset = body + size + (size.isOdd ? 1 : 0);
    }
    if (byteRate == null || byteRate == 0 || dataStart == null) return null;
    // Trust the file's length over the header's size field: a truncated file
    // with an optimistic header would otherwise produce a bogus copy.
    final available = bytes.length - dataStart;
    final length = (dataLength == null || dataLength > available)
        ? available
        : dataLength;
    return _WavInfo(
      byteRate: byteRate,
      dataStart: dataStart,
      dataLength: length,
    );
  }

  /// Write [source] to [destination] with [silence] of leading quiet.
  ///
  /// Returns the path written, or [source] unchanged when the file isn't a
  /// PCM WAV or anything goes wrong — a mispadded file would be worse than
  /// the clipped syllable this works around.
  static Future<String> prepend(
    String source,
    String destination, {
    Duration silence = const Duration(milliseconds: 350),
  }) async {
    try {
      final bytes = await File(source).readAsBytes();
      final info = _parse(bytes);
      if (info == null) return source;

      // Whole frames only — a partial frame would shift every sample after it
      // and turn the audio to noise.
      final frameSize = _frameSize(bytes, info);
      var padBytes = (info.byteRate * silence.inMilliseconds / 1000).round();
      padBytes -= padBytes % frameSize;
      if (padBytes <= 0) return source;

      final header = bytes.sublist(0, info.dataStart);
      final audio = bytes.sublist(
        info.dataStart,
        info.dataStart + info.dataLength,
      );
      final out = BytesBuilder()
        ..add(header)
        ..add(Uint8List(padBytes)) // PCM silence is zeroes
        ..add(audio);
      final result = out.toBytes();

      // Fix the two length fields the sizes changed under.
      final view = ByteData.sublistView(result);
      view.setUint32(4, result.length - 8, Endian.little); // RIFF size
      view.setUint32(
        info.dataStart - 4,
        info.dataLength + padBytes,
        Endian.little,
      ); // data chunk size

      await File(destination).writeAsBytes(result, flush: true);
      return destination;
    } catch (_) {
      return source;
    }
  }

  /// Write [source] to [destination] with the quiet before the voice cut to
  /// at most [lead] and the quiet after it to at most [trail]. A null side
  /// is left as it is.
  ///
  /// Why this exists: a long line is spoken as several clips, and every clip
  /// comes with ~0.3 s of quiet in front and ~0.7 s behind. Played back to
  /// back that is a pause of a second or more at every join, where the same
  /// voice pauses ~0.4 s at a semicolon and ~0.65 s at a full stop inside
  /// one clip (measured on clips generated on a phone, 2026-10-10).
  ///
  /// Returns the path written, or [source] unchanged when the file isn't
  /// 16-bit PCM, holds no voice at all, needs no trimming, or anything goes
  /// wrong.
  static Future<String> trimQuiet(
    String source,
    String destination, {
    Duration? lead,
    Duration? trail,
  }) async {
    try {
      final bytes = await File(source).readAsBytes();
      final info = _parse(bytes);
      if (info == null) return source;
      final frameSize = _frameSize(bytes, info);
      final channels = _channels(bytes);
      if (channels == 0 || frameSize != channels * 2) return source;

      final frames = info.dataLength ~/ frameSize;
      final frameRate = info.byteRate ~/ frameSize;
      final window = frameRate ~/ 100; // 10 ms
      if (window == 0 || frames < window) return source;

      // Loudness of each 10 ms window.
      final samples = ByteData.sublistView(
        bytes,
        info.dataStart,
        info.dataStart + frames * frameSize,
      );
      final windows = frames ~/ window;
      final level = Float64List(windows);
      var loudest = 0.0;
      for (var w = 0; w < windows; w++) {
        var sum = 0.0;
        final from = w * window * channels;
        final count = window * channels;
        for (var i = 0; i < count; i++) {
          final v = samples.getInt16((from + i) * 2, Endian.little) / 32768.0;
          sum += v * v;
        }
        level[w] = sum / count;
        if (level[w] > loudest) loudest = level[w];
      }
      // Quiet = under 5% of the clip's loudest window, and never under
      // -40 dBFS (squared here, as the levels are).
      final quiet = loudest * 0.0025 > 0.0001 ? loudest * 0.0025 : 0.0001;
      var first = 0;
      while (first < windows && level[first] < quiet) {
        first++;
      }
      if (first == windows) return source; // no voice in it
      var last = windows - 1;
      while (level[last] < quiet) {
        last--;
      }

      var keepFrom = 0;
      if (lead != null) {
        final allowed = frameRate * lead.inMilliseconds ~/ 1000;
        final start = first * window - allowed;
        if (start > 0) keepFrom = start;
      }
      var keepTo = frames;
      if (trail != null) {
        final allowed = frameRate * trail.inMilliseconds ~/ 1000;
        final end = (last + 1) * window + allowed;
        if (end < frames) keepTo = end;
      }
      if (keepFrom == 0 && keepTo == frames) return source;

      final kept = (keepTo - keepFrom) * frameSize;
      final out = BytesBuilder()
        ..add(bytes.sublist(0, info.dataStart))
        ..add(
          bytes.sublist(
            info.dataStart + keepFrom * frameSize,
            info.dataStart + keepTo * frameSize,
          ),
        );
      final result = out.toBytes();
      final view = ByteData.sublistView(result);
      view.setUint32(4, result.length - 8, Endian.little); // RIFF size
      view.setUint32(info.dataStart - 4, kept, Endian.little); // data size

      await File(destination).writeAsBytes(result, flush: true);
      return destination;
    } catch (_) {
      return source;
    }
  }

  /// How long the voice should stop where one clip of a line hands over to
  /// the next, judged by how the first clip's text ends: the pauses the
  /// voice itself makes inside a clip.
  static Duration pauseAfter(String chunkText) {
    final text = chunkText.trimRight();
    if (text.isEmpty) return const Duration(milliseconds: 120);
    final end = text[text.length - 1];
    if ('.!?'.contains(end)) return const Duration(milliseconds: 650);
    if (',;:—–-'.contains(end)) return const Duration(milliseconds: 380);
    return const Duration(milliseconds: 120); // cut between two words
  }

  /// Quiet left in front of a clip that continues a line.
  static const joinLead = Duration(milliseconds: 60);

  static int _channels(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    var offset = 12;
    while (offset + 8 <= bytes.length) {
      final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
      final size = data.getUint32(offset + 4, Endian.little);
      if (id == 'fmt ') return data.getUint16(offset + 10, Endian.little);
      offset = offset + 8 + size + (size.isOdd ? 1 : 0);
    }
    return 0;
  }

  /// Bytes per sample frame (channels x bits/8), read back out of the header.
  static int _frameSize(Uint8List bytes, _WavInfo info) {
    final data = ByteData.sublistView(bytes);
    var offset = 12;
    while (offset + 8 <= bytes.length) {
      final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
      final size = data.getUint32(offset + 4, Endian.little);
      if (id == 'fmt ') {
        final channels = data.getUint16(offset + 10, Endian.little);
        final bits = data.getUint16(offset + 22, Endian.little);
        final frame = channels * (bits ~/ 8);
        return frame > 0 ? frame : 2;
      }
      offset = offset + 8 + size + (size.isOdd ? 1 : 0);
    }
    return 2; // 16-bit mono, which is what Kokoro emits
  }
}

class _WavInfo {
  const _WavInfo({
    required this.byteRate,
    required this.dataStart,
    required this.dataLength,
  });

  final int byteRate;
  final int dataStart;
  final int dataLength;
}
