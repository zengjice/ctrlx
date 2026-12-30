"use strict";
(() => {
  const root = document.getElementById("messages");
  const latest = document.getElementById("latest");
  const rows = /* @__PURE__ */ new Map(), images = /* @__PURE__ */ new Map(), waitingImages = new Map();
  const userImages = new Map();
  const htmlFiles = new Map(), htmlResources = new Map(), markdownFiles = new Map(), mermaidFiles = new Map();
  const imagePaths = new Map();
  let imageRequestsScheduled = false;
  let dark = false, follow = true, serial = 0, lastHeight = -1, lastAutoScrollY = null, currentPreviewToken = '';
  let historyAnchor = null, layoutViewport = innerHeight, touchY = null;
  let pendingRestore = null, recordsScroll = false, reportScrollTimer = null, lastReportedScroll = null, activeScrollKey = null, scrollStateEpoch = 0;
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
    down: '<path d="M12 4v16m-6-6 6 6 6-6"/>',
    photo: '<rect x="3" y="5" width="18" height="14" rx="2"/><circle cx="8.5" cy="10" r="1.5"/><path d="m21 15-5-5-4 4-2-2-7 7"/>',
    file: '<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"/><path d="M14 3v5h5"/>'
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
  function syncArticleExpanded(row) {
    row.element.classList.toggle('expanding', !!row.element.querySelector('.resource-modal, img.expanded-image'));
  }
  // Keep the iframe in its original DOM parent. Moving it into a sheet reloads it.
  function resourceShell(content, row, title, cleanup = row.cleanup) {
    const shell = node('dialog', 'resource-shell');
    shell.open = true;
    shell.setAttribute('role', 'group');
    shell.setAttribute('aria-label', title);
    const header = node('header', 'resource-header');
    const label = node('strong', '', title);
    const done = button('Done', () => close());
    header.append(label, done);
    shell.append(header, content);
    let placeholder, saved, origin;
    function close(disposing = false) {
      if (!saved) return;
      const state = saved;
      saved = null;
      activeResource = null;
      touchY = null;
      shell.classList.remove('resource-modal');
      shell.setAttribute('role', 'group');
      shell.close();
      shell.open = true;
      placeholder.remove();
      document.documentElement.classList.remove('resource-open');
      syncArticleExpanded(row);
      send({kind:'resource', expanded:false});
      const sameSession = activeScrollKey === state.scrollKey;
      const shouldRestoreScroll = sameSession && !pendingRestore && scrollStateEpoch === state.epoch;
      if (shouldRestoreScroll) {
        follow = state.follow;
        historyAnchor = state.anchor;
        window.scrollTo(0, state.y);
        lastAutoScrollY = window.scrollY;
      }
      shell.dispatchEvent(new Event('resource-toggle'));
      layout();
      if (!disposing && sameSession && shell.isConnected) {
        const focusTarget = (origin && origin.isConnected && !origin.hidden && origin.getClientRects().length)
          ? origin
          : shell.querySelector('[data-expand]');
        focusTarget?.focus({preventScroll:true});
      }
    }
    function open() {
      if (saved) { close(); return; }
      activeResource?.close(true);
      origin = document.activeElement;
      touchY = null;
      if (!follow && !historyAnchor?.element.isConnected && root.children.length > 0) {
        const captured = captureAnchor();
        if (captured) historyAnchor = { element: captured.element, top: captured.top };
      }
      saved = {follow, anchor:historyAnchor, y:window.scrollY, epoch:scrollStateEpoch, scrollKey:activeScrollKey};
      placeholder = node('div', 'resource-placeholder');
      placeholder.style.height = shell.getBoundingClientRect().height + 'px';
      shell.before(placeholder);
      shell.close();
      shell.classList.add('resource-modal');
      shell.setAttribute('role', 'dialog');
      activeResource = {close};
      document.documentElement.classList.add('resource-open');
      syncArticleExpanded(row);
      shell.showModal();
      send({kind:'resource', expanded:true});
      shell.dispatchEvent(new Event('resource-toggle'));
    }
    shell.addEventListener('cancel', event => {
      event.preventDefault();
      const opened = shell.querySelector('.chat-menu[open]');
      if (opened) {
        opened.open = false;
        opened.querySelector('summary')?.focus();
        return;
      }
      const expandedImage = shell.querySelector('img.expanded-image');
      if (expandedImage) {
        expandedImage.click();
        return;
      }
      close();
    });
    cleanup.push(() => close(true));
    return {shell, open, close, get expanded() { return !!saved; }};
  }
  narrow.addEventListener('change', () => { layout(); });
  function chatTable(table, row) {
    if (table.parentElement?.closest('table')) return;
    const card = node('section', 'mobile-table');
    table.before(card);
    const source = node('div', 'table-original');
    source.append(table);
    const heading = [...(table.tHead?.rows[0]?.cells || [])];
    const records = [...table.tBodies].flatMap(body => [...body.rows]);
    const columns = heading.length;
    const regular = mobileChat() && columns > 3 && [...table.rows].every(tr =>
      tr.cells.length === columns && [...tr.cells].every(cell => cell.colSpan === 1 && cell.rowSpan === 1));
    let list = null;
    if (regular) {
      list = node('div', 'table-records');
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
    const syncStickyColumn = () => {
      if (!modal.expanded) {
        source.classList.remove('no-sticky-first');
        return;
      }
      const containerWidth = source.clientWidth;
      const firstCell = [...table.rows].map(tr => tr.cells[0]).find(cell => cell && cell.colSpan === 1) || table.rows[0]?.cells[0];
      if (!containerWidth || !firstCell) {
        source.classList.remove('no-sticky-first');
        return;
      }
      source.classList.toggle('no-sticky-first', firstCell.getBoundingClientRect().width > containerWidth * 0.4);
    };
    modal.shell.addEventListener('resource-toggle', syncStickyColumn);
    const tableResizeObserver = new ResizeObserver(syncStickyColumn);
    tableResizeObserver.observe(source);
    row.cleanup.push(() => tableResizeObserver.disconnect());
    const open = button('Open complete table', () => {
      modal.open();
    });
    open.className = 'table-open';
    open.append(node('span', 'table-count', columns ? records.length + ' rows · ' + columns + ' columns' : 'Original layout'), icon('expand'));
    if (list) card.append(list);
    card.append(modal.shell, open);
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
      opened.querySelector('summary')?.focus();
      event.preventDefault();
      event.stopPropagation();
      return;
    }
    const expandedImage = document.querySelector('img.expanded-image');
    if (expandedImage) {
      expandedImage.click();
      event.preventDefault();
      event.stopPropagation();
      return;
    }
    if (activeResource) {
      activeResource.close();
      event.preventDefault();
      event.stopPropagation();
    }
  }, true);
  latest.replaceChildren(icon('down'));
  latest.title = 'Back to latest';
  latest.setAttribute('aria-label', 'Back to latest');
  const nearBottom = () => window.scrollY + window.innerHeight >= document.documentElement.scrollHeight - 28;
  function toggleImage(image, row, cleanup = row.cleanup) {
    if (compactChat() && !image.closest('.resource-modal')) {
      const copy = image.cloneNode(true);
      copy.className = 'resource-image';
      const modal = resourceShell(copy, row, image.alt || 'Image', cleanup);
      image.after(modal.shell);
      modal.shell.addEventListener('resource-toggle', () => {
        if (!modal.expanded) modal.shell.remove();
      });
      modal.open();
      return;
    }
    image.classList.toggle('expanded-image');
    syncArticleExpanded(row);
    if (image.classList.contains('expanded-image') && !image.dataset.expandCleanup) {
      image.dataset.expandCleanup = '1';
      cleanup.push(() => {
        image.classList.remove('expanded-image');
        delete image.dataset.expandCleanup;
        syncArticleExpanded(row);
      });
    }
  }
  function imagePlaceholder(target, alt, reference) {
    const image = node("img", "image-placeholder");
    image.alt = alt;
    image.dataset.imageKey = String(++serial);
    image.dataset.imageReference = target;
    if (reference !== undefined) image.dataset.repoReference = String(reference);
    return image;
  }
  function resolveImagePath(row, target, key, markdownReference) {
    return new Promise(resolve => {
      imagePaths.set(key, resolve);
      row.cleanup.push(() => { imagePaths.delete(key); resolve(null); });
      if (markdownReference !== undefined) {
        send({ kind: 'markdownImagePath', messageID: row.model.id, reference: markdownReference, target, key });
      } else {
        send({ kind: 'imagePath', messageID: row.model.id, target, key });
      }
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
  function captureAnchor() {
    const element = [...root.children].find(el => el.getBoundingClientRect().bottom > 0) || root.firstElementChild;
    if (!element) return null;
    return { element, messageID: element.dataset.messageId || null, top: element.getBoundingClientRect().top };
  }
  function emitScroll() {
    reportScrollTimer = null;
    if (!recordsScroll || pendingRestore || activeResource || !root.children.length) return;
    const anchor = follow ? null : captureAnchor();
    const state = {
      scrollKey: activeScrollKey,
      follow,
      anchorMessageID: anchor?.messageID || null,
      anchorOffsetTop: anchor ? Math.round(anchor.top * 10) / 10 : 0,
      scrollY: Math.round(Math.max(0, window.scrollY) * 10) / 10
    };
    const signature = JSON.stringify(state);
    if (signature === lastReportedScroll) return;
    lastReportedScroll = signature;
    send({ kind: 'scroll', ...state });
  }
  function scheduleScrollReport(immediate = false) {
    if (!recordsScroll || pendingRestore || activeResource) return;
    if (reportScrollTimer) { clearTimeout(reportScrollTimer); reportScrollTimer = null; }
    if (immediate) emitScroll();
    else reportScrollTimer = setTimeout(emitScroll, 120);
  }
  function cancelPendingRestore() {
    if (!pendingRestore) return;
    pendingRestore = null;
  }
  function applyPendingRestore() {
    if (!pendingRestore || activeResource || !root.children.length) return;
    const maxScroll = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
    let targetY;
    if (pendingRestore.anchorMessageID) {
      const row = rows.get(pendingRestore.anchorMessageID);
      if (row?.element.isConnected) {
        targetY = window.scrollY + row.element.getBoundingClientRect().top - pendingRestore.anchorOffsetTop;
      } else {
        targetY = pendingRestore.scrollY;
      }
    } else {
      targetY = pendingRestore.scrollY;
    }
    const clamped = Math.max(0, Math.min(Number.isFinite(targetY) ? targetY : 0, maxScroll));
    window.scrollTo(0, clamped);
    lastAutoScrollY = window.scrollY;
    latest.hidden = follow;
  }
  function layout() {
    if (activeResource) return;
    const height = root.scrollHeight;
    layoutViewport = innerHeight;
    if (height !== lastHeight) {
      lastHeight = height;
      send({ kind: "height", height });
    }
    if (pendingRestore) {
      applyPendingRestore();
    } else if (follow) {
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
    const changed = follow;
    follow = false;
    pendingRestore = null;
    historyAnchor = null;
    lastAutoScrollY = null;
    latest.hidden = false;
    if (changed) scheduleScrollReport();
  }
  window.addEventListener('wheel', event => {
    if (activeResource) return;
    cancelPendingRestore();
    if (event.deltaY < 0) stopFollowing();
  }, { passive: true });
  window.addEventListener('touchstart', event => {
    if (activeResource) return;
    touchY = event.touches[0]?.clientY ?? null;
  }, { passive: true });
  window.addEventListener('touchmove', event => {
    if (activeResource) return;
    const y = event.touches[0]?.clientY ?? null;
    if (y !== null && touchY !== null) {
      if (Math.abs(y - touchY) > 4) cancelPendingRestore();
      if (y > touchY) stopFollowing();
    }
    touchY = y;
  }, { passive: true });
  window.addEventListener('keydown', event => {
    if (activeResource) return;
    if (['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End'].includes(event.key) || event.key === ' ') {
      cancelPendingRestore();
    }
    if (['ArrowUp', 'PageUp', 'Home'].includes(event.key) || (event.key === ' ' && event.shiftKey)) stopFollowing();
  });
  window.addEventListener("scroll", () => {
    if (activeResource) return;
    // WebKit can adjust scroll before ResizeObserver reports lazy content or viewport changes.
    if (root.scrollHeight !== lastHeight || innerHeight !== layoutViewport) {
      layout();
      return;
    }
    if (lastAutoScrollY !== null && Math.abs(window.scrollY - lastAutoScrollY) < 2) return;
    lastAutoScrollY = null;
    historyAnchor = null;
    if (pendingRestore) pendingRestore = null;
    follow = nearBottom();
    latest.hidden = follow;
    scheduleScrollReport();
    document.querySelectorAll('.chat-menu[open]').forEach(positionMenu);
  }, { passive: true });
  window.addEventListener('resize', () => {
    layout();
    document.querySelectorAll('.chat-menu[open]').forEach(positionMenu);
  });
  latest.onclick = () => {
    pendingRestore = null;
    historyAnchor = null;
    follow = true;
    layout();
    scheduleScrollReport(true);
  };
  function inputFence(line, fence) {
    const match = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(line.trimEnd());
    if (!match) return fence;
    if (!fence) return { character: match[1][0], length: match[1].length };
    return match[1][0] === fence.character && match[1].length >= fence.length && !match[2].trim() ? null : fence;
  }
  const USER_IMAGE_EXTS = new Set(['png', 'jpg', 'jpeg', 'gif', 'heic', 'webp', 'tiff', 'tif', 'bmp', 'svg']);
  const STRICT_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
  const SHELL_ESCAPED = new Set([' ', '\t', '(', ')', "'", '"', '$', '\\', '`', '!', ';', '&', '|', '*', '?', '[', ']', '<', '>', '#', '{', '}', '~']);
  const TRUNCATED_TEMP_PREFIXES = ['/var/folders/', '/private/var/folders/', '/tmp/', '/private/tmp/'];
  const utf8Length = (value) => new TextEncoder().encode(value).length;
  function isControlChar(str) {
    for (let i = 0; i < str.length; i++) {
      const code = str.charCodeAt(i);
      if (code <= 0x1f || (code >= 0x7f && code <= 0x9f)) return true;
    }
    return false;
  }
  function isImageFilename(name) {
    const dot = name.lastIndexOf('.');
    if (dot <= 0 || dot === name.length - 1) return false;
    return USER_IMAGE_EXTS.has(name.slice(dot + 1).toLowerCase());
  }
  function stagedDisplayName(filename, isChatStaged) {
    if (!isChatStaged) return filename;
    const match = /^[1-9][0-9]*-(.+)$/.exec(filename);
    return match && match[1] ? match[1] : filename;
  }
  function isValidStagedFilename(name) {
    return !!name && utf8Length(name) <= 255 && name !== '.' && name !== '..' && !name.includes('/') && !isControlChar(name);
  }
  function parseStagedPath(path) {
    if (!path.startsWith('/') || path.includes('\0') || path.includes('\n') || path.includes('\r')) return null;
    const lastSlash = path.lastIndexOf('/');
    if (lastSlash <= 0) return null;
    const filename = path.slice(lastSlash + 1);
    if (!isValidStagedFilename(filename)) return null;
    const dirPath = path.slice(0, lastSlash);
    const dirSlash = dirPath.lastIndexOf('/');
    if (dirSlash < 0) return null;
    const dirName = dirPath.slice(dirSlash + 1);
    const parentDir = dirSlash === 0 ? '/' : dirPath.slice(0, dirSlash);
    const parts = parentDir.split('/').filter(Boolean);
    if (parts.includes('..') || parts.includes('.')) return null;
    let isChatStaged = false;
    let suffix = null;
    if (dirName.startsWith('ctrlx-drop-chat-')) {
      isChatStaged = true;
      suffix = dirName.slice('ctrlx-drop-chat-'.length);
    } else if (dirName.startsWith('ctrlx-drop-')) {
      suffix = dirName.slice('ctrlx-drop-'.length);
    }
    if (!suffix || !STRICT_UUID_RE.test(suffix)) return null;
    return {
      rawPath: path,
      displayName: stagedDisplayName(filename, isChatStaged),
      isImage: isImageFilename(filename),
      isTruncated: false
    };
  }
  function isPartialUUID(value) {
    if (value.length > 36) return false;
    const hyphens = new Set([8, 13, 18, 23]);
    for (let i = 0; i < value.length; i++) {
      const ch = value[i];
      if (hyphens.has(i)) {
        if (ch !== '-') return false;
      } else if (!/[0-9a-f]/i.test(ch)) {
        return false;
      }
    }
    return true;
  }
  function hasFileExtension(name) {
    const dot = name.lastIndexOf('.');
    if (dot <= 0) return false;
    return /^[A-Za-z0-9]{1,10}$/.test(name.slice(dot + 1));
  }
  function isAngleCloseBoundary(text, closeIndex) {
    const next = closeIndex + 1;
    if (next >= text.length) return true;
    const ch = text[next];
    if (isSpaceChar(ch)) return true;
    return ch === '<' && next + 1 < text.length && text[next + 1] === '/';
  }
  function hasTraversalSegments(path) {
    return path.split('/').some(part => part === '.' || part === '..');
  }
  function matchesTruncatedTempDirectory(candidate, isBracketed) {
    if (isBracketed && candidate.length >= 5 && TRUNCATED_TEMP_PREFIXES.some(prefix => prefix.startsWith(candidate))) {
      return true;
    }
    for (const prefix of ['/var/folders/', '/private/var/folders/']) {
      if (!candidate.startsWith(prefix)) continue;
      const rest = candidate.slice(prefix.length);
      const trailingSlash = rest.endsWith('/');
      const parts = rest.split('/').filter(Boolean);
      if (parts.length <= 2) return true;
      if (parts.length === 3) return parts[2] === 'T';
      if (parts.length === 4) return parts[2] === 'T' && !trailingSlash && 'ctrlx-drop-chat-'.startsWith(parts[3]);
      return false;
    }
    for (const prefix of ['/tmp/', '/private/tmp/']) {
      if (!candidate.startsWith(prefix)) continue;
      const rest = candidate.slice(prefix.length);
      if (rest.includes('/')) return false;
      if (!rest) return isBracketed;
      const minLen = isBracketed ? 1 : 5;
      return rest.length >= minLen && 'ctrlx-drop-chat-'.startsWith(rest);
    }
    return false;
  }
  function parseTruncatedStagedPath(candidate, isBracketed, isTruncatedPreview) {
    if (!isTruncatedPreview || !candidate.startsWith('/') || candidate.includes('\0') || candidate.includes('\n') || candidate.includes('\r') || isControlChar(candidate)) {
      return null;
    }
    const markerIndex = candidate.indexOf('/ctrlx-drop-');
    if (markerIndex >= 0) {
      const ancestor = candidate.slice(0, markerIndex);
      if (hasTraversalSegments(ancestor)) return null;
      const afterMarker = candidate.slice(markerIndex + '/ctrlx-drop-'.length);
      if (afterMarker.startsWith('buf-')) return null;
      const isChatStaged = afterMarker.startsWith('chat-');
      const afterPrefix = isChatStaged ? afterMarker.slice('chat-'.length) : afterMarker;
      const slash = afterPrefix.indexOf('/');
      if (slash >= 0) {
        const uuid = afterPrefix.slice(0, slash);
        if (!STRICT_UUID_RE.test(uuid)) return null;
        const partialName = afterPrefix.slice(slash + 1);
        if (partialName.includes('/') || utf8Length(partialName) > 255) return null;
        if (!partialName || partialName === '.' || partialName === '..') {
          return { rawPath: candidate, displayName: 'Attachment…', isImage: false, isTruncated: true };
        }
        const cleaned = stagedDisplayName(partialName, isChatStaged);
        if (!cleaned || cleaned === '.' || cleaned === '..') {
          return { rawPath: candidate, displayName: 'Attachment…', isImage: false, isTruncated: true };
        }
        return {
          rawPath: candidate,
          displayName: cleaned + '…',
          isImage: isImageFilename(partialName),
          isTruncated: true
        };
      }
      if ('chat-'.startsWith(afterMarker) || isPartialUUID(afterPrefix)) {
        return { rawPath: candidate, displayName: 'Attachment…', isImage: false, isTruncated: true };
      }
      return null;
    }
    if (hasTraversalSegments(candidate)) return null;
    if (matchesTruncatedTempDirectory(candidate, isBracketed)) {
      return { rawPath: candidate, displayName: 'Attachment…', isImage: false, isTruncated: true };
    }
    const lastSlash = candidate.lastIndexOf('/');
    if (lastSlash >= 0) {
      const tail = candidate.slice(lastSlash + 1);
      if (tail.length >= 6 && 'ctrlx-drop-chat-'.startsWith(tail)) {
        return { rawPath: candidate, displayName: 'Attachment…', isImage: false, isTruncated: true };
      }
    }
    return null;
  }
  function findClosingBackticks(text, start, length) {
    let i = start;
    while (i < text.length) {
      if (text[i] === '`') {
        let end = i;
        while (end < text.length && text[end] === '`') end++;
        if (end - i === length) return end;
        i = end;
      } else i++;
    }
    return -1;
  }
  function isSpaceChar(ch) {
    return ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r';
  }
  function consumeShellEscapedToken(text, start) {
    let out = '', i = start;
    while (i < text.length) {
      const ch = text[i];
      if (isSpaceChar(ch)) break;
      if (ch === '\\' && i + 1 < text.length && SHELL_ESCAPED.has(text[i + 1])) {
        out += text[i + 1];
        i += 2;
        continue;
      }
      out += ch;
      i++;
    }
    return { unescaped: out, end: i };
  }
  function parseUserPlainText(text, isTruncatedPreview, atEndOfText) {
    const segments = [];
    const pushText = value => {
      if (!value) return;
      const last = segments[segments.length - 1];
      if (last && last.type === 'text') last.value += value;
      else segments.push({ type: 'text', value });
    };
    let i = 0, literalStart = 0;
    while (i < text.length) {
      const ch = text[i];
      if (ch === '`') {
        let tickEnd = i;
        while (tickEnd < text.length && text[tickEnd] === '`') tickEnd++;
        const closeEnd = findClosingBackticks(text, tickEnd, tickEnd - i);
        i = closeEnd >= 0 ? closeEnd : tickEnd;
        continue;
      }
      if (ch === '<' && i + 1 < text.length && text[i + 1] === '/') {
        let scan = i + 1, closedAt = -1;
        while (scan < text.length) {
          const c = text[scan];
          if (c === '>') { closedAt = scan; break; }
          if (c === '\n' || c === '\r') break;
          if (c === '<' && scan + 1 < text.length && text[scan + 1] === '/') break;
          scan++;
        }
        if (closedAt >= 0) {
          let chosenClose = closedAt;
          const firstCandidate = text.slice(i + 1, closedAt);
          const firstParsed = parseStagedPath(firstCandidate);
          if (firstParsed && !hasFileExtension(firstCandidate.slice(firstCandidate.lastIndexOf('/') + 1))) {
            let lookahead = closedAt + 1, extendedClose = -1;
            while (lookahead < text.length) {
              const c = text[lookahead];
              if (c === '\n' || c === '\r' || c === '<' || c === '/') break;
              if (c === '>' && isAngleCloseBoundary(text, lookahead)) {
                const candidate = text.slice(i + 1, lookahead);
                if (parseStagedPath(candidate) && hasFileExtension(candidate.slice(candidate.lastIndexOf('/') + 1))) {
                  extendedClose = lookahead;
                }
              }
              lookahead++;
            }
            if (extendedClose >= 0) chosenClose = extendedClose;
          }
          const parsed = chosenClose === closedAt ? firstParsed : parseStagedPath(text.slice(i + 1, chosenClose));
          if (parsed) {
            pushText(text.slice(literalStart, i));
            segments.push({ type: 'attachment', ...parsed });
            i = chosenClose + 1;
            literalStart = i;
            continue;
          }
        } else if (atEndOfText && scan === text.length && isTruncatedPreview) {
          const truncated = parseTruncatedStagedPath(text.slice(i + 1), true, isTruncatedPreview);
          if (truncated) {
            pushText(text.slice(literalStart, i));
            segments.push({ type: 'attachment', ...truncated });
            i = text.length;
            literalStart = i;
            break;
          }
        }
        i++;
        continue;
      }
      if (ch === '/' && (i === 0 || isSpaceChar(text[i - 1]))) {
        const { unescaped, end } = consumeShellEscapedToken(text, i);
        if (atEndOfText && end === text.length && isTruncatedPreview) {
          const truncated = parseTruncatedStagedPath(unescaped, false, true);
          if (truncated) {
            pushText(text.slice(literalStart, i));
            segments.push({ type: 'attachment', ...truncated });
            i = end;
            literalStart = i;
            break;
          }
        } else {
          const parsed = parseStagedPath(unescaped);
          if (parsed) {
            pushText(text.slice(literalStart, i));
            segments.push({ type: 'attachment', ...parsed });
            i = end;
            literalStart = i;
            continue;
          }
        }
        i = end;
        continue;
      }
      i++;
    }
    pushText(text.slice(literalStart));
    return segments;
  }
  function makeUserAttachmentChip(displayName, isImage, loading = false) {
    const chip = node('span', 'user-attachment-chip' + (isImage ? ' is-image' : ' is-file') + (loading ? ' is-loading' : ''));
    chip.title = displayName;
    chip.append(icon(isImage ? 'photo' : 'file'), node('span', 'user-attachment-name', displayName));
    return chip;
  }
  function makeUserThumbnailImage(src, alt, row) {
    const img = node('img', 'user-attachment-image');
    img.src = src;
    img.alt = alt;
    img.title = alt;
    img.addEventListener('click', () => toggleImage(img, row, row.inputCleanup));
    return img;
  }
  function requestUserAttachmentPreview(row, slot, placeholder, item) {
    const key = String(++serial);
    const token = currentPreviewToken;
    const version = row.inputRenderVersion;
    placeholder.classList.add('is-loading');
    const entry = { row, version, previewToken: token, rawPath: item.rawPath, displayName: item.displayName, slot, placeholder };
    userImages.set(key, entry);
    row.inputCleanup.push(() => { userImages.delete(key); });
    send({ kind: 'userAttachmentImage', messageID: row.model.id, target: item.rawPath, key });
  }
  function retryPendingUserAttachments(row) {
    if (!row.retryableUserAttachments?.length) return;
    // Cancel obsolete in-flight requests from prior connection/capability tokens for this row.
    for (const [key, entry] of userImages) {
      if (entry.row === row && entry.previewToken !== currentPreviewToken) {
        userImages.delete(key);
      }
    }
    const stillPending = [];
    for (const pending of row.retryableUserAttachments) {
      if (!pending.slot.isConnected) continue;
      const cached = row.loadedUserImages.get(pending.rawPath);
      if (cached) {
        pending.slot.replaceChildren(makeUserThumbnailImage(cached, pending.displayName, row));
        continue;
      }
      stillPending.push(pending);
      requestUserAttachmentPreview(row, pending.slot, pending.placeholder, pending);
    }
    row.retryableUserAttachments = stillPending;
  }
  function appendUserPlainSegmentNodes(text, row, isTruncatedPreview, atEndOfText, out) {
    const segments = parseUserPlainText(text, isTruncatedPreview, atEndOfText);
    if (!segments.some(seg => seg.type === 'attachment')) {
      if (text) out.push(document.createTextNode(text));
      return;
    }
    const groups = [];
    for (const seg of segments) {
      const prev = groups[groups.length - 1];
      if (seg.type === 'attachment') {
        if (prev && prev.type === 'attachments') prev.items.push(seg);
        else groups.push({ type: 'attachments', items: [seg] });
      } else if (prev && prev.type === 'attachments' && !seg.value.trim()) {
        // Collapse pure whitespace between adjacent attachments in one strip.
        groups.push({ type: 'gap', value: seg.value });
      } else {
        groups.push(seg);
      }
    }
    // Restore trailing gap if not followed by another attachment.
    const collapsed = [];
    for (let i = 0; i < groups.length; i++) {
      const g = groups[i];
      if (g.type === 'gap') {
        if (groups[i + 1]?.type === 'attachments') {
          continue;
        }
        collapsed.push({ type: 'text', value: g.value });
      } else if (g.type === 'attachments' && collapsed[collapsed.length - 1]?.type === 'attachments') {
        collapsed[collapsed.length - 1].items.push(...g.items);
      } else {
        collapsed.push(g);
      }
    }
    for (let i = 0; i < collapsed.length; i++) {
      const block = collapsed[i];
      if (block.type === 'text') {
        let value = block.value;
        if (collapsed[i - 1]?.type === 'attachments') value = value.replace(/^(?:[ \t]*\r?\n)+/, '');
        if (collapsed[i + 1]?.type === 'attachments') value = value.replace(/(?:\r?\n[ \t]*)+$/, '');
        if (value) out.push(document.createTextNode(value));
      } else {
        const container = node('div', 'user-attachments');
        container.classList.toggle('is-multi', block.items.length > 1);
        for (const item of block.items) {
          if (item.isTruncated || !item.isImage) {
            container.append(makeUserAttachmentChip(item.displayName, item.isImage, false));
          } else {
            const slot = node('div', 'user-attachment-slot');
            slot.dataset.attachmentPath = item.rawPath;
            const cached = row.loadedUserImages.get(item.rawPath);
            if (cached) {
              slot.append(makeUserThumbnailImage(cached, item.displayName, row));
            } else {
              const placeholder = makeUserAttachmentChip(item.displayName, true, true);
              slot.append(placeholder);
              const pending = { rawPath: item.rawPath, displayName: item.displayName, slot, placeholder };
              row.retryableUserAttachments.push(pending);
              requestUserAttachmentPreview(row, slot, placeholder, pending);
            }
            container.append(slot);
          }
        }
        out.push(container);
      }
    }
  }
  function renderInput(row) {
    row.inputCleanup.forEach(fn => fn());
    row.inputCleanup = [];
    row.retryableUserAttachments = [];
    row.inputRenderVersion = (row.inputRenderVersion || 0) + 1;
    const model = row.model, text = model.text;
    const isCodex = ['codex', 'traex'].includes(model.source?.pluginID);
    const opened = isCodex ? new Set([...row.user.querySelectorAll('.skill[open]')].map(element => element.dataset.skillKey)) : new Set();
    const lines = text.match(/[^\n]*\n|[^\n]+$/g) || [], content = [];
    const canLoad = row.inputPreview && model.actions.some(action => action.id === 'load-text');
    let plain = '', fence = null, skillIndex = 0;
    const flushPlain = (atEndOfText, trimLeadingAfterSkill = false) => {
      if (!plain) return;
      const value = trimLeadingAfterSkill ? plain.replace(/^(?:[ \t]*\r?\n)+/, '') : plain;
      plain = '';
      if (value) appendUserPlainSegmentNodes(value, row, row.inputPreview, atEndOfText, content);
    };
    for (let index = 0; index < lines.length; index++) {
      const line = lines[index], nextFence = inputFence(line, fence);
      if (fence || nextFence) {
        flushPlain(false, false);
        content.push(document.createTextNode(line));
        fence = nextFence;
        continue;
      }
      if (!isCodex || !/^<skill>[ \t]*\r?\n?$/.test(line)) {
        plain += line;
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
      plain = '';
      if (before) appendUserPlainSegmentNodes(before, row, false, false, content);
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
    flushPlain(true, skillIndex > 0);
    row.user.replaceChildren(...content);
  }
  function normalizeMermaidSVG(svg) {
    const viewBox = (svg.getAttribute('viewBox') || '').trim().split(/[\s,]+/).map(Number);
    if (viewBox.length === 4 && Number.isFinite(viewBox[2]) && Number.isFinite(viewBox[3]) && viewBox[2] > 0 && viewBox[3] > 0) {
      const widthAttr = (svg.getAttribute('width') || '').trim();
      const heightAttr = (svg.getAttribute('height') || '').trim();
      if (!widthAttr || widthAttr.endsWith('%')) svg.setAttribute('width', String(Math.ceil(viewBox[2])));
      if (!heightAttr || heightAttr.endsWith('%')) svg.setAttribute('height', String(Math.ceil(viewBox[3])));
      svg.style.removeProperty('max-width');
    }
    return svg;
  }
  function makeOpenOverlay(labelText, extraClass, onOpen) {
    const open = button('', onOpen);
    open.className = extraClass ? 'open-webpage ' + extraClass : 'open-webpage';
    open.setAttribute('aria-label', labelText);
    const pill = node('span', 'open-webpage-label', labelText);
    pill.append(icon('expand'));
    open.append(pill);
    return open;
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
    const modal = resourceShell(card, row, language || 'Code');
    const expand = iconButton('Open original code', 'expand', modal.open);
    expand.dataset.expand = 'true';
    header.append(expand);
    // The original source stays selectable and unwrapped inside the modal.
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
    return { card: modal.shell, header, pre, copy };
  }
  function previewCard(source, language, row, kind, isDocument = false, renderSource = source) {
    const diagramIndex = kind === 'mermaid' ? row.diagramCount++ : 0;
    const { card, header, pre, copy, highlight } = codeBlock(source, language, row, true);
    const maxHeight = 720;
    const inlineInitialHeight = 480;
    const frameScrollCSS = ':root{overflow:var(--orbie-frame-overflow,clip)!important;scrollbar-width:var(--orbie-frame-scrollbar,none)!important}';
    const modal = resourceShell(card, row, kind === 'html' ? 'Webpage' : 'Diagram');
    if (kind === 'html') card.classList.add('html-card');
    const options = menu("Preview options");
    options.items.append(copy);
    copy.className = "";
    copy.replaceChildren(document.createTextNode("Copy"));
    card.append(pre);
    const preview = node("div", kind === "html" ? "widget" : "diagram");
    const status = node("div", "card-error");
    let frame = null, open = null;
    let widget, started = false, userPaused = false, runVersion = 0;
    let lastMeasuredSize = { width: 0, height: 0 }, lastVisibleHeight = 0;
    const updateClipped = () => {
      if (!frame || !open) return;
      const active = !modal.expanded && !preview.hidden && !!widget;
      open.hidden = !active;
      if (!active) {
        frame.classList.remove('is-clipped');
        return;
      }
      const clientH = preview.clientHeight;
      const clientW = preview.clientWidth;
      if (clientH > 0) lastVisibleHeight = Math.round(clientH);
      const contentH = Math.max(preview.scrollHeight, lastMeasuredSize.height || 0);
      const contentW = Math.max(preview.scrollWidth, lastMeasuredSize.width || 0);
      const clipped = clientH > 0 && (contentH > clientH + 2 || (clientW > 0 && contentW > clientW + 2));
      frame.classList.toggle('is-clipped', clipped);
    };
    const syncFrameState = () => {
      if (kind !== 'html') return;
      const expanded = modal.expanded;
      preview.inert = !expanded;
      preview.querySelector('iframe')?.setAttribute('tabindex', expanded ? '0' : '-1');
      widget?.setContext({
        styles: {
          variables: {
            '--orbie-frame-overflow': expanded ? 'auto' : 'clip',
            '--orbie-frame-scrollbar': expanded ? 'auto' : 'none'
          }
        }
      });
      updateClipped();
    };
    const show = button("Preview", () => {
      preview.hidden = false;
      pre.hidden = true;
      show.setAttribute("aria-pressed", "true");
      raw.setAttribute("aria-pressed", "false");
      updateClipped();
      layout();
    });
    const raw = button("Source", () => {
      preview.hidden = true;
      pre.hidden = false;
      show.setAttribute("aria-pressed", "false");
      raw.setAttribute("aria-pressed", "true");
      updateClipped();
      layout();
    });
    raw.addEventListener('click', highlight, { once: true });
    options.items.append(show, raw);
    const expand = iconButton("Expand", "expand", () => modal.open());
    expand.dataset.expand = 'true';
    header.append(expand, options.details);
    if (kind === 'html') {
      frame = node('div', 'preview-frame');
      open = makeOpenOverlay('Open webpage', '', () => modal.open());
      frame.append(preview, open);
      card.append(frame, status);
      modal.shell.addEventListener('resource-toggle', syncFrameState);
      const resizeObserver = new ResizeObserver(updateClipped);
      resizeObserver.observe(preview);
      row.cleanup.push(() => resizeObserver.disconnect());
      syncFrameState();
    } else {
      card.append(preview, status);
    }
    pre.hidden = true;
    show.setAttribute("aria-pressed", "true");
    const stop = () => {
      ++runVersion;
      widget?.dispose();
      widget = void 0;
      started = false;
      lastMeasuredSize = { width: 0, height: 0 };
      updateClipped();
    };
    const handleMeasuredSize = (version, size) => {
      if (version !== runVersion || !widget?.iframe || !size) return;
      if (Number.isFinite(size.width)) lastMeasuredSize.width = size.width;
      if (Number.isFinite(size.height)) {
        lastMeasuredSize.height = size.height;
        widget.iframe.style.height = Math.min(maxHeight, Math.max(60, size.height)) + 'px';
        preview.style.removeProperty('--initial-frame-height');
        preview.style.height = '';
      }
      updateClipped();
    };
    const run = () => {
      if (started || userPaused || !card.isConnected) return;
      if (kind === "html" && window.orbieChat.activeWidgets() >= 4) {
        status.textContent = "Four interactive previews are already running. Close another preview, then choose Run.";
        updateClipped();
        return;
      }
      started = true;
      const version = ++runVersion;
      status.textContent = "";
      if (kind === "html") {
        // Measure viewport-relative layouts (e.g. 100vh) at inline preview size,
        // keeping the loading placeholder stable until the document is ready.
        preview.replaceChildren();
        preview.style.setProperty('--initial-frame-height', inlineInitialHeight + 'px');
        preview.style.height ||= '60px';
        widget = OrbieWidgets.createWidget({
          container: preview,
          code: OrbieWidgets.prepareDocument(renderSource, isDocument),
          opaqueOrigin: true,
          csp: { cdnOrigins: [] },
          animate: false,
          minHeight: 60,
          maxHeight,
          css: frameScrollCSS,
          tokens: OrbieWidgets.defaultThemeTokens(dark ? "dark" : "light"),
          readyTimeoutMs: 1e4,
          onOpenLink: () => {
          },
          onError: (error) => {
            if (version === runVersion) status.textContent = error.message;
          }
        });
        // WebKit throttles transparent frames before their first size report. Local frames already have their theme.
        const slot = preview.querySelector('[data-generative-frame]');
        if (slot) slot.style.opacity = '1';
        widget.on('end', ({size}) => handleMeasuredSize(version, size));
        widget.on('resize', size => handleMeasuredSize(version, size));
        row.widgets.set(card, widget);
        syncFrameState();
        widget.ready.then(() => {
          if (version === runVersion && widget?.iframe) {
            widget.iframe.title = 'Interactive HTML preview';
            syncFrameState();
          }
        }).catch((error) => {
          if (version !== runVersion) return;
          status.textContent = String(error);
          preview.style.removeProperty('--initial-frame-height');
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
            image.src=svgImageURL(normalizeMermaidSVG(sanitizeSVG(result.svg)));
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
      preview.style.removeProperty('--initial-frame-height');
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
      else if (kind === "html" && started && !modal.expanded) {
        // Keep scroll position stable using the bounded visible inline preview height.
        const preservedHeight = Math.round(preview.getBoundingClientRect().height) || lastVisibleHeight;
        if (preservedHeight > 0) preview.style.height = preservedHeight + 'px';
        stop();
        row.widgets.delete(card);
        preview.replaceChildren(node('div', 'card-error', 'Preview paused while offscreen.'));
        status.textContent = '';
      }
    }, { rootMargin: "300px" });
    observer.observe(card);
    row.cleanup.push(() => {
      observer.disconnect();
      stop();
    });
    return modal.shell;
  }
  function filePreviewKind(reference) {
    if (!reference) return null;
    if (reference.previewKind === 'image' || reference.previewKind === 'html') return reference.previewKind;
    let decodedTarget = reference.target || '';
    try { decodedTarget = decodeURIComponent(decodedTarget); } catch {}
    if ((reference.target || '').endsWith('/') || decodedTarget.endsWith('/')) return null;
    const name = (reference.path || '').split('/').pop() || '';
    const dot = name.lastIndexOf('.');
    if (dot <= 0) return null;
    const ext = name.slice(dot + 1).toLowerCase();
    if (ext === 'md' || ext === 'markdown') return 'markdown';
    if (ext === 'mmd' || ext === 'mermaid') return 'mermaid';
    return null;
  }
  function markdownHeadingID(text) {
    return "md-" + text.toLowerCase().replace(/[^\p{L}\p{N}_\-\s]/gu, "").replace(/\s/g, "-");
  }
  const markdownDocumentParser = new marked.Marked({ gfm: true });
  function markdownCard(source, path, row, referenceIndex) {
    const filename = path.split('/').pop() || 'Markdown';
    const { card, header, pre, copy, highlight } = codeBlock(source, 'markdown', row, true);
    card.classList.add('markdown-card');
    const titleEl = card.querySelector('.card-title');
    if (titleEl) {
      titleEl.textContent = filename;
      titleEl.title = path;
    }
    const modal = resourceShell(card, row, filename);
    const options = menu("Preview options");
    options.items.append(copy);
    copy.className = "";
    copy.replaceChildren(document.createTextNode("Copy"));
    card.append(pre);
    const frame = node("div", "preview-frame");
    const preview = node("div", "markdown-preview");
    const previewContent = node("div", "markdown-preview-content");
    preview.append(previewContent);
    const status = node("div", "card-error");
    const open = makeOpenOverlay('Open document', 'open-document', () => modal.open());
    const updateClipped = () => {
      const active = !modal.expanded && !preview.hidden;
      open.hidden = !active;
      if (!active) {
        frame.classList.remove('is-clipped');
        return;
      }
      const clipped = preview.clientHeight > 0 && preview.scrollHeight > preview.clientHeight + 2;
      frame.classList.toggle('is-clipped', clipped);
    };
    const show = button("Preview", () => {
      preview.hidden = false;
      pre.hidden = true;
      show.setAttribute("aria-pressed", "true");
      raw.setAttribute("aria-pressed", "false");
      updateClipped();
      layout();
    });
    const raw = button("Source", () => {
      preview.hidden = true;
      pre.hidden = false;
      show.setAttribute("aria-pressed", "false");
      raw.setAttribute("aria-pressed", "true");
      updateClipped();
      layout();
    });
    raw.addEventListener('click', highlight, { once: true });
    options.items.append(show, raw);
    const expand = iconButton("Expand", "expand", () => modal.open());
    expand.dataset.expand = 'true';
    header.append(expand, options.details);
    frame.append(preview, open);
    card.append(frame, status);
    const sync = () => {
      preview.inert = !modal.expanded;
      updateClipped();
    };
    modal.shell.addEventListener('resource-toggle', sync);
    const resizeObserver = new ResizeObserver(updateClipped);
    resizeObserver.observe(preview);
    resizeObserver.observe(previewContent);
    row.cleanup.push(() => resizeObserver.disconnect());
    sync();
    pre.hidden = true;
    show.setAttribute("aria-pressed", "true");

    const cardScope = "mdcard-" + ++serial + "-";
    const fragment = DOMPurify.sanitize(markdownDocumentParser.parse(source), {
      RETURN_DOM_FRAGMENT: true,
      ALLOWED_TAGS: [
        "a", "abbr", "b", "blockquote", "br", "caption", "code", "col", "colgroup",
        "dd", "del", "details", "div", "dl", "dt", "em", "h1", "h2", "h3", "h4", "h5", "h6",
        "hr", "i", "img", "input", "kbd", "li", "mark", "ol", "p", "pre", "q", "rp", "rt", "ruby",
        "s", "samp", "small", "span", "strong", "sub", "summary", "sup", "table", "tbody",
        "td", "th", "thead", "tfoot", "tr", "u", "ul", "var", "wbr"
      ],
      ALLOWED_ATTR: [
        "href", "src", "alt", "title", "width", "height", "align", "valign", "colspan", "rowspan",
        "open", "start", "reversed", "type", "checked", "disabled", "class"
      ],
      ALLOW_DATA_ATTR: false,
      ALLOW_ARIA_ATTR: false
    });
    for (const element of fragment.querySelectorAll("[class]")) {
      const language = element.tagName === "CODE"
        ? Array.from(element.classList).find(name => /^language-[\w-]+$/.test(name)) : null;
      element.removeAttribute("class");
      if (language) element.className = language;
    }
    const headings = new Map();
    for (const heading of fragment.querySelectorAll("h1, h2, h3, h4, h5, h6")) {
      const baseID = markdownHeadingID(heading.textContent);
      const count = headings.get(baseID) || 0;
      headings.set(baseID, count + 1);
      heading.id = cardScope + baseID + (count ? "-" + count : "");
    }
    for (const input of fragment.querySelectorAll("input")) {
      if (input.type === "checkbox") input.disabled = true;
      else input.remove();
    }
    for (const link of fragment.querySelectorAll("a[href]")) {
      const target = link.getAttribute("href") || "";
      link.removeAttribute("target");
      if (target.startsWith("#")) {
        link.addEventListener("click", event => {
          event.preventDefault();
          let decoded;
          try { decoded = decodeURIComponent(target.slice(1)); } catch { return; }
          preview.querySelector("#" + CSS.escape(cardScope + markdownHeadingID(decoded)))?.scrollIntoView();
        });
      } else if (/^(?:https?|mailto):/i.test(target)) {
        link.addEventListener("click", event => {
          event.preventDefault();
          send({ kind: "url", messageID: row.model.id, target });
        });
      } else {
        link.addEventListener("click", event => {
          event.preventDefault();
          send({ kind: "markdownLink", messageID: row.model.id, reference: referenceIndex, target });
        });
      }
    }
    const imagePlans = [], resolvedPaths = new Map();
    const encoder = new TextEncoder();
    for (const img of [...fragment.querySelectorAll("img")]) {
      const target = img.getAttribute("src") || "";
      const alt = img.getAttribute("alt") || "";
      img.removeAttribute("src");
      if (!target) {
        img.replaceWith(node("small", "issue", "This image has no supported source."));
        continue;
      }
      const placeholder = imagePlaceholder(target, alt);
      placeholder.removeAttribute("data-image-reference");
      placeholder.onclick = () => toggleImage(placeholder, row);
      img.replaceWith(placeholder);
      const key = placeholder.dataset.imageKey;
      const payload = { kind: "markdownImage", messageID: row.model.id, reference: referenceIndex, target, key };
      if (encoder.encode(target).length > 4096 || encoder.encode(JSON.stringify({ ...payload, kind: "markdownImagePath" })).length > 16384) {
        placeholder.replaceWith(node("small", "issue", "Image address exceeds the preview limit."));
        continue;
      }
      let resolved = resolvedPaths.get(target);
      if (!resolved) {
        resolved = resolveImagePath(row, target, key, referenceIndex);
        resolvedPaths.set(target, resolved);
      }
      imagePlans.push(resolved.then(result => result && { ...result, image: placeholder, payload }));
    }
    const mermaidSlots = [];
    let diagramIndex = 0;
    for (const code of [...fragment.querySelectorAll("pre > code")]) {
      const preEl = code.parentElement;
      if (code.classList.contains("language-mermaid")) {
        const text = code.textContent || "";
        const idx = diagramIndex++;
        if (idx >= 16) {
          preEl.before(node("small", "issue", "This preview displays at most 16 diagrams."));
          continue;
        }
        if (encoder.encode(text).length > 65536) {
          preEl.before(node("small", "issue", "This diagram exceeds 64 KiB."));
          continue;
        }
        const figure = node("div", "markdown-diagram");
        figure.append(node("small", "issue", "Rendering diagram…"));
        preEl.replaceWith(figure);
        mermaidSlots.push({ figure, text, fallback: preEl, renderVersion: 0 });
      } else if (window.hljs) {
        const lang = Array.from(code.classList).find(name => name.startsWith("language-"))?.slice(9);
        try {
          if (lang && hljs.getLanguage(lang)) code.innerHTML = hljs.highlight(code.textContent || "", { language: lang }).value;
        } catch {}
      }
    }
    for (const table of [...fragment.querySelectorAll("table")]) {
      if (table.parentElement?.closest("table")) continue;
      const wrapper = node("div", "markdown-table-scroll");
      table.before(wrapper);
      wrapper.append(table);
    }
    previewContent.append(fragment);
    updateClipped();

    const renderVersion = row.renderVersion;
    const renderDiagrams = () => {
      for (const slot of mermaidSlots) {
        if (!slot.figure.isConnected) continue;
        const version = ++slot.renderVersion;
        loadMermaid().then(() => {
          if (!slot.figure.isConnected || row.renderVersion !== renderVersion || slot.renderVersion !== version) return;
          mermaid.initialize({ startOnLoad: false, securityLevel: "strict", theme: dark ? "dark" : "default", htmlLabels: false, flowchart: { htmlLabels: false }, maxEdges: 500, maxTextSize: 65536, suppressErrorRendering: true, secure: ['secure', 'securityLevel', 'startOnLoad', 'htmlLabels', 'flowchart', 'theme', 'maxEdges', 'maxTextSize', 'suppressErrorRendering'] });
          return mermaid.render("orbieMdDiagram" + ++serial, slot.text);
        }).then(result => {
          if (!result || !slot.figure.isConnected || row.renderVersion !== renderVersion || slot.renderVersion !== version) return;
          const image = node("img", "", "");
          image.alt = "Diagram";
          image.src = svgImageURL(normalizeMermaidSVG(sanitizeSVG(result.svg)));
          image.onclick = () => toggleImage(image, row);
          slot.figure.replaceChildren(image);
          updateClipped();
        }).catch(() => {
          if (!slot.figure.isConnected || row.renderVersion !== renderVersion || slot.renderVersion !== version) return;
          const notice = node("small", "issue", "This diagram could not be rendered. Its source is shown below.");
          slot.figure.replaceChildren(notice, slot.fallback.cloneNode(true));
          updateClipped();
        });
      }
    };
    if (mermaidSlots.length) {
      let diagramsStarted = false;
      const startDiagrams = () => {
        if (diagramsStarted || !card.isConnected) return;
        diagramsStarted = true;
        renderDiagrams();
      };
      row.redrawDiagrams.push(() => { if (diagramsStarted) renderDiagrams(); });
      const observer = new IntersectionObserver(entries => {
        if (entries.some(e => e.isIntersecting)) {
          observer.disconnect();
          startDiagrams();
        }
      }, { rootMargin: "300px" });
      observer.observe(card);
      row.cleanup.push(() => observer.disconnect());
    }
    if (imagePlans.length) {
      Promise.all(imagePlans).then(entries => {
        if (row.renderVersion !== renderVersion || !row.element.isConnected || !card.isConnected) return;
        const targets = new Map();
        for (const entry of entries) {
          if (!entry || !entry.image.isConnected) continue;
          if (entry.error) {
            entry.image.replaceWith(node("small", "issue", entry.error));
            continue;
          }
          if (!targets.has(entry.path)) targets.set(entry.path, []);
          targets.get(entry.path).push(entry);
        }
        for (const positions of targets.values()) {
          const key = positions[0].payload.key;
          const group = { images: positions.map(p => p.image), issues: [], payload: { ...positions[0].payload, key } };
          waitingImages.set(key, group);
          requestImages();
          row.cleanup.push(() => {
            waitingImages.delete(key);
            if (images.delete(key)) requestImages();
          });
        }
        updateClipped();
      });
    }
    return modal.shell;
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
    let htmlCount = 0, markdownCount = 0, mermaidFileCount = 0;
    for (const link of fragment.querySelectorAll('a[data-reference]')) {
      const index = Number(link.dataset.reference), reference = row.model.references[index];
      const previewKind = filePreviewKind(reference);
      if (!previewKind || shownFiles.has(reference.path)) continue;
      shownFiles.add(reference.path);
      let block = link;
      const container = agentChat ? link.parentElement.closest('.answer-bubble') : fragment;
      while (block.parentNode !== container) block = block.parentNode;
      const anchor = insertions.get(block) || block;
      let preview;
      if (previewKind === 'image') {
        preview = node('div', 'file-image');
        preview.append(imagePlaceholder(reference.path, reference.path.split('/').pop(), index));
      } else if (previewKind === 'html') {
        if (htmlCount++ >= 4) {
          preview = node('p', 'issue', 'This reply previews at most four HTML files. Open the file link for more.');
        } else {
          const key = String(++serial);
          preview = node('p', 'issue file-preview', 'Loading HTML preview…');
          const entry = { row, placeholder: preview, reference: index, cancelled: false };
          htmlFiles.set(key, entry);
          row.cleanup.push(() => { entry.cancelled = true; htmlFiles.delete(key); });
          fileRequests.push({ kind: 'html', messageID: row.model.id, reference: index, key });
        }
      } else if (previewKind === 'markdown') {
        if (markdownCount++ >= 4) {
          preview = node('p', 'issue', 'This reply previews at most four Markdown files. Open the file link for more.');
        } else {
          const key = String(++serial);
          preview = node('p', 'issue file-preview', 'Loading Markdown preview…');
          const entry = { row, placeholder: preview, reference: index, cancelled: false };
          markdownFiles.set(key, entry);
          row.cleanup.push(() => { entry.cancelled = true; markdownFiles.delete(key); });
          fileRequests.push({ kind: 'markdown', messageID: row.model.id, reference: index, key });
        }
      } else {
        if (mermaidFileCount++ >= 4) {
          preview = node('p', 'issue', 'This reply previews at most four Mermaid files. Open the file link for more.');
        } else {
          const key = String(++serial);
          preview = node('p', 'issue file-preview', 'Loading diagram preview…');
          const entry = { row, placeholder: preview, reference: index, cancelled: false };
          mermaidFiles.set(key, entry);
          row.cleanup.push(() => { entry.cancelled = true; mermaidFiles.delete(key); });
          fileRequests.push({ kind: 'mermaidFile', messageID: row.model.id, reference: index, key });
        }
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
    for (const table of fragment.querySelectorAll('table')) chatTable(table, row);
    mobileBubbles(fragment);
    row.body.append(fragment);
    // A single reply can span many screens. Only admit nearby files to the
    // transfer queue. Multiple placements of an image share the first read.
    const deferred = new Map();
    let observer;
    function whenNear(elements, load) {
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
    for (const payload of fileRequests) {
      const entry = payload.kind === 'html' ? htmlFiles.get(payload.key)
        : payload.kind === 'markdown' ? markdownFiles.get(payload.key)
        : mermaidFiles.get(payload.key);
      if (entry) whenNear([entry.placeholder], () => send(payload));
    }
  }
  function dispose(row) {
    row.observer.disconnect();
    row.cleanup.forEach((fn) => fn());
    row.inputCleanup.forEach((fn) => fn());
    row.loadedUserImages?.clear();
    row.element.remove();
  }
  window.orbieChat = {
    mermaidReady: error => completeMermaid?.(error),
    activeWidgets: () => [...rows.values()].reduce((n, row) => n + row.widgets.size, 0),
    update(messages, title, isDark, pendingNotices = {}, inputPreviewIDs = [], scrollOptions = null, attachmentPreviewToken = '') {
      const previewTokenChanged = currentPreviewToken !== attachmentPreviewToken;
      currentPreviewToken = attachmentPreviewToken;
      const eagerLayout = document.documentElement.classList.contains('eager-layout');
      const inputPreviews = new Set(inputPreviewIDs);
      const isTransition = scrollOptions?.mode === 'restore' || scrollOptions?.mode === 'reset';
      if (scrollOptions) {
        recordsScroll = true;
        if (scrollOptions.key !== undefined && scrollOptions.key !== activeScrollKey) {
          activeScrollKey = scrollOptions.key;
          scrollStateEpoch++;
        }
        if (isTransition) {
          scrollStateEpoch++;
          if (reportScrollTimer) {
            clearTimeout(reportScrollTimer);
            reportScrollTimer = null;
          }
        }
        if (scrollOptions.mode === 'restore') {
          lastReportedScroll = null;
          historyAnchor = null;
          follow = !!scrollOptions.follow;
          if (!follow) {
            pendingRestore = {
              anchorMessageID: scrollOptions.anchorMessageID || null,
              anchorOffsetTop: Number.isFinite(scrollOptions.anchorOffsetTop) ? scrollOptions.anchorOffsetTop : 0,
              scrollY: Number.isFinite(scrollOptions.scrollY) ? Math.max(0, scrollOptions.scrollY) : 0
            };
          } else {
            pendingRestore = null;
          }
        } else if (scrollOptions.mode === 'reset') {
          lastReportedScroll = null;
          pendingRestore = null;
          historyAnchor = null;
          follow = scrollOptions.follow !== false;
        }
      }
      const firstID = root.firstElementChild?.dataset.messageId;
      const prepends = !isTransition && firstID && messages.findIndex(message => message.id === firstID) > 0;
      if (prepends) scrollStateEpoch++;
      if (!isTransition && !pendingRestore && (prepends || (!follow && root.children.length > 0))) {
        if (!activeResource || !historyAnchor?.element.isConnected) {
          const captured = captureAnchor();
          if (captured) historyAnchor = { element: captured.element, top: captured.top };
        }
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
          row = { element, model: null, user: node("div", "user"), author: node("div", "author"), reply: node("div", "reply"), activity: node("div", "activity"), status: node("div", "pending-status"), statusActions: node("div", "pending-actions"), body: node("div", "markdown-body"), actions: node("div", "actions"), issue: node("div", "issue"), delegations: node("div", "delegations"), recovery: node("div", "reply automatic-recovery"), cleanup: [], inputCleanup: [], retryableUserAttachments: [], loadedUserImages: new Map(), widgets: /* @__PURE__ */ new Map(), codes: [], diagramCount: 0, redrawDiagrams: [] };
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
        else if (previewTokenChanged) retryPendingUserAttachments(row);
        if(row.author.textContent !== "\u2726 " + title) row.author.textContent = "\u2726 " + title;
        if (!previous || previous.answer !== model.answer || JSON.stringify(previous.answerSegmentStarts) !== JSON.stringify(model.answerSegmentStarts)) {
          if (eagerLayout || row.visible) renderAnswer(row);
          else {
            row.cleanup.forEach(fn => fn());
            row.cleanup = [];
            row.widgets.clear();
            row.renderedAnswer = undefined;
            row.body.replaceChildren(node('p', 'issue', model.answer ? 'Preparing reply…' : ''));
          }
        }
        const delegationActions = (model.delegationReports?.length ? (model.actions || []).filter(a => a.id.startsWith('workflow-run:') || a.id.startsWith('executor:') || a.id.startsWith('orbiter:')) : []);
        const prevDelegationActions = (previous?.delegationReports?.length ? (previous?.actions || []).filter(a => a.id.startsWith('workflow-run:') || a.id.startsWith('executor:') || a.id.startsWith('orbiter:')) : []);
        row.delegations.hidden = !model.delegationReports?.length;
        if (JSON.stringify(previous?.delegationReports) !== JSON.stringify(model.delegationReports) || JSON.stringify(prevDelegationActions) !== JSON.stringify(delegationActions)) {
          const cards = (model.delegationReports || []).map(text => node("div", "delegation-card", text));
          if (delegationActions.length) {
            const bar = node("div", "delegation-actions");
            for (const action of delegationActions) {
              bar.append(button(action.title, () => send({ kind: 'action', messageID: model.id, target: action.id })));
            }
            cards.push(bar);
          }
          row.delegations.replaceChildren(...cards);
        }
        row.recovery.hidden = !model.recovery;
        if (model.recovery && JSON.stringify(previous?.recovery) !== JSON.stringify(model.recovery)) {
          const labels = {
            restarting: 'Restoring this Agent…\nI’m exiting and resuming the original conversation, then I’ll retry your last message once.',
            resending: 'Retrying your last message…',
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
            else if (action.id === 'load-text') (waiting ? row.statusActions : row.actions).append(button(action.title, invoke));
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
      if (scrollOptions?.mode === 'reset' && !follow) {
        window.scrollTo(0, 0);
        lastAutoScrollY = window.scrollY;
      }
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
      if (prepared.warnings.length) (card.querySelector('.card') || card).append(node('div', 'card-error', 'Some HTML resources could not be loaded:\n' + prepared.warnings.join('\n')));
      entry.placeholder.replaceWith(card);
    },
    markdown(key, source, error) {
      const entry = markdownFiles.get(key);
      if (!entry || !entry.placeholder.isConnected) return;
      markdownFiles.delete(key);
      if (error) {
        entry.placeholder.replaceWith(node('p', 'issue', error));
        return;
      }
      if (!source) {
        entry.placeholder.remove();
        return;
      }
      const path = entry.row.model.references[entry.reference].path;
      const card = markdownCard(source, path, entry.row, entry.reference);
      entry.placeholder.replaceWith(card);
    },
    mermaidFile(key, source, error) {
      const entry = mermaidFiles.get(key);
      if (!entry || !entry.placeholder.isConnected) return;
      mermaidFiles.delete(key);
      if (error) {
        entry.placeholder.replaceWith(node('p', 'issue', error));
        return;
      }
      if (!source) {
        entry.placeholder.remove();
        return;
      }
      const path = entry.row.model.references[entry.reference].path;
      const card = previewCard(source, 'mermaid', entry.row, 'mermaid');
      const filename = path.split('/').pop() || 'Diagram';
      const titleEl = card.querySelector('.card-title');
      if (titleEl) {
        titleEl.textContent = filename;
        titleEl.title = path;
      }
      if (card.classList.contains('resource-shell')) {
        card.setAttribute('aria-label', filename);
        const headerStrong = card.querySelector('.resource-header strong');
        if (headerStrong) headerStrong.textContent = filename;
      }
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
    },
    async userImage(key, base64, mime, svg, unavailable) {
      const entry = userImages.get(key);
      if (!entry) return;
      userImages.delete(key);
      if (entry.version !== entry.row.inputRenderVersion || entry.previewToken !== currentPreviewToken || !entry.slot.isConnected) return;
      let source = null;
      if (!unavailable) {
        try {
          source = svg ? svgImageURL(sanitizeSVG(svg)) : (mime === 'image/jpeg' ? "data:image/jpeg;base64," : "data:image/png;base64,") + base64;
          const img = makeUserThumbnailImage(source, entry.displayName, entry.row);
          img.decoding = 'async';
          await img.decode();
          if (entry.version !== entry.row.inputRenderVersion || entry.previewToken !== currentPreviewToken || !entry.slot.isConnected) return;
          entry.row.loadedUserImages.set(entry.rawPath, source);
          entry.row.retryableUserAttachments = entry.row.retryableUserAttachments.filter(item => item.slot !== entry.slot);
          entry.slot.replaceChildren(img);
          layout();
          return;
        } catch {
          source = null;
        }
      }
      if (entry.version !== entry.row.inputRenderVersion || entry.previewToken !== currentPreviewToken || !entry.slot.isConnected) return;
      entry.placeholder.classList.remove('is-loading');
    }
  };
  send({ kind: "ready" });
})();
