"use strict";
(() => {
  const quoted = String.raw`(?:"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*')`;
  const urlToken = String.raw`url\(\s*(?:${quoted}|(?:\\[\s\S]|[^)'"\\])*)\s*\)`;
  const tokens = new RegExp(String.raw`\/\*[\s\S]*?\*\/|@import\s+(?:${urlToken}|${quoted})[^;]*;|${urlToken}|${quoted}`, 'gi');
  const imported = new RegExp(String.raw`^@import\s+(${urlToken}|${quoted})\s*([^;]*);$`, 'i');
  const unquote = value => value.replace(/^(?:url\(\s*)?([\s\S]*?)(?:\s*\))?$/i, '$1').trim().replace(/^(["'])([\s\S]*)\1$/, '$2')
    .replace(/\\(?:([\da-f]{1,6})\s?|([\s\S]))/gi, (_, hex, char) => hex ? String.fromCodePoint(Math.min(0x10ffff, parseInt(hex, 16)) || 0xfffd) : char);
  const embedded = value => /^data:/i.test(value) || value.startsWith('#');

  async function prepare(source, documentPath, request) {
    const doc = new DOMParser().parseFromString(source, 'text/html');
    const assets = new Map(), warnings = [], preparedStyles = new WeakSet();
    const byteLimit = 8 * 1024 * 1024, encoder = new TextEncoder();
    let bytes = 0, byteLimitExceeded = false;
    let expandedBytes = encoder.encode('<!doctype html>\n' + doc.documentElement.outerHTML).length;
    // Charge every inserted copy before concatenation, including nested imports.
    // Allow for escaping when the text becomes an HTML attribute or CSS/script text.
    const reserve = (part, base64Length = 0) => {
      const remaining = byteLimit - expandedBytes - base64Length;
      if (byteLimitExceeded || part.length > remaining) {
        byteLimitExceeded = true;
        throw new Error('HTML resources exceed the 8 MiB preview limit.');
      }
      const size = encoder.encode(part).length + 5 * (part.match(/[&<>"\\\u0000-\u001f\u00a0]/g)?.length || 0);
      if (size > remaining) {
        byteLimitExceeded = true;
        throw new Error('HTML resources exceed the 8 MiB preview limit.');
      }
      expandedBytes += size + base64Length;
    };
    const warn = error => {
      const message = String(error?.message || error);
      if (warnings.length < 4 && !warnings.includes(message)) warnings.push(message);
    };
    const load = (target, base, kind) => {
      let key;
      try {
        const encodedBase = base.split('/').map(encodeURIComponent).join('/');
        const url = new URL(target, 'https://orbie-assets.invalid/' + encodedBase);
        key = kind + ':' + url.origin + decodeURIComponent(url.pathname);
        if (target.includes('\\')) key = kind + ':' + base + ':' + target;
      } catch { return Promise.reject(new Error('Invalid HTML resource: ' + target)); }
      if (!assets.has(key)) {
        if (byteLimitExceeded) return Promise.reject(new Error('HTML resources exceed the 8 MiB preview limit.'));
        if (assets.size >= 32) return Promise.reject(new Error('This HTML preview supports at most 32 local resources.'));
        assets.set(key, request(target, base, kind).then(asset => {
          bytes += asset.base64.length * 3 / 4 - (asset.base64.endsWith('==') ? 2 : asset.base64.endsWith('=') ? 1 : 0);
          if (bytes > byteLimit) {
            byteLimitExceeded = true;
            throw new Error('HTML resources exceed the 8 MiB preview limit.');
          }
          return asset;
        }));
      }
      return assets.get(key);
    };
    const decoder = new TextDecoder('utf-8', { fatal: true });
    const text = asset => {
      if (Uint8Array.fromBase64) return decoder.decode(Uint8Array.fromBase64(asset.base64));
      const raw = atob(asset.base64), data = new Uint8Array(raw.length);
      for (let i = 0; i < raw.length; ++i) data[i] = raw.charCodeAt(i);
      return decoder.decode(data);
    };
    const resourceURL = async (target, base) => {
      if (embedded(target)) return target;
      const asset = await load(target, base, 'asset');
      const prefix = 'data:' + asset.mime + ';base64,';
      const suffix = target.includes('#') ? '#' + target.split('#').slice(1).join('#') : '';
      // Native Base64 is ASCII and needs no HTML escaping. Charge every copy
      // without allocating a second multi-megabyte UTF-8 buffer.
      reserve(prefix + suffix, asset.base64.length);
      return prefix + asset.base64 + suffix;
    };
    const css = async (source, base, ancestors = new Set()) => {
      reserve(source);
      let result = '', end = 0;
      // Tokenize comments and strings too, so their url(...) examples remain literal.
      const matches = [...source.matchAll(new RegExp(tokens.source, tokens.flags))];
      for (const match of matches) {
        const value = match[0];
        result += source.slice(end, match.index);
        end = match.index + value.length;
        try {
          if (/^@import\b/i.test(value)) {
            const parts = value.match(imported), target = unquote(parts[1]);
            const condition = parts[2].replace(/\/\*[\s\S]*?\*\//g, ' ').trim();
            if (/^(?:layer\b|supports\s*\()/i.test(condition)) throw new Error('CSS @import layer() and supports() conditions require the Browser: ' + target);
            const asset = await load(target, base, 'style');
            if (ancestors.has(asset.path)) throw new Error('Circular CSS import: ' + target);
            const content = await css(text(asset), asset.path, new Set([...ancestors, asset.path]));
            result += parts[2].trim() ? '@media ' + parts[2] + '{' + content + '}' : content;
          } else if (/^url\(/i.test(value)) {
            reserve('url("")');
            result += 'url(' + JSON.stringify(await resourceURL(unquote(value), base)) + ')';
          } else result += value;
        } catch (error) { warn(error); }
      }
      return result + source.slice(end);
    };
    for (const base of doc.querySelectorAll('base')) base.remove();
    for (const link of doc.querySelectorAll('link[rel~="stylesheet"][href]')) {
      try {
        const asset = await load(link.getAttribute('href'), documentPath, 'style');
        const style = doc.createElement('style');
        reserve('<style></style>');
        style.textContent = (await css(text(asset), asset.path, new Set([asset.path]))).replace(/<\/style/gi, '\\3c /style');
        if (link.media) style.media = link.media;
        preparedStyles.add(style);
        link.replaceWith(style);
      } catch (error) { warn(error); link.remove(); }
    }
    for (const style of doc.querySelectorAll('style')) {
      // External stylesheets have already resolved URLs against their own path.
      if (!preparedStyles.has(style)) {
        try { style.textContent = (await css(style.textContent, documentPath)).replace(/<\/style/gi, '\\3c /style'); }
        catch (error) { warn(error); style.remove(); }
      }
    }
    for (const element of doc.querySelectorAll('[style]')) {
      try { element.setAttribute('style', await css(element.getAttribute('style'), documentPath)); }
      catch (error) { warn(error); element.removeAttribute('style'); }
    }
    for (const script of doc.querySelectorAll('script[src]')) {
      try {
        if (script.type && !['text/javascript', 'application/javascript'].includes(script.type.toLowerCase())) throw new Error('Module scripts require the Browser; this preview supports local classic scripts.');
        const asset = await load(script.getAttribute('src'), documentPath, 'script');
        const content = text(asset).replace(/<\/script/gi, '<\\/script');
        reserve(content);
        script.removeAttribute('src');
        script.removeAttribute('async');
        script.removeAttribute('defer');
        script.textContent = content;
      } catch (error) { warn(error); script.remove(); }
    }
    for (const image of doc.querySelectorAll('img[src],input[type="image"][src]')) {
      try { image.setAttribute('src', await resourceURL(image.getAttribute('src'), documentPath)); }
      catch (error) { warn(error); image.removeAttribute('src'); }
    }
    for (const image of doc.querySelectorAll('[srcset]')) {
      const value = image.getAttribute('srcset');
      if (/data:/i.test(value)) continue;
      try {
        const candidates = [];
        for (const candidate of value.split(',')) {
          const parts = candidate.trim().match(/^(\S+)(\s+[\d.]+[wx])?$/);
          if (!parts) throw new Error('Unsupported image srcset.');
          candidates.push(await resourceURL(parts[1], documentPath) + (parts[2] || ''));
        }
        image.setAttribute('srcset', candidates.join(', '));
      } catch (error) { warn(error); image.removeAttribute('srcset'); }
    }
    return { source: '<!doctype html>\n' + doc.documentElement.outerHTML, warnings };
  }
  window.OrbieHTMLResources = { prepare };
})();
