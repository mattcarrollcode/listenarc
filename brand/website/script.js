const menuButton = document.querySelector('.menu-toggle');
const siteNav = document.querySelector('#site-nav');

if (menuButton && siteNav) {
  const mobileNavQuery = window.matchMedia('(max-width: 760px)');
  const firstNavLink = siteNav.querySelector('a');

  const setMenuOpen = (open, restoreFocus = false) => {
    const nextOpen = open && mobileNavQuery.matches;
    siteNav.classList.toggle('is-open', nextOpen);
    siteNav.hidden = mobileNavQuery.matches && !nextOpen;
    menuButton.setAttribute('aria-expanded', String(nextOpen));
    menuButton.setAttribute('aria-label', nextOpen ? 'Close navigation' : 'Open navigation');

    if (nextOpen) {
      firstNavLink?.focus();
    } else if (restoreFocus) {
      menuButton.focus({ preventScroll: true });
    }
  };

  setMenuOpen(false);
  document.documentElement.classList.add('nav-enhanced');

  menuButton.addEventListener('click', () => {
    setMenuOpen(menuButton.getAttribute('aria-expanded') !== 'true');
  });

  siteNav.querySelectorAll('a').forEach((link) => {
    link.addEventListener('click', () => {
      setMenuOpen(false, true);
    });
  });

  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape' && menuButton.getAttribute('aria-expanded') === 'true') {
      setMenuOpen(false, true);
    }
  });

  document.addEventListener('click', (event) => {
    if (
      menuButton.getAttribute('aria-expanded') === 'true'
      && !menuButton.contains(event.target)
      && !siteNav.contains(event.target)
    ) {
      setMenuOpen(false, siteNav.contains(document.activeElement));
    }
  });

  window.addEventListener('resize', () => {
    const focusWillBeHidden = mobileNavQuery.matches && siteNav.contains(document.activeElement);
    setMenuOpen(false, focusWillBeHidden);
  });
}

const year = document.querySelector('#year');
if (year) year.textContent = new Date().getFullYear();

const revealItems = document.querySelectorAll('.reveal');
const reducedMotionQuery = window.matchMedia('(prefers-reduced-motion: reduce)');

if ('IntersectionObserver' in window && !reducedMotionQuery.matches && revealItems.length > 0) {
  try {
    const revealObserver = new IntersectionObserver((entries, observer) => {
      entries.forEach((entry) => {
        if (!entry.isIntersecting) return;
        entry.target.classList.add('is-visible');
        observer.unobserve(entry.target);
      });
    }, { threshold: 0.12 });

    document.documentElement.classList.add('reveal-enhanced');
    revealItems.forEach((item) => revealObserver.observe(item));
  } catch {
    document.documentElement.classList.remove('reveal-enhanced');
  }
}
