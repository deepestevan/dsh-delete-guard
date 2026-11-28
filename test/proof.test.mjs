/**
 * The Recycle Bin proof: a new `$I` record **and** its `$R` item.
 *
 * `SHFileOperationW` with `FOF_ALLOWUNDO` preserves undo information *"if possible"*: when the
 * volume has no store for the item it silently erases instead and still returns 0. "The path
 * is gone" is exactly what a permanent delete looks like, so the bridge looks for the record.
 *
 * Two things the end-to-end tests cannot exercise are tested here, against a hand-written fake
 * bin: a record that was **already there** before the call (which proves nothing about it), and
 * a record whose `$R` item is missing or the wrong kind (which means there is nothing to
 * restore). Both must be reported as failures. `test/proof-harness.ps1` dot-sources the real
 * bridge script, so the functions under test are the shipped ones.
 *
 * Windows-only: the whole bridge is SHFileOperationW.
 */

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises';
import { spawn } from 'node:child_process';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const WINDOWS = process.platform === 'win32';

const { resolvePowershell } = await import('../lib/recycle.js');

/**
 * One `$I` record, in the format the bridge reads.
 *
 * 8 bytes header, 8 bytes size, 8 bytes FILETIME, 4 bytes path length in characters, then the
 * path as UTF-16LE. Version 2 records look like this; only the length + path block is read.
 *
 * @param target - the original path to store in the record.
 * @returns the record's bytes.
 */
function recordBytes(target) {
  const header = Buffer.alloc(28);
  header.writeBigUInt64LE(2n, 0); // version
  header.writeBigUInt64LE(0n, 8); // size
  header.writeBigUInt64LE(0n, 16); // deletion time
  header.writeInt32LE(target.length, 24);
  return Buffer.concat([header, Buffer.from(target, 'utf16le')]);
}

/** The bin folder of a fake volume, one SID folder deep. */
function fakeBin(root) {
  return join(root, '$Recycle.Bin', 'S-1-5-21-0000000000-0000000000-0000000000-1000');
}

/**
 * Write one `$I`/`$R` pair into a fake bin.
 *
 * @param root - the fake volume root.
 * @param id - the 6-character name suffix the pair shares.
 * @param target - the original path stored in the `$I` record.
 * @param kind - `'file'`, `'dir'` or `'none'` (record only, no item).
 * @returns the `$I` path.
 */
async function writePair(root, id, target, kind) {
  const bin = fakeBin(root);
  await mkdir(bin, { recursive: true });
  const record = join(bin, `$I${id}`);
  await writeFile(record, recordBytes(target));
  if (kind === 'file') await writeFile(join(bin, `$R${id}`), 'content', 'utf8');
  if (kind === 'dir') await mkdir(join(bin, `$R${id}`), { recursive: true });
  return record;
}

/**
 * Write the descriptor to disk and run the harness.
 *
 * The descriptor is a file rather than argv because a path list in argv would be split and
 * requoted by the shell on its way in; the bridge also consumes all of stdin, so the request it
 * needs has to be the only thing there.
 *
 * @param dir - where to put the descriptor.
 * @param scenarios - the scenarios.
 * @returns the harness results.
 */
async function prove(dir, scenarios) {
  const file = join(dir, `descriptor-${Math.random().toString(36).slice(2)}.json`);
  await writeFile(file, JSON.stringify({ scenarios }), 'utf8');
  const child = spawn(
    resolvePowershell(),
    ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
      join(HERE, 'proof-harness.ps1'), file],
    { stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true },
  );
  let out = '';
  let err = '';
  child.stdout.setEncoding('utf8');
  child.stderr.setEncoding('utf8');
  child.stdout.on('data', (chunk) => { out += chunk; });
  child.stderr.on('data', (chunk) => { err += chunk; });
  // The bridge reads one request from stdin when it is dot-sourced, and an empty stdin makes
  // it `exit` — which would end the harness before the scenarios run.
  child.stdin.end('{"op":"_probe"}', 'utf8');
  const code = await new Promise((resolve, reject) => {
    child.on('error', reject);
    child.on('close', resolve);
  });
  // The bridge answered the probe before the scenarios ran, and it writes without a trailing
  // newline, so the marker is searched for rather than matched at the start of a line.
  const at = out.indexOf('RESULT ');
  if (at < 0) {
    throw new Error(`harness produced no RESULT line (exit ${code}). stdout: ${out} stderr: ${err}`);
  }
  return JSON.parse(out.slice(at + 'RESULT '.length).trim());
}

test('a new record with its $R item proves the recycle', { skip: !WINDOWS }, async () => {
  const dir = await mkdtemp(join(tmpdir(), 'dsh-proof-'));
  const root = join(dir, 'vol');
  const target = 'C:\\ws\\a.txt';
  await writePair(root, 'found1', target, 'file');

  const [result] = await prove(dir, [
    { name: 'found', root, target, wantDirectory: false, before: [] },
  ]);

  assert.equal(result.status, 'found');
  assert.match(result.record, /\$Ifound1$/);
});

test('a record that already existed proves nothing', { skip: !WINDOWS }, async () => {
  const dir = await mkdtemp(join(tmpdir(), 'dsh-proof-'));
  const root = join(dir, 'vol');
  const target = 'C:\\ws\\b.txt';
  const record = await writePair(root, 'old001', target, 'file');

  const [result] = await prove(dir, [
    { name: 'not-new', root, target, wantDirectory: false, before: [record] },
  ]);

  assert.equal(result.status, 'missing', 'an old record must not be read as this call\'s');
});

test('a record whose $R item is gone is not a recycle', { skip: !WINDOWS }, async () => {
  const dir = await mkdtemp(join(tmpdir(), 'dsh-proof-'));
  const root = join(dir, 'vol');
  const target = 'C:\\ws\\c.txt';
  await writePair(root, 'unpr01', target, 'none');

  const [result] = await prove(dir, [
    { name: 'unpaired', root, target, wantDirectory: false, before: [] },
  ]);

  assert.equal(result.status, 'unpaired', 'nothing is restorable without the $R item');
});

test('the $R item must be the same kind as the deleted item', { skip: !WINDOWS }, async () => {
  const dir = await mkdtemp(join(tmpdir(), 'dsh-proof-'));
  const root = join(dir, 'vol');
  const target = 'C:\\ws\\tree';
  await writePair(root, 'kind01', target, 'file');

  const [result] = await prove(dir, [
    { name: 'wrong-kind', root, target, wantDirectory: true, before: [] },
  ]);

  assert.equal(result.status, 'unpaired', 'a directory stored as a file would restore empty');
});

test('a directory pair is found when the deleted item was a directory', { skip: !WINDOWS }, async () => {
  const dir = await mkdtemp(join(tmpdir(), 'dsh-proof-'));
  const root = join(dir, 'vol');
  const target = 'C:\\ws\\tree2';
  await writePair(root, 'dir001', target, 'dir');

  const [result] = await prove(dir, [
    { name: 'found-dir', root, target, wantDirectory: true, before: [] },
  ]);

  assert.equal(result.status, 'found');
});

test('a bin that cannot be listed is unknown, not empty', { skip: !WINDOWS }, async () => {
  const dir = await mkdtemp(join(tmpdir(), 'dsh-proof-'));
  const root = join(dir, 'novol');
  await mkdir(root, { recursive: true });

  const [result] = await prove(dir, [
    { name: 'unreadable', root, target: 'C:\\ws\\d.txt', wantDirectory: false, before: [] },
  ]);

  assert.equal(result.status, 'unreadable');
});

test('a pre-scan that already failed is reported as unknown', { skip: !WINDOWS }, async () => {
  const dir = await mkdtemp(join(tmpdir(), 'dsh-proof-'));
  const root = join(dir, 'vol2');
  await writePair(root, 'late01', 'C:\\ws\\e.txt', 'file');

  const [result] = await prove(dir, [
    {
      name: 'no-before',
      root,
      target: 'C:\\ws\\e.txt',
      wantDirectory: false,
      before: [],
      beforeStatus: 'unreadable',
    },
  ]);

  assert.equal(result.status, 'unreadable', 'without a "before" picture nothing can be proven new');
});
