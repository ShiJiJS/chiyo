import 'dart:io';

Future<void> main() async {
  // Only terminate the worker that just created this synthetic test process.
  if (Platform.environment['GH_TOKEN'] != 'synthetic-token') exit(71);
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  Future<void> waitFor(String name) async {
    while (!await File(name).exists()) {
      if (DateTime.now().isAfter(deadline)) exit(70);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  await File('target-ready').writeAsString('ready');
  await waitFor('kill-worker');
  final workerPid = int.tryParse((await File('kill-worker').readAsString()).trim());
  if (workerPid == null || workerPid <= 0 || workerPid == pid) {
    exit(72);
  }
  if (!Process.killPid(workerPid)) exit(73);
  await File('worker-killed').writeAsString('killed');
  await waitFor('release');
  exit(7);
}
