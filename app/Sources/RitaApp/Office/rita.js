let office, sessions = [];
function refresh(rows) {
  sessions = rows;
  office?.update(rows);
}
function start(Renderer) {
  office?.destroy();
  document.querySelectorAll('canvas').forEach(c => c.remove());
  office = new Renderer(document.body, {
    compact: true, showAgent: false, label: s => s.name,
    onHover(s, point, click) {
      document.body.style.cursor = s?.jump ? 'pointer' : 'default';
      if (click && s?.jump) window.webkit.messageHandlers.jump.postMessage(s.key);
    }
  });
  refresh(sessions);
  office.ready.then(ok => {
    if (!ok && Renderer !== Office) start(Office);
  });
}
function load(src) {
  return new Promise((resolve, reject) => {
    const script = document.createElement('script');
    script.onload = resolve;
    script.onerror = reject;
    script.src = src;
    document.body.append(script);
  });
}
start(Office);
if (location.hash === '#3d') {
  load('models.js').then(() => load('office3d.js'))
    .then(() => start(Office3D)).catch(() => start(Office));
}
