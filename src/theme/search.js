(function() {
  const input = document.querySelector('[data-search-input]');
  const results = document.querySelector('[data-search-results]');
  const empty = document.querySelector('[data-search-empty]');
  if (!input || !results || !empty) return;

  let index = [];
  let loaded = false;
  let userTyped = false;

  function normalize(value) {
    return String(value || '').toLowerCase();
  }

  function isSafeUrl(url) {
    if (typeof url !== 'string' || !url) return false;
    if (url.startsWith('/') || url.startsWith('./') || url.startsWith('../') || url.startsWith('#')) return true;
    try {
      const parsed = new URL(url, window.location.origin);
      return parsed.protocol === 'http:' || parsed.protocol === 'https:';
    } catch {
      return false;
    }
  }

  function clampCodeUnit(str, idx, dir) {
    if (idx <= 0 || idx >= str.length) return idx;
    const code = str.charCodeAt(idx);
    if (code >= 0xdc00 && code <= 0xdfff) return idx + dir;
    return idx;
  }

  function buildSnippet(item, terms) {
    const body = item.body || '';
    const desc = item.description || '';
    const source = body || desc;
    if (!source) return '';
    if (!terms.length) {
      if (desc) return desc;
      const end = clampCodeUnit(body, Math.min(body.length, 180), -1);
      return body.slice(0, end) + (body.length > 180 ? '...' : '');
    }

    const pickSource = (text) => {
      const lower = text.toLowerCase();
      let bestPos = -1;
      for (const term of terms) {
        const idx = lower.indexOf(term);
        if (idx !== -1 && (bestPos === -1 || idx < bestPos)) bestPos = idx;
      }
      return bestPos;
    };

    let text = body;
    let bestPos = pickSource(body);
    if (bestPos === -1 && desc) {
      const descPos = pickSource(desc);
      if (descPos !== -1) {
        text = desc;
        bestPos = descPos;
      }
    }
    if (bestPos === -1) {
      const fallback = desc || body;
      const end = clampCodeUnit(fallback, Math.min(fallback.length, 180), -1);
      return fallback.slice(0, end) + (fallback.length > 180 ? '...' : '');
    }
    const start = clampCodeUnit(text, Math.max(0, bestPos - 60), 1);
    const end = clampCodeUnit(text, Math.min(text.length, start + 200), -1);
    return (start > 0 ? '...' : '') + text.slice(start, end) + (end < text.length ? '...' : '');
  }

  function appendHighlighted(el, text, terms) {
    const str = String(text || '');
    if (!terms.length || !str) {
      el.textContent = str;
      return;
    }
    const unique = [...new Set(terms.filter(Boolean))].sort((a, b) => b.length - a.length);
    if (!unique.length) {
      el.textContent = str;
      return;
    }
    const escaped = unique.map(t => t.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
    const re = new RegExp(escaped.join('|'), 'gi');
    let last = 0;
    for (const match of str.matchAll(re)) {
      if (match.index > last) el.appendChild(document.createTextNode(str.slice(last, match.index)));
      const mark = document.createElement('mark');
      mark.textContent = match[0];
      el.appendChild(mark);
      last = match.index + match[0].length;
    }
    if (last < str.length) el.appendChild(document.createTextNode(str.slice(last)));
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
    results.replaceChildren();
    empty.hidden = items.length !== 0;
    const frag = document.createDocumentFragment();
    for (const item of items.slice(0, 30)) {
      const li = document.createElement('li');
      const a = document.createElement('a');
      a.href = isSafeUrl(item.url) ? item.url : '#';
      appendHighlighted(a, item.title, terms);
      const h3 = document.createElement('h3');
      h3.appendChild(a);
      const meta = document.createElement('div');
      meta.className = 'meta';
      meta.textContent = [item.section, item.date].filter(Boolean).join(' · ');
      const p = document.createElement('p');
      p.className = 'description';
      appendHighlighted(p, buildSnippet(item, terms), terms);
      li.append(h3, meta, p);
      frag.appendChild(li);
    }
    results.appendChild(frag);
  }

  function search(query) {
    if (!loaded) return;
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

  fetch(input.dataset.searchIndex || '/search-index.json')
    .then(r => {
      if (!r.ok) throw new Error(r.status);
      return r.json();
    })
    .then(data => {
      if (!Array.isArray(data)) throw new Error('Invalid search index');
      index = data;
      loaded = true;
      if (!userTyped && !input.value) {
        const initial = new URLSearchParams(window.location.search).get('q') || '';
        if (initial) input.value = initial;
      }
      search(input.value);
    })
    .catch(() => {
      empty.hidden = false;
      empty.textContent = 'Could not load search index.';
    });

  let timer;
  input.addEventListener('input', () => {
    userTyped = true;
    clearTimeout(timer);
    timer = setTimeout(() => search(input.value), 60);
  });
})();
