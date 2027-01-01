const office = new Office(document.body, {
  compact: true, showAgent: false, label: s => s.name,
  onHover(s, point, click) {
    document.body.style.cursor = s?.jump ? 'pointer' : 'default';
    if (click && s?.jump) window.webkit.messageHandlers.jump.postMessage(s.key);
  }
});

function refresh(rows) {
  office.update(rows);
}
