(function () {
  var KEY = 'reading-mode';

  function applyReading(state, btn) {
    var active = state === true;
    document.body.classList.toggle('reading-mode', active);
    if (btn) {
      btn.classList.toggle('reading-active', active);
      btn.setAttribute('aria-pressed', active ? 'true' : 'false');
      btn.setAttribute('title', active ? '退出沉浸式阅读' : '沉浸式阅读');
      btn.setAttribute('aria-label', active ? '退出沉浸式阅读' : '沉浸式阅读');
    }
    if (!active) closeToc();
  }

  function openToc(handle) {
    var toc = document.querySelector('.toc');
    var backdrop = document.querySelector('.toc-backdrop');
    if (toc) toc.classList.add('is-open');
    if (backdrop) backdrop.classList.add('is-show');
    if (handle) handle.classList.add('is-hidden');
  }

  function closeToc() {
    var toc = document.querySelector('.toc');
    var backdrop = document.querySelector('.toc-backdrop');
    var handle = document.querySelector('.toc-handle');
    if (toc) toc.classList.remove('is-open');
    if (backdrop) backdrop.classList.remove('is-show');
    if (handle) handle.classList.remove('is-hidden');
  }

  function toggleToc(handle) {
    var toc = document.querySelector('.toc');
    if (toc && toc.classList.contains('is-open')) {
      closeToc();
    } else {
      openToc(handle);
    }
  }

  document.addEventListener('DOMContentLoaded', function () {
    var btn = document.querySelector('[data-reading-toggle]');
    if (!btn) return;

    var saved = null;
    try { saved = localStorage.getItem(KEY); } catch (e) {}
    if (saved === '1') applyReading(true, btn);

    btn.addEventListener('click', function () {
      var next = !document.body.classList.contains('reading-mode');
      applyReading(next, btn);
      try { localStorage.setItem(KEY, next ? '1' : '0'); } catch (e) {}
    });

    // 悬浮手柄：点击召唤/隐藏目录
    var handle = document.querySelector('[data-toc-handle]');
    if (handle) {
      handle.addEventListener('click', function () { toggleToc(handle); });
    }

    // 遮罩：点击关闭目录
    var backdrop = document.querySelector('.toc-backdrop');
    if (backdrop) {
      backdrop.addEventListener('click', closeToc);
    }

    // Esc 关闭目录
    document.addEventListener('keydown', function (e) {
      if (e.key === 'Escape') closeToc();
    });

    // 目录里的链接点击后自动收起抽屉
    var toc = document.querySelector('.toc');
    if (toc) {
      toc.addEventListener('click', function (e) {
        if (e.target.closest('a')) closeToc();
      });
    }
  });
})();
