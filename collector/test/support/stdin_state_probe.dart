import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'fixture_vm_service.dart';
import 'stdin_state_extension.dart';

Future<void> main(List<String> args) async {
  registerStdinStateExtension();
  await startFixtureVmService();
  // Intentionally retain one known test port after main returns. The parent
  // owns this synthetic child and kills/reaps it in teardown.
  RawReceivePort((_) {}, 'quotabot diagnostic held port');
  final received = Completer<void>();
  final subscription = stdin.listen((_) {
    if (!received.isCompleted) received.complete();
  });
  stderr.writeln('fixture VM pid: $pid');
  stderr.writeln('fixture stdin probe ready');
  await received.future;
  if (!args.contains('--active')) {
    await subscription.cancel();
    // Windows completes native destruction after stream cancellation.
    // Only mark the closed control ready once the state is observable.
    final wait = Stopwatch()..start();
    while (true) {
      final state = snapshotStdinState();
      if (state['isClosed'] == true && state['event_port_present'] == false) {
        break;
      }
      if (wait.elapsed >= const Duration(seconds: 5)) {
        throw StateError('Fixture stdin did not finish closing');
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }
  stderr.writeln('fixture stdin probe main returned');
}
