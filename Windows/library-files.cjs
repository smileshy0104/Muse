const fs = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');

// Only fixed application files can be accessed by the renderer. Keep storage synchronous
// so that the last playback checkpoint also works during window teardown.
function libraryFiles(directory) {
  const backups = new Set(['previous', 'previous-2', 'previous-3']);
  const files = new Set(['library', ...backups, 'playback', 'unreadable']);
  return (operation, name, value) => {
    if (!files.has(name)) throw Error('Invalid library file');
    const file = path.join(directory, name + '.json');
    if (operation === 'read') {
      try { return fs.readFileSync(file, 'utf8'); }
      catch (error) { if (error.code === 'ENOENT') return null; throw error; }
    }
    if (operation === 'remove' && backups.has(name)) return fs.rmSync(file, { force: true });
    if (operation !== 'write' || typeof value !== 'string') throw Error('Invalid library write');
    fs.mkdirSync(directory, { recursive: true });
    const temp = path.join(directory, randomUUID() + '.tmp');
    try {
      fs.writeFileSync(temp, value, { flag: 'wx', flush: true });
      if (name === 'unreadable' && fs.existsSync(file)) {
        fs.copyFileSync(file, path.join(directory, 'unreadable-' + randomUUID() + '.json'));
      }
      fs.renameSync(temp, file);
    } finally { fs.rmSync(temp, { force: true }); }
  };
}
module.exports = { libraryFiles };
