import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';

const repoRoot = path.resolve(__dirname, '..');
const wrapperPath = path.resolve(__dirname, 'factory-worker-test');
const tempDirectories: string[] = [];

const makeTempDirectory = (): string => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'factory-worker-test-'));
  tempDirectories.push(directory);
  return directory;
};

const withPinnedNode = (binDirectory: string): NodeJS.ProcessEnv => {
  fs.mkdirSync(binDirectory, { recursive: true });
  fs.symlinkSync(process.execPath, path.join(binDirectory, 'node'));

  return {
    ...process.env,
    PATH: `${binDirectory}${path.delimiter}${process.env.PATH ?? ''}`,
  };
};

afterEach(() => {
  for (const directory of tempDirectories.splice(0)) {
    fs.rmSync(directory, { recursive: true, force: true });
  }
});

describe('factory-worker-test', () => {
  it('forwards command arguments without changing their boundaries', () => {
    const binDirectory = path.join(makeTempDirectory(), 'bin');
    const result = spawnSync(
      wrapperPath,
      [
        process.execPath,
        '-e',
        'process.stdout.write(JSON.stringify(process.argv.slice(1)))',
        'first',
        'two words',
      ],
      {
        cwd: repoRoot,
        encoding: 'utf8',
        env: withPinnedNode(binDirectory),
      },
    );

    expect(result.status).toBe(0);
    expect(result.stdout).toBe('["first","two words"]');
  });

  it('selects disposable integration fixtures for worker commands', () => {
    const result = spawnSync(
      wrapperPath,
      [process.execPath, '-p', "process.env['BRAD_FACTORY_WORKER_TEST']"],
      { encoding: 'utf8', env: withPinnedNode(path.join(makeTempDirectory(), 'bin')) },
    );
    expect(result.status).toBe(0);
    expect(result.stdout.trim()).toBe('1');
  });

  it('returns the child command exit status', () => {
    const binDirectory = path.join(makeTempDirectory(), 'bin');
    const result = spawnSync(wrapperPath, [process.execPath, '-e', 'process.exit(37)'], {
      cwd: repoRoot,
      encoding: 'utf8',
      env: withPinnedNode(binDirectory),
    });

    expect(result.status).toBe(37);
  });

  it('stops after a rejected runtime check and before starting the child', () => {
    const tempDirectory = makeTempDirectory();
    const binDirectory = path.join(tempDirectory, 'bin');
    const sentinelPath = path.join(tempDirectory, 'child-started');
    fs.mkdirSync(binDirectory, { recursive: true });
    fs.writeFileSync(
      path.join(binDirectory, 'node'),
      [
        '#!/bin/sh',
        'if [ "$1" = "scripts/check-node-version.js" ]; then',
        "  printf 'runtime guard rejected node\\n' >&2",
        '  exit 19',
        'fi',
        ': > "$FACTORY_WORKER_CHILD_SENTINEL"',
        'exit 0',
        '',
      ].join('\n'),
      { mode: 0o755 },
    );
    const result = spawnSync(wrapperPath, ['node', '-e', 'ignored'], {
      cwd: repoRoot,
      encoding: 'utf8',
      env: {
        ...process.env,
        FACTORY_WORKER_CHILD_SENTINEL: sentinelPath,
        PATH: `${binDirectory}${path.delimiter}${process.env.PATH ?? ''}`,
      },
    });

    expect(result.status).toBe(19);
    expect(result.stderr).toContain('runtime guard rejected node');
    expect(fs.existsSync(sentinelPath)).toBe(false);
  });

  it('explains how to select the pinned runtime when Node is missing', () => {
    const tempDirectory = makeTempDirectory();
    const sentinelPath = path.join(tempDirectory, 'child-started');
    const noNodeBinDirectory = path.join(tempDirectory, 'no-node-bin');
    fs.mkdirSync(noNodeBinDirectory, { recursive: true });
    fs.symlinkSync('/bin/bash', path.join(noNodeBinDirectory, 'bash'));
    const result = spawnSync(
      wrapperPath,
      ['/bin/sh', '-c', 'touch "$1"', 'sh', sentinelPath],
      {
        cwd: repoRoot,
        encoding: 'utf8',
        env: {
          ...process.env,
          PATH: noNodeBinDirectory,
        },
      },
    );

    expect(result.status).toBe(1);
    expect(result.stderr).toContain('Node 22 from .nvmrc is required');
    expect(result.stderr).toContain('nvm install 22 && nvm use 22');
    expect(result.stderr).toContain('brew install node@22');
    expect(fs.existsSync(sentinelPath)).toBe(false);
  });

  it('prints usage and does not report success without a child command', () => {
    const binDirectory = path.join(makeTempDirectory(), 'bin');
    const result = spawnSync(wrapperPath, [], {
      cwd: repoRoot,
      encoding: 'utf8',
      env: withPinnedNode(binDirectory),
    });

    expect(result.status).toBe(2);
    expect(result.stderr).toContain('Usage: scripts/factory-worker-test');
  });
});
