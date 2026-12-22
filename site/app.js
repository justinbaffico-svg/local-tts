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
      title: 'Paste, play, and keep working',
      caption: 'Paste or type text, press Play, and adjust speed live while the spoken sentence stays highlighted. Audio keeps playing in your earbuds when you switch back to another app.',
    },
    {
      src: 'assets/ui-voices.jpg',
      alt: 'Voices and Models window showing the offline curated catalog with licenses, fine-tune lineage, and Source Page buttons',
      title: 'Choose a voice with clear licensing',
      caption: 'Browse 10 offline-listed English Piper voices with plain-English license notes and file sizes. Nothing downloads until you review and approve it.',
    },
    {
      src: 'assets/ui-huggingface.jpg',
      alt: 'Hugging Face Link tab showing pre-populated common Piper voice presets, browse/search buttons, and an inspected pinned commit result',
      title: 'Import more Piper voices from Hugging Face',
      caption: 'Pick a built-in preset or paste any Hugging Face voice link to check compatibility, license, and size before downloading — without fetching model files first.',
    },
    {
      src: 'assets/ui-agent-settings.jpg',
      alt: 'Settings window showing Playback Defaults, External Model Storage outside the app bundle, and the opt-in kernel-watched Background Inbox listener',
      title: 'Let agents speak without switching apps',
      caption: 'Keep voice models outside the app, enable the optional local agent inbox for hands-free updates, and control the optional thinking chime.',
    },
  ];

  const shotTabs = Array.from(document.querySelectorAll('.shot-tab'));
  const shotImg = document.getElementById('shot-image');
  const shotTitle = document.getElementById('shot-title');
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
      if (shotTitle) shotTitle.textContent = item.title;
      shotCaption.textContent = item.caption;
    });
  });

  function openLightbox() {
    if (!lightbox || !lightboxImg || !shotImg) return;
    lightboxImg.src = shotImg.src;
    lightboxImg.alt = shotImg.alt;
    lightbox.hidden = false;
    lightboxClose?.focus();
  }

  if (shotFrame && lightbox && lightboxImg) {
    shotFrame.addEventListener('click', openLightbox);
    shotFrame.addEventListener('keydown', (event) => {
      if (event.key === 'Enter' || event.key === ' ') {
        event.preventDefault();
        openLightbox();
      }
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
