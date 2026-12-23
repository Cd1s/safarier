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
      // Every document tree that can be reached: the page and the open shadow trees in it.
      roots() {
        const roots = [document];
        for (let i = 0; i < roots.length; i++) {
          for (const el of roots[i].querySelectorAll('*')) if (el.shadowRoot instanceof ShadowRoot) roots.push(el.shadowRoot);
        }
        return roots;
      },
      all(selector) {
        return this.roots().flatMap(root => Array.from(root.querySelectorAll(selector)));
      },
      // Child nodes as they are rendered: a shadow tree instead of the children, and in its slots what the page put there.
      children(el) {
        if (el.shadowRoot instanceof ShadowRoot) return Array.from(el.shadowRoot.childNodes);
        if (el instanceof HTMLSlotElement && el.assignedNodes().length) return el.assignedNodes();
        // A form field named "childNodes" would hide the property of its form.
        return Array.from(Object.getOwnPropertyDescriptor(Node.prototype, 'childNodes').get.call(el));
      },
      elementsInOrder(selector) {
        const found = [], waiting = [document.documentElement];
        while (waiting.length) {
          const el = waiting.pop();
          if (Element.prototype.matches.call(el, selector)) found.push(el);
          const children = this.children(el);
          for (let i = children.length; i--;) if (children[i] instanceof Element) waiting.push(children[i]);
        }
        return found;
      },
      active() {
        let el = document.activeElement;
        while (el && el.shadowRoot instanceof ShadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
        return el;
      },
      clean(text) {
        // Icon fonts use the private area; it says nothing without the font.
        return String(text || '').replace(/[\uE000-\uF8FF]/g, '').replace(/\s+/g, ' ').trim();
      },
      // The accessible name, in the order of the W3C "Accessible Name and Description Computation".
      accessibleName(el) {
        let budget = 300;
        const hidden = node => {
          const style = getComputedStyle(node);
          return style.display === 'none' || style.visibility === 'hidden' || node.getAttribute('aria-hidden') === 'true';
        };
        const pseudo = (node, which) => {
          const match = getComputedStyle(node, which).content.match(/^"((?:[^"\\]|\\.)*)"/);
          return match ? match[1].replace(/\\(.)/g, '$1') : '';
        };
        const content = (node, options) => {
          let text = pseudo(node, '::before');
          for (const child of this.children(node)) {
            if (child.nodeType === Node.TEXT_NODE) text += child.data;
            else if (child instanceof Element) {
              if (child === options.skip) continue;
              const part = name(child, { ...options, inside: true });
              text += child.tagName === 'BR' || !getComputedStyle(child).display.startsWith('inline') ? ' ' + part + ' ' : part;
            }
          }
          return text + pseudo(node, '::after');
        };
        // `inside`: part of another name. `referenced`: named by aria-labelledby, which also counts when it is hidden.
        const name = (node, options) => {
          if (budget-- <= 0) return '';
          if (options.inside && !options.referenced && hidden(node)) return '';
          const tag = node.localName, type = tag === 'input' ? node.type : '';
          if (!options.referenced && node.hasAttribute('aria-labelledby')) {
            const root = node.getRootNode();
            const text = this.clean(node.getAttribute('aria-labelledby').split(/\s+/).map(id => root.getElementById && root.getElementById(id))
              .filter(Boolean).map(other => name(other, { referenced: true })).join(' '));
            if (text) return text;
          }
          if (options.inside) {
            if (tag === 'select') return Array.from(node.selectedOptions, option => option.label).join(' ');
            if (tag === 'textarea' || tag === 'input' && /^(text|search|email|tel|url|number|range|date|time|month|week|datetime-local)$/.test(type)) return node.value;
          }
          const label = this.clean(node.getAttribute('aria-label'));
          if (label) return label;
          if (!options.inside && node.labels && node.labels.length) {
            const text = this.clean(Array.from(node.labels, other => content(other, { inside: true, skip: node })).join(' '));
            if (text) return text;
          }
          if (type === 'submit' || type === 'reset' || type === 'button') {
            const text = node.value || (type === 'submit' ? 'Submit' : type === 'reset' ? 'Reset' : '');
            if (text) return text;
          }
          if (tag === 'img' || tag === 'area' || type === 'image') {
            const text = this.clean(node.getAttribute('alt'));
            if (text) return text;
          }
          if (node instanceof SVGElement) {
            const title = Array.from(node.children).find(child => child.localName === 'title');
            if (title) return title.textContent;
          }
          const role = node.getAttribute('role');
          const holdsValue = /^(input|select|textarea|iframe|frame)$/.test(tag) || /^(textbox|searchbox|combobox|listbox|slider|spinbutton)$/.test(role) || !options.inside && node.isContentEditable;
          if (!holdsValue && !(node instanceof SVGElement)) {
            const text = content(node, options);
            if (this.clean(text)) return text;
          }
          return this.clean(node.getAttribute('title')) || (options.inside ? '' : this.clean(node.getAttribute('placeholder') || node.getAttribute('aria-placeholder')));
        };
        return this.clean(name(el, {}));
      },
      // What a screen reader would say about the element, next to its name. Absent properties are left out.
      state(el) {
        const aria = name => { const value = el.getAttribute('aria-' + name); return value === 'true' ? true : value === 'false' ? false : value === 'mixed' ? 'mixed' : null; };
        const state = { checked: aria('checked'), selected: aria('selected'), expanded: aria('expanded'), pressed: aria('pressed') };
        if (el.localName === 'input' && (el.type === 'checkbox' || el.type === 'radio')) state.checked = el.indeterminate ? 'mixed' : el.checked;
        if (el.localName === 'summary' && el.parentElement instanceof HTMLDetailsElement) state.expanded = el.parentElement.open;
        let invalid = el.hasAttribute('aria-invalid') && !['', 'false'].includes(el.getAttribute('aria-invalid'));
        try { invalid = invalid || el.matches(':user-invalid'); } catch (_) {}
        if (invalid) state.invalid = true;
        if (el.required === true || aria('required')) state.required = true;
        if (el.readOnly === true || aria('readonly')) state.readonly = true;
        if (this.disabled(el)) state.disabled = true;
        return state;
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
          if (!refs) throw new Error('Stale element reference; the document was replaced after the snapshot, take a new one: ' + raw);
          if (frame && frame !== window.__safarierFrame) throw new Error('Not in this frame: ' + raw + '. Use the reference with an agent command, or run eval with --frame ' + frame);
          if (!el || !el.isConnected) throw new Error('Stale element reference; take a new snapshot: ' + raw);
          return el;
        }
        let el = document.querySelector(raw);
        if (!el || !this.usable(el)) {
          const all = this.all(raw);
          el = all.find(other => this.usable(other)) || all[0];
        }
        if (!el) throw new Error('Element not found: ' + raw);
        return el;
      },
      isFileInput(el) { return el.localName === 'input' && el.type === 'file'; },
      // An action needs an element a person could see. A file input is the exception: pages hide it behind their own button.
      usable(el) { return this.visible(el) || this.isFileInput(el); },
      describe(el) {
        const id = el.id ? ' id="' + String(el.id).slice(0, 60) + '"' : '', text = this.clean(el.getAttribute('aria-label') || el.textContent).slice(0, 60);
        return '<' + el.localName + id + '>' + (text ? ' ' + JSON.stringify(text) : '');
      },
      match(target) {
        try {
          const el = this.resolve(target);
          return { usable: this.usable(el), file: this.isFileInput(el), text: this.describe(el) };
        } catch (_) { return null; }
      },
      // The embedded pages that this document shows.
      framePlacements() {
        const view = { x: 0, y: 0, scaleX: 1, scaleY: 1, clip: [0, 0, 0, 0] };
        return this.elementsInOrder('iframe, frame').filter(el => el.contentWindow && this.visible(el)).map(el => ({ ref: '', ...this.framePlacement(el, view) }));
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
        const limit = options.limit || 20000;
        const refs = Object.create(null), prefix = options.frame || '';
        window.__safarierRefs = refs;
        window.__safarierFrame = prefix || undefined;
        const view = options.view === undefined ? { x: 0, y: 0, scaleX: 1, scaleY: 1, clip: [0, 0, innerWidth, innerHeight] } : options.view;
        const selector = 'a[href], area[href], button, input, textarea, select, ' +
          ['button', 'link', 'checkbox', 'radio', 'switch', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'option', 'treeitem',
            'combobox', 'textbox', 'searchbox', 'slider', 'spinbutton'].map(role => '[role="' + role + '"]').join(', ') +
          ', [contenteditable]:not([contenteditable="false"]), iframe, frame, summary, [onclick]';
        let elements = [];
        const frames = [];
        for (const el of this.elementsInOrder(selector)) {
          const tag = el.tagName.toLowerCase();
          const type = (el.getAttribute('type') || '').toLowerCase();
          // Pages hide the real file input behind a button of their own; `upload` needs the input.
          const shown = this.visible(el);
          if (type === 'hidden' || !shown && !(tag === 'input' && type === 'file')) continue;
          const number = 'e' + (elements.length + 1), ref = prefix + number;
          refs[number] = el;
          const r = el.getBoundingClientRect();
          const value = type === 'password' ? '[redacted]' : ('value' in el ? String(el.value) : (el.isContentEditable ? el.innerText : null));
          const box = view && shown && { left: view.x + r.left * view.scaleX, top: view.y + r.top * view.scaleY, width: r.width * view.scaleX, height: r.height * view.scaleY };
          const x = box ? box.left + box.width / 2 : null, y = box ? box.top + box.height / 2 : null;
          const inViewport = !shown ? false : box && box.top + box.height > view.clip[1] && box.left + box.width > view.clip[0] && box.top < view.clip[3] && box.left < view.clip[2];
          const state = this.state(el);
          elements.push({
            ref, tag, type: type || null, role: el.getAttribute('role'),
            label: (this.accessibleName(el) || this.clean('value' in el ? '' : el.innerText) || this.clean(el.getAttribute('name'))).slice(0, 160),
            x, y, width: box ? box.width : r.width, height: box ? box.height : r.height, value, inViewport, frame: prefix || null, hidden: !shown || null,
            options: tag === 'select' ? Array.from(el.options, option => this.clean(option.label).slice(0, 60)).slice(0, 30) : null,
            selectedText: tag === 'select' ? Array.from(el.selectedOptions, option => this.clean(option.label)).join(', ').slice(0, 160) : null,
            moreOptions: tag === 'select' && el.options.length > 30 ? el.options.length - 30 : null,
            ...state, checked: state.checked === 'mixed' ? null : state.checked, pressed: state.pressed === 'mixed' ? null : state.pressed,
            mixed: state.checked === 'mixed' || state.pressed === 'mixed' || null, disabled: Boolean(state.disabled)
          });
          if (el.contentWindow) {
            const placement = this.framePlacement(el, view || { x: 0, y: 0, scaleX: 1, scaleY: 1, clip: [0, 0, 0, 0] });
            frames.push({ ref, ...placement, view: view ? placement.view : null });
          }
        }
        const title = document.title || '', url = location.href || '';
        const text = this.clean(document.body ? document.body.innerText : '');

        // The elements are what an agent acts on, so everything else gives way first: the text, then long names and values,
        // then elements outside the viewport, the farthest first.
        const size = lines => lines.reduce((sum, line) => sum + line.length + 1, 0);
        let lines = elements.map(element => this.line(element, 160));
        const textSummary = text.slice(0, Math.min(1000, Math.max(200, limit - size(lines))));
        const room = Math.max(500, limit - textSummary.length);
        let note = '';
        if (size(lines) > room) lines = elements.map(element => this.line(element, 40));
        if (size(lines) > room) {
          const middle = view ? (view.clip[1] + view.clip[3]) / 2 : 0;
          const distance = element => element.inViewport || element.y === null ? 0 : Math.abs(element.y - middle);
          const order = elements.map((_, index) => index).sort((a, b) => distance(elements[a]) - distance(elements[b]) || a - b);
          const kept = new Set();
          let used = 0;
          for (const index of order) {
            used += lines[index].length + 1;
            if (used > room) break;
            kept.add(index);
          }
          note = '(' + (elements.length - kept.size) + ' more elements are not listed, those farthest from the viewport; scroll, or raise --max-chars)';
          lines = lines.filter((_, index) => kept.has(index));
          elements = elements.filter((_, index) => kept.has(index));
        }
        const header = 'Title: ' + title + '\nURL: ' + url + (textSummary ? '\nText: ' + textSummary + (text.length > textSummary.length ? '…' : '') : '');
        if (note) lines.push(note);
        return { title, url, textSummary, elements, formatted: header + '\nElements:\n' + (lines.join('\n') || '(none)'), lines, frames };
      },
      line(element, length) {
        const quoted = text => JSON.stringify(text.length > length ? text.slice(0, length) + '…' : text);
        let line = '[' + element.ref + '] <' + element.tag + (element.type ? ' type="' + element.type + '"' : '') + (element.role ? ' role="' + element.role + '"' : '') + '>';
        if (element.label) line += ' ' + quoted(element.label);
        if (element.x !== null) line += ' @(' + Math.round(element.x) + ',' + Math.round(element.y) + ' ' + Math.round(element.width) + 'x' + Math.round(element.height) + ')';
        const isButton = element.tag === 'button' || /^(submit|reset|button|image|checkbox|radio)$/.test(element.type || '');
        if (element.value !== null && !isButton) line += ' value=' + quoted(element.value);
        if (element.selectedText && element.selectedText !== element.value) line += ' (' + quoted(element.selectedText) + ')';
        if (element.options) line += ' options=' + JSON.stringify(length < 160 ? element.options.slice(0, 8) : element.options) +
          (element.moreOptions || length < 160 && element.options.length > 8 ? '…' : '');
        for (const name of ['checked', 'selected', 'expanded', 'pressed']) {
          if (typeof element[name] === 'boolean') line += ' ' + name + '=' + element[name];
        }
        for (const name of ['mixed', 'required', 'invalid', 'readonly', 'disabled', 'hidden']) if (element[name]) line += ' ' + name;
        if (element.inViewport === false && !element.hidden) line += ' offscreen';
        return line;
      },
      prepare(target) {
        const el = this.resolve(target);
        if (!this.usable(el)) throw new Error('Element is hidden: ' + this.describe(el) + '. Use one that a snapshot lists');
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
        if (el instanceof w.HTMLSelectElement) {
          // By value, or by the text a person sees. An unknown value would silently clear the selection.
          const options = Array.from(el.options), same = (a, b) => this.clean(a).toLocaleLowerCase() === this.clean(b).toLocaleLowerCase();
          const option = options.find(option => option.value === value) || options.find(option => same(option.label, value));
          if (!option) throw new Error('No such option: ' + value + '. Options: ' + options.slice(0, 30).map(option => this.clean(option.label)).join(', '));
          Object.getOwnPropertyDescriptor(w.HTMLSelectElement.prototype, 'selectedIndex').set.call(el, options.indexOf(option));
          return;
        }
        const prototype = el instanceof w.HTMLInputElement ? w.HTMLInputElement.prototype :
          el instanceof w.HTMLTextAreaElement ? w.HTMLTextAreaElement.prototype : null;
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
          const el = this.active();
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
        const active = this.active() || document.body;
        for (const type of ['keydown', 'keypress', 'keyup']) active.dispatchEvent(new KeyboardEvent(type, { key: String(key), bubbles: true, cancelable: true }));
        return { pressed: String(key) };
      },
      wait(msOrSelector) {
        if (typeof msOrSelector === 'string') return this.waitFor(msOrSelector);
        return new Promise(resolve => setTimeout(resolve, Math.max(0, Number(msOrSelector) || 0)));
      },
      // What a wait looks for: a current reference, a CSS match, or the innermost visible text.
      find(query) {
        if (this.isReference(query)) return this.resolve(query);
        try {
          const matches = this.all(String(query));
          if (matches.length) return matches.find(el => this.visible(el));
        } catch (_) {}
        const needle = this.clean(query).toLocaleLowerCase();
        const contains = node => node instanceof HTMLElement && !['SCRIPT', 'STYLE', 'IFRAME'].includes(node.tagName) && this.visible(node) &&
          this.clean(node.innerText).toLocaleLowerCase().includes(needle);
        for (const root of this.roots()) {
          let node = Array.from(root === document ? [document.body] : root.children).find(contains);
          for (let inner = node; inner; inner = Array.from(inner.children).find(contains)) node = inner;
          if (node) return node;
        }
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
