(() => {
  const THEME_KEY = 'baffico-theme';

  function readCookieTheme() {
    const match = document.cookie.match(/(?:^|;\s*)baffico_theme=(dark|light)(?:;|$)/);
    return match ? match[1] : null;
  }

  function applyTheme(theme) {
    document.documentElement.dataset.theme = theme;
    const toggle = document.getElementById('theme-toggle');
    if (toggle) {
      toggle.setAttribute('aria-label', theme === 'dark' ? 'Switch to light theme' : 'Switch to dark theme');
      toggle.textContent = theme === 'dark' ? '☀' : '☾';
    }
  }

  const initialTheme = (() => {
    try {
      const saved = localStorage.getItem(THEME_KEY);
      if (saved === 'dark' || saved === 'light') return saved;
    } catch {}
    return readCookieTheme() || 'dark';
  })();
  applyTheme(initialTheme);

  const themeToggle = document.getElementById('theme-toggle');
  if (themeToggle) {
    themeToggle.addEventListener('click', () => {
      const next = document.documentElement.dataset.theme === 'dark' ? 'light' : 'dark';
      applyTheme(next);
      try {
        localStorage.setItem(THEME_KEY, next);
      } catch {}
      document.cookie = `baffico_theme=${next}; Path=/; Domain=.baffico.me; Max-Age=31536000; SameSite=Lax`;
    });
  }

  // Console workflow tabs
  const consoleTabs = Array.from(document.querySelectorAll('.tab-btn'));
  const consolePanels = Array.from(document.querySelectorAll('.console-panel'));
  consoleTabs.forEach((btn) => {
    btn.addEventListener('click', () => {
      const target = btn.getAttribute('aria-controls');
      consoleTabs.forEach((t) => t.setAttribute('aria-selected', String(t === btn)));
      consolePanels.forEach((p) => {
        p.hidden = p.id !== target;
      });
    });
  });

  // Screenshot tabs
  const shots = [
    {
      src: 'assets/ui-overview.jpg',
      alt: 'Local TTS main macOS window speaking a Skydive Blender render update at 1.25x speed with active reading-position highlight',
      caption: 'Main Window — Skydive pastes or types a quick update, plays over AirPods Pro, highlights the spoken sentence, and adjusts speed live.',
    },
    {
      src: 'assets/ui-voices.jpg',
      alt: 'Voices and Models window showing the offline curated catalog with licenses, fine-tune lineage, and Source Page buttons',
      caption: 'Curated Voices — Offline catalog of 10 English Piper voices with verified licenses, dataset lineage, exact byte sizes, and Source Page links.',
    },
    {
      src: 'assets/ui-huggingface.jpg',
      alt: 'Hugging Face Link tab showing pre-populated common Piper voice presets, browse/search buttons, and an inspected pinned commit result',
      caption: 'Hugging Face Link — Pick a pre-populated preset or browse Hugging Face, inspect metadata with zero code execution, and review warnings before downloading.',
    },
    {
      src: 'assets/ui-agent-settings.jpg',
      alt: 'Settings window showing Playback Defaults, External Model Storage outside the app bundle, and the opt-in kernel-watched Background Inbox listener',
      caption: 'Settings — External model storage outside LocalTTS.app, opt-in local kqueue inbox (off by default, zero OCR), and explicit thinking-status bloop controls.',
    },
  ];

  const shotTabs = Array.from(document.querySelectorAll('.shot-tab'));
  const shotImg = document.getElementById('shot-image');
  const shotCaption = document.getElementById('shot-caption-text');
  const shotFrame = document.getElementById('shot-frame');
  const lightbox = document.getElementById('lightbox');
  const lightboxImg = document.getElementById('lightbox-image');
  const lightboxClose = document.getElementById('lightbox-close');

  shotTabs.forEach((tab) => {
    tab.addEventListener('click', () => {
      const idx = Number(tab.dataset.shot || 0);
      const item = shots[idx];
      if (!item || !shotImg || !shotCaption) return;
      shotTabs.forEach((t) => t.setAttribute('aria-selected', String(t === tab)));
      shotImg.src = item.src;
      shotImg.alt = item.alt;
      shotCaption.textContent = item.caption;
    });
  });

  if (shotFrame && lightbox && lightboxImg) {
    shotFrame.addEventListener('click', () => {
      lightboxImg.src = shotImg.src;
      lightboxImg.alt = shotImg.alt;
      lightbox.hidden = false;
      lightboxClose?.focus();
    });
  }

  function closeLightbox() {
    if (lightbox) lightbox.hidden = true;
  }

  lightboxClose?.addEventListener('click', closeLightbox);
  lightbox?.addEventListener('click', (event) => {
    if (event.target === lightbox) closeLightbox();
  });
  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape' && lightbox && !lightbox.hidden) closeLightbox();
  });

  // Copy buttons
  document.querySelectorAll('[data-copy]').forEach((button) => {
    button.addEventListener('click', async () => {
      const text = button.getAttribute('data-copy') || '';
      const original = button.textContent;
      try {
        await navigator.clipboard.writeText(text);
        button.textContent = 'Copied';
      } catch {
        button.textContent = 'Press ⌘C';
      }
      setTimeout(() => {
        button.textContent = original;
      }, 1500);
    });
  });
})();
