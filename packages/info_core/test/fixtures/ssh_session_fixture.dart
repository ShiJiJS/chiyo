import 'dart:convert';

List<int> knownHostBytes() {
  final key = base64Encode([
    0,
    0,
    0,
    11,
    ...ascii.encode('ssh-ed25519'),
    0,
    0,
    0,
    32,
    ...List.generate(32, (i) => i + 1),
  ]);
  return utf8.encode('[test.beichen.example]:2222 ssh-ed25519 $key\n');
}
