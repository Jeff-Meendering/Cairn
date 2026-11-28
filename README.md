# Cairn

<p align="center">
  <img src="assets/mascot.png" alt="Cairn" width="200">
</p>

<p align="center">
  A fast, Hugo-style static site generator written in pure Zig.<br>
  Single binary, zero runtime dependencies, batteries included.
</p>

## Highlights

- **Hugo-familiar project layout:** `cairn.toml`, `content/`, `layouts/`, `static/`, `data/`, `themes/`, and `public/`.
- **Real parsers:** Pure-Zig TOML, YAML, and JSON parsers powering `cairn.toml`, frontmatter (`+++`, `---`, `{`), and `data/*`.
- **Clean template engine:** Jinja/Tera-style syntax (`{{ expr }}`, `{% tag %}`), template inheritance (`extends`/`block`/`super()`), partials (`include`), macros, auto-HTML-escaping with `| safe`, inline conditionals (`a if cond else b`), tests (`x is defined`), 40+ filters, and line/column diagnostics that name the right template.
- **Spec-compliant Markdown:** Passes all 652 examples of the CommonMark 0.31.2 specification (checked on every test run), plus GFM tables, task lists, strikethrough, autolinks and footnotes. Headings get deterministic anchor IDs (or an explicit `## Title {#id}`) and a structured TOC (`page.toc`); `<!--more-->` marks the summary.
- **Shortcodes that cannot break the page:** Hugo-style `{{< figure ... >}}` and `{{% callout %}}...{{% /callout %}}`. Their output is never re-parsed as Markdown.
- **Images handled for you:** Every Markdown image gets its real `width` and `height` (no layout shift) plus lazy loading. Set `image_max_width = 1600` and oversized PNG/JPEG files are published as resized copies; add `image_format = "webp"` and photos are served as WebP. All in pure Zig with no external tools; `resize(path, width)` does the same from templates.
- **Multilingual:** Name a file `post.fr.md` and it becomes the French version, with its own URL tree, language switcher, `hreflang` links and translated interface strings.
- **Links that just work:** Link to `other-post.md` or `../img/chart.png` relative to the source file and Cairn rewrites it to the published URL. A link to a page that does not exist is reported at build time.
- **Deploy anywhere, including sub-paths:** Set `base_url = "https://user.github.io/project/"` and every generated URL, asset, feed, and Markdown link is prefixed correctly.
- **Build-time syntax highlighting:** Pure-Zig lexers for about 25 languages (Zig, C-family, Rust, Go, JS/TS, Python, Ruby, Lua, shell, SQL, HTML, CSS, JSON, TOML, YAML, diff, …) emitting CSS-class spans with zero client-side JavaScript.
- **Batteries included:** Leaf & branch page bundles, page resources, custom taxonomies, pagination, section prev/next & related pages, alias redirects, RSS (site + per-section), `sitemap.xml`, `robots.txt`, on-demand asset fingerprinting (`fingerprint(path)`), full-text `search-index.json`, and a live-reload dev server with an in-browser error overlay.
- **Fast and correct by design:** Every stage (reading, Markdown, templates, writing, copying) runs on a worker pool with per-thread arenas. Output files are rewritten only when their bytes change, so rebuilds are cheap and can never leave stale pages behind.
- **Helpful when things go wrong:** Unknown config keys, wrong value types, invalid dates, two pages writing the same file, URLs that escape the output directory, broken internal links, and unknown shortcodes are all reported with file names.

## Performance

Same content, equivalent templates (lists with pagination, tags, related pages, table of contents, syntax highlighting, RSS, sitemap), best of several runs on a 24-core Linux desktop. Hugo is v0.170.1.

| 5,000 posts (7,500 pages) | Cairn | Hugo |
| :--- | ---: | ---: |
| Full build | **0.09 s** | 2.04 s |
| Full build, `--minify` | **0.09 s** | 2.09 s |
| Rebuild, nothing changed | **0.02 s** | 2.04 s |
| Peak memory | **145 MB** | 1,324 MB |

| 20,000 posts (30,000 pages) | Cairn | Hugo |
| :--- | ---: | ---: |
| Full build | **0.44 s** | 23.8 s |
| Peak memory | **547 MB** | 3,026 MB |

The Cairn binary is 1.5 MB; Hugo's is 60 MB.

Reproduce it (Hugo is picked up from `PATH` or `$HUGO`):

```sh
bench/run.sh 5000
```

`bench/gen.py` writes the content plus a `cairn.toml`, a `hugo.toml` and matching Hugo layouts, so both tools build the same site. Cairn's search index is switched off for the comparison because Hugo has no equivalent. `cairn build --timings` prints how long each stage took, which is the quickest way to see where a slow site spends its time.

## Install

Build from source (requires Zig 0.16+):

```sh
zig build -Doptimize=ReleaseFast
cp zig-out/bin/cairn /usr/local/bin/
```

Or via the installer script:

```sh
curl -fsSL https://raw.githubusercontent.com/Jeff-Meendering/Cairn/main/install.sh | sh
```

## Quick Start

```sh
cairn new site my-site
cd my-site
cairn serve
```

Create new content:

```sh
cairn new blog/my-first-post.md
```

Build for production:

```sh
cairn build --minify
```

## CLI Reference

```sh
cairn [build] [dir]             # Build site into public/ (default)
cairn serve [dir]               # Live-reload dev server at http://127.0.0.1:1313
cairn new site <dir>            # Scaffold a new site (config + sample content)
cairn new <section/slug.md>     # Create a new Markdown page with frontmatter
cairn new layouts               # Copy the built-in theme into layouts/ to customise it
cairn import hugo <dir> [dest]  # Convert a Hugo site
cairn clean [dir]               # Remove public/ and .cairn-dev/ (only if Cairn generated them)
cairn version                   # Print the version
```

### Flags

| Flag | Description |
| :--- | :--- |
| `-o, --out <dir>` | Output directory (default: `public`) |
| `-D, --build-drafts` | Include content marked `draft = true` |
| `-F, --build-future` | Include content with a future `date` / `publish_date` |
| `--base-url <url>` | Override `base_url` from `cairn.toml` |
| `--minify` | Minify generated HTML (whitespace-safe: never joins words) |
| `--force` | Rewrite every file, ignoring the build cache |
| `-j, --jobs <n>` | Worker threads (default: one per CPU) |
| `--timings` | Show how long each build stage took |
| `-q, --quiet` | Only print warnings and errors |
| `-p, --port <port>` | Dev server port (default: `1313`) |
| `--host <address>` | Dev server bind address (default: `127.0.0.1`; `0.0.0.0` to open the site from a phone) |

### How rebuilds work

Cairn records a hash of every file it writes in `public/.cairn-manifest`.

- If no input changed since the last build, the build exits immediately.
- Otherwise everything is re-rendered (that is the fast part) and each output is compared with what is already on disk. Only files whose content changed are written, so modification times stay meaningful for `rsync`, CDNs, and deploy tools.
- Files that are no longer produced (a deleted post, a renamed tag) are removed, along with any directories that become empty.

Because skipping is decided by comparing output, not by guessing dependencies, a change to one post always reaches every list, feed, and tag page that shows it.

## Templates at a Glance

```jinja
{% extends "baseof.html" %}
{% block main %}
  <h1>{{ page.title }}</h1>
  {% for post in site.pages | where("section", "blog") | limit(5) %}
    <a href="{{ post.url }}">{{ post.title }}</a>
    <time>{{ post.date | date("%B %e, %Y") }}</time>
  {% else %}
    <p>No posts yet.</p>
  {% endfor %}
  <link rel="stylesheet" href="{{ fingerprint('css/style.css') }}">
  <a href="{{ '/about/' | rel_url }}">About</a>
{% endblock %}
```

| Kind | Available |
| :--- | :--- |
| Page | `title` `url` `permalink` `kind` `path` `section` `section_url` `date` `lastmod` `description` `summary` `content` `plain` `toc` `word_count` `reading_time` `params` `resources` `prev` `next` `related`, plus one list per taxonomy (`page.tags`) |
| Site | `title` `base_url` `base_path` `language` `params` `data` `menus` `pages` `sections` `taxonomies` `home` |
| Lists | `paginator.pages` `page_number` `total_pages` `total_items` `prev` `next` |
| Strings | `upper` `lower` `title` `capitalize` `trim` `truncate(n)` `replace(a, b)` `split(sep)` `slugify` `urlencode` `plainify` `markdownify` `escape` `safe` `starts_with` `ends_with` `word_count` |
| Collections | `length` `first` `last` `reverse` `slice(a, b)` `limit(n)` `sort_by(field)` `where(field, op, value)` `group_by(field)` `unique` `join(sep)` `keys` `values` `contains` |
| Values | `default(x)` `date(fmt)` `jsonify` `int` `float` `string` `abs` `round` `pluralize(one, many)` |
| URLs | `rel_url` `lang_url` `abs_url` `fingerprint(path)` |
| Functions | `range(n)` `t("key")` `image(path)` `resize(path, width[, "webp"])` `super()` and your own macros |
| Tests | `is defined` `is none` `is empty` `is string` `is number` `is list` `is map` `is odd` `is even` (all accept `is not`) |

### Macros

Define a reusable fragment once, in any template, and call it from every other one:

```jinja
{# layouts/macros.html #}
{% macro card(post, class="card") %}
<a class="{{ class }}" href="{{ post.url }}">
  <h3>{{ post.title }}</h3>
  {{ post.summary | safe }}
</a>
{% endmacro %}
```

```jinja
{% for post in paginator.pages %}{{ card(post) }}{% endfor %}
{{ card(page.next, class="card next") }}
```

## Multilingual Sites

Add a `[languages]` table and name translated files with the language code. Nothing else changes.

```toml
default_language = "en"

[languages.en]
name = "English"

[languages.fr]
name = "Français"
title = "Mon site"          # title, description, author, params and menus can be overridden
```

```text
content/
├── about.md                # /about/
├── about.fr.md             # /fr/about/
└── blog/hello/
    ├── index.md            # /blog/hello/
    ├── index.fr.md         # /fr/blog/hello/
    └── photo.jpg           # published once, shared by both
```

- The default language lives at the root; every other language gets its own tree under `/<code>/` with its own lists, tags, feed and search index.
- `page.translations` lists the same page in other languages (the built-in theme emits `hreflang` links from it); `page.languages` drives a language switcher that lands on the translated page when there is one.
- Interface strings live in `i18n/<code>.toml` (`read_more = "Lire la suite"`) and are used as `{{ t("read_more") }}`. Missing keys fall back to the default language.
- A link to `other.md` from a French page goes to the French version when it exists.
- Use `{{ '/tags/' | lang_url }}` for hand-written links that should stay inside the current language.
- Prefer one directory per language? Set `content_dir` and skip the file-name suffixes. The directory is not part of the URL:

  ```toml
  [languages.en]
  content_dir = "content/en"    # content/en/about.md -> /about/
  [languages.fr]
  content_dir = "content/fr"    # content/fr/about.md -> /fr/about/
  ```

- Any layout, partial or shortcode can have a per-language variant: `partials/footer.fr.html` is used instead of `partials/footer.html` on French pages.

## Images

Markdown images need no extra syntax:

```markdown
![Sunset over the bay](sunset.jpg)
```

```html
<img src="/blog/trip/sunset.1600w.jpg" alt="Sunset over the bay" width="1600" style="aspect-ratio:1600/1067" loading="lazy" decoding="async">
```

- The size is read from the file (PNG, JPEG, GIF, WebP) and written as a width plus an aspect ratio, so the browser reserves the right space before the image loads and nothing jumps. It needs no CSS on your side: the image still scales down correctly under a plain `max-width: 100%`. Turn it off with `image_dimensions = false`.
- With `image_max_width = 1600` in `cairn.toml`, any PNG or JPEG wider than that is published as a resized copy next to the original (`sunset.1600w.jpg`); smaller images are left alone. `image_quality` (default `82`) sets the JPEG quality.
- With `image_format = "webp"`, JPEG photos are published as WebP (`sunset.1600w.webp`), typically 25-45% smaller at the same quality. PNG files stay PNG, because they are lossless.
- In templates, `resize(path, width)` returns `{ url, width, height }` for a resized copy and `image(path)` the same for the original. `path` is a file under `static/` (`"img/hero.jpg"`) or the `url` of a page resource. A third argument, `resize(path, width, "webp")`, converts any PNG or JPEG to WebP.

```jinja
{% set hero = resize("img/hero.jpg", 1200) %}
<img src="{{ hero.url }}" width="{{ hero.width }}" style="aspect-ratio:{{ hero.width }}/{{ hero.height }}" alt="">
```

Resizing runs in parallel, keeps colour profiles and EXIF orientation, and is skipped on later builds unless the source image changes. A 12-megapixel JPEG takes about 0.1 s the first time. WebP output does not carry an embedded colour profile, so keep wide-gamut photos as JPEG. AVIF is not generated: an AV1 encoder would be several times the size of Cairn itself.

## Search
## Search

`search-index.json` is generated at build time and the built-in search page works without any service or dependency. Titles, headings, tags and descriptions are always indexed in full. Page bodies are indexed in full too until the index would exceed `search_max_kb` (default `2048`); beyond that each body is trimmed evenly, so a 10-page blog gets complete full-text search and a 10,000-page site still loads quickly. Set `search_max_kb = 0` for no limit or `enable_search = false` to turn it off.

## Migrating from Hugo

```sh
cairn import hugo path/to/hugo-site my-site
cd my-site && cairn serve
```

The importer converts the configuration (title, base URL, params, menus, taxonomies, pagination, languages), copies `content/`, `static/`, `data/` and `i18n/`, and rewrites `ref`/`relref` shortcodes into plain relative links and `highlight` shortcodes into fenced code blocks. Front matter needs no changes. Go templates cannot be translated automatically, so the site comes up with Cairn's built-in theme and the importer lists exactly what is left to port: custom layouts and any shortcodes without a Cairn template.

## Project Layout
## Project Layout

```text
my-site/
├── cairn.toml              # Site configuration ([params], [taxonomies], [[menus.*]])
├── content/
│   ├── _index.md           # Home page content
│   └── blog/
│       ├── _index.md       # Branch bundle (section metadata)
│       └── hello/
│           ├── index.md    # Leaf bundle
│           └── diagram.svg # Page resource, published next to the page
├── layouts/                # Optional. Overrides the built-in theme (`cairn new layouts` copies it here)
│   ├── baseof.html         # Base layout with {% block %} slots
│   ├── index.html          # Home template
│   ├── list.html           # Section list template
│   ├── single.html         # Single page template
│   ├── taxonomy.html       # Taxonomy overview template
│   ├── term.html           # Taxonomy term listing template
│   ├── 404.html            # Not found page
│   ├── partials/           # Reusable includes
│   └── shortcodes/         # Shortcode templates
├── data/                   # .toml, .yaml, .json exposed as site.data.*
├── i18n/                   # Optional interface strings per language (fr.toml, ...)
├── static/                 # Copied verbatim to output root
├── themes/<name>/          # Optional theme fallback for layouts/ and static/
└── public/                 # Generated static site
```

## Example Site

Explore [examples/starter-site](examples/starter-site) and build it with:

```sh
zig build run -- build examples/starter-site
```

## Deploy

Cairn outputs plain static files to `public/`. Set your host's build command to `cairn build --minify` and publish directory to `public`.

For a site served from a sub-path (GitHub Pages project sites, for example), put the full URL in `cairn.toml` or pass it at build time:

```sh
cairn build --minify --base-url https://user.github.io/project/
```

Use `{{ '/some/path/' | rel_url }}` for hand-written links in your own layouts so they pick up the sub-path too.

## Development

```sh
zig build test                        # unit, end-to-end, and smoke-fuzz tests
zig build -Doptimize=ReleaseFast      # optimized binary in zig-out/bin/
zig build release                     # cross-compile every release target
```
