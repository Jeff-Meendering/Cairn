// Cairn Search - client-side full-text search with keyboard navigation
(function() {
  const input = document.querySelector('[data-search-input]');
  const results = document.querySelector('[data-search-results]');
  const empty = document.querySelector('[data-search-empty]');
  if (!input || !results || !empty) return;

  let index = [];
  let activeIndex = -1;

  function normalize(value) {
    return String(value || '').toLowerCase().normalize('NFD').replace(/[\u0300-\u036f]/g, '');
  }

  function highlight(text, terms) {
    if (!text || !terms.length) return escapeHtml(text || '');
    let result = escapeHtml(text);
    for (const term of terms) {
      const re = new RegExp('(' + term.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + ')', 'gi');
      result = result.replace(re, '<mark>$1</mark>');
    }
    return result;
  }

  function escapeHtml(str) {
    return str.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  }

  function render(items, terms) {
    results.innerHTML = '';
    empty.hidden = items.length !== 0;
    activeIndex = -1;
    const fragment = document.createDocumentFragment();
    for (const item of items.slice(0, 30)) {
      const li = document.createElement('li');
      li.setAttribute('role', 'option');
      const title = document.createElement('a');
      title.className = 'search-hit-title';
      title.href = '../' + item.url;
      title.innerHTML = highlight(item.title, terms);
      const path = document.createElement('div');
      path.className = 'search-hit-path';
      path.textContent = item.path;
      const desc = document.createElement('p');
      desc.className = 'description';
      const descText = item.description || item.excerpt || '';
      desc.innerHTML = highlight(descText.slice(0, 160), terms);
      li.append(title, path, desc);
      fragment.append(li);
    }
    results.append(fragment);
  }

  function score(item, terms) {
    const title = normalize(item.title);
    const path = normalize(item.path);
    const tags = normalize((item.tags || []).join(' '));
    const desc = normalize(item.description || '');
    const body = normalize(item.excerpt || '');
    let s = 0;
    for (const term of terms) {
      const inTitle = title.includes(term);
      const inPath = path.includes(term);
      const inTags = tags.includes(term);
      const inDesc = desc.includes(term);
      const inBody = body.includes(term);
      if (!inTitle && !inPath && !inTags && !inDesc && !inBody) return -1;
      if (inTitle) s += 20;
      if (title === term) s += 30;
      if (title.startsWith(term)) s += 10;
      if (inTags) s += 8;
      if (inPath) s += 4;
      if (inDesc) s += 3;
      if (inBody) s += 1;
    }
    return s;
  }

  function search(query) {
    const q = normalize(query).trim();
    if (!q) {
      render(index.slice(0, 15), []);
      updateUrl('');
      return;
    }
    const terms = q.split(/\s+/).filter(Boolean);
    const scored = [];
    for (const item of index) {
      const s = score(item, terms);
      if (s > 0) scored.push({ item, score: s });
    }
    scored.sort((a, b) => b.score - a.score);
    render(scored.map(x => x.item), terms);
    updateUrl(query);
  }

  function updateUrl(query) {
    const url = new URL(window.location);
    if (query) {
      url.searchParams.set('q', query);
    } else {
      url.searchParams.delete('q');
    }
    history.replaceState(null, '', url);
  }

  function getInitialQuery() {
    const params = new URLSearchParams(window.location.search);
    return params.get('q') || '';
  }

  // Keyboard navigation
  input.addEventListener('keydown', e => {
    const items = results.querySelectorAll('li');
    if (!items.length) return;
    if (e.key === 'ArrowDown') {
      e.preventDefault();
      activeIndex = Math.min(activeIndex + 1, items.length - 1);
      updateActive(items);
    } else if (e.key === 'ArrowUp') {
      e.preventDefault();
      activeIndex = Math.max(activeIndex - 1, -1);
      updateActive(items);
    } else if (e.key === 'Enter' && activeIndex >= 0) {
      e.preventDefault();
      const link = items[activeIndex].querySelector('a');
      if (link) link.click();
    }
  });

  function updateActive(items) {
    items.forEach((li, i) => {
      li.classList.toggle('active', i === activeIndex);
      if (i === activeIndex) li.scrollIntoView({ block: 'nearest' });
    });
  }

  // Initialize with URL query parameter
  const initialQuery = getInitialQuery();
  if (initialQuery) input.value = initialQuery;

  fetch('../search-index.json')
    .then(r => r.json())
    .then(data => {
      index = data;
      search(input.value);
    })
    .catch(() => {
      empty.hidden = false;
      empty.textContent = 'Search index could not be loaded.';
    });

  let debounceTimer;
  input.addEventListener('input', () => {
    clearTimeout(debounceTimer);
    debounceTimer = setTimeout(() => search(input.value), 80);
  });
})();
