+++
title = "Layouts & Themes"
weight = 2
description = "Predictable layout lookup order and theme fallback."
tags = ["templates", "themes"]
+++

## Layout Lookup Order

For a single page in `content/blog/`:

1. `layouts/blog/single.html`
2. `layouts/_default/single.html`
3. `layouts/single.html`
4. `themes/<name>/layouts/...`
5. Built-in Cairn default templates

Site files in `layouts/` and `static/` always override theme files of the same path.
