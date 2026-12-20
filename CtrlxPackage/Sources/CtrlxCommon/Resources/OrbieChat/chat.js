"use strict";
(() => {
  const root = document.getElementById("messages");
  const latest = document.getElementById("latest");
  const rows = /* @__PURE__ */ new Map(), images = /* @__PURE__ */ new Map(), waitingImages = new Map();
  const htmlFiles = new Map(), htmlResources = new Map();
  const imagePaths = new Map();
  let imageRequestsScheduled = false;
  let dark = false, follow = true, serial = 0, lastHeight = -1, lastAutoScrollY = null;
  let historyAnchor = null, layoutViewport = innerHeight, touchY = null;
  const narrow = matchMedia('(max-width:600px)');
  const mobileChat = () => document.documentElement.classList.contains('mobile-chat');
  const compactChat = () => mobileChat() && narrow.matches;
  let activeResource = null;
  const send = (payload) => document.dispatchEvent(new CustomEvent("orbie-native", { detail: JSON.stringify(payload) }));
  let mermaidLoading, completeMermaid;
  function loadMermaid() {
    if (window.mermaid) return Promise.resolve();
    if (!mermaidLoading) {
      mermaidLoading = new Promise((resolve, reject) => {
        completeMermaid = error => {
          completeMermaid = null;
          if (error || !window.mermaid) {
            mermaidLoading = null;
            reject(new Error(error || 'The diagram renderer is unavailable.'));
          } else resolve();
        };
      });
      send({ kind: 'mermaid' });
    }
    return mermaidLoading;
  }
  const node = (tag, cls, text) => {
    const el = document.createElement(tag);
    if (cls) el.className = cls;
    if (text !== void 0) el.textContent = text;
    return el;
  };
  const button = (text, fn) => {
    const el = node("button", "", text);
    el.type = "button";
    el.addEventListener("click", fn);
    return el;
  };
  const icons = {
    copy: '<path d="M8 7V4h12v13h-3M4 8h12v13H4z"/>',
    more: '<circle cx="5" cy="12" r="1"/><circle cx="12" cy="12" r="1"/><circle cx="19" cy="12" r="1"/>',
    expand: '<path d="M9 4H4v5m0-5 6 6m5 10h5v-5m0 5-6-6"/>',
    stop: '<rect x="7" y="7" width="10" height="10" rx="2" fill="currentColor" stroke="none"/>',
    down: '<path d="M12 4v16m-6-6 6 6 6-6"/>'
  };
  function icon(kind) {
    const el = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    el.setAttribute('viewBox', '0 0 24 24');
    el.setAttribute('fill', 'none');
    el.setAttribute('stroke', 'currentColor');
    el.setAttribute('stroke-width', '1.7');
    el.setAttribute('stroke-linecap', 'round');
    el.setAttribute('stroke-linejoin', 'round');
    el.setAttribute('aria-hidden', 'true');
    el.innerHTML = icons[kind];
    return el;
  }
  function iconButton(label, kind, fn) {
    const el = button('', fn);
    el.className = 'icon-button';
    el.title = label;
    el.setAttribute('aria-label', label);
    el.append(icon(kind), node('span', 'sr-only', label));
    return el;
  }
  // Keep the iframe in its original DOM parent. Moving it into a sheet reloads it.
  function resourceShell(content, row, title) {
    const shell = node('dialog', 'resource-shell');
    shell.open = true;
    shell.setAttribute('role', 'group');
    shell.setAttribute('aria-label', title);
    const header = node('header', 'resource-header');
    const label = node('strong', '', title);
    const done = button('Done', close);
    header.append(label, done);
    shell.append(header, content);
    let placeholder, saved, origin;
    function close() {
      if (!saved) return;
      const state = saved;
      saved = null;
      activeResource = null;
      shell.classList.remove('resource-modal');
      shell.setAttribute('role', 'group');
      shell.close();
      shell.open = true;
      placeholder.remove();
      document.documentElement.classList.remove('resource-open');
      send({kind:'resource', expanded:false});
      follow = state.follow;
      historyAnchor = state.anchor;
      window.scrollTo(0, state.y);
      lastAutoScrollY = window.scrollY;
      origin?.focus({preventScroll:true});
      shell.dispatchEvent(new Event('resource-toggle'));
      layout();
    }
    function open() {
      if (saved) { close(); return; }
      activeResource?.close();
      origin = document.activeElement;
      saved = {follow, anchor:historyAnchor, y:window.scrollY};
      placeholder = node('div', 'resource-placeholder');
      placeholder.style.height = shell.getBoundingClientRect().height + 'px';
      shell.before(placeholder);
      shell.close();
      shell.classList.add('resource-modal');
      shell.setAttribute('role', 'dialog');
      activeResource = {close};
      document.documentElement.classList.add('resource-open');
      shell.showModal();
      send({kind:'resource', expanded:true});
      shell.dispatchEvent(new Event('resource-toggle'));
    }
    shell.addEventListener('cancel', event => { event.preventDefault(); close(); });
    row.cleanup.push(close);
    return {shell, open, close, get expanded() { return !!saved; }};
  }
  narrow.addEventListener('change', () => { activeResource?.close(); layout(); });
  function mobileTable(table, row) {
    if (!mobileChat() || table.parentElement?.closest('table')) return;
    const card = node('section', 'mobile-table');
    table.before(card);
    const source = node('div', 'table-original');
    source.append(table);
    const heading = [...(table.tHead?.rows[0]?.cells || [])];
    const records = [...table.tBodies].flatMap(body => [...body.rows]);
    const columns = heading.length;
    const regular = columns > 3 && [...table.rows].every(tr =>
      tr.cells.length === columns && [...tr.cells].every(cell => cell.colSpan === 1 && cell.rowSpan === 1));
    const list = node('div', 'table-records');
    if (regular) {
      const labels = node('div', 'table-summary table-labels');
      heading.slice(0,3).forEach(cell => labels.append(node('span', '', cell.textContent)));
      list.append(labels);
      for (const tr of records) {
        const details = node('details'), summary = node('summary', 'table-summary');
        [...tr.cells].slice(0,3).forEach(cell => summary.append(node('span', '', cell.textContent)));
        summary.append(icon('down'));
        const fields = node('dl', 'table-fields');
        [...tr.cells].forEach((cell,index) => {
          fields.append(node('dt', '', heading[index].textContent), node('dd', '', cell.textContent));
        });
        summary.addEventListener('click', stopFollowing);
        details.append(summary, fields);
        list.append(details);
      }
    }
    card.classList.toggle('has-records', regular);
    card.classList.toggle('wide-table', columns > 3 || columns === 0);
    card.classList.toggle('small-table', columns > 0 && columns <= 3);
    const modal = resourceShell(source, row, 'Table');
    const open = button('Open complete table', () => {
      stopFollowing();
      modal.open();
    });
    open.className = 'table-open';
    open.append(node('span', 'table-count', columns ? records.length + ' rows · ' + columns + ' columns' : 'Original layout'), icon('expand'));
    card.append(list, modal.shell, open);
  }
  function mobileBubbles(fragment) {
    if (!mobileChat()) return;
    for (const bubble of fragment.querySelectorAll('.answer-bubble')) {
      let prose;
      for (const child of [...bubble.childNodes]) {
        if (child.nodeType === Node.TEXT_NODE && !child.textContent.trim()) {
          child.remove();
          continue;
        }
        if (child.nodeType === Node.ELEMENT_NODE && child.matches('.card,.resource-shell,.mobile-table,.file-image,.file-preview,p:has(img)')) {
          prose = null;
          continue;
        }
        if (!prose) {
          prose = node('div', 'bubble-prose');
          child.before(prose);
        }
        prose.append(child);
      }
    }
  }
  function activityKeys(model, log) {
    if (model.activityIDs?.length === model.activity.length && new Set(model.activityIDs).size === model.activity.length) {
      return model.activityIDs.map(id => 'id:' + id);
    }
    const previous = [...log.children], activity = model.activity;
    // Keep the longest old suffix in order, allowing recovery inserts between entries.
    for (let start = 0; start < previous.length; start++) {
      const keys = [];
      let index = start;
      activity.forEach((text, position) => {
        if (previous[index]?.textContent === text) {
          keys[position] = previous[index++].dataset.activityKey;
        }
      });
      if (index === previous.length) {
        return activity.map((_, position) => keys[position] || 'legacy:' + ++serial);
      }
    }
    return activity.map(() => 'legacy:' + ++serial);
  }
  function positionMenu(details) {
    const summary = details.querySelector('summary'), items = details.querySelector('.menu-items');
    items.style.maxHeight = Math.max(44, innerHeight - 16) + 'px';
    const bounds = summary.getBoundingClientRect(), height = items.offsetHeight, width = items.offsetWidth;
    const below = innerHeight - bounds.bottom - 8, above = bounds.top - 8;
    const top = below < height && above > below ? bounds.top - height : bounds.bottom;
    const left = details.closest('.actions,.pending-actions') ? bounds.left : bounds.right - width;
    items.style.top = Math.max(8, Math.min(top, innerHeight - height - 8)) + 'px';
    items.style.left = Math.max(8, Math.min(left, innerWidth - width - 8)) + 'px';
  }
  function menu(label) {
    const details = node('details', 'chat-menu');
    const summary = node('summary');
    summary.title = label;
    summary.setAttribute('aria-label', label);
    summary.append(icon('more'));
    const items = node('div', 'menu-items');
    details.append(summary, items);
    items.addEventListener('click', event => { if (event.target.closest('button')) details.open = false; });
    details.addEventListener('toggle', () => {
      if (details.open) {
        document.querySelectorAll('.chat-menu[open]').forEach(other => { if (other !== details) other.open = false; });
        positionMenu(details);
      }
    });
    return {details, items};
  }
  document.addEventListener('click', event => {
    document.querySelectorAll('.chat-menu[open]').forEach(details => { if (!details.contains(event.target)) details.open = false; });
  });
  document.addEventListener('keydown', event => {
    if (event.key !== 'Escape') return;
    const opened = document.querySelector('.chat-menu[open]');
    if (opened) {
      opened.open = false;
      opened.querySelector('summary').focus();
      event.preventDefault();
    } else {
      const expanded = document.querySelector('.card.expanded [data-expand]') || document.querySelector('img.expanded-image');
      if (expanded) { expanded.click(); event.preventDefault(); }
    }
  });
  latest.replaceChildren(icon('down'));
  latest.title = 'Back to latest';
  latest.setAttribute('aria-label', 'Back to latest');
  const nearBottom = () => window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 28;
  function toggleImage(image, row) {
    if (compactChat() && !image.closest('.resource-modal')) {
      const copy = image.cloneNode(true);
      copy.className = 'resource-image';
      const modal = resourceShell(copy, row, image.alt || 'Image');
      image.after(modal.shell);
      modal.shell.addEventListener('resource-toggle', () => {
        if (!modal.expanded) modal.shell.remove();
      });
      modal.open();
      return;
    }
    image.classList.toggle('expanded-image');
    row.element.classList.toggle('expanding', image.classList.contains('expanded-image'));
  }
  function imagePlaceholder(target, alt, reference) {
    const image = node("img", "image-placeholder");
    image.alt = alt;
    image.dataset.imageKey = String(++serial);
    image.dataset.imageReference = target;
    if (reference !== undefined) image.dataset.repoReference = String(reference);
    return image;
  }
  function resolveImagePath(row, target, key) {
    return new Promise(resolve => {
      imagePaths.set(key, resolve);
      row.cleanup.push(() => { imagePaths.delete(key); resolve(null); });
      send({ kind: 'imagePath', messageID: row.model.id, target, key });
    });
  }
  function requestImages() {
    if (imageRequestsScheduled) return;
    imageRequestsScheduled = true;
    // Finish the whole message update before admitting groups whose quota was released.
    queueMicrotask(() => {
      imageRequestsScheduled = false;
      for (const [key, group] of waitingImages) {
        if (images.size >= 24) {
          if (!group.issues.length) group.issues = group.images.map(image => {
            const issue = node("small", "issue", "This conversation displays at most 24 unique images.");
            image.replaceWith(issue);
            return issue;
          });
          continue;
        }
        waitingImages.delete(key);
        images.set(key, group);
        group.issues.forEach((issue, index) => issue.replaceWith(group.images[index]));
        group.issues = [];
        send(group.payload);
      }
    });
  }
  function layout() {
    if (activeResource) return;
    const height = root.scrollHeight;
    layoutViewport = innerHeight;
    if (height !== lastHeight) {
      lastHeight = height;
      send({ kind: "height", height });
    }
    if (follow) {
      window.scrollTo(0, document.documentElement.scrollHeight);
      lastAutoScrollY = window.scrollY;
    } else if (historyAnchor?.element.isConnected) {
      const delta = historyAnchor.element.getBoundingClientRect().top - historyAnchor.top;
      if (Math.abs(delta) > 1) {
        window.scrollBy(0, delta);
        lastAutoScrollY = window.scrollY;
      }
    }
    latest.hidden = follow;
    document.querySelectorAll('.chat-menu[open]').forEach(positionMenu);
  }
  new ResizeObserver(layout).observe(root);
  function stopFollowing() {
    follow = false;
    historyAnchor = null;
    lastAutoScrollY = null;
  }
  window.addEventListener('wheel', event => { if (event.deltaY < 0) stopFollowing(); }, { passive: true });
  window.addEventListener('touchstart', event => { touchY = event.touches[0]?.clientY ?? null; }, { passive: true });
  window.addEventListener('touchmove', event => {
    const y = event.touches[0]?.clientY ?? null;
    if (y !== null && touchY !== null && y > touchY) stopFollowing();
    touchY = y;
  }, { passive: true });
  window.addEventListener('keydown', event => {
    if (['ArrowUp', 'PageUp', 'Home'].includes(event.key) || (event.key === ' ' && event.shiftKey)) stopFollowing();
  });
  window.addEventListener("scroll", () => {
    if (activeResource) return;
    // WebKit can adjust scroll before ResizeObserver reports lazy content or viewport changes.
    if (follow && (root.scrollHeight !== lastHeight || innerHeight !== layoutViewport)) {
      layout();
      return;
    }
    if (lastAutoScrollY !== null && Math.abs(window.scrollY - lastAutoScrollY) < 2) return;
    lastAutoScrollY = null;
    historyAnchor = null;
    follow = nearBottom();
    latest.hidden = follow;
    document.querySelectorAll('.chat-menu[open]').forEach(positionMenu);
  }, { passive: true });
  window.addEventListener('resize', () => {
    layout();
    document.querySelectorAll('.chat-menu[open]').forEach(positionMenu);
  });
  latest.onclick = () => {
    follow = true;
    layout();
  };
  function inputFence(line, fence) {
    const match = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(line.trimEnd());
    if (!match) return fence;
    if (!fence) return { character: match[1][0], length: match[1].length };
    return match[1][0] === fence.character && match[1].length >= fence.length && !match[2].trim() ? null : fence;
  }
  function renderInput(row) {
    const model = row.model, text = model.text;
    if (!document.documentElement.classList.contains('agent-chat') || !['codex', 'traex'].includes(model.source?.pluginID)) {
      row.user.textContent = text;
      return;
    }
    const opened = new Set([...row.user.querySelectorAll('.skill[open]')].map(element => element.dataset.skillKey));
    const lines = text.match(/[^\n]*\n|[^\n]+$/g) || [], content = [];
    const canLoad = row.inputPreview && model.actions.some(action => action.id === 'load-text');
    let plain = '', fence = null, skillIndex = 0;
    for (let index = 0; index < lines.length; index++) {
      const line = lines[index], nextFence = inputFence(line, fence);
      if (fence || nextFence || !/^<skill>[ \t]*\r?\n?$/.test(line)) {
        plain += line;
        fence = nextFence;
        continue;
      }
      const name = /^<name>([^<>\r\n]+)<\/name>[ \t]*\r?\n?$/.exec(lines[index + 1] || '')?.[1].trim();
      const path = /^<path>([^<>\r\n]+)<\/path>[ \t]*\r?\n?$/.exec(lines[index + 2] || '')?.[1].trim();
      if (!name || !path) {
        plain += line;
        continue;
      }
      let end = index + 3, bodyFence = null;
      for (; end < lines.length; end++) {
        if (!bodyFence && /^<\/skill>[ \t]*\r?\n?$/.test(lines[end])) break;
        bodyFence = inputFence(lines[end], bodyFence);
      }
      if (end === lines.length && !canLoad) {
        plain += lines.slice(index).join('');
        break;
      }
      const before = plain.replace(/(?:\r?\n[ \t]*)+$/, '');
      if (before) content.push(document.createTextNode(before));
      plain = '';
      const details = node('details', 'skill'), summary = node('summary');
      details.dataset.skillKey = JSON.stringify([skillIndex++, name, path]);
      details.open = opened.has(details.dataset.skillKey);
      summary.append(node('span', 'skill-label', 'Skill'), node('span', 'skill-name', name));
      summary.addEventListener('click', stopFollowing);
      details.append(summary, node('div', 'skill-path', path), node('pre', 'skill-body', lines.slice(index + 3, end).join('')));
      if (end === lines.length) {
        details.append(button('Load Complete Text', () => send({ kind: 'action', messageID: row.model.id, target: 'load-text' })));
      }
      content.push(details);
      index = end;
    }
    if (plain) content.push(document.createTextNode(skillIndex ? plain.replace(/^(?:[ \t]*\r?\n)+/, '') : plain));
    row.user.replaceChildren(...content);
  }
  function codeBlock(source, language, row, preview = false) {
    const card = node("section", "card"), header = node("div", "card-header");
    const codeIndex = row.codes.push(source);
    const copy = iconButton("Copy", "copy", () => send({ kind: "code", messageID: row.model.id, reference: codeIndex }));
    header.append(node("span", "card-title", language || "Text"), copy);
    const pre = node("pre"), code = node("code", "", source);
    pre.append(code);
    const highlight = () => {
      if (source.length < 32e3 && OrbieWidgets.hljs.getLanguage(language || "")) code.innerHTML = OrbieWidgets.hljs.highlight(source, { language }).value;
    };
    card.append(header);
    if (preview) return { card, header, pre, copy, highlight };
    if (mobileChat()) {
      const modal = resourceShell(card, row, language || 'Code');
      const expand = iconButton('Open original code', 'expand', modal.open);
      expand.classList.add('mobile-only');
      expand.dataset.expand = 'true';
      header.append(expand);
      // The original source stays selectable and unwrapped inside the sheet.
      modal.shell.classList.add('code-resource');
      if (source.split("\n").length > 14) {
        const details = node('details', 'long-code');
        let inlineOpen = false;
        modal.shell.addEventListener('resource-toggle', () => {
          if (modal.expanded) {
            inlineOpen = details.open;
            details.open = true;
          } else details.open = inlineOpen;
        });
        details.append(node('summary', '', 'Show code'), pre);
        card.append(details);
      } else card.append(pre);
      highlight();
      return {card:modal.shell, header, pre, copy};
    }
    highlight();
    if (source.split("\n").length > 14) {
      const details = node("details", "long-code");
      details.append(node("summary", "", "Show code"), pre);
      card.append(details);
    } else card.append(pre);
    return { card, header, pre, copy };
  }
  function previewCard(source, language, row, kind, isDocument = false, renderSource = source) {
    const diagramIndex = kind === 'mermaid' ? row.diagramCount++ : 0;
    const { card, header, pre, copy, highlight } = codeBlock(source, language, row, true);
    const agentChat = document.documentElement.classList.contains('agent-chat');
    const maxHeight = agentChat ? 720 : 480;
    const modal = mobileChat() ? resourceShell(card, row, kind === 'html' ? 'Webpage' : 'Diagram') : null;
    if (kind === 'html') card.classList.add('html-card');
    const options = menu("Preview options");
    options.items.append(copy);
    copy.className = "";
    copy.replaceChildren(document.createTextNode("Copy"));
    card.append(pre);
    const preview = node("div", kind === "html" ? "widget" : "diagram");
    const status = node("div", "card-error");
    const show = button("Preview", () => {
      preview.hidden = false;
      pre.hidden = true;
      show.setAttribute("aria-pressed", "true");
      raw.setAttribute("aria-pressed", "false");
      layout();
    });
    const raw = button("Source", () => {
      preview.hidden = true;
      pre.hidden = false;
      show.setAttribute("aria-pressed", "false");
      raw.setAttribute("aria-pressed", "true");
      layout();
    });
    raw.addEventListener('click', highlight, { once: true });
    options.items.append(show, raw);
    const expand = iconButton("Expand", "expand", () => {
      if (compactChat()) { modal.open(); return; }
      card.classList.toggle("expanded");
      row.element.classList.toggle('expanding', card.classList.contains('expanded'));
      const label = card.classList.contains("expanded") ? "Close expanded preview" : "Expand";
      expand.title = label;
      expand.setAttribute("aria-label", label);
    });
    expand.dataset.expand = 'true';
    header.append(expand, options.details);
    card.append(preview, status);
    if (modal && kind === 'html') {
      const open = button('Open webpage', () => modal.open());
      open.className = 'open-webpage mobile-only';
      open.append(icon('expand'));
      card.append(open);
      const sync = () => {
        const inert = compactChat() && !modal.expanded;
        preview.inert = inert;
        preview.querySelector('iframe')?.setAttribute('tabindex', inert ? '-1' : '0');
      };
      modal.shell.addEventListener('resource-toggle', sync);
      narrow.addEventListener('change', sync);
      row.cleanup.push(() => narrow.removeEventListener('change', sync));
      sync();
      // The transparent button owns touches over the noninteractive first screen.
    }
    pre.hidden = true;
    show.setAttribute("aria-pressed", "true");
    let widget, started = false, userPaused = false, runVersion = 0;
    const stop = () => {
      ++runVersion;
      widget?.dispose();
      widget = void 0;
      started = false;
    };
    const run = () => {
      if (started || userPaused || !card.isConnected) return;
      if (kind === "html" && window.orbieChat.activeWidgets() >= 4) {
        status.textContent = "Four interactive previews are already running. Close another preview, then choose Run.";
        return;
      }
      started = true;
      const version = ++runVersion;
      status.textContent = "";
      if (kind === "html") {
        // Measure viewport-relative layouts (e.g. 100vh) at reading size,
        // keeping the loading placeholder stable until the document is ready.
        if (agentChat) {
          preview.style.setProperty('--initial-frame-height', maxHeight + 'px');
          preview.style.height ||= '60px';
        }
        widget = OrbieWidgets.createWidget({
          container: preview,
          code: OrbieWidgets.prepareDocument(renderSource, isDocument),
          opaqueOrigin: true,
          csp: { cdnOrigins: [] },
          animate: false,
          minHeight: 60,
          maxHeight,
          tokens: OrbieWidgets.defaultThemeTokens(dark ? "dark" : "light"),
          readyTimeoutMs: 1e4,
          onOpenLink: () => {
          },
          onError: (error) => {
            if(version === runVersion) status.textContent = error.message;
          }
        });
        // WebKit throttles transparent frames before their first size report. Local frames already have their theme.
        const slot = preview.querySelector('[data-generative-frame]');
        if (slot) slot.style.opacity = '1';
        widget.on('end', ({size}) => {
          if(version === runVersion && widget?.iframe && Number.isFinite(size.height)) {
            widget.iframe.style.height = Math.min(maxHeight, Math.max(60, size.height)) + 'px';
            preview.style.removeProperty('--initial-frame-height');
            preview.style.height = '';
          }
        });
        row.widgets.set(card, widget);
        widget.ready.then(() => {
          if(version === runVersion && widget?.iframe) {
            widget.iframe.title = 'Interactive HTML preview';
            if (modal) modal.shell.dispatchEvent(new Event('resource-toggle'));
          }
        }).catch((error) => {
          if(version !== runVersion) return;
          status.textContent = String(error);
          preview.style.height = '';
          stop();
          row.widgets.delete(card);
        });
      } else {
        if (new TextEncoder().encode(source).length > 65536 || diagramIndex >= 16) {
          status.textContent = "Diagram exceeds the preview limit. Its source is available.";
          raw.click();
          return;
        }
        loadMermaid().then(() => {
          if (!card.isConnected || version !== runVersion) return;
          mermaid.initialize({ startOnLoad: false, securityLevel: "strict", theme: dark ? "dark" : "default", htmlLabels:false, flowchart:{htmlLabels:false}, maxEdges: 500, maxTextSize: 65536, suppressErrorRendering:true, secure:['secure','securityLevel','startOnLoad','htmlLabels','flowchart','theme','maxEdges','maxTextSize','suppressErrorRendering'] });
          return mermaid.render("orbieDiagram" + ++serial, source);
        }).then((result) => {
          if (result && card.isConnected && version === runVersion) {
            const image=node('img', '', '');
            image.alt='Diagram';
            image.src=svgImageURL(sanitizeSVG(result.svg));
            image.onclick=()=>toggleImage(image, row);
            preview.replaceChildren(image);
          }
        }).catch(() => {
          if (!card.isConnected || version !== runVersion) return;
          status.textContent = "This diagram could not be rendered. Its source is available.";
          raw.click();
        });
      }
    };
    if (kind === "html") options.items.append(button("Run again", () => {
      userPaused = false;
      stop();
      row.widgets.delete(card);
      preview.replaceChildren();
      run();
    }));
    if (kind === "html") options.items.append(button("Pause", () => {
      userPaused = true;
      preview.style.height = '';
      stop();
      row.widgets.delete(card);
      preview.replaceChildren();
      status.textContent = "Preview paused. Choose Run again to restart.";
    }));
    let visible = false;
    if(kind === 'mermaid') row.redrawDiagrams.push(() => { started=false; if(visible)run(); });
    const observer = new IntersectionObserver((entries) => {
      visible = entries.some((e) => e.isIntersecting);
      if (visible) run();
      else if (kind === "html" && started) {
        // Keep scroll position stable when a tall frame is released above the viewport.
        if (agentChat && widget?.iframe) preview.style.height = widget.iframe.style.height;
        stop();
        row.widgets.delete(card);
        preview.replaceChildren();
        status.textContent = "Preview paused while offscreen.";
      }
    }, { rootMargin: "300px" });
    observer.observe(card);
    row.cleanup.push(() => {
      observer.disconnect();
      stop();
    });
    return modal?.shell || card;
  }
  function answerSegments(answer, starts) {
    const parts = [];
    let start = 0;
    for (const next of starts || []) {
      // Offsets refer to the full reply, even when only a prefix has been loaded.
      if (next >= answer.length) break;
      if (!Number.isSafeInteger(next) || next <= start + 2 || !answer.startsWith('\n\n', next - 2)) return [answer];
      parts.push(answer.slice(start, next - 2));
      start = next;
    }
    parts.push(answer.slice(start));
    return parts;
  }
  function renderAnswer(row) {
    row.cleanup.forEach((fn) => fn());
    row.cleanup = [];
    row.widgets.clear();
    row.codes = [];
    row.diagramCount = 0;
    row.redrawDiagrams = [];
    const version = row.renderVersion = (row.renderVersion || 0) + 1;
    const answer = row.model.answer;
    row.renderedAnswer = answer;
    row.body.replaceChildren();
    if (answer === null || answer === void 0) return;
    if (new TextEncoder().encode(answer).length > 524288) {
      row.body.append(node("p", "", "This reply exceeds the automatic preview limit. Copy the original reply to read it in full."));
      return;
    }
    const cards = [];
    const registered = new Map(row.model.references.map((reference, index) => [reference.target, {reference, index}]));
    const referenceForMarker = (marker) => /^(<repo:[^<>\s]+>|\(repo:[^()\s]+\))$/.test(marker) ? registered.get(marker.slice(1, -1)) : undefined;
    const referenceHTML = (entry, label) => {
      const a = node('a', 'repo', label ?? entry.reference.path);
      a.href = '#';
      a.title = entry.reference.path;
      a.dataset.reference = String(entry.index);
      return a.outerHTML;
    };
    const parser = new marked.Marked({ gfm: true, breaks: true, extensions: [{
      name: 'repoReference', level: 'inline',
      start(source) { return source.match(/<repo:|\(repo:/)?.index; },
      tokenizer(source) {
        const match = /^(<repo:[^<>\s]+>|\(repo:[^()\s]+\))/.exec(source);
        if (match) return {type:'repoReference', raw:match[0]};
      },
      renderer(token) {
        const entry = referenceForMarker(token.raw);
        return entry ? referenceHTML(entry) : node('span', '', token.raw).outerHTML;
      }
    }], renderer: {
      codespan(token) {
        const entry = referenceForMarker(token.text);
        return entry ? '<code>' + referenceHTML(entry) + '</code>' : false;
      },
      link(token) {
        const entry = registered.get(token.href);
        return entry ? referenceHTML(entry, token.text) : false;
      },
      code(token) {
        const key = cards.length;
        const fence = token.raw.match(/^ {0,3}(`{3,}|~{3,})/);
        const complete = !fence || new RegExp("\\n[ \\t]*" + fence[1][0] + "{" + fence[1].length + ",}[ \\t]*\\n?$").test(token.raw);
        cards.push({ source: token.text, language: (token.lang || "").split(/\s/)[0], complete });
        return `<div data-orbie-card="${key}"></div>`;
      },
      html(token) {
        if (token.text.startsWith("<repo:")) return token.text.replace(/</g, "&lt;").replace(/>/g, "&gt;");
        if (token.block) {
          const key = cards.length;
          cards.push({ source: token.text, language: "html", complete: true });
          return `<div data-orbie-card="${key}"></div>`;
        }
        return token.text;
      },
      image(token) {
        return imagePlaceholder(token.href, token.text).outerHTML;
      }
    } });
    const parse = text => DOMPurify.sanitize(parser.parse(text), { RETURN_DOM_FRAGMENT: true, USE_PROFILES: { html: true }, FORBID_TAGS: ["script", "style", "iframe", "object", "embed", "form", "video", "audio", "source", "button", "textarea", "select", "base", "meta", "link"], FORBID_ATTR: ["style", "id", "name", "src", "srcset", "sizes"] });
    const agentChat = document.documentElement.classList.contains('agent-chat');
    const fragment = document.createDocumentFragment();
    if (agentChat) {
      // Parse Markdown independently, but keep code indices and media limits scoped to the turn.
      for (const part of answerSegments(answer, row.model.answerSegmentStarts)) {
        const bubble = node('div', 'answer-bubble');
        bubble.append(parse(part));
        if (bubble.hasChildNodes()) fragment.append(bubble);
      }
    } else fragment.append(parse(answer));
    for (const input of fragment.querySelectorAll("input")) {
      if (input.type === "checkbox") input.disabled = true;
      else input.remove();
    }
    for (const a of fragment.querySelectorAll("a")) {
      const index = a.dataset.reference;
      if (index !== void 0) {
        a.onclick = (event) => {
          event.preventDefault();
          send({ kind: "reference", messageID: row.model.id, reference: Number(index) });
        };
        continue;
      }
      const target = a.getAttribute("href") || "";
      a.onclick = (event) => {
        event.preventDefault();
        send({ kind: "url", messageID: row.model.id, target });
      };
    }
    const shownFiles = new Set();
    const insertions = new Map(), fileRequests = [];
    let htmlCount = 0;
    for (const link of fragment.querySelectorAll('a[data-reference]')) {
      const index = Number(link.dataset.reference), reference = row.model.references[index];
      if (!reference) continue;
      const isImage = reference.previewKind === 'image', isHTML = reference.previewKind === 'html';
      if ((!isImage && !isHTML) || shownFiles.has(reference.path)) continue;
      shownFiles.add(reference.path);
      let block = link;
      const container = agentChat ? link.parentElement.closest('.answer-bubble') : fragment;
      while (block.parentNode !== container) block = block.parentNode;
      const anchor = insertions.get(block) || block;
      let preview;
      if (isImage) {
        preview = node('div', 'file-image');
        preview.append(imagePlaceholder(reference.path, reference.path.split('/').pop(), index));
      } else if (htmlCount++ >= 4) {
        preview = node('p', 'issue', 'This reply previews at most four HTML files. Open the file link for more.');
      } else {
        const key = String(++serial);
        preview = node('p', 'issue file-preview', 'Loading HTML preview…');
        const entry = { row, placeholder: preview, reference: index, cancelled: false };
        htmlFiles.set(key, entry);
        row.cleanup.push(() => { entry.cancelled = true; htmlFiles.delete(key); });
        fileRequests.push({ kind: 'html', messageID: row.model.id, reference: index, key });
      }
      anchor.after(preview);
      insertions.set(block, preview);
    }
    for (const el of fragment.querySelectorAll("[data-orbie-card]")) {
      const item = cards[Number(el.dataset.orbieCard)];
      if (!item) {
        el.remove();
        continue;
      }
      const language = item.language.toLowerCase();
      el.replaceWith(item.complete && ["html", "htm", "mermaid"].includes(language) ? previewCard(item.source, language, row, language === "mermaid" ? "mermaid" : "html") : codeBlock(item.source, language, row).card);
    }
    const paths = new Map(), plans = [];
    for (const img of fragment.querySelectorAll("img")) {
      const key = img.dataset.imageKey, target = img.dataset.imageReference;
      const index = img.dataset.repoReference === undefined ? undefined : Number(img.dataset.repoReference);
      const reference = index === undefined ? undefined : row.model.references[index];
      img.removeAttribute("data-image-reference");
      img.removeAttribute("data-repo-reference");
      if (!key || !target || (index !== undefined && reference?.previewKind !== 'image')) {
        img.remove();
        continue;
      }
      const payload = { kind: "image", messageID: row.model.id, key, ...(reference ? { reference: index } : { target }) };
      const encoder = new TextEncoder();
      if (!reference && (encoder.encode(target).length > 4096 || encoder.encode(JSON.stringify({...payload, kind: 'imagePath'})).length > 16384)) {
        img.replaceWith(node('small', 'issue', 'Image address exceeds the preview limit.'));
        continue;
      }
      let path = reference ? Promise.resolve({ path: reference.path }) : paths.get(target);
      if (!path) {
        path = resolveImagePath(row, target, key);
        paths.set(target, path);
      }
      plans.push(path.then(result => result && { ...result, image: img, payload, automatic: !!reference }));
      img.onclick = () => toggleImage(img, row);
    }
    for (const table of fragment.querySelectorAll('table')) mobileTable(table, row);
    mobileBubbles(fragment);
    row.body.append(fragment);
    // A single reply can span many screens. Only admit nearby files to the
    // transfer queue. Multiple placements of an image share the first read.
    const deferred = new Map();
    let observer;
    function whenNear(elements, load) {
      if (!agentChat) return load();
      if (!observer) {
        observer = new IntersectionObserver(entries => {
          for (const entry of entries) if (entry.isIntersecting) deferred.get(entry.target)?.();
        }, { rootMargin: '400px' });
        row.cleanup.push(() => { observer.disconnect(); deferred.clear(); });
      }
      const start = () => {
        for (const element of elements) {
          observer.unobserve(element);
          deferred.delete(element);
        }
        if (row.renderVersion === version && row.element.isConnected) load();
      };
      for (const element of elements) {
        deferred.set(element, start);
        observer.observe(element);
      }
    }
    Promise.all(plans).then(entries => {
      if (row.renderVersion !== version || !row.element.isConnected) return;
      const targets = new Map();
      for (const entry of entries) {
        if (!entry || !entry.image.isConnected) continue;
        if (entry.error) {
          entry.image.replaceWith(node('small', 'issue', entry.error));
          continue;
        }
        if (!targets.has(entry.path)) targets.set(entry.path, []);
        targets.get(entry.path).push(entry);
      }
      for (const positions of targets.values()) {
        const explicit = positions.filter(entry => !entry.automatic);
        const displayed = explicit.length ? explicit : positions.slice(0, 1);
        for (const entry of positions) if (!displayed.includes(entry)) (entry.image.closest('.file-image') || entry.image).remove();
        const key = positions[0].payload.key;
        const origin = positions.find(entry => entry.automatic) || positions[0];
        const group = { images: displayed.map(entry => entry.image), issues: [], payload: { ...origin.payload, key } };
        whenNear(group.images, () => {
          waitingImages.set(key, group);
          requestImages();
        });
        row.cleanup.push(() => {
          waitingImages.delete(key);
          if (images.delete(key)) requestImages();
        });
      }
    });
    for (const payload of fileRequests) whenNear([htmlFiles.get(payload.key).placeholder], () => send(payload));
  }
  function dispose(row) {
    row.observer.disconnect();
    row.cleanup.forEach((fn) => fn());
    row.element.remove();
  }
  window.orbieChat = {
    mermaidReady: error => completeMermaid?.(error),
    activeWidgets: () => [...rows.values()].reduce((n, row) => n + row.widgets.size, 0),
    update(messages, title, isDark, pendingNotices = {}, inputPreviewIDs = []) {
      const agentChat = document.documentElement.classList.contains('agent-chat');
      const inputPreviews = new Set(inputPreviewIDs);
      const firstID = root.firstElementChild?.dataset.messageId;
      const prepends = firstID && messages.findIndex(message => message.id === firstID) > 0;
      if (prepends) {
        const element = [...root.children].find(element => element.getBoundingClientRect().bottom > 0);
        if (element) historyAnchor = { element, top: element.getBoundingClientRect().top };
      }
      const oldFollow = prepends ? false : follow;
      const themeChanged = dark !== isDark;
      dark = isDark;
      document.documentElement.classList.toggle("dark", dark);
      const ids = new Set(messages.map((message) => message.id));
      for (const [id, row] of rows) if (!ids.has(id)) {
        dispose(row);
        rows.delete(id);
      }
      for (const model of messages) {
        let row = rows.get(model.id);
        if (!row) {
          const element = node("article");
          element.dataset.messageId = model.id;
          row = { element, model: null, user: node("div", "user"), author: node("div", "author"), reply: node("div", "reply"), activity: node("div", "activity"), status: node("div", "pending-status"), statusActions: node("div", "pending-actions"), body: node("div", "markdown-body"), actions: node("div", "actions"), issue: node("div", "issue"), delegations: node("div", "delegations"), recovery: node("div", "reply automatic-recovery"), cleanup: [], widgets: /* @__PURE__ */ new Map(), codes: [], diagramCount: 0, redrawDiagrams: [] };
          row.visible = false;
          row.observer = new IntersectionObserver(entries => {
            row.visible = entries.some(entry => entry.isIntersecting);
            if(row.visible && row.renderedAnswer !== row.model?.answer) renderAnswer(row);
          }, {rootMargin:'500px'});
          row.reply.append(row.author, row.body, row.issue);
          row.status.append(row.statusActions);
          element.append(row.user, row.status, row.reply, row.activity, row.actions, row.recovery, row.delegations);
          row.suggestion = node("div", "bot-suggestion");
          element.append(row.suggestion);
          row.delegations.setAttribute("aria-live", "polite");
          row.recovery.setAttribute("role", "status");
          row.recovery.setAttribute("aria-live", "polite");
          rows.set(model.id, row);
          root.append(element);
          row.observer.observe(element);
        }
        const previous = row.model;
        const previousPreview = row.inputPreview;
        row.inputPreview = inputPreviews.has(model.id);
        row.model = model;
        row.element.classList.toggle("pending", model.pending);
        if (previous?.pending !== model.pending) {
          if (model.pending) row.status.prepend(row.activity);
          else row.element.append(row.activity);
        }
        if(!previous || previous.text !== model.text || previous.source?.pluginID !== model.source?.pluginID || previousPreview !== row.inputPreview) renderInput(row);
        if(row.author.textContent !== "\u2726 " + title) row.author.textContent = "\u2726 " + title;
        if (!previous || previous.answer !== model.answer || JSON.stringify(previous.answerSegmentStarts) !== JSON.stringify(model.answerSegmentStarts)) {
          if(agentChat || row.visible) renderAnswer(row);
          else {
            row.cleanup.forEach(fn => fn());
            row.cleanup = [];
            row.widgets.clear();
            row.renderedAnswer = undefined;
            row.body.replaceChildren(node('p', 'issue', model.answer ? 'Preparing reply…' : ''));
          }
        }
        row.delegations.hidden = !model.delegationReports?.length;
        if (JSON.stringify(previous?.delegationReports) !== JSON.stringify(model.delegationReports)) {
          row.delegations.replaceChildren(...(model.delegationReports || []).map(text => node("div", "reply automatic-recovery", text)));
        }
        row.recovery.hidden = !model.recovery;
        if (model.recovery && JSON.stringify(previous?.recovery) !== JSON.stringify(model.recovery)) {
          const labels = {
            restarting: 'Restoring this Agent…\nI’m exiting and resuming the original conversation, then I’ll retry your last message once.',
            resending: 'Agent resumed.\nI’m resending your last message.',
            completed: 'Recovery completed.\nYour last message was submitted again. Its reply will appear below.',
            failed: 'Automatic recovery stopped.\nCheck the Agent terminal before trying again.',
            interrupted: 'Automatic recovery interrupted.'
          };
          row.recovery.textContent = ['CtrlX', labels[model.recovery.phase] || 'Check the Agent terminal for recovery status.', model.recovery.detail].filter(Boolean).join('\n\n');
          row.recovery.classList.toggle('recovering', ['restarting', 'resending'].includes(model.recovery.phase));
        }
        const waiting = model.pending && !model.answer;
        row.status.hidden = !model.pending;
        const notice = model.issue || (model.pending ? pendingNotices[model.id] || '' : '');
        const noticeChanged = row.statusNotice !== notice;
        row.statusNotice = notice;
        row.status.classList.toggle('has-issue', !!notice);
        row.reply.hidden = waiting;
        row.actions.hidden = waiting;
        if (!previous || JSON.stringify(previous.activity) !== JSON.stringify(model.activity) || previous.pending !== model.pending || JSON.stringify(previous.activityIDs) !== JSON.stringify(model.activityIDs) || noticeChanged) {
          const samePhase = previous?.pending === model.pending;
          const oldHistory = samePhase ? row.activity.querySelector('details') : null;
          const open = oldHistory?.open === true;
          const label = model.pending ? notice || model.activity.at(-1) || 'Working…' : 'Agent activity';
          const tag = model.activity.length ? 'summary' : 'div';
          const oldSummary = samePhase ? row.activity.querySelector('.activity-summary') : null;
          const summary = oldSummary?.tagName.toLowerCase() === tag ? oldSummary : node(tag, 'activity-summary');
          if (!summary.firstChild) {
            if (model.pending) {
              const dots = node('span', 'status-dots');
              dots.setAttribute('aria-hidden', 'true');
              dots.append(node('span'), node('span'), node('span'));
              summary.append(dots);
            }
            const text = node('span', 'activity-label');
            if (model.pending) {
              text.setAttribute('role', 'status');
              text.setAttribute('aria-live', 'polite');
            }
            summary.append(text);
          }
          summary.querySelector('.activity-label').textContent = label;
          if (model.activity.length) {
            const history = oldHistory || node('details');
            const log = history.querySelector('.activity-log') || node('div', 'activity-log');
            const top = log.getBoundingClientRect().top;
            const anchors = open ? [...log.children].filter(p => p.getBoundingClientRect().bottom > top && p.getBoundingClientRect().top < top + log.clientHeight)
              .map(p => ({key: p.dataset.activityKey, offset: p.getBoundingClientRect().top - top})) : [];
            // Keep the intended subpixel offset across updates; WebKit can round scrollTop.
            if (open && log.orbieAnchor?.scrollTop === log.scrollTop) anchors.unshift(log.orbieAnchor);
            const previousRows = new Map([...log.children].map(p => [p.dataset.activityKey, p]));
            const keys = activityKeys(model, log);
            const currentRows = new Map();
            model.activity.forEach((item, index) => {
              const key = keys[index], paragraph = previousRows.get(key) || node('p');
              paragraph.dataset.activityKey = key;
              if (paragraph.textContent !== item) paragraph.textContent = item;
              if (log.children[index] !== paragraph) log.insertBefore(paragraph, log.children[index] || null);
              currentRows.set(key, paragraph);
            });
            for (const [key, paragraph] of previousRows) if (!currentRows.has(key)) paragraph.remove();
            if (summary.parentNode !== history) history.prepend(summary);
            if (log.parentNode !== history) history.append(log);
            history.open = open;
            if (history.parentNode !== row.activity) row.activity.replaceChildren(history);
            // Preserve a surviving visible entry, including its partial-line offset.
            const anchor = anchors.find(item => currentRows.has(item.key));
            if (anchor) {
              const paragraph = currentRows.get(anchor.key);
              const target = log.scrollTop + paragraph.getBoundingClientRect().top - log.getBoundingClientRect().top - anchor.offset;
              const bounded = Math.max(0, Math.min(target, log.scrollHeight - log.clientHeight));
              log.scrollTop = bounded;
              log.orbieAnchor = {key: anchor.key, scrollTop: log.scrollTop, offset: target === bounded ? anchor.offset : paragraph.getBoundingClientRect().top - log.getBoundingClientRect().top};
            } else if (anchors.length) {
              log.scrollTop = 0;
              log.orbieAnchor = null;
            }
          } else if (summary.parentNode !== row.activity) row.activity.replaceChildren(summary);
          row.activity.hidden = !model.pending && !model.activity.length;
        }
        row.issue.textContent = model.pending ? '' : model.issue || (!model.answer ? 'Stopped waiting. Check the Agent tab for work still in progress.' : '');
        if (!previous || JSON.stringify(previous.actions) !== JSON.stringify(model.actions) || previous.pending !== model.pending || !!previous.answer !== !!model.answer) {
          row.actions.replaceChildren();
          row.suggestion.replaceChildren();
          row.statusActions.replaceChildren();
          const options = menu('Reply options');
          for (const action of model.actions) {
            const invoke = () => send({ kind: 'action', messageID: model.id, target: action.id });
            if (action.id === 'preview-bot') {
              row.suggestion.append(node('strong', '', 'Save “' + action.title + '” as an Orbiter?'), button('Review & Create', invoke));
            } else if (action.id === 'dismiss-bot') row.suggestion.append(button(action.title, invoke));
            else if (action.id === 'stop' && model.pending) row.statusActions.append(iconButton(action.title, 'stop', invoke));
            else if (action.id === 'copy' && !waiting) row.actions.append(iconButton(action.title, 'copy', invoke));
            else options.items.append(button(action.title, invoke));
          }
          if (!waiting || options.items.childElementCount) {
            options.items.append(button('Original replies', () => send({ kind: 'original', messageID: model.id })));
            (waiting ? row.statusActions : row.actions).append(options.details);
          }
        }
        if(themeChanged) for (const widget of row.widgets.values()) widget.setTheme(OrbieWidgets.defaultThemeTokens(dark ? "dark" : "light"));
        if(themeChanged) row.redrawDiagrams.forEach(redraw => redraw());
      }
      messages.forEach((model, index) => {
        const el = rows.get(model.id).element;
        if (root.children[index] !== el) root.insertBefore(el, root.children[index] || null);
      });
      follow = oldFollow;
      layout();
    },
    code(messageID, index) {
      return rows.get(messageID)?.codes[index - 1];
    },
    async html(key, source, error) {
      const entry = htmlFiles.get(key);
      if (!entry || !entry.placeholder.isConnected) return;
      if (error) {
        htmlFiles.delete(key);
        entry.placeholder.replaceWith(node('p', 'issue', error));
        return;
      }
      const prepared = await OrbieHTMLResources.prepare(source, entry.row.model.references[entry.reference].path, (target, base, resourceType) => new Promise((resolve, reject) => {
        if (entry.cancelled) { reject(new Error('HTML preview was removed.')); return; }
        const resourceKey = String(++serial);
        const payload = { kind: 'htmlResource', messageID: entry.row.model.id, reference: entry.reference, key: resourceKey, target, base, resourceType };
        const encoder = new TextEncoder();
        if (encoder.encode(target).length > 4096 || encoder.encode(base).length > 4096 || encoder.encode(JSON.stringify(payload)).length > 16384) {
          reject(new Error('HTML resource address exceeds the preview limit.')); return;
        }
        htmlResources.set(resourceKey, { resolve, reject });
        entry.row.cleanup.push(() => { htmlResources.delete(resourceKey); reject(new Error('HTML preview was removed.')); });
        send(payload);
      }));
      if (entry.cancelled || !entry.placeholder.isConnected) return;
      htmlFiles.delete(key);
      const card = previewCard(source, 'html', entry.row, 'html', true, prepared.source);
      const path = entry.row.model.references[entry.reference].path;
      card.querySelector('.card-title').textContent = path.split('/').pop();
      card.querySelector('.card-title').title = path;
      if (card.classList.contains('resource-shell')) {
        card.setAttribute('aria-label', path.split('/').pop());
        card.querySelector('.resource-header strong').textContent = path.split('/').pop();
      }
      if (prepared.warnings.length) card.append(node('div', 'card-error', 'Some HTML resources could not be loaded:\n' + prepared.warnings.join('\n')));
      entry.placeholder.replaceWith(card);
    },
    htmlResource(key, base64, mime, path, error) {
      const pending = htmlResources.get(key);
      htmlResources.delete(key);
      if (error) pending?.reject(new Error(error));
      else pending?.resolve({ base64, mime, path });
    },
    imagePath(key, path, error) {
      const resolve = imagePaths.get(key);
      imagePaths.delete(key);
      resolve?.({ path, error });
    },
    async image(key, base64, error, svg, mime) {
      const group = images.get(key);
      if (!group) return;
      let source;
      if (!error) {
        try { source = svg ? svgImageURL(sanitizeSVG(svg)) : (mime === 'image/jpeg' ? "data:image/jpeg;base64," : "data:image/png;base64,") + base64; }
        catch { error = 'This image cannot be decoded.'; }
      }
      await Promise.all(group.images.map(async image => {
        let failure = error;
        if (!failure) {
          try {
            image.decoding = 'async';
            image.src = source;
            await image.decode();
          } catch { failure = 'This image cannot be decoded.'; }
        }
        if (images.get(key) !== group || !image.isConnected) return;
        if (failure) {
          image.removeAttribute('src');
          image.replaceWith(node('small', 'issue', failure));
        } else image.classList.remove('image-placeholder');
      }));
    }
  };
  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape") {
      const expanded=document.querySelectorAll('.card.expanded [data-expand], img.expanded-image');
      if(expanded.length){event.preventDefault();event.stopPropagation();expanded.forEach(element=>element.click());}
    }
  });
  send({ kind: "ready" });
})();
