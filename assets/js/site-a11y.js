/* 站点级 a11y/交互补丁（issue #15 汇总：模板组+无障碍组+移动端组+锚点组）
   独立 IIFE，随 core bundle 加载。能 CSS 解决的进 site-a11y.css，需要 JS 的在这里。 */
(function () {
  'use strict';

  /* 1. 打印时展开全部折叠代码块：details closed 会让 Ctrl+P 的 PDF 丢代码 */
  window.addEventListener('beforeprint', function () {
    document.querySelectorAll('details.code-collapse').forEach(function (d) {
      d.open = true;
    });
  });

  /* 1.5 搜索弹窗 X 按钮：触屏没有 Esc，点它等同按 Esc（走主题 keydown 通道） */
  document.addEventListener('click', function (e) {
    var btn = e.target.closest && e.target.closest('[data-search-close]');
    if (!btn) return;
    document.dispatchEvent(
      new KeyboardEvent('keydown', { key: 'Escape', bubbles: true })
    );
  });

  /* 2. 搜索弹窗 Esc 关闭后焦点还原到触发按钮（原版焦点掉 body） */
  document.addEventListener('keydown', function (e) {
    if (e.key !== 'Escape') return;
    var modal = document.querySelector('.search-modal');
    if (modal && !modal.hidden) {
      setTimeout(function () {
        var opener = document.querySelector('[data-search-open]');
        if (opener) opener.focus({ preventScroll: true });
      }, 170); /* 等主题 search.js 关闭动画结束 */
    }
  });

  /* 3. 搜索弹窗简单焦点陷阱：Tab 循环在弹窗内（原版会跑到底层页面漫游） */
  document.addEventListener('keydown', function (e) {
    if (e.key !== 'Tab') return;
    var modal = document.querySelector('.search-modal');
    if (!modal || modal.hidden) return;
    var focusables = modal.querySelectorAll(
      'input, button, a[href], [tabindex]:not([tabindex="-1"])'
    );
    if (!focusables.length) return;
    var first = focusables[0];
    var last = focusables[focusables.length - 1];
    if (e.shiftKey && document.activeElement === first) {
      e.preventDefault();
      last.focus();
    } else if (!e.shiftKey && document.activeElement === last) {
      e.preventDefault();
      first.focus();
    }
  });

  /* 4. 灯箱键盘可达：Enter/Space 打开，Esc 由 lightbox 自身处理；
        打开/关闭时焦点管理（原图不还原） */
  function initLightboxKeys() {
    var imgs = document.querySelectorAll('.post-image img');
    imgs.forEach(function (img) {
      if (img.dataset.a11yBound) return;
      img.dataset.a11yBound = '1';
      img.setAttribute('tabindex', '0');
      img.setAttribute('role', 'button');
      img.setAttribute('aria-label', '放大查看图片');
      img.addEventListener('keydown', function (e) {
        if (e.key === 'Enter' || e.key === ' ') {
          e.preventDefault();
          img.click();
          /* 焦点移入灯箱（若其容器可聚焦） */
          setTimeout(function () {
            var lb = document.querySelector('.lightbox, [class*="lightbox"]');
            if (lb && lb.focus) lb.focus();
          }, 50);
        }
      });
    });
  }
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', initLightboxKeys);
  } else {
    initLightboxKeys();
  }

  /* 5. back-to-top：滚动超 40% 浮现，点击回顶（8 篇 1500+ 行产物无返回手段） */
  function initBackToTop() {
    if (document.querySelector('.back-to-top')) return;
    var btn = document.createElement('button');
    btn.className = 'back-to-top';
    btn.setAttribute('aria-label', '回到顶部');
    btn.innerHTML = '↑';
    btn.hidden = true;
    document.body.appendChild(btn);
    var ticking = false;
    window.addEventListener(
      'scroll',
      function () {
        if (ticking) return;
        ticking = true;
        requestAnimationFrame(function () {
          btn.hidden = window.scrollY < document.documentElement.scrollHeight * 0.4;
          ticking = false;
        });
      },
      { passive: true }
    );
    btn.addEventListener('click', function () {
      window.scrollTo({ top: 0, behavior: 'smooth' });
      /* 焦点回到正文起点，读屏用户不迷路 */
      var main = document.querySelector('main, #content');
      if (main) main.focus({ preventScroll: true });
    });
  }
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', initBackToTop);
  } else {
    initBackToTop();
  }
})();
