#!/usr/bin/env python3
"""Generate a synthetic Cairn site for benchmarking.

Usage: python3 bench/gen.py <out_dir> [pages=5000]
"""
import os
import random
import sys

out = sys.argv[1]
n = int(sys.argv[2]) if len(sys.argv) > 2 else 5000
rnd = random.Random(42)

WORDS = ("cairn zig static site generator fast build template markdown page content "
         "render output theme layout section taxonomy tag series deploy server reload "
         "incremental parallel arena allocator parser lexer token value filter shortcode").split()
TAGS = ["zig", "ssg", "perf", "web", "docs", "release", "howto", "design", "tooling", "notes"]
SECTIONS = ["blog", "docs", "notes", "guides"]


def sentence(lo=8, hi=20):
    return " ".join(rnd.choice(WORDS) for _ in range(rnd.randint(lo, hi))).capitalize() + "."


def paragraph():
    s = " ".join(sentence() for _ in range(rnd.randint(3, 6)))
    return (s.replace("fast", "**fast**", 1)
             .replace("zig", "[zig](https://ziglang.org)", 1)
             .replace("parser", "`parser`", 1))


def body():
    parts = [paragraph(), "<!--more-->"]
    for h in range(rnd.randint(3, 5)):
        parts.append("## " + sentence(3, 6).rstrip("."))
        parts.append(paragraph())
        parts.append(paragraph())
        if h % 2 == 0:
            parts.append("- " + "\n- ".join(sentence(4, 9) for _ in range(4)))
        if h == 1:
            parts.append("```zig\nconst std = @import(\"std\");\n\npub fn main() !void {\n"
                         "    const x: u32 = 42; // answer\n    std.debug.print(\"{d}\\n\", .{x});\n}\n```")
        if h == 2:
            parts.append("| Name | Value | Notes |\n| :--- | ---: | --- |\n| alpha | 1 | first |\n| beta | 2 | second |")
        if h == 3:
            parts.append("> " + sentence() + "\n> " + sentence())
    return "\n\n".join(parts) + "\n"


os.makedirs(os.path.join(out, "content"), exist_ok=True)
# The search index has no Hugo equivalent, so it is off to keep the comparison like-for-like.
with open(os.path.join(out, "cairn.toml"), "w") as f:
    f.write('title = "Bench Site"\nbase_url = "https://example.com"\npaginate = 10\n'
            'enable_search = false\n\n[taxonomies]\ntags = "tag"\n')

# The same content builds with Hugo: its config and an equivalent set of layouts live
# where Cairn does not look (hugo.toml and themes/hugobench/).
HUGO_CONFIG = """baseURL = "https://example.com/"
title = "Bench Site"
theme = "hugobench"
enableRobotsTXT = true

[pagination]
pagerSize = 10

[taxonomies]
tag = "tags"

[outputs]
home = ["html", "rss"]
section = ["html", "rss"]
taxonomy = ["html"]
term = ["html"]

[markup.highlight]
noClasses = false
"""

HUGO_LAYOUTS = {
    "baseof.html": """<!doctype html>
<html lang="{{ site.Language.LanguageCode | default "en" }}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{{ if .IsHome }}{{ site.Title }}{{ else }}{{ .Title }} · {{ site.Title }}{{ end }}</title>
  {{ with .Description }}<meta name="description" content="{{ . }}">{{ end }}
  <link rel="canonical" href="{{ .Permalink }}">
  <meta property="og:title" content="{{ .Title }}">
  <meta property="og:url" content="{{ .Permalink }}">
  <link rel="alternate" type="application/rss+xml" title="{{ site.Title }}" href="{{ "rss.xml" | absURL }}">
  <link rel="stylesheet" href="{{ "css/style.css" | relURL }}">
</head>
<body>
  <header class="site-header"><nav class="site-nav">
    <a class="site-title" href="{{ "/" | relURL }}">{{ site.Title }}</a>
    <div class="nav-links"><a href="{{ "/" | relURL }}">Home</a>{{ range site.Sections }}<a href="{{ .RelPermalink }}">{{ .Title }}</a>{{ end }}<a href="{{ "/tags/" | relURL }}">Tags</a></div>
  </nav></header>
  <main id="content">{{ block "main" . }}{{ end }}</main>
  <footer class="site-footer"><span>Built with Hugo</span></footer>
</body>
</html>
""",
    "_partials/postlist.html": """<ul class="post-list">
{{ range .Pages }}
<li>
  <h2><a href="{{ .RelPermalink }}">{{ .Title }}</a></h2>
  <div class="post-meta">
    {{ if not .Date.IsZero }}<time datetime="{{ .Date.Format "2006-01-02" }}">{{ .Date.Format "January 2, 2006" }}</time>{{ end }}
    {{ with .Section }}<span><a href="{{ printf "/%s/" . | relURL }}">{{ . | title }}</a></span>{{ end }}
    {{ if gt .ReadingTime 0 }}<span>{{ .ReadingTime }} min read</span>{{ end }}
  </div>
  {{ with .Summary }}<div class="description">{{ . }}</div>{{ end }}
</li>
{{ end }}
</ul>
{{ if gt .TotalPages 1 }}
<nav class="pagination">
  {{ if .HasPrev }}<a class="page-link" href="{{ .Prev.URL }}">&larr; Newer</a>{{ else }}<span></span>{{ end }}
  <span class="meta">Page {{ .PageNumber }} of {{ .TotalPages }}</span>
  {{ if .HasNext }}<a class="page-link" href="{{ .Next.URL }}">Older &rarr;</a>{{ else }}<span></span>{{ end }}
</nav>
{{ end }}
""",
    "home.html": """{{ define "main" }}
<section class="card">
  <h1>{{ .Title }}</h1>
  <div class="intro">{{ .Content }}</div>
  {{ partial "postlist.html" (.Paginate site.RegularPages) }}
</section>
{{ end }}
""",
    "section.html": """{{ define "main" }}
<section class="card">
  <h1>{{ .Title }}</h1>
  {{ partial "postlist.html" (.Paginate .RegularPagesRecursive) }}
</section>
{{ end }}
""",
    "term.html": """{{ define "main" }}
<section class="card">
  <h1>{{ .Title }}</h1>
  {{ partial "postlist.html" (.Paginate .Pages) }}
</section>
{{ end }}
""",
    "taxonomy.html": """{{ define "main" }}
<section class="card">
  <h1>{{ .Title }}</h1>
  <div class="tags">{{ range .Data.Terms.Alphabetical }}<a class="tag" href="{{ .Page.RelPermalink }}">{{ .Page.Title }} ({{ .Count }})</a>{{ end }}</div>
</section>
{{ end }}
""",
    "page.html": """{{ define "main" }}
<div class="content-layout">
  <article class="post">
    <header>
      <h1>{{ .Title }}</h1>
      <div class="post-meta">
        {{ if not .Date.IsZero }}<time datetime="{{ .Date.Format "2006-01-02" }}">{{ .Date.Format "January 2, 2006" }}</time>{{ end }}
        {{ with .Section }}<span><a href="{{ printf "/%s/" . | relURL }}">{{ . | title }}</a></span>{{ end }}
        {{ if gt .ReadingTime 0 }}<span>{{ .ReadingTime }} min read</span>{{ end }}
      </div>
      {{ with .GetTerms "tags" }}<div class="tags">{{ range . }}<a class="tag" href="{{ .RelPermalink }}">#{{ .LinkTitle }}</a>{{ end }}</div>{{ end }}
    </header>
    <div class="post-body">{{ .Content }}</div>
    <nav class="prev-next">
      {{ with .PrevInSection }}<a class="prev" href="{{ .RelPermalink }}"><span class="meta">Previous</span><strong>{{ .Title }}</strong></a>{{ end }}
      {{ with .NextInSection }}<a class="next" href="{{ .RelPermalink }}"><span class="meta">Next</span><strong>{{ .Title }}</strong></a>{{ end }}
    </nav>
    {{ with first 5 (site.RegularPages.Related .) }}
    <section class="related"><h3>Related</h3><ul>{{ range . }}<li><a href="{{ .RelPermalink }}">{{ .Title }}</a></li>{{ end }}</ul></section>
    {{ end }}
  </article>
  <aside class="toc"><p class="toc-title">On this page</p>{{ .TableOfContents }}</aside>
</div>
{{ end }}
""",
    "404.html": """{{ define "main" }}<section class="card"><h1>404 — Page Not Found</h1></section>{{ end }}
""",
}

with open(os.path.join(out, "hugo.toml"), "w") as f:
    f.write(HUGO_CONFIG)
for name, layout in HUGO_LAYOUTS.items():
    path = os.path.join(out, "themes", "hugobench", "layouts", name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(layout)
with open(os.path.join(out, "content", "_index.md"), "w") as f:
    f.write("---\ntitle: Bench Home\n---\nWelcome.\n")

for i in range(n):
    sec = SECTIONS[i % len(SECTIONS)]
    d = os.path.join(out, "content", sec)
    os.makedirs(d, exist_ok=True)
    y, m, day = 2015 + (i % 10), 1 + (i % 12), 1 + (i % 28)
    tags = rnd.sample(TAGS, 3)
    with open(os.path.join(d, f"post-{i:06d}.md"), "w") as f:
        f.write(f"---\ntitle: Post number {i}\ndate: {y}-{m:02d}-{day:02d}\n"
                f"tags: [{', '.join(tags)}]\ndescription: {sentence()}\n---\n")
        f.write(body())
print(f"generated {n} pages in {out}")
