// kokoro_onnx_service.dart relies on ReceivePort.listen(onDone:) to notice
// that the synthesis isolate died. It never fires. `dart run` this file.
import 'dart:async';
import 'dart:isolate';

void crash(SendPort p) {
  p.send('hello');
  throw StateError('isolate died');
}

Future<void> main() async {
  var onDone = false, onExit = false;
  final port = ReceivePort(), exit = ReceivePort();
  port.listen((_) {}, onDone: () => onDone = true);
  exit.listen((_) => onExit = true);
  await Isolate.spawn(crash, port.sendPort, onExit: exit.sendPort);
  await Future<void>.delayed(const Duration(seconds: 2));
  print('2 s after the isolate died: onDone=$onDone  onExit=$onExit');
  port.close(); exit.close();
}
