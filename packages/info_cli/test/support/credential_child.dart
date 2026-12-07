import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  stdout.writeln(
    jsonEncode({
      'tokenMatches': Platform.environment['GH_TOKEN'] == 'synthetic-token',
      'argsMatch': args.join('|') == 'api|user|--method|GET',
      'hasPath': Platform.environment.entries.any(
        (e) => e.key.toLowerCase() == 'path' && e.value.isNotEmpty,
      ),
      'sessionAbsent': Platform.environment.keys.every((k) {
        final lower = k.toLowerCase();
        return !lower.startsWith('chiyo_') &&
            !lower.startsWith('info_') &&
            !lower.startsWith('agent_info_');
      }),
    }),
  );
}
