#!/usr/bin/env node
import { execFileSync } from 'node:child_process';
import { lstatSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const args = process.argv.slice(2);
if (args.length > 1 || args[0]?.startsWith('-')) {
  console.log('Usage: coronagraph-install-gui [destination-directory]');
  process.exit(args.length === 1 && args[0] === '--help' ? 0 : 1);
}

const directory = resolve(args[0] ?? join(homedir(), 'Applications'));
const destination = join(directory, 'Coronagraph.app');
const archive = fileURLToPath(new URL('../bin/Coronagraph.zip', import.meta.url));
const { version } = JSON.parse(readFileSync(new URL('../package.json', import.meta.url)));

function install() {
  const locations = args.length ? [destination] : [destination, '/Applications/Coronagraph.app'];
  for (const path of locations) {
    if (lstatSync(path, { throwIfNoEntry: false })) {
      throw new Error(`Found ${path}. Quit the app and move the existing copy to a backup location first.`);
    }
  }
  mkdirSync(directory, { recursive: true });
  const staging = mkdtempSync(join(directory, '.coronagraph-'));
  try {
    const app = join(staging, 'Coronagraph.app');
    execFileSync('/usr/bin/ditto', ['-x', '-k', archive, staging]);
    execFileSync('/usr/bin/codesign', ['--verify', '--deep', '--strict', '-R=identifier "com.yoonshi.PulseAtlas"', app]);
    const installed = execFileSync('/usr/bin/plutil', [
      '-extract', 'CFBundleShortVersionString', 'raw', join(app, 'Contents/Info.plist')
    ], { encoding: 'utf8' }).trim();
    if (installed !== version) throw new Error('The app version does not match the npm package.');
    renameSync(app, destination);
    console.log(`Installed Coronagraph ${version} at ${destination}`);
  } finally {
    rmSync(staging, { recursive: true, force: true });
  }
}

try {
  install();
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
