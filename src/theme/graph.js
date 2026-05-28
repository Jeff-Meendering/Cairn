// Cairn Graph Visualization - optimized force-directed graph using Canvas
(function() {
  const canvas = document.getElementById('graph-canvas');
  if (!canvas) return;
  const ctx = canvas.getContext('2d');
  let nodes = [], edges = [];
  let width, height;
  let dragging = null, hovered = null;
  let offsetX = 0, offsetY = 0, scale = 1;
  let settled = false;
  let iterations = 0;
  const MAX_ITERATIONS = 300;

  function resize() {
    const rect = canvas.parentElement.getBoundingClientRect();
    width = rect.width;
    height = Math.max(450, Math.min(700, window.innerHeight - 200));
    canvas.width = width * devicePixelRatio;
    canvas.height = height * devicePixelRatio;
    canvas.style.width = width + 'px';
    canvas.style.height = height + 'px';
    ctx.setTransform(devicePixelRatio, 0, 0, devicePixelRatio, 0, 0);
  }

  function initGraph(data) {
    const pages = data.pages || [];
    const links = data.links || [];
    const idMap = {};
    pages.forEach((p, i) => {
      idMap[p.id] = i;
      nodes.push({
        x: width / 2 + (Math.random() - 0.5) * Math.min(width, 600) * 0.7,
        y: height / 2 + (Math.random() - 0.5) * Math.min(height, 400) * 0.7,
        vx: 0, vy: 0,
        id: p.id, title: p.title, url: p.url,
        links: 0
      });
    });
    links.forEach(l => {
      const s = idMap[l.source], t = idMap[l.target];
      if (s !== undefined && t !== undefined) {
        edges.push({ source: s, target: t });
        nodes[s].links++;
        nodes[t].links++;
      }
    });
    if (!nodes.length) {
      drawEmpty('No published notes to graph yet.');
      return;
    }
    animate();
  }

  function simulate() {
    if (settled) return;
    iterations++;
    const n = nodes.length;
    // Adaptive parameters based on graph size
    const repulsion = n > 100 ? 600 : 900;
    const k = n > 100 ? 0.015 : 0.012;
    const damping = 0.88;
    const centerForce = 0.003;
    const idealDist = n > 100 ? 80 : 120;

    // Repulsion - for large graphs, only check nearby nodes
    const threshold = n > 200 ? 300 : Infinity;
    for (let i = 0; i < n; i++) {
      for (let j = i + 1; j < n; j++) {
        const dx = nodes[j].x - nodes[i].x;
        const dy = nodes[j].y - nodes[i].y;
        const distSq = dx * dx + dy * dy;
        if (distSq > threshold * threshold) continue;
        const safeDistSq = Math.max(distSq, 1);
        const dist = Math.sqrt(safeDistSq);
        const force = repulsion / safeDistSq;
        const fx = (dx / dist) * force;
        const fy = (dy / dist) * force;
        nodes[i].vx -= fx;
        nodes[i].vy -= fy;
        nodes[j].vx += fx;
        nodes[j].vy += fy;
      }
    }
    // Attraction along edges
    for (const e of edges) {
      const dx = nodes[e.target].x - nodes[e.source].x;
      const dy = nodes[e.target].y - nodes[e.source].y;
      const dist = Math.sqrt(dx * dx + dy * dy) || 1;
      const force = (dist - idealDist) * k;
      const fx = (dx / dist) * force;
      const fy = (dy / dist) * force;
      nodes[e.source].vx += fx;
      nodes[e.source].vy += fy;
      nodes[e.target].vx -= fx;
      nodes[e.target].vy -= fy;
    }
    // Center gravity and velocity update
    let totalMovement = 0;
    for (const node of nodes) {
      if (node === dragging) continue;
      node.vx += (width / 2 - node.x) * centerForce;
      node.vy += (height / 2 - node.y) * centerForce;
      node.vx *= damping;
      node.vy *= damping;
      node.x += node.vx;
      node.y += node.vy;
      totalMovement += Math.abs(node.vx) + Math.abs(node.vy);
    }
    // Stop simulation when settled
    if (iterations > 50 && totalMovement / n < 0.1) settled = true;
    if (iterations >= MAX_ITERATIONS) settled = true;
  }

  function drawEmpty(message) {
    ctx.clearRect(0, 0, width, height);
    ctx.font = '14px system-ui, sans-serif';
    ctx.fillStyle = getComputedStyle(document.documentElement).getPropertyValue('--muted').trim() || '#5c6670';
    ctx.fillText(message, 20, 30);
  }

  function draw() {
    ctx.clearRect(0, 0, width, height);
    ctx.save();
    ctx.translate(offsetX, offsetY);
    ctx.scale(scale, scale);

    const style = getComputedStyle(document.documentElement);
    const lineColor = style.getPropertyValue('--line').trim() || '#d9dee4';
    const accent = style.getPropertyValue('--accent').trim() || '#0d6b63';
    const textColor = style.getPropertyValue('--text').trim() || '#1a1d1f';

    // Draw edges
    ctx.strokeStyle = lineColor;
    ctx.lineWidth = 0.8;
    ctx.globalAlpha = 0.6;
    for (const e of edges) {
      ctx.beginPath();
      ctx.moveTo(nodes[e.source].x, nodes[e.source].y);
      ctx.lineTo(nodes[e.target].x, nodes[e.target].y);
      ctx.stroke();
    }
    ctx.globalAlpha = 1;

    // Draw nodes
    const showLabels = nodes.length < 50 || scale > 1.5;
    for (const n of nodes) {
      const r = Math.max(3.5, Math.min(10, 3 + n.links * 1.2));
      ctx.beginPath();
      ctx.arc(n.x, n.y, r, 0, Math.PI * 2);
      ctx.fillStyle = (n === hovered) ? accent : (n.links > 3 ? accent : textColor);
      ctx.globalAlpha = (n === hovered) ? 1 : 0.75;
      ctx.fill();
      ctx.globalAlpha = 1;

      if (n === hovered || showLabels) {
        ctx.font = (n === hovered ? 'bold ' : '') + '10px system-ui, sans-serif';
        ctx.fillStyle = textColor;
        ctx.textAlign = 'center';
        ctx.globalAlpha = n === hovered ? 1 : 0.8;
        ctx.fillText(n.title.length > 24 ? n.title.slice(0, 22) + '…' : n.title, n.x, n.y - r - 4);
        ctx.globalAlpha = 1;
      }
    }

    ctx.restore();
  }

  function animate() {
    simulate();
    draw();
    if (!settled || dragging) {
      requestAnimationFrame(animate);
    }
  }

  function getNodeAt(mx, my) {
    const x = (mx - offsetX) / scale;
    const y = (my - offsetY) / scale;
    for (let i = nodes.length - 1; i >= 0; i--) {
      const n = nodes[i];
      const r = Math.max(3.5, Math.min(10, 3 + n.links * 1.2)) + 4;
      if ((x - n.x) ** 2 + (y - n.y) ** 2 < r * r) return n;
    }
    return null;
  }

  canvas.addEventListener('mousedown', e => {
    const rect = canvas.getBoundingClientRect();
    const n = getNodeAt(e.clientX - rect.left, e.clientY - rect.top);
    if (n) { dragging = n; canvas.style.cursor = 'grabbing'; settled = false; requestAnimationFrame(animate); }
  });

  canvas.addEventListener('mousemove', e => {
    const rect = canvas.getBoundingClientRect();
    const mx = e.clientX - rect.left, my = e.clientY - rect.top;
    if (dragging) {
      dragging.x = (mx - offsetX) / scale;
      dragging.y = (my - offsetY) / scale;
      dragging.vx = 0; dragging.vy = 0;
    } else {
      const n = getNodeAt(mx, my);
      if (n !== hovered) { hovered = n; draw(); }
      canvas.style.cursor = n ? 'pointer' : 'default';
    }
  });

  canvas.addEventListener('mouseup', () => { dragging = null; canvas.style.cursor = 'default'; });
  canvas.addEventListener('mouseleave', () => { dragging = null; hovered = null; draw(); });

  canvas.addEventListener('dblclick', e => {
    const rect = canvas.getBoundingClientRect();
    const n = getNodeAt(e.clientX - rect.left, e.clientY - rect.top);
    if (n && n.url) window.location.href = '../' + n.url;
  });

  canvas.addEventListener('wheel', e => {
    e.preventDefault();
    const rect = canvas.getBoundingClientRect();
    const mx = e.clientX - rect.left, my = e.clientY - rect.top;
    const zoom = e.deltaY > 0 ? 0.9 : 1.1;
    const newScale = Math.max(0.3, Math.min(5, scale * zoom));
    if (newScale === scale) return;
    const factor = newScale / scale;
    offsetX = mx - (mx - offsetX) * factor;
    offsetY = my - (my - offsetY) * factor;
    scale = newScale;
    draw();
  }, { passive: false });

  // Touch support with pinch-to-zoom
  let pinchDist = 0;
  canvas.addEventListener('touchstart', e => {
    if (e.touches.length === 1) {
      const rect = canvas.getBoundingClientRect();
      const t = e.touches[0];
      const n = getNodeAt(t.clientX - rect.left, t.clientY - rect.top);
      if (n) { dragging = n; settled = false; requestAnimationFrame(animate); }
    } else if (e.touches.length === 2) {
      const dx = e.touches[0].clientX - e.touches[1].clientX;
      const dy = e.touches[0].clientY - e.touches[1].clientY;
      pinchDist = Math.sqrt(dx * dx + dy * dy);
    }
  });
  canvas.addEventListener('touchmove', e => {
    e.preventDefault();
    if (e.touches.length === 1 && dragging) {
      const rect = canvas.getBoundingClientRect();
      const t = e.touches[0];
      dragging.x = (t.clientX - rect.left - offsetX) / scale;
      dragging.y = (t.clientY - rect.top - offsetY) / scale;
      dragging.vx = 0; dragging.vy = 0;
    } else if (e.touches.length === 2 && pinchDist > 0) {
      const dx = e.touches[0].clientX - e.touches[1].clientX;
      const dy = e.touches[0].clientY - e.touches[1].clientY;
      const dist = Math.sqrt(dx * dx + dy * dy);
      const zoom = dist / pinchDist;
      const newScale = Math.max(0.3, Math.min(5, scale * zoom));
      scale = newScale;
      pinchDist = dist;
      draw();
    }
  }, { passive: false });
  canvas.addEventListener('touchend', () => { dragging = null; pinchDist = 0; });

  resize();
  window.addEventListener('resize', () => { resize(); draw(); });

  fetch('../graph.json')
    .then(r => r.json())
    .then(initGraph)
    .catch(() => {
      drawEmpty('Could not load graph data.');
    });
})();
