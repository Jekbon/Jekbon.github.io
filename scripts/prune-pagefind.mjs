// 删除 Pagefind 产物中主题用不到的官方 UI 变体（性能审计 issue #16）。
// 主题用自研 UI + pagefind.js 动态 import，官方 pagefind-ui/component-ui/modular-ui
// 及其 css 引用数为 0，纯死资源（约 332KB）。存在才删，防 Pagefind 改名时误报。
import { existsSync, unlinkSync } from 'node:fs';

const files = [
  'public/pagefind/pagefind-component-ui.js',
  'public/pagefind/pagefind-ui.js',
  'public/pagefind/pagefind-modular-ui.js',
  'public/pagefind/pagefind-component-ui.css',
  'public/pagefind/pagefind-ui.css',
  'public/pagefind/pagefind-modular-ui.css',
];

let freed = 0;
for (const f of files) {
  if (existsSync(f)) {
    unlinkSync(f);
    freed++;
  }
}
console.log(`prune-pagefind: removed ${freed} dead UI files`);
