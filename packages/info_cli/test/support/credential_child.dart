import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  stdout.writeln(
    jsonEncode({
      'tokenMatches': Platform.environment['GH_TOKEN'] == 'synthetic-token',
      'argsMatch': args.join('|') == 'api|user|--method|GET',
      'privateConfig':
          Platform.environment['HOME'] != null &&
          Platform.environment['HOME'] ==
              Platform.environment['XDG_CONFIG_HOME'] &&
          Platform.environment['HOME'] == Platform.environment['USERPROFILE'],
      'sessionAbsent': Platform.environment.keys.every(
        (k) =>
            !k.contains('INFO_') &&
            !k.contains('CODEX') &&
            !k.contains('GITHUB_TOKEN'),
      ),
    }),
  );
}
