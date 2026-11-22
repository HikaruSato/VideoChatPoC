import { execFileSync } from 'node:child_process';
import { cp, mkdir, rm } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';

const source = new URL('../../signaling/', import.meta.url);
const staged = new URL('../.build/signaling/', import.meta.url);
await rm(staged, { recursive: true, force: true });
await mkdir(staged, { recursive: true });
for (const entry of ['package.json', 'package-lock.json', 'dist', 'public']) {
  await cp(new URL(entry, source), new URL(entry, staged), { recursive: true });
}
execFileSync('npm', ['ci', '--omit=dev', '--ignore-scripts', '--no-fund', '--no-audit'], {
  cwd: fileURLToPath(staged),
  stdio: 'inherit',
});
