// WAI Wake Fixture (Electron):只开一个 800x600 窗口加载共享 fixture.html。
// 源码树里 shared/ 在 ../shared;打包后 build.sh 把 app 放 Resources/app、shared 放 Resources/shared,相对路径一致。
const { app, BrowserWindow } = require('electron');
const path = require('path');

app.whenReady().then(() => {
  const win = new BrowserWindow({
    width: 800,
    height: 600,
    title: 'WAI Wake Fixture',
    show: true,
    webPreferences: { sandbox: true, contextIsolation: true },
  });
  win.loadFile(path.join(__dirname, '..', 'shared', 'fixture.html'));
});

app.on('window-all-closed', () => app.quit());

// 诊断:把 Chromium 无障碍开关的变化打到 stdout(用 open -g --stdout <file> 收)
const t0 = Date.now();
const axlog = (why) => console.log(`[wake-fixture] +${Date.now() - t0}ms ${why} accessibilitySupportEnabled=${app.isAccessibilitySupportEnabled()}`);
app.whenReady().then(() => axlog('ready'));
app.on('accessibility-support-changed', () => axlog('changed'));
