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
- **Clean template engine:** Jinja/Tera-style syntax (`{{ expr }}`, `{% tag %}`), template inheritance (`extends`/`block`/`super()`), partials (`include`), auto-HTML-escaping with `| safe`, built-in filters, and line/column diagnostics.
- **CommonMark + GFM + Shortcodes:** Headings with deterministic anchor IDs & structured TOC (`page.toc`), nested lists, task lists, nested blockquotes, aligned GFM tables, footnotes, `<!--more-->` summaries, and Hugo-style shortcodes (`{{< figure ... >}}`, `{{< callout >}}...{{< /callout >}}`).
- **Build-time syntax highlighting:** Pure-Zig token-based lexer emitting CSS-class spans with zero client-side highlighter JavaScript.
- **Batteries included:** Leaf & branch page bundles, custom taxonomies, pagination, section prev/next & related pages, alias redirects, RSS (site + per-section), `sitemap.xml`, `robots.txt`, asset fingerprinting (`fingerprint(path)`), full-text `search-index.json`, and a live-reload dev server.
- **Fast by design:** Parallel worker rendering with per-task arena allocators and dependency-aware incremental builds.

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
cairn dev [dir]                 # Alias for serve
cairn new site <dir>            # Scaffold a starter site
cairn new <section/slug.md>     # Create a new Markdown page with frontmatter
cairn clean [dir]               # Safely delete Cairn output directory
```

### Flags

| Flag | Description |
| :--- | :--- |
| `-o, --out <dir>` | Output directory (default: `public`) |
| `-D, --build-drafts` | Include content marked `draft = true` |
| `-F, --build-future` | Include content with future publish dates |
| `--base-url <url>` | Override `base_url` from `cairn.toml` |
| `--minify` | Minify generated HTML output |
| `-p, --port <port>` | Dev server port (default: `1313`) |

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
│           └── diagram.svg # Colocated asset copied alongside page
├── layouts/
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
