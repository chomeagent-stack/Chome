/* CHOMEDICINE · Research Factory — shared behaviour (no dependencies) */
(function () {
  'use strict';

  var reduceMotion = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  /* ---------- Sticky header state ---------- */
  var header = document.querySelector('.site-header');
  function onScroll() {
    if (!header) return;
    header.classList.toggle('is-scrolled', window.scrollY > 8);
  }
  window.addEventListener('scroll', onScroll, { passive: true });
  onScroll();

  /* ---------- Mobile navigation ---------- */
  var toggle = document.querySelector('.nav-toggle');
  var panel = document.querySelector('.mobile-panel');
  if (toggle && panel) {
    toggle.addEventListener('click', function () {
      var open = toggle.getAttribute('aria-expanded') === 'true';
      toggle.setAttribute('aria-expanded', String(!open));
      panel.classList.toggle('is-open', !open);
      document.body.style.overflow = !open ? 'hidden' : '';
    });
    panel.querySelectorAll('a').forEach(function (a) {
      a.addEventListener('click', function () {
        toggle.setAttribute('aria-expanded', 'false');
        panel.classList.remove('is-open');
        document.body.style.overflow = '';
      });
    });
    window.addEventListener('keydown', function (e) {
      if (e.key === 'Escape' && panel.classList.contains('is-open')) {
        toggle.setAttribute('aria-expanded', 'false');
        panel.classList.remove('is-open');
        document.body.style.overflow = '';
        toggle.focus();
      }
    });
  }

  /* ---------- Reveal on scroll ---------- */
  var revealables = document.querySelectorAll('.reveal');
  if (revealables.length) {
    if (reduceMotion || !('IntersectionObserver' in window)) {
      revealables.forEach(function (el) { el.classList.add('is-in'); });
    } else {
      var io = new IntersectionObserver(function (entries) {
        entries.forEach(function (entry) {
          if (entry.isIntersecting) {
            entry.target.classList.add('is-in');
            io.unobserve(entry.target);
          }
        });
      }, { rootMargin: '0px 0px -8% 0px', threshold: 0.08 });
      revealables.forEach(function (el) { io.observe(el); });
    }
  }

  /* ---------- Research Factory: the line runs ---------- */
  var factoryCards = Array.prototype.slice.call(document.querySelectorAll('.factory-card'));
  if (factoryCards.length) {
    var active = 0;
    var paused = false;
    var timer = null;
    var setActive = function (i) {
      active = (i + factoryCards.length) % factoryCards.length;
      factoryCards.forEach(function (c, k) {
        c.classList.toggle('is-active', k === active);
        c.setAttribute('aria-selected', k === active ? 'true' : 'false');
      });
    };
    setActive(0);
    if (!reduceMotion) {
      timer = window.setInterval(function () { if (!paused) setActive(active + 1); }, 4200);
      factoryCards.forEach(function (c, i) {
        c.addEventListener('mouseenter', function () { paused = true; setActive(i); });
        c.addEventListener('mouseleave', function () { paused = false; });
        c.addEventListener('click', function () { paused = true; setActive(i); });
        c.addEventListener('keydown', function (e) {
          if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); setActive(i); }
        });
      });
      window.addEventListener('pagehide', function () { if (timer) window.clearInterval(timer); });
    }
  }

  /* ---------- Pipeline filters ---------- */
  var pcards = Array.prototype.slice.call(document.querySelectorAll('.pcard'));
  var filterButtons = Array.prototype.slice.call(document.querySelectorAll('.fbtn'));
  var countEl = document.querySelector('.result-count');
  if (pcards.length && filterButtons.length) {
    var state = { area: 'all', stage: 'all' };
    var apply = function () {
      var shown = 0;
      pcards.forEach(function (card) {
        var areas = (card.getAttribute('data-area') || '').split(' ');
        var stages = (card.getAttribute('data-stage') || '').split(' ');
        var okArea = state.area === 'all' || areas.indexOf(state.area) !== -1;
        var okStage = state.stage === 'all' || stages.indexOf(state.stage) !== -1;
        var show = okArea && okStage;
        card.classList.toggle('is-hidden', !show);
        if (show) shown++;
      });
      if (countEl) {
        countEl.textContent = shown + ' of ' + pcards.length + ' programmes';
      }
    };
    filterButtons.forEach(function (btn) {
      btn.addEventListener('click', function () {
        var group = btn.getAttribute('data-group');
        state[group] = btn.getAttribute('data-value');
        filterButtons.forEach(function (b) {
          if (b.getAttribute('data-group') === group) {
            b.setAttribute('aria-pressed', String(b === btn));
          }
        });
        apply();
      });
    });
    apply();
  }

  /* ---------- News filter ---------- */
  var newsItems = Array.prototype.slice.call(document.querySelectorAll('.news-item[data-cat]'));
  var newsButtons = Array.prototype.slice.call(document.querySelectorAll('.filters .fbtn'));
  if (newsItems.length && newsButtons.length) {
    newsButtons.forEach(function (btn) {
      btn.addEventListener('click', function () {
        var value = btn.getAttribute('data-value');
        newsButtons.forEach(function (b) { b.setAttribute('aria-pressed', String(b === btn)); });
        newsItems.forEach(function (item) {
          item.hidden = !(value === 'all' || item.getAttribute('data-cat') === value);
        });
      });
    });
  }

  /* ---------- Contact: compose an email, store nothing ---------- */
  var form = document.querySelector('form[data-mailto]');
  if (form) {
    form.addEventListener('submit', function (e) {
      e.preventDefault();
      var to = form.getAttribute('data-mailto');
      var get = function (name) {
        var el = form.querySelector('[name="' + name + '"]');
        return el ? el.value.trim() : '';
      };
      var subject = 'Website enquiry — ' + (get('topic') || 'General');
      var lines = [
        'Name: ' + get('name'),
        'Organisation: ' + get('org'),
        'Email: ' + get('email'),
        'Topic: ' + get('topic'),
        '',
        get('message')
      ];
      var href = 'mailto:' + to +
        '?subject=' + encodeURIComponent(subject) +
        '&body=' + encodeURIComponent(lines.join('\n'));
      window.location.href = href;
      var status = form.querySelector('.form-status');
      if (status) {
        status.textContent = 'Opening your email app with this message ready to send. If nothing opens, write to ' + to + '.';
        status.classList.add('is-on');
      }
    });
  }

  /* ---------- Year ---------- */
  document.querySelectorAll('[data-year]').forEach(function (el) {
    el.textContent = String(new Date().getFullYear());
  });
})();
