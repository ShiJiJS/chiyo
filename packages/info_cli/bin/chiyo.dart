import 'dart:convert';
import 'dart:io';
import 'package:info_cli/chiyo_cli.dart';
import 'package:info_cli/cli_registration.dart';
import 'package:info_cli/desktop_control.dart';

Future<void> main(List<String> args) async {
  stdout.encoding = utf8;
  stderr.encoding = utf8;
  if (args.isNotEmpty && args.first == 'app') {
    final control = await desktopControlCommand(args);
    stdout.writeln(jsonEncode(control.output));
    exitCode = control.exitCode;
    return;
  }
  if (args.isNotEmpty && args.first == 'runtime') {
    final registered = await chiyoRuntimeCommand(args);
    stdout.writeln(jsonEncode(registered.output));
    exitCode = registered.exitCode;
    return;
  }
  final result = await ChiyoCli().run(args);
  stdout.writeln(result.render());
  exitCode = result.exitCode;
}
