import Foundation

/// The helpers behind `safarier agent`. They are defined in the isolated `WKContentWorld.defaultClient` of a frame, as
/// `window.safarier`: they share the document with the page, but the page cannot see them and its globals stay untouched.
/// References live in `window.__safarierRefs` until the next snapshot; a document that was replaced has none.
enum AgentPageScript {
    static let helpers = #"""
    window.safarier = {
      visible(el) {
        const style = getComputedStyle(el);
        return !el.hidden && style.display !== 'none' && style.visibility !== 'hidden' && el.getClientRects().length > 0;
      },
      disabled(el) {
        return el.matches(':disabled') || el.getAttribute('aria-disabled') === 'true' || Boolean(el.closest('[inert]'));
      },
      isReference(target) {
        return /^(?:\[(?:ref=)?(?:f\d+)?e\d+\]|(?:f\d+)?e\d+)$/.test(String(target).trim());
      },
      // Waiting for something to go away: a reference that no longer works is gone.
      gone(query) {
        try { return this.probe(query) === null; } catch (error) { if (this.isReference(query)) return true; throw error; }
      },
      resolve(target) {
        if (!target) throw new Error('Empty target');
        const raw = String(target).trim();
        const ref = raw.match(/^(?:\[(?:ref=)?(f\d+)?(e\d+)\]|(f\d+)?(e\d+))$/);
        if (ref) {
          const frame = ref[1] || ref[3], refs = window.__safarierRefs, el = refs && refs[ref[2] || ref[4]];
          if (frame && frame !== window.__safarierFrame) throw new Error('Not in this frame: ' + raw + '. Use the reference with an agent command, or run eval with --frame ' + frame);
          if (!refs) throw new Error('Stale element reference; the document was replaced after the snapshot, take a new one: ' + raw);
          if (!el || !el.isConnected) throw new Error('Stale element reference; take a new snapshot: ' + raw);
          return el;
        }
        const el = document.querySelector(raw);
        if (!el) throw new Error('Element not found: ' + raw);
        return el;
      },
      has(target) {
        try { return Boolean(this.resolve(target)); } catch (_) { return false; }
      },
      // Position of a window among the frames of its parent. Both sides can compute it, also across origins.
      frameIndex(child, parent) {
        for (let i = 0; i < parent.length; i++) if (parent[i] === child) return i;
        return -1;
      },
      identify() {
        return { index: window.parent === window ? -1 : this.frameIndex(window, window.parent), width: innerWidth, height: innerHeight };
      },
      // Where the content of an embedded page lies, in the coordinates of `view`.
      framePlacement(el, view) {
        const r = el.getBoundingClientRect(), style = getComputedStyle(el), px = name => parseFloat(style[name]) || 0;
        const scaleX = el.offsetWidth ? r.width / el.offsetWidth : 1, scaleY = el.offsetHeight ? r.height / el.offsetHeight : 1;
        const width = el.clientWidth - px('paddingLeft') - px('paddingRight'), height = el.clientHeight - px('paddingTop') - px('paddingBottom');
        const x = view.x + (r.x + (el.clientLeft + px('paddingLeft')) * scaleX) * view.scaleX;
        const y = view.y + (r.y + (el.clientTop + px('paddingTop')) * scaleY) * view.scaleY;
        const inner = { x, y, scaleX: scaleX * view.scaleX, scaleY: scaleY * view.scaleY };
        const clip = [Math.max(view.clip[0], x), Math.max(view.clip[1], y),
          Math.min(view.clip[2], x + width * inner.scaleX), Math.min(view.clip[3], y + height * inner.scaleY)];
        return { index: this.frameIndex(el.contentWindow, window), width, height, view: { ...inner, clip } };
      },
      // `options.frame` is the name of this frame, `options.view` its place in the top-level viewport (null when unknown).
      snapshot(options = {}) {
        const refs = Object.create(null), prefix = options.frame || '';
        window.__safarierRefs = refs;
        window.__safarierFrame = prefix || undefined;
        const view = options.view === undefined ? { x: 0, y: 0, scaleX: 1, scaleY: 1, clip: [0, 0, innerWidth, innerHeight] } : options.view;
        const selector = 'a[href], button, input, textarea, select, [role="button"], [role="link"], [role="checkbox"], [role="tab"], [role="menuitem"], [role="option"], [role="combobox"], [contenteditable]:not([contenteditable="false"]), iframe, frame, summary, [onclick]';
        const elements = [], lines = [], frames = [];
        for (const el of document.querySelectorAll(selector)) {
          const tag = el.tagName.toLowerCase();
          const type = (el.getAttribute('type') || '').toLowerCase();
          // Pages hide the real file input behind a button of their own; `upload` needs the input.
          const shown = this.visible(el);
          if (type === 'hidden' || !shown && !(tag === 'input' && type === 'file')) continue;
          const number = 'e' + (elements.length + 1), ref = prefix + number;
          refs[number] = el;
          const secret = type === 'password';
          const label = String(el.getAttribute('aria-label') || el.innerText || el.getAttribute('placeholder') ||
            el.getAttribute('name') || el.getAttribute('title') || '').trim().replace(/\s+/g, ' ').slice(0, 160);
          const r = el.getBoundingClientRect();
          const value = secret ? '[redacted]' : ('value' in el ? String(el.value) : (el.isContentEditable ? el.innerText : null));
          const checked = 'checked' in el ? Boolean(el.checked) : (el.hasAttribute('aria-checked') ? el.getAttribute('aria-checked') === 'true' : null);
          const disabled = Boolean(el.disabled || el.getAttribute('aria-disabled') === 'true');
          const box = view && shown && { left: view.x + r.left * view.scaleX, top: view.y + r.top * view.scaleY, width: r.width * view.scaleX, height: r.height * view.scaleY };
          const x = box ? box.left + box.width / 2 : null, y = box ? box.top + box.height / 2 : null;
          const inViewport = !shown ? false : box && box.top + box.height > view.clip[1] && box.left + box.width > view.clip[0] && box.top < view.clip[3] && box.left < view.clip[2];
          elements.push({ ref, tag, type: type || null, label, x, y, width: box ? box.width : r.width, height: box ? box.height : r.height,
            value, checked, disabled, inViewport, frame: prefix || null });
          let desc = '[' + ref + '] <' + tag + (type ? ' type="' + type + '"' : '') + '>';
          if (label) desc += ' ' + JSON.stringify(label);
          if (box) desc += ' @(' + Math.round(x) + ',' + Math.round(y) + ' ' + Math.round(box.width) + 'x' + Math.round(box.height) + ')';
          if (value !== null) desc += ' value=' + JSON.stringify(value.slice(0, 160));
          if (checked !== null) desc += ' checked=' + checked;
          if (disabled) desc += ' disabled';
          if (!shown) desc += ' hidden';
          if (shown && inViewport === false) desc += ' offscreen';
          lines.push(desc);
          if (el.contentWindow) {
            const placement = this.framePlacement(el, view || { x: 0, y: 0, scaleX: 1, scaleY: 1, clip: [0, 0, 0, 0] });
            frames.push({ ref, ...placement, view: view ? placement.view : null });
          }
        }
        const title = document.title || '', url = location.href || '';
        const textSummary = (document.body ? document.body.innerText || '' : '').trim().replace(/\s+/g, ' ').slice(0, 1000);
        const header = 'Title: ' + title + '\nURL: ' + url + (textSummary ? '\nText: ' + textSummary : '');
        return { title, url, textSummary, elements, formatted: header + '\nElements:\n' + (lines.join('\n') || '(none)'), lines, frames };
      },
      prepare(target) {
        const el = this.resolve(target);
        el.scrollIntoView({ block: 'center', inline: 'center' });
        if (el.disabled || el.readOnly || el.getAttribute('aria-disabled') === 'true') throw new Error('Element is not editable or enabled');
        if (typeof el.focus === 'function') el.focus();
        return el;
      },
      click(target) {
        const el = this.prepare(target);
        el.click();
        return { clicked: String(target), tag: el.tagName.toLowerCase() };
      },
      setValue(el, value) {
        const w = el.ownerDocument.defaultView;
        const prototype = el instanceof w.HTMLInputElement ? w.HTMLInputElement.prototype :
          el instanceof w.HTMLTextAreaElement ? w.HTMLTextAreaElement.prototype :
          el instanceof w.HTMLSelectElement ? w.HTMLSelectElement.prototype : null;
        if (prototype) {
          Object.getOwnPropertyDescriptor(prototype, 'value').set.call(el, value);
        } else if (el.isContentEditable) {
          el.textContent = value;
        } else {
          throw new Error('Target is not an input, textarea, select or editable element');
        }
      },
      input(el, value, data, inputType) {
        const w = el.ownerDocument.defaultView;
        if (!el.dispatchEvent(new w.InputEvent('beforeinput', { bubbles: true, composed: true, cancelable: true, inputType, data }))) return false;
        this.setValue(el, value);
        el.dispatchEvent(new w.InputEvent('input', { bubbles: true, composed: true, inputType, data }));
        return true;
      },
      fill(target, value) {
        const el = this.prepare(target), text = String(value);
        if (!this.input(el, text, text, 'insertText')) throw new Error('Page cancelled beforeinput');
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return { filled: String(target), length: text.length };
      },
      async type(target, text, delayMs = 30) {
        this.prepare(target);
        const delay = Number(delayMs);
        if (!Number.isFinite(delay) || delay < 0 || delay > 1000) throw new Error('delayMs must be between 0 and 1000');
        let count = 0;
        for (const key of String(text)) {
          const el = document.activeElement;
          if (!el || el.disabled || el.readOnly) throw new Error('Active element is not editable');
          const options = { key, bubbles: true, cancelable: true, composed: true };
          const down = el.dispatchEvent(new KeyboardEvent('keydown', options));
          const press = down && el.dispatchEvent(new KeyboardEvent('keypress', options));
          if (press) {
            const current = el.isContentEditable ? el.textContent : el.value;
            if (current === undefined) throw new Error('Active element is not editable');
            let next;
            if (el.maxLength === 1) next = key;
            else if (typeof el.selectionStart === 'number') next = current.slice(0, el.selectionStart) + key + current.slice(el.selectionEnd);
            else next = current + key;
            if (el.maxLength > 1) next = next.slice(0, el.maxLength);
            const caret = typeof el.selectionStart === 'number' ? el.selectionStart + key.length : next.length;
            if (this.input(el, next, key, 'insertText')) {
              if (typeof el.setSelectionRange === 'function') {
                try { el.setSelectionRange(caret, caret); } catch (_) {}
              }
              count++;
            }
          }
          el.dispatchEvent(new KeyboardEvent('keyup', options));
          await this.wait(delay);
        }
        return { typed: String(target), characters: count };
      },
      press(key) {
        const active = document.activeElement || document.body;
        for (const type of ['keydown', 'keypress', 'keyup']) active.dispatchEvent(new KeyboardEvent(type, { key: String(key), bubbles: true, cancelable: true }));
        return { pressed: String(key) };
      },
      wait(msOrSelector) {
        if (typeof msOrSelector === 'string') return this.waitFor(msOrSelector);
        return new Promise(resolve => setTimeout(resolve, Math.max(0, Number(msOrSelector) || 0)));
      },
      // What a wait looks for: a current reference, a CSS match, or visible text.
      find(query) {
        if (this.isReference(query)) return this.resolve(query);
        try {
          const matches = Array.from(document.querySelectorAll(String(query)));
          if (matches.length) return matches.find(el => this.visible(el));
        } catch (_) {}
        const needle = String(query).toLocaleLowerCase();
        return Array.from(document.querySelectorAll('body *')).find(node =>
          this.visible(node) && !['SCRIPT', 'STYLE', 'IFRAME'].includes(node.tagName) &&
          (node.innerText || '').trim().toLocaleLowerCase().includes(needle));
      },
      probe(query) {
        const el = this.find(query);
        return el && this.visible(el) ? { matched: String(query), tag: el.tagName.toLowerCase(), enabled: !this.disabled(el) } : null;
      },
      async waitFor(query, timeoutMs = 10000) {
        const timeout = Number(timeoutMs);
        if (!query || !Number.isFinite(timeout) || timeout < 0 || timeout > 60000) throw new Error('waitFor requires a query and timeout between 0 and 60000 ms');
        const deadline = performance.now() + timeout;
        do {
          let found;
          try { found = this.probe(query); } catch (_) {}
          if (found) return { matched: found.matched, tag: found.tag };
          if (performance.now() >= deadline) break;
          await this.wait(Math.min(100, Math.max(0, deadline - performance.now())));
        } while (true);
        throw new Error('Timed out waiting for: ' + query);
      },
      text(selector) {
        const el = selector ? this.resolve(selector) : document.body;
        return el ? (el.innerText || el.textContent || el.value || '').trim() : '';
      }
    };
    """#
}
