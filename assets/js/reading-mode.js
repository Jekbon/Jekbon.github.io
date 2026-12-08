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
    if (toc) {
      // 普通模式点过收起（tocCollapsed=1）时 .toc.is-collapsed .toc-body 是
      // display:none，抽屉会滑出但内容为空——抽屉模式忽略收起态
      toc.classList.remove('is-collapsed');
      toc.classList.add('is-open');
      // 无障碍：手柄 aria-expanded 同步 + 打开时焦点进入抽屉
      var innerToggle = toc.querySelector('[data-toc-toggle]');
      if (innerToggle) innerToggle.setAttribute('aria-expanded', 'true');
      var firstLink = toc.querySelector('a');
      if (firstLink) firstLink.focus({ preventScroll: true });
      // 当前章节高亮项滚入视野（长目录打开后默认停在顶部，看不到自己在哪）
      var active = toc.querySelector('li.active');
      if (active && active.scrollIntoView) {
        active.scrollIntoView({ block: 'center' });
      }
    }
    if (backdrop) backdrop.classList.add('is-show');
    if (handle) handle.classList.add('is-hidden');
  }

  function closeToc() {
    var toc = document.querySelector('.toc');
    var backdrop = document.querySelector('.toc-backdrop');
    var handle = document.querySelector('.toc-handle');
    if (toc) {
      toc.classList.remove('is-open');
      var innerToggle = toc.querySelector('[data-toc-toggle]');
      if (innerToggle) innerToggle.setAttribute('aria-expanded', 'false');
    }
    if (backdrop) backdrop.classList.remove('is-show');
    if (handle) {
      handle.classList.remove('is-hidden');
      // 焦点还原到手柄
      if (document.activeElement && toc && toc.contains(document.activeElement)) {
        handle.focus({ preventScroll: true });
      }
    }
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
