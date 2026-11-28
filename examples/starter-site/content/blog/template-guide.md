---
title: Mastering Cairn Templates
date: 2026-02-22
description: Template inheritance, partials, filters, and auto-escaping explained.
tags:
  - templates
  - guide
categories:
  - tutorials
series:
  - cairn-internals
params:
  author_key: editor
---

Cairn uses a clean Jinja/Tera-style template engine instead of Go templates.

<!--more-->

## Inheritance & Blocks

Templates extend `baseof.html` and override named blocks cleanly:

```html
{% extends "baseof.html" %}
{% block main %}
  <h1>{{ page.title }}</h1>
  {{ page.content | safe }}
{% endblock %}
```

## Built-in Filters

Chain filters with `|`:

- `{{ page.title | upper }}`
- `{{ page.date | date("%Y-%m-%d") }}`
- `{{ site.pages | where("section", "blog") | sort_by("date") | reverse }}`
- `{{ page.params | jsonify }}`
