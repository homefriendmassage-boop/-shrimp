(() => {
  let start = null;
  let distance = 0;
  let refresh = () => location.reload();
  let refreshing = false;
  const threshold = 85;
  let indicator;

  function show(message) {
    if (!indicator) {
      indicator = document.createElement('div');
      indicator.setAttribute('role', 'status');
      indicator.style.cssText = 'position:fixed;top:12px;left:50%;transform:translateX(-50%);z-index:9999;pointer-events:none;background:#1d2639;color:#fff;padding:8px 14px;border-radius:20px;white-space:nowrap';
      document.body.append(indicator);
    }
    indicator.textContent = message;
    indicator.hidden = !message;
  }

  function clearGesture() {
    start = null;
    distance = 0;
    if (!refreshing && indicator) indicator.hidden = true;
  }

  window.setPullToRefresh = handler => { refresh = handler; };
  if (!matchMedia('(pointer: coarse)').matches) return;
  document.documentElement.style.overscrollBehaviorY = 'none';
  document.addEventListener('touchstart', event => {
    clearGesture();
    if (refreshing || event.touches.length !== 1 || window.scrollY > 0) return;
    const target = event.composedPath()[0];
    if (!(target instanceof Element) || target.closest('input, textarea, select, [contenteditable]:not([contenteditable=false])')) return;
    // Leave nested panels to their own scrolling.
    for (const node of event.composedPath()) {
      if (node instanceof Element && node !== document.scrollingElement &&
          node.scrollHeight > node.clientHeight + 1 && /auto|scroll/.test(getComputedStyle(node).overflowY)) return;
    }
    const point = event.touches[0];
    start = { x: point.clientX, y: point.clientY };
  }, { passive: true });
  document.addEventListener('touchmove', event => {
    if (!start) return;
    if (event.touches.length !== 1) return clearGesture();
    const point = event.touches[0];
    distance = point.clientY - start.y;
    if (distance < -8 || Math.abs(point.clientX - start.x) > 35) return clearGesture();
    if (distance > 25) {
      if (event.cancelable) event.preventDefault();
      show(distance >= threshold ? 'ปล่อยเพื่อรีเฟรช' : 'ดึงลงเพื่อรีเฟรช');
    } else if (indicator) indicator.hidden = true;
  }, { passive: false });
  document.addEventListener('touchcancel', clearGesture, { passive: true });
  document.addEventListener('touchend', async () => {
    const shouldRefresh = start && distance >= threshold;
    clearGesture();
    if (!shouldRefresh || refreshing) return;
    refreshing = true;
    show('กำลังรีเฟรช…');
    try {
      await refresh();
      show('');
    } catch {
      show('โหลดไม่สำเร็จ ลองดึงลงอีกครั้ง');
    } finally {
      refreshing = false;
    }
  }, { passive: true });
})();
