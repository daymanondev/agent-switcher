import { describe, it, beforeEach, afterEach } from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import * as os from 'node:os';
import * as path from 'node:path';
import {
  FileProfileStore,
  formatProfileJson,
  getDefaultProfilesDir,
  validateProfileAlias,
} from '../../src/core/profile-store.ts';
import { AgySwitcherError } from '../../src/core/errors.ts';

describe('FileProfileStore', () => {
  let tmpDir: string;
  let store: FileProfileStore;

  beforeEach(async () => {
    tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'agy-profile-store-test-'));
    store = new FileProfileStore(tmpDir);
  });

  afterEach(async () => {
    await fs.rm(tmpDir, { recursive: true, force: true });
  });

  it('resolves getDefaultProfilesDir via AGY_PROFILES_DIR, XDG_CONFIG_HOME, and HOME', () => {
    const origAgy = process.env.AGY_PROFILES_DIR;
    const origXdg = process.env.XDG_CONFIG_HOME;

    try {
      process.env.AGY_PROFILES_DIR = '/tmp/custom-profiles';
      assert.equal(getDefaultProfilesDir(), path.resolve('/tmp/custom-profiles'));

      delete process.env.AGY_PROFILES_DIR;
      process.env.XDG_CONFIG_HOME = '/tmp/custom-xdg';
      assert.equal(getDefaultProfilesDir(), path.join('/tmp/custom-xdg', 'agy-switcher', 'profiles'));

      delete process.env.XDG_CONFIG_HOME;
      assert.equal(getDefaultProfilesDir(), path.join(os.homedir(), '.config', 'agy-switcher', 'profiles'));
    } finally {
      if (origAgy !== undefined) process.env.AGY_PROFILES_DIR = origAgy;
      else delete process.env.AGY_PROFILES_DIR;
      if (origXdg !== undefined) process.env.XDG_CONFIG_HOME = origXdg;
      else delete process.env.XDG_CONFIG_HOME;
    }
  });

  it('validates aliases and rejects path traversal characters', () => {
    assert.equal(validateProfileAlias('  work_1-test  '), 'work_1-test');
    assert.throws(() => validateProfileAlias(''), AgySwitcherError);
    assert.throws(() => validateProfileAlias('../secret'), AgySwitcherError);
    assert.throws(() => validateProfileAlias('foo/bar'), AgySwitcherError);
    assert.throws(() => validateProfileAlias('foo.bar'), AgySwitcherError);
  });

  it('performs CRUD with 0700 directories, 0600 files, and atomic overwrite', async () => {
    assert.equal(await store.hasProfile('antigravity', 'work'), false);
    assert.equal(await store.readProfile('antigravity', 'work'), null);
    assert.deepEqual(await store.listProfileAliases('antigravity'), []);

    const payload1 = formatProfileJson({ email: 'one@example.com' });
    await store.writeProfile('antigravity', 'work', payload1);

    assert.equal(await store.hasProfile('antigravity', 'work'), true);
    assert.equal(await store.readProfile('antigravity', 'work'), payload1);

    const filePath = store.getProfilePath('antigravity', 'work');
    const providerDir = store.getProviderDir('antigravity');
    assert.equal((await fs.stat(tmpDir)).mode & 0o777, 0o700);
    assert.equal((await fs.stat(providerDir)).mode & 0o777, 0o700);
    assert.equal((await fs.stat(filePath)).mode & 0o777, 0o600);

    const payload2 = formatProfileJson({ email: 'two@example.com' });
    await store.writeProfile('antigravity', 'work', payload2);
    assert.equal(await store.readProfile('antigravity', 'work'), payload2);

    await store.writeProfile('antigravity', 'alpha', payload1);
    assert.deepEqual(await store.listProfileAliases('antigravity'), ['alpha', 'work']);

    assert.equal(await store.deleteProfile('antigravity', 'work'), true);
    assert.equal(await store.deleteProfile('antigravity', 'work'), false);
    assert.deepEqual(await store.listProfileAliases('antigravity'), ['alpha']);
  });

  it('ignores dotfiles, non-json files, and invalid alias filenames in listProfileAliases', async () => {
    const codexDir = store.getProviderDir('codex');
    await fs.mkdir(codexDir, { recursive: true, mode: 0o700 });
    await fs.writeFile(path.join(codexDir, '.DS_Store'), 'junk');
    await fs.writeFile(path.join(codexDir, '.tmp.json'), '{}');
    await fs.writeFile(path.join(codexDir, 'notes.txt'), 'hello');
    await fs.writeFile(path.join(codexDir, 'bad name.json'), '{}');
    await fs.writeFile(path.join(codexDir, 'valid_1.json'), '{}');

    assert.deepEqual(await store.listProfileAliases('codex'), ['valid_1']);
  });
});
