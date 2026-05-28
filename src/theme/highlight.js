// Cairn Syntax Highlighting - lightweight, zero-dependency code highlighter
// Supports: javascript, typescript, python, rust, go, zig, html, css, bash, json, yaml, toml, sql, c, cpp, java, ruby, php
(function(){
  const RULES = {
    comment: /\/\/.*$|\/\*[\s\S]*?\*\/|#(?![\[{!]).*$|--.*$/gm,
    string: /(["'`])(?:(?!\1|\\).|\\.)*\1/g,
    keyword: /\b(fn|function|const|let|var|if|else|for|while|return|import|export|from|class|struct|enum|pub|try|catch|throw|new|this|self|def|async|await|yield|match|switch|case|break|continue|type|interface|impl|trait|use|mod|crate|package|where|extends|implements|abstract|static|final|override|virtual|public|private|protected|extern|inline|comptime|defer|errdefer|orelse|unreachable|undefined|null|nil|None|True|False|true|false)\b/g,
    number: /\b(?:0[xXoObB][\da-fA-F_]+|\d[\d_]*\.?[\d_]*(?:[eE][+-]?\d+)?)\b/g,
    builtin: /\b(print|println|printf|fmt|log|console|document|window|Math|String|Array|Object|Promise|Error|std|io|mem|fs|os|path|net|http|json|yaml|toml)\b/g,
    punctuation: /[{}()\[\];,.:?!@#$%^&*+=<>\/\\|~-]/g,
    operator: /(?:=>|->|::|\.\.\.?|\?\?|&&|\|\||[+\-*/%]=?|[<>!=]=?|<<?|>>?)/g,
  };

  function highlight(code, lang) {
    let tokens = [];
    let text = code;

    // Extract strings first (they take priority)
    text = text.replace(RULES.string, function(m, _, offset) {
      tokens.push({ start: offset, end: offset + m.length, cls: 'string', text: m });
      return '\x00'.repeat(m.length);
    });

    // Extract comments
    text = text.replace(RULES.comment, function(m, offset) {
      tokens.push({ start: offset, end: offset + m.length, cls: 'comment', text: m });
      return '\x00'.repeat(m.length);
    });

    // Sort tokens by position
    tokens.sort((a, b) => a.start - b.start);

    // Build highlighted output
    let result = code;
    let offset = 0;
    // Apply remaining rules to non-token regions
    let highlighted = escapeHtml(code);

    // Simple approach: escape then wrap known patterns
    highlighted = highlighted.replace(/&quot;(?:[^&]|&(?!quot;))*?&quot;|&#39;(?:[^&]|&(?!#39;))*?&#39;|`(?:[^`])*?`/g, '<span class="token string">$&</span>');
    highlighted = highlighted.replace(/(\/\/.*$|\/\*[\s\S]*?\*\/|#(?![\[{!]).*$)/gm, '<span class="token comment">$&</span>');
    highlighted = highlighted.replace(/\b(fn|function|const|let|var|if|else|for|while|return|import|export|from|class|struct|enum|pub|try|catch|throw|new|this|self|def|async|await|yield|match|switch|case|break|continue|type|interface|impl|trait|use|mod|crate|package|where|extends|implements|abstract|static|final|override|virtual|public|private|protected|extern|inline|comptime|defer|errdefer|orelse|unreachable|undefined|null|nil|None|True|False|true|false)\b/g, '<span class="token keyword">$&</span>');
    highlighted = highlighted.replace(/\b(?:0[xXoObB][\da-fA-F_]+|\d[\d_]*\.?[\d_]*(?:[eE][+-]?\d+)?)\b/g, '<span class="token number">$&</span>');

    return highlighted;
  }

  function escapeHtml(s) {
    return s.replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;').replace(/'/g,'&#39;');
  }

  // Process all code blocks on page load
  document.querySelectorAll('pre code[class*="language-"]').forEach(function(el) {
    const raw = el.textContent;
    const lang = (el.className.match(/language-(\w+)/) || [])[1] || '';
    el.innerHTML = highlight(raw, lang);
  });
})();
