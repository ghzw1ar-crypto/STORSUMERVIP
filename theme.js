(function () {
  const key = 'sumer_app_theme';
  const root = document.documentElement;
  const normalized = value => value === 'light' ? 'light' : 'dark';
  let theme = 'dark';
  try { theme = normalized(localStorage.getItem(key)); } catch {}
  root.dataset.theme = theme;

  function updateControls() {
    const nextIsLight = root.dataset.theme === 'dark';
    const label = nextIsLight ? 'التبديل إلى الوضع الفاتح' : 'التبديل إلى الوضع المظلم';
    const icon = nextIsLight ? 'sun' : 'moon';
    document.querySelector('meta[name="theme-color"]')?.setAttribute('content', nextIsLight ? '#101214' : '#ffffff');
    document.querySelectorAll('[data-theme-toggle]').forEach(button => {
      button.setAttribute('aria-label', label);
      button.title = label;
      button.querySelector('use').setAttribute('href', './icons/ui.svg?v=theme#' + icon);
      const caption = button.querySelector('[data-theme-label]');
      if (caption) caption.textContent = nextIsLight ? 'فاتح' : 'مظلم';
    });
  }

  document.addEventListener('DOMContentLoaded', updateControls);
  document.addEventListener('click', event => {
    if (!event.target.closest?.('[data-theme-toggle]')) return;
    root.dataset.theme = root.dataset.theme === 'dark' ? 'light' : 'dark';
    try { localStorage.setItem(key, root.dataset.theme); } catch {}
    updateControls();
  });
  window.addEventListener('storage', event => {
    if (event.key !== key && event.key !== null) return;
    root.dataset.theme = normalized(event.newValue);
    updateControls();
  });
})();
