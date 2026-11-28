pub const default_style_css = @embedFile("theme/style.css");
pub const default_search_js = @embedFile("theme/search.js");

pub const NamedTemplate = struct {
    name: []const u8,
    source: []const u8,
};

pub const default_templates: []const NamedTemplate = &.{
    .{ .name = "baseof.html", .source = baseof_html },
    .{ .name = "partials/header.html", .source = header_html },
    .{ .name = "partials/footer.html", .source = footer_html },
    .{ .name = "index.html", .source = index_html },
    .{ .name = "list.html", .source = list_html },
    .{ .name = "single.html", .source = single_html },
    .{ .name = "taxonomy.html", .source = taxonomy_html },
    .{ .name = "term.html", .source = term_html },
    .{ .name = "404.html", .source = not_found_html },
    .{ .name = "search.html", .source = search_html },
    .{ .name = "shortcodes/figure.html", .source = shortcode_figure_html },
    .{ .name = "shortcodes/callout.html", .source = shortcode_callout_html },
    .{ .name = "shortcodes/youtube.html", .source = shortcode_youtube_html },
};

pub const baseof_html =
    \\<!doctype html>
    \\<html lang="{{ site.language | default('en') }}">
    \\<head>
    \\  <meta charset="utf-8">
    \\  <meta name="viewport" content="width=device-width, initial-scale=1">
    \\  <title>{% block title %}{% if page.title and page.title != site.title %}{{ page.title }} · {{ site.title }}{% else %}{{ site.title }}{% endif %}{% endblock %}</title>
    \\  {% if page.description or site.description %}<meta name="description" content="{{ page.description | default(site.description) }}">{% endif %}
    \\  {% if site.base_url %}<link rel="canonical" href="{{ page.url | abs_url }}">{% endif %}
    \\  <meta property="og:title" content="{{ page.title | default(site.title) }}">
    \\  <meta property="og:type" content="{{ 'article' if page.kind == 'page' else 'website' }}">
    \\  {% if page.description or site.description %}<meta property="og:description" content="{{ page.description | default(site.description) }}">{% endif %}
    \\  {% if site.base_url %}<meta property="og:url" content="{{ page.url | abs_url }}">{% endif %}
    \\  {% for tr in page.translations %}<link rel="alternate" hreflang="{{ tr.lang }}" href="{{ tr.url | abs_url }}">
    \\  {% endfor %}<meta name="generator" content="Cairn">
    \\  {% if site.enable_rss %}<link rel="alternate" type="application/rss+xml" title="{{ site.title }}" href="{{ '/rss.xml' | lang_url | abs_url }}">{% endif %}
    \\  <link rel="stylesheet" href="{{ fingerprint('css/style.css') }}">
    \\  {% block head %}{% endblock %}
    \\</head>
    \\<body>
    \\  {% include "partials/header.html" %}
    \\  <main id="content">
    \\    {% block main %}{% endblock %}
    \\  </main>
    \\  {% include "partials/footer.html" %}
    \\</body>
    \\</html>
    \\
;

pub const header_html =
    \\<header class="site-header">
    \\  <nav class="site-nav" aria-label="Primary">
    \\    <a class="site-title" href="{{ site.home_url }}">{{ site.title }}</a>
    \\    <div class="nav-links">
    \\      {% if site.menus.main -%}
    \\        {% for item in site.menus.main -%}
    \\          <a href="{{ item.url | lang_url }}">{{ item.name }}</a>
    \\        {%- endfor %}
    \\      {%- else -%}
    \\        <a href="{{ site.home_url }}">{{ t("home", "Home") }}</a>
    \\        {% for sec in site.sections -%}
    \\          <a href="{{ sec.url }}">{{ sec.title }}</a>
    \\        {%- endfor %}
    \\        {% if site.taxonomies.tags %}<a href="{{ '/tags/' | lang_url }}">{{ t("tags", "Tags") }}</a>{% endif %}
    \\      {%- endif %}
    \\      {% if site.enable_search %}<a href="{{ '/search/' | lang_url }}">{{ t("search", "Search") }}</a>{% endif %}
    \\      {% for l in page.languages | default(site.languages) %}{% if not l.current %}<a class="lang" href="{{ l.url }}" hreflang="{{ l.code }}">{{ l.name }}</a>{% endif %}{% endfor %}
    \\    </div>
    \\  </nav>
    \\</header>
    \\
;

pub const footer_html =
    \\<footer class="site-footer">
    \\  <span>{% if site.author %}&copy; {{ site.author }} · {% endif %}Built with <a href="https://github.com/Jeff-Meendering/Cairn">Cairn</a></span>
    \\  <span>{% if site.enable_rss %}<a href="{{ '/rss.xml' | lang_url }}">RSS</a>{% endif %}</span>
    \\</footer>
    \\
;

pub const index_html =
    \\{% extends "baseof.html" %}
    \\{% block main %}
    \\<section class="card">
    \\  <h1>{{ page.title | default(site.title) }}</h1>
    \\  {% if page.content %}<div class="intro">{{ page.content | safe }}</div>{% elif site.description %}<p class="description">{{ site.description }}</p>{% endif %}
    \\  {% if paginator.pages | length > 0 %}
    \\  <ul class="post-list">
    \\    {% for post in paginator.pages %}
    \\    <li>
    \\      <h2><a href="{{ post.url }}">{{ post.title }}</a></h2>
    \\      <div class="post-meta">
    \\        {% if post.date %}<time datetime="{{ post.date | date('%Y-%m-%d') }}">{{ post.date | date('%B %e, %Y') }}</time>{% endif %}
    \\        {% if post.section %}<span><a href="{{ post.section_url }}">{{ post.section | title }}</a></span>{% endif %}
    \\        {% if post.reading_time > 0 %}<span>{{ post.reading_time }} min read</span>{% endif %}
    \\      </div>
    \\      {% if post.summary %}<div class="description">{{ post.summary | safe }}</div>{% endif %}
    \\    </li>
    \\    {% endfor %}
    \\  </ul>
    \\  {% if paginator.total_pages > 1 %}
    \\  <nav class="pagination" aria-label="Pagination">
    \\    {% if paginator.prev %}<a class="page-link" href="{{ paginator.prev }}">&larr; Newer</a>{% else %}<span></span>{% endif %}
    \\    <span class="meta">Page {{ paginator.page_number }} of {{ paginator.total_pages }}</span>
    \\    {% if paginator.next %}<a class="page-link" href="{{ paginator.next }}">Older &rarr;</a>{% else %}<span></span>{% endif %}
    \\  </nav>
    \\  {% endif %}
    \\  {% else %}
    \\  <p class="meta">No content published yet.</p>
    \\  {% endif %}
    \\</section>
    \\{% endblock %}
    \\
;

pub const list_html =
    \\{% extends "baseof.html" %}
    \\{% block main %}
    \\<section class="card">
    \\  <h1>{{ page.title }}</h1>
    \\  {% if page.content %}<div class="intro">{{ page.content | safe }}</div>{% endif %}
    \\  {% if paginator.pages | length > 0 %}
    \\  <ul class="post-list">
    \\    {% for post in paginator.pages %}
    \\    <li>
    \\      <h2><a href="{{ post.url }}">{{ post.title }}</a></h2>
    \\      <div class="post-meta">
    \\        {% if post.date %}<time datetime="{{ post.date | date('%Y-%m-%d') }}">{{ post.date | date('%B %e, %Y') }}</time>{% endif %}
    \\        {% if post.reading_time > 0 %}<span>{{ post.reading_time }} min read</span>{% endif %}
    \\      </div>
    \\      {% if post.summary %}<div class="description">{{ post.summary | safe }}</div>{% endif %}
    \\    </li>
    \\    {% endfor %}
    \\  </ul>
    \\  {% if paginator.total_pages > 1 %}
    \\  <nav class="pagination" aria-label="Pagination">
    \\    {% if paginator.prev %}<a class="page-link" href="{{ paginator.prev }}">&larr; Newer</a>{% else %}<span></span>{% endif %}
    \\    <span class="meta">Page {{ paginator.page_number }} of {{ paginator.total_pages }}</span>
    \\    {% if paginator.next %}<a class="page-link" href="{{ paginator.next }}">Older &rarr;</a>{% else %}<span></span>{% endif %}
    \\  </nav>
    \\  {% endif %}
    \\  {% endif %}
    \\</section>
    \\{% endblock %}
    \\
;

pub const single_html =
    \\{% extends "baseof.html" %}
    \\{% block main %}
    \\<div class="content-layout">
    \\  <article class="post">
    \\    <header>
    \\      <h1>{{ page.title }}</h1>
    \\      <div class="post-meta">
    \\        {% if page.date %}<time datetime="{{ page.date | date('%Y-%m-%d') }}">{{ page.date | date('%B %e, %Y') }}</time>{% endif %}
    \\        {% if page.section %}<span><a href="{{ page.section_url }}">{{ page.section | title }}</a></span>{% endif %}
    \\        {% if page.reading_time > 0 %}<span>{{ page.reading_time }} min read</span>{% endif %}
    \\      </div>
    \\      {% if page.tags | length > 0 %}
    \\      <div class="tags">
    \\        {% for tag in page.tags %}<a class="tag" href="{{ ('/tags/' ~ tag | slugify ~ '/') | lang_url }}">#{{ tag }}</a>{% endfor %}
    \\      </div>
    \\      {% endif %}
    \\    </header>
    \\    <div class="post-body">
    \\      {{ page.content | safe }}
    \\    </div>
    \\    {% if page.prev or page.next %}
    \\    <nav class="prev-next" aria-label="Adjacent pages">
    \\      {% if page.prev %}<a class="prev" href="{{ page.prev.url }}"><span class="meta">Previous</span><strong>{{ page.prev.title }}</strong></a>{% else %}<span></span>{% endif %}
    \\      {% if page.next %}<a class="next" href="{{ page.next.url }}"><span class="meta">Next</span><strong>{{ page.next.title }}</strong></a>{% else %}<span></span>{% endif %}
    \\    </nav>
    \\    {% endif %}
    \\    {% if page.related | length > 0 %}
    \\    <section class="related">
    \\      <h3>Related</h3>
    \\      <ul>
    \\        {% for rel in page.related %}<li><a href="{{ rel.url }}">{{ rel.title }}</a></li>{% endfor %}
    \\      </ul>
    \\    </section>
    \\    {% endif %}
    \\  </article>
    \\  {% if page.toc | length > 0 %}
    \\  <aside class="toc" aria-label="Table of contents">
    \\    <p class="toc-title">On this page</p>
    \\    {% for item in page.toc %}
    \\      <a class="toc-depth-{{ item.level }}" href="#{{ item.id }}">{{ item.text }}</a>
    \\    {% endfor %}
    \\  </aside>
    \\  {% endif %}
    \\</div>
    \\{% endblock %}
    \\
;

pub const taxonomy_html =
    \\{% extends "baseof.html" %}
    \\{% block main %}
    \\<section class="card">
    \\  <h1>{{ page.title }}</h1>
    \\  <div class="tags">
    \\    {% for term in terms %}
    \\      <a class="tag" href="{{ term.url }}">{{ term.name }} ({{ term.count }})</a>
    \\    {% endfor %}
    \\  </div>
    \\</section>
    \\{% endblock %}
    \\
;

pub const term_html =
    \\{% extends "baseof.html" %}
    \\{% block main %}
    \\<section class="card">
    \\  <h1>{{ page.title }}</h1>
    \\  <ul class="post-list">
    \\    {% for post in paginator.pages %}
    \\    <li>
    \\      <h2><a href="{{ post.url }}">{{ post.title }}</a></h2>
    \\      {% if post.date %}<div class="post-meta"><time datetime="{{ post.date | date('%Y-%m-%d') }}">{{ post.date | date('%B %e, %Y') }}</time></div>{% endif %}
    \\      {% if post.summary %}<div class="description">{{ post.summary | safe }}</div>{% endif %}
    \\    </li>
    \\    {% endfor %}
    \\  </ul>
    \\  {% if paginator.total_pages > 1 %}
    \\  <nav class="pagination" aria-label="Pagination">
    \\    {% if paginator.prev %}<a class="page-link" href="{{ paginator.prev }}">&larr; Newer</a>{% else %}<span></span>{% endif %}
    \\    <span class="meta">Page {{ paginator.page_number }} of {{ paginator.total_pages }}</span>
    \\    {% if paginator.next %}<a class="page-link" href="{{ paginator.next }}">Older &rarr;</a>{% else %}<span></span>{% endif %}
    \\  </nav>
    \\  {% endif %}
    \\</section>
    \\{% endblock %}
    \\
;

pub const not_found_html =
    \\{% extends "baseof.html" %}
    \\{% block main %}
    \\<section class="card">
    \\  <h1>404 — Page Not Found</h1>
    \\  <p class="description">The page you requested could not be found.</p>
    \\  <p><a href="{{ site.home_url }}">Return home</a></p>
    \\</section>
    \\{% endblock %}
    \\
;

pub const search_html =
    \\{% extends "baseof.html" %}
    \\{% block main %}
    \\<section class="card">
    \\  <h1>Search</h1>
    \\  <input class="search-box" type="search" placeholder="Search full text, titles, headings, and tags..." aria-label="Search site" data-search-input data-search-index="{{ '/search-index.json' | lang_url }}" autofocus>
    \\  <p class="meta" data-search-empty hidden>No matching pages found.</p>
    \\  <ul class="post-list" data-search-results></ul>
    \\  <script src="{{ fingerprint('js/search.js') }}" defer></script>
    \\</section>
    \\{% endblock %}
    \\
;

pub const shortcode_figure_html =
    \\<figure{% if class %} class="{{ class }}"{% endif %}>
    \\  {% if link %}<a href="{{ link | rel_url if link | starts_with('/') else link }}">{% endif %}<img src="{{ src | rel_url if src | starts_with('/') else src }}" alt="{{ alt | default(caption) | default('') }}" loading="lazy">{% if link %}</a>{% endif %}
    \\  {% if caption %}<figcaption>{{ caption }}</figcaption>{% endif %}
    \\</figure>
;

pub const shortcode_callout_html =
    \\<aside class="callout callout-{{ type | default('note') }}">
    \\  {% if title %}<div class="callout-title">{{ title }}</div>{% endif %}
    \\  <div class="callout-body">{{ inner }}</div>
    \\</aside>
;

pub const shortcode_youtube_html =
    \\<div class="video-embed"><iframe src="https://www.youtube-nocookie.com/embed/{{ id | default(arg0) }}" title="{{ title | default('YouTube video') }}" allowfullscreen loading="lazy"></iframe></div>
;
