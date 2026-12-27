const tracks = [
  { title: '暮色列车', file: 'dusk', cover: 'print1', alt: '落日下驶过大桥的列车' },
  { title: '蓝色时刻', file: 'blue', cover: 'print4', alt: '蓝天中的飞机和云朵' },
  { title: '松林深处', file: 'mist', cover: 'print2', alt: '晨雾中的松林' }
];
const audio = document.querySelector('#audio');
const seek = document.querySelector('#seek');
const play = document.querySelector('#play');
const statusText = document.querySelector('#status');
const cover = document.querySelector('#cover');
let index = 0;

function clock(seconds) {
  return Math.floor(seconds / 60) + ':' + String(Math.floor(seconds % 60)).padStart(2, '0');
}

function updateTime() {
  if (!Number.isFinite(audio.duration)) return;
  seek.max = audio.duration;
  seek.value = audio.currentTime;
  seek.style.setProperty('--fill', (100 * audio.currentTime / audio.duration) + '%');
  seek.setAttribute('aria-valuetext', clock(audio.currentTime) + ' / ' + clock(audio.duration));
  document.querySelector('#elapsed').textContent = clock(audio.currentTime);
  document.querySelector('#duration').textContent = clock(audio.duration);
}

function updatePlayback() {
  document.body.classList.toggle('playing', !audio.paused);
  play.setAttribute('aria-label', audio.paused ? '播放' : '暂停');
  document.querySelector('#listen-label').textContent = audio.paused ? '试听一首' : '暂停试听';
  statusText.textContent = audio.paused ? '音乐试听' : '正在播放';
}

async function start() {
  try {
    await audio.play();
  } catch (error) {
    if (error.name !== 'AbortError') statusText.textContent = '试听加载失败';
  }
}

function toggle() {
  if (audio.paused) start();
  else audio.pause();
}

function changeTrack(step) {
  index = (index + step + tracks.length) % tracks.length;
  const track = tracks[index];
  document.querySelector('#song').textContent = track.title;
  document.querySelector('#count').textContent = (index + 1) + ' / ' + tracks.length;
  cover.src = 'assets/' + track.cover + '.jpg';
  cover.alt = track.alt;
  audio.src = 'assets/' + track.file + '.mp3';
  start();
}

play.addEventListener('click', toggle);
document.querySelector('#listen').addEventListener('click', toggle);
document.querySelector('#prev').addEventListener('click', () => changeTrack(-1));
document.querySelector('#next').addEventListener('click', () => changeTrack(1));
seek.addEventListener('input', () => {
  audio.currentTime = seek.valueAsNumber;
  updateTime();
});
audio.addEventListener('play', updatePlayback);
audio.addEventListener('pause', updatePlayback);
audio.addEventListener('loadedmetadata', updateTime);
audio.addEventListener('timeupdate', updateTime);
audio.addEventListener('ended', () => {
  if (index < tracks.length - 1) changeTrack(1);
  else updatePlayback();
});
updateTime();
