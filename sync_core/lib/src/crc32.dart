/// CRC-32, a short number that changes when the data changes by accident.
/// It finds damage. It doesn't stop somebody who edits the data on purpose.
int crc32(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final byte in bytes) {
    crc = _table[(crc ^ byte) & 0xFF] ^ (crc >> 8);
  }
  return crc ^ 0xFFFFFFFF;
}

final List<int> _table = List.generate(256, (n) {
  var c = n;
  for (var bit = 0; bit < 8; bit++) {
    c = c.isOdd ? 0xEDB88320 ^ (c >> 1) : c >> 1;
  }
  return c;
});
