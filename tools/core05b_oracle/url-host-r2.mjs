// Pure Node25.9.0 fileURLToPath host/encoded-drive probes; no filesystem access.
import { fileURLToPath } from 'node:url';
const cases = [
  'file://[::1]/share/a', 'file://[0:0:0:0:0:0:0:1]/share/a',
  'file://127.1/share/a', 'file://0x7f000001/share/a',
  'file://xn--bcher-kva/share/a', 'file://BÜCHER/share/a',
  'file:///C%7C/a', 'file:///C%3A/a',
];
for (const input of cases) {
  try { console.log(JSON.stringify({ input, result: fileURLToPath(input, { windows: true }) })); }
  catch (error) { console.log(JSON.stringify({ input, error: error.code })); }
}
