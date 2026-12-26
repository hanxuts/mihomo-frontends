'use strict';

(() => {
  let mounted = false;
  const message = document.getElementById('loading-message');
  const retry = document.getElementById('reload');
  function fail(text) {
    if (mounted) return;
    if (message) message.textContent = text;
    if (retry) retry.hidden = false;
  }
  const timer = setTimeout(() => fail('界面加载较慢，请确认 WebView 支持 WebAssembly，或重新加载。'), 45000);
  window.mihomoReady = () => {
    mounted = true;
    clearTimeout(timer);
    const loading = document.getElementById('loading');
    if (loading) loading.remove();
  };
  window.addEventListener('error', () => fail('界面未能启动，请更新 Android System WebView 后重试。'));
  window.addEventListener('unhandledrejection', () => fail('界面初始化失败，请重新加载。'));
  // Compose 只在 window resize 时重算视口；KernelSU 会在启动后注入安全区变量并缩小 #composeApp。
  const appRoot = document.getElementById('composeApp');
  if (appRoot && typeof ResizeObserver === 'function') {
    let lastWidth = appRoot.clientWidth;
    let lastHeight = appRoot.clientHeight;
    new ResizeObserver(() => {
      const width = appRoot.clientWidth;
      const height = appRoot.clientHeight;
      if (width === lastWidth && height === lastHeight) return;
      lastWidth = width;
      lastHeight = height;
      window.dispatchEvent(new Event('resize'));
    }).observe(appRoot);
  }
  if (window.ksu) {
    const insets = document.createElement('link');
    insets.rel = 'stylesheet';
    insets.href = 'https://mui.kernelsu.org/internal/insets.css';
    document.head.appendChild(insets);
  }
  if (typeof WebAssembly !== 'object') {
    clearTimeout(timer);
    fail('当前 WebView 不支持 WebAssembly，请更新 Android System WebView。');
    return;
  }
  // Compose 把画布渲染在 #composeApp 内的 Shadow DOM 里。根容器需要保持可触摸平移，原生输入框才能滚动；
  // Compose 宿主单独锁为 touch-action:none，避免浏览器接管/取消画布手势。
  if (appRoot) {
    let observer = null;
    const stopWatching = () => {
      if (!observer) return;
      observer.disconnect();
      observer = null;
    };
    const lockComposeSurface = () => {
      let found = false;
      for (const host of appRoot.querySelectorAll('*')) {
        if (!host.shadowRoot) continue;
        host.classList.add('mh-compose-surface');
        found = true;
      }
      if (found) stopWatching();
      return found;
    };
    if (!lockComposeSurface()) {
      observer = new MutationObserver(lockComposeSurface);
      observer.observe(appRoot, { childList: true, subtree: true });
      let attempts = 0;
      const retry = () => {
        if (lockComposeSurface()) return;
        if (++attempts < 1800) requestAnimationFrame(retry);
      };
      requestAnimationFrame(retry);
    }
  }
  const script = document.createElement('script');
  script.src = 'mihomo.js';
  script.onerror = () => fail('界面资源加载失败，请重新安装完整模块后重试。');
  document.body.appendChild(script);
})();
