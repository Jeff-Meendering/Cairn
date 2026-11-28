// Cairn Full-Text Search
(function() {
  const input = document.querySelector('[data-search-input]');
  const results = document.querySelector('[data-search-results]');
  const empty = document.querySelector('[data-search-empty]');
  if (!input || !results || !empty) return;

  let index = [];

  function normalize(value) {
    return String(value || '').toLowerCase();
  }

  function escapeHtml(str) {
    return String(str || '')
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  function buildSnippet(body, terms) {
    if (!body) return '';
    const lower = body.toLowerCase();
    let bestPos = -1;
    for (const term of terms) {
      const idx = lower.indexOf(term);
      if (idx !== -1 && (bestPos === -1 || idx < bestPos)) bestPos = idx;
    }
    if (bestPos === -1) return body.slice(0, 180) + (body.length > 180 ? '...' : '');
    const start = Math.max(0, bestPos - 60);
    const end = Math.min(body.length, start + 200);
    const prefix = start > 0 ? '...' : '';
    const suffix = end < body.length ? '...' : '';
    return prefix + body.slice(start, end) + suffix;
  }

  function highlight(text, terms) {
    let out = escapeHtml(text);
    for (const term of terms) {
      if (!term) continue;
      const re = new RegExp('(' + term.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + ')', 'gi');
      out = out.replace(re, '<mark>$1</mark>');
    }
    return out;
  }

  function score(item, terms) {
    const title = normalize(item.title);
    const section = normalize(item.section);
    const tags = normalize((item.tags || []).join(' '));
    const headings = normalize((item.headings || []).join(' '));
    const desc = normalize(item.description);
    const body = normalize(item.body);
    let total = 0;
    for (const term of terms) {
      const inTitle = title.includes(term);
      const inTags = tags.includes(term);
      const inHeadings = headings.includes(term);
      const inDesc = desc.includes(term);
      const inSection = section.includes(term);
      const inBody = body.includes(term);
      if (!inTitle && !inTags && !inHeadings && !inDesc && !inSection && !inBody) return -1;
      if (inTitle) total += 25;
      if (inHeadings) total += 12;
      if (inTags) total += 10;
      if (inDesc) total += 6;
      if (inSection) total += 4;
      if (inBody) total += 2;
    }
    return total;
  }

  function render(items, terms) {
    results.innerHTML = '';
    empty.hidden = items.length !== 0;
    const frag = document.createDocumentFragment();
    for (const item of items.slice(0, 30)) {
      const li = document.createElement('li');
      const a = document.createElement('a');
      a.href = item.url;
      a.innerHTML = highlight(item.title, terms);
      const h3 = document.createElement('h3');
      h3.appendChild(a);
      const meta = document.createElement('div');
      meta.className = 'meta';
      meta.textContent = [item.section, item.date].filter(Boolean).join(' · ');
      const p = document.createElement('p');
      p.className = 'description';
      const snippet = terms.length ? buildSnippet(item.body || item.description, terms) : (item.description || (item.body || '').slice(0, 180));
      p.innerHTML = highlight(snippet, terms);
      li.append(h3, meta, p);
      frag.appendChild(li);
    }
    results.appendChild(frag);
  }

  function search(query) {
    const q = normalize(query).trim();
    if (!q) {
      render(index.slice(0, 15), []);
      return;
    }
    const terms = q.split(/\s+/).filter(Boolean);
    const matches = [];
    for (const item of index) {
      const s = score(item, terms);
      if (s > 0) matches.push({ item, s });
    }
    matches.sort((a, b) => b.s - a.s);
    render(matches.map(m => m.item), terms);
  }

  // The index URL is provided by the template so the search works under a sub-path.
  fetch(input.dataset.searchIndex || '/search-index.json')
    .then(r => r.json())
    .then(data => {
      index = data;
      const params = new URLSearchParams(window.location.search);
      const initial = params.get('q') || '';
      if (initial) input.value = initial;
      search(input.value);
    })
    .catch(() => {
      empty.hidden = false;
      empty.textContent = 'Could not load search index.';
    });

  let timer;
  input.addEventListener('input', () => {
    clearTimeout(timer);
    timer = setTimeout(() => search(input.value), 60);
  });
})();
