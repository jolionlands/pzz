// Read-only scoped call-site and fixture inventory for CORE-06 increment 1.
import { readFileSync } from 'node:fs';
const file = process.argv[2];
if (file) {
    if (!file.startsWith('src/') || file.includes('..')) throw new Error('src/ path required');
    const pattern = new RegExp(process.argv[3]);
    const lines = readFileSync(file, 'utf8').split('\n');
    for (const [i, line] of lines.entries()) if (pattern.test(line)) console.log(`${i + 1}: ${line}`);
} else {
    const fixture = JSON.parse(readFileSync('src/core/providers/core06_turn_reference.json', 'utf8'));
    const cases = fixture.cases.filter(c => c.group.startsWith('R-'));
    console.log(JSON.stringify({cases: cases.length, requests: cases.reduce((n, c) => n + c.requests.length, 0), estimates: cases.filter(c => c.group === 'R-EST').reduce((n, c) => n + c.requests.length, 0)}));
}
