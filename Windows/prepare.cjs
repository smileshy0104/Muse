const fs = require('node:fs');
const path = require('node:path');
const root = path.resolve(__dirname, '..');
const target = path.join(__dirname, 'renderer', 'Muse.html');
fs.mkdirSync(path.dirname(target), { recursive: true });
fs.copyFileSync(path.join(root, 'App', 'Assets.xcassets', 'AppIcon.appiconset', 'icon_16x16@2x.png'),
  path.join(__dirname, 'renderer', 'tray.png'));
let html = fs.readFileSync(path.join(root, 'Prototypes', 'Muse.html'), 'utf8');
const library = fs.readFileSync(path.join(__dirname, 'library.js'), 'utf8');
const runtime = fs.readFileSync(path.join(__dirname, 'windows-runtime.js'), 'utf8');
const audio = fs.readFileSync(path.join(root, 'App', 'BiliAudio.js'), 'utf8');
html = html.replace('</script>', () => '\n' + audio + '\n' + library + '\n' + runtime + '\n</script>');
fs.writeFileSync(target, html);
console.log('Prepared Windows/renderer/Muse.html');
