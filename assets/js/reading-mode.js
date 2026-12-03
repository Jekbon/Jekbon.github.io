(function () {
  var KEY = 'reading-mode';

  function apply(state, btn) {
    var active = state === true;
    document.body.classList.toggle('reading-mode', active);
    if (btn) {
      btn.classList.toggle('reading-active', active);
      btn.setAttribute('aria-pressed', active ? 'true' : 'false');
      btn.setAttribute('title', active ? '退出沉浸式阅读' : '沉浸式阅读');
      btn.setAttribute('aria-label', active ? '退出沉浸式阅读' : '沉浸式阅读');
    }
  }

  document.addEventListener('DOMContentLoaded', function () {
    var btn = document.querySelector('[data-reading-toggle]');
    if (!btn) return;

    var saved = null;
    try { saved = localStorage.getItem(KEY); } catch (e) {}

    // 默认关闭；用户显式开过才恢复
    if (saved === '1') apply(true, btn);

    btn.addEventListener('click', function () {
      var next = !document.body.classList.contains('reading-mode');
      apply(next, btn);
      try { localStorage.setItem(KEY, next ? '1' : '0'); } catch (e) {}
    });
  });
})();
