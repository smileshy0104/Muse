// Check build metadata offline. Only switch public links after GitHub has all six assets.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const root = path.resolve(__dirname, '..');
const read = name => fs.readFileSync(path.join(root, name), 'utf8');
const config = read('Muse.xcconfig');
const marketing = config.match(/^MARKETING_VERSION = (\S+)/m)[1];
const channel = config.match(/^MUSE_CHANNEL = (\S+)/m)?.[1];
const version = channel ? marketing + '-' + channel : marketing;
const tag = 'v' + version;
const lock = JSON.parse(read('Windows/package-lock.json'));
assert.equal(JSON.parse(read('Windows/package.json')).version, version);
assert.equal(lock.version, version);
assert.equal(lock.packages[''].version, version);
for (const name of ['Docs/QuickStart.txt', 'Docs/Privacy.txt']) {
  assert.ok(read(name).split('\n')[0].includes(version + ' '), name + ' 版本不一致');
}
if (process.env.GITHUB_REF_TYPE === 'tag') assert.equal(process.env.GITHUB_REF_NAME, tag);

const project = 'smileshy0104/Muse';
const releases = 'https://github.com/' + project + '/releases/';
const files = ['README.md', 'Site/index.html'];
const platforms = ['macOS-arm64.dmg', 'Windows-x64-Setup.exe', 'Windows-x64-Portable.exe'];
const assetNames = v => platforms.map(platform => 'Muse-' + v + '-' + platform);
function checkLinks(text, v) {
  const expected = assetNames(v).map(name => releases + 'download/v' + v + '/' + name);
  expected.push(releases + 'tag/v' + v);
  const actual = text.match(/https:\/\/github\.com\/smileshy0104\/Muse\/releases\/(?:tag|download)\/[^\s")]+/g);
  assert.deepEqual(actual?.sort(), expected.sort(), '请核对 README 和官网的发布及下载链接');
}

const sync = process.argv.includes('--sync-latest');
const documents = files.map(read);
function downloadVersion(text) {
  const match = text.match(/\/releases\/tag\/v(\d+\.\d+\.\d+(?:-rc\.\d+)?)/);
  assert.ok(match, '缺少发布链接');
  return match[1];
}
const published = downloadVersion(documents[0]);
if (sync) {
  const latest = JSON.parse(execFileSync('gh', ['api', 'repos/' + project + '/releases/latest'], { encoding: 'utf8' }));
  assert.equal(latest.tag_name, tag, '当前源码与 GitHub Latest 版本不同');
  const ready = new Set(latest.assets.filter(a => a.state === 'uploaded' && a.size > 0).map(a => a.name));
  for (const name of assetNames(version)) {
    assert.ok(ready.has(name) && ready.has(name + '.sha256'), '缺少安装包或校验文件 ' + name);
  }
}
const updated = documents.map(text => {
  const prior = downloadVersion(text);
  const output = sync ? text.split('\n').map(line => line.includes(releases)
    ? line.replaceAll(prior, version) : line).join('\n') : text;
  checkLinks(output, sync ? version : published);
  return output;
});
if (sync) {
  files.forEach((file, index) => {
    if (updated[index] !== documents[index]) fs.writeFileSync(path.join(root, file), updated[index]);
  });
}
console.log('构建版本 ' + version + ' · 下载版本 ' + (sync ? version : published));
