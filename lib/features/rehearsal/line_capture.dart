/// How an attempt to start recording a line ended.
enum CaptureStart {
  /// Recording.
  started,

  /// The recorder would not start. The actor must be told.
  failed,

  /// The line was left while the recorder was starting; nothing is recording.
  abandoned,
}

/// The one recording a rehearsal can have running: the actor's current line.
///
/// The recorder refuses to start while a recording is active, so a recording
/// that outlives its line blocks every line after it. That happened: Restart
/// Scene, Back and Pause left the line without ending its recording, and the
/// next line reported "Couldn't record your line — check microphone access"
/// (field, builds 170 and 171, 2026-10-10: ALREADY_RECORDING one line after a
/// restart). Each exit had to remember to stop it; two did. Here the
/// recording is ended by whatever leaves the line, in one place, and a start
/// that is refused clears a leftover recording and tries once more.
class LineCapture {
  LineCapture({
    required Future<Map<String, dynamic>?> Function() stop,
    void Function(String message)? log,
  }) : _stop = stop,
       _log = log;

  final Future<Map<String, dynamic>?> Function() _stop;
  final void Function(String message)? _log;

  bool _active = false;
  int _begun = 0;

  /// Whether a recording this object started is running.
  bool get isActive => _active;

  /// Start recording with [start]. [stillWanted] is asked once the recorder
  /// has answered: the actor may have left the line in the meantime, and a
  /// recording nobody is waiting for must not be left running.
  Future<CaptureStart> begin(
    Future<bool> Function() start, {
    required bool Function() stillWanted,
  }) async {
    final attempt = ++_begun;
    var ok = await start();
    if (!ok && attempt == _begun && stillWanted()) {
      _log?.call(
        'Capture: recorder refused to start — ending any recording left '
        'running and trying once more',
      );
      await _stop();
      if (attempt == _begun && stillWanted()) ok = await start();
    }
    if (attempt != _begun) {
      // A later line has started its own; whatever is recording is its.
      return CaptureStart.abandoned;
    }
    if (!stillWanted()) {
      if (ok) {
        _log?.call('Capture: line left while the recorder started — ended');
        await _stop();
      }
      return CaptureStart.abandoned;
    }
    _active = ok;
    return ok ? CaptureStart.started : CaptureStart.failed;
  }

  /// End the recording and return what the recorder reports for it, or null
  /// when nothing was recording.
  Future<Map<String, dynamic>?> end() {
    if (!_active) return Future.value();
    _active = false;
    return _stop();
  }

  /// The line was left: end its recording without waiting for the file.
  void abandon() {
    if (!_active) return;
    _active = false;
    _log?.call('Capture: ended with its line');
    _stop();
  }
}
