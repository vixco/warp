const test = require('node:test');
const assert = require('node:assert/strict');

const { snapPixels } = require('../dist/electron/client.js');

test('snaps scaled Windows monitor sizes back to their real pixel size', () => {
  const widths = [1920, 2560];
  const heights = [1080, 1440];
  // Measured at 110% scaling: 2560x1440 and two 1920x1080 monitors.
  assert.equal(snapPixels(2561, widths), 2560);
  assert.equal(snapPixels(1922, widths), 1920);
  assert.equal(snapPixels(1441, heights), 1440);
  assert.equal(snapPixels(1082, heights), 1080);
  // Nothing standard nearby: an even number.
  assert.equal(snapPixels(1999, widths), 2000);
});
