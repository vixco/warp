const test = require('node:test');
const assert = require('node:assert/strict');

const {
  buildMagicPacket,
  normalizeMac,
  normalizeMacList,
  parseHardwarePortMacs,
  parseLinkKinds,
  keepsCableAddress,
} = require('../dist/electron/discovery.js');

test('normalizes and deduplicates wake MAC addresses', () => {
  assert.equal(normalizeMac('AA-BB-CC-DD-EE-FF'), 'aa:bb:cc:dd:ee:ff');
  assert.equal(normalizeMac('invalid'), null);
  assert.deepEqual(
    normalizeMacList(['AA-BB-CC-DD-EE-FF', 'aa:bb:cc:dd:ee:ff', '11:22:33:44:55:66']),
    ['aa:bb:cc:dd:ee:ff', '11:22:33:44:55:66'],
  );
});

test('builds a standards-compliant 102-byte magic packet', () => {
  const packet = buildMagicPacket('01:23:45:67:89:ab');
  assert.ok(packet);
  assert.equal(packet.length, 102);
  assert.deepEqual([...packet.subarray(0, 6)], [255, 255, 255, 255, 255, 255]);
  for (let offset = 6; offset < packet.length; offset += 6) {
    assert.deepEqual([...packet.subarray(offset, offset + 6)], [1, 35, 69, 103, 137, 171]);
  }
});

test('extracts hardware MACs from macOS networksetup output', () => {
  const output = `
Hardware Port: Wi-Fi
Device: en0
Ethernet Address: a0:9a:8e:32:38:4a

Hardware Port: Ethernet
Device: en3
Ethernet Address: 10:20:30:40:50:60
`;
  assert.deepEqual(parseHardwarePortMacs(output), [
    'a0:9a:8e:32:38:4a',
    '10:20:30:40:50:60',
  ]);
});

test('tells cable links from Wi-Fi in macOS networksetup output', () => {
  const kinds = parseLinkKinds([
    'Hardware Port: USB 10/100/1000 LAN', 'Device: en7', 'Ethernet Address: 00:e0:4c:68:00:01', '',
    'Hardware Port: Thunderbolt Bridge', 'Device: bridge0', 'Ethernet Address: 36:dc:9a:66:99:00', '',
    'Hardware Port: Wi-Fi', 'Device: en0', 'Ethernet Address: a0:9a:8e:32:38:4a', '',
    'Hardware Port: iPhone USB', 'Device: en5', 'Ethernet Address: 00:00:00:00:00:00', '',
  ].join('\n'));
  assert.equal(kinds.get('en7'), 'wired');
  assert.equal(kinds.get('bridge0'), 'wired');
  assert.equal(kinds.get('en0'), 'wifi');
  assert.equal(kinds.get('en5'), undefined);
});

test('a host on both a cable and Wi-Fi keeps its cable address', () => {
  const cable = { ip: '169.254.10.2', wired: true };
  const wifi = { ip: '192.168.1.91', wired: false };
  // Wi-Fi announcement while the cable was heard a moment ago: stay on the cable.
  assert.equal(keepsCableAddress(cable, 10_000, wifi, 11_000), true);
  // The cable has been silent (pulled out): Wi-Fi takes over.
  assert.equal(keepsCableAddress(cable, 10_000, wifi, 17_000), false);
  // Wi-Fi first, then the cable shows up: switch to the cable.
  assert.equal(keepsCableAddress(wifi, 0, cable, 11_000), false);
  // A host never seen before.
  assert.equal(keepsCableAddress(undefined, 0, wifi, 11_000), false);
  // An older host that says nothing about its links behaves as before.
  assert.equal(keepsCableAddress({ ip: '192.168.1.5' }, 0, { ip: '192.168.1.6' }, 11_000), false);
});
