---
name: safarier-browser
description: Control Safarier browser profiles through its local CLI for authorized browsing, form testing, snapshots, screenshots and human-assisted workflows. Use when a task needs Safarier profile storage or proxy isolation.
---

# Safarier browser automation

Use the installed executable, even when `safarier` is absent from PATH:

```sh
SF=/Applications/Safarier.app/Contents/MacOS/Safarier
"$SF" agent spaces
```

In interactive shells, `alias safarier='/Applications/Safarier.app/Contents/MacOS/Safarier'` is optional. For a custom installation, use that app's executable path instead. CLI syntax below assumes the `SF` variable above.

## Workflow

1. Choose an existing profile by UUID or exact name. Open it without taking foreground focus:
   ```sh
   "$SF" agent open "Test Space" https://example.com --background
   "$SF" agent snapshot "Test Space"
   ```
2. Read the snapshot. Each visible interactive element has an `eN` reference, its accessible name (label, `aria-labelledby`, `alt`, text, title or placeholder), viewport center `@(x,y widthxheight)`, value and state: `checked`, `selected`, `expanded`, `pressed` with `=true` or `=false`, and `mixed`, `required`, `invalid`, `readonly`, `disabled` when they apply. Content of open shadow trees is included, and selectors find it too. A `select` lists its options; `fill` takes the value or the visible text of one. Password values are redacted. A snapshot is about 20000 characters long at most (`--max-chars N` changes that): on a larger page the text is cut first, then elements far outside the viewport, and a note says how many. Offscreen coordinates are marked; scroll and take another snapshot before using them. References last until a new snapshot or document replacement; take a fresh snapshot after navigation or structural changes.
3. Fill controlled forms or type through segmented inputs:
   ```sh
   "$SF" agent fill "Test Space" e1 user@example.com
   "$SF" agent click "Test Space" e2
   "$SF" agent wait "Test Space" 'input[autocomplete="one-time-code"]'
   "$SF" agent type "Test Space" 'input[autocomplete="one-time-code"]' 123456 --delay-ms 30
   ```
   Use an OTP supplied by the user or an authorized test fixture. `type` follows the active element on each character, including auto-advancing single-character inputs. `fill` uses native value setters and beforeinput/input/change events; `beforeinput` cancellation is honored. Site-specific controls may still need their own interaction flow.
4. Re-snapshot and verify the result before a consequential action. A successful command means the interaction was dispatched, not that an account was created or a transaction completed.

## Embedded frames

A snapshot covers the frames that can be seen, cross-origin ones included. Each has a heading `Frame f1 in [e4]`, and its elements have references such as `f1e2`; coordinates are those of the whole page and work with `click-xy`. A frame keeps its name as long as it exists.

```sh
"$SF" agent fill "Test Space" f1e2 "Example Name"
"$SF" agent click "Test Space" 'button[type=submit]' --frame f1
"$SF" agent eval "Test Space" 'return location.href;' --frame f1
```

`click`, `fill`, `type`, `wait` and `eval` accept `--frame NAME` (`main` for the main frame). Without it, a selector is looked up in the main frame first and then in the others; if several of them match, the command stops and names them. `click`, `fill` and `type` need an element that is visible, in a visible frame; the error names a hidden match. Only a file input may be hidden, because pages put their own button in front of it. `wait` looks in all frames, `eval` runs in the main one. A reference into a frame that was removed or went to another page fails: take a new snapshot.

## Dialogs

`alert`, `confirm`, `prompt` and the question before a page with unsaved input is replaced by another one stop the page until someone answers. Closing a tab or window does not ask: `tab-close` discards unsaved input without notice. `click` and `fill` say when they opened one; `status` and `snapshot` show an open one, and other commands fail until it is answered:

```sh
"$SF" agent status "Test Space"
"$SF" agent dialog "Test Space"
"$SF" agent dialog "Test Space" accept
"$SF" agent dialog "Test Space" accept "text for a prompt"
"$SF" agent dialog "Test Space" dismiss
```

Read the message before you accept it: a `confirm` may delete or buy something. Requests for the camera or microphone, logins and links to other apps are reported too, but only the user can accept them (`focus`); you can dismiss them. An open file chooser is dismissed the same way; use `upload` to answer one.

## Files

```sh
"$SF" agent upload "Test Space" e7 ./report.pdf
"$SF" agent upload "Test Space" 'input[type=file]' a.png b.png --frame f1
```

`upload` clicks the element and answers the file chooser it opens with exactly the files on the command line. Name the file input, or the button that opens the chooser; a snapshot lists file inputs even when the page hides them. Upload only files the user meant to share.

```sh
"$SF" agent click "Test Space" e9
"$SF" agent downloads "Test Space" --wait --timeout-ms 120000
"$SF" agent downloads "Test Space"
"$SF" agent downloads "Test Space" 3 --wait
```

`downloads` lists number, state (`running`, `finished`, `failed`), tab and path. It covers all tabs of the environment, for `--wait` too; add `--tab N` when several tabs download, to see only what began in that tab. A link that opens a new tab downloads in the new one. `--wait` returns the next download that ended and was not returned by an earlier `--wait`, so it does not matter whether a quick one ended before the command started. With a number it waits for that one.

## Waiting

```sh
"$SF" agent wait "Test Space" "Order confirmed"
"$SF" agent wait "Test Space" .spinner --gone
"$SF" agent wait "Test Space" 'button[type=submit]' --enabled
"$SF" agent wait "Test Space" --url '*/checkout/done*' --timeout-ms 20000
"$SF" agent wait "Test Space" --load
"$SF" agent wait "Test Space" --network-idle
```

One condition per command, with a limit of 10 seconds unless `--timeout-ms` (at most 60000) says otherwise. A target is a CSS selector, a reference or visible text, in any frame. In a `--url` pattern `*` stands for anything; without one, any part of the address matches. After a click that opens another page, `--url` or a text of the new page is more exact than `--load`, because the new load may not have begun. `--network-idle` means no request for half a second; streams and requests that run longer than 5 seconds do not count. When the time is up, the error says what was missing and shows the address, title and first text of the page.

## Batch execution

```sh
"$SF" agent eval "Test Space" '
  safarier.fill("#email", "user@example.com");
  safarier.click("button[type=submit]");
  await safarier.waitFor("#confirmation", 10000);
  return { text: safarier.text("#confirmation"), snapshot: safarier.snapshot() };
'
```

Scripts run in an isolated WebKit client world; `safarier` does not become a page-global object. This shares the DOM, not page JS variables or framework internals. One script works in one frame: `--frame NAME` selects it, and coordinates from `safarier.snapshot()` are then relative to that frame. `eval` is asynchronous, returns JSON, and is given up after 15 seconds (`--timeout-ms N`, at most 600000). Interrupting the command gives it up as well. Neither stops a script that already runs in the page. Keep batches bounded; use `wait` for longer conditions. After a timeout inspect state before retrying: earlier steps may have completed.

Use `--page-world` to read page globals, including state exposed by a userscript. Page-world execution shares the website's JavaScript context and omits the `safarier` helpers.

```sh
"$SF" agent eval "Test Space" 'return Boolean(window.__myUserScript);' --page-world
```

Helpers:

- `safarier.snapshot()` refreshes refs and returns `{title,url,textSummary,elements,formatted}`.
- `safarier.click(target)` scrolls, focuses and invokes a DOM click.
- `safarier.fill(target,value)` fills input, textarea, select or contenteditable.
- `await safarier.type(target,text,delayMs=30)` types using the current focused field for every character.
- `await safarier.waitFor(selectorOrText,timeoutMs=10000)` waits for a visible CSS match, current ref or text substring. Prefer precise CSS selectors to ambiguous text.
- `await safarier.wait(msOrSelector)` sleeps or waits for a selector.
- `safarier.press(key)` dispatches DOM keyboard events; it does not implement OS shortcuts or browser default editing.
- `safarier.text([selector])` extracts rendered text.

Targets accept `e1`, `[e1]`, `[ref=e1]` or CSS selectors. DOM helper events are synthetic. `type` is not OS keyboard input or a human-behavior simulation.

## Coordinates, screenshots and human handoff

```sh
"$SF" agent screenshot "Test Space" /tmp/page.png
"$SF" agent click-xy "Test Space" 240 380 --tab 1
"$SF" agent click-xy "Test Space" 240 380 --hold-ms 1000 --tab 1
"$SF" agent focus "Test Space" --tab 1
```

`click-xy <PROFILE> <X> <Y> [--hold-ms MS] [--tab N]` dispatches native AppKit mouse events to the visible web viewport, in CSS viewport pixels from its top-left corner (page zoom is accounted for). Use a fresh snapshot/screenshot; coordinates change after scrolling, zooming, resizing or navigation. It also reaches canvas controls and content in frames. The optional `--hold-ms MS` keeps the left mouse button down for 0–15000 milliseconds before releasing it (default: 0). Use it for ordinary press-and-hold controls; the CLI extends its response timeout by the hold duration. Direct IPC clients pass this duration in `AgentRequest.delayMs` and must allow enough response time. Native dispatch is not a guarantee that a site accepts an action.

If a CAPTCHA, passkey confirmation, consent prompt or other human-verification step appears, use `focus`, ask the user to complete it, then inspect the result. Do not solve or bypass CAPTCHA challenges, impersonate a human, or promise an undetectable browser. Profile isolation and Skill availability do not grant permission for external actions.

## Tabs and installation

```sh
"$SF" agent tab-list "Test Space"
"$SF" agent tab-new "Test Space" https://example.org
"$SF" agent tab-close "Test Space" --tab 2
"$SF" agent install-skill
"$SF" agent skill
```

Commands accepting `--tab N` use 1-based indices; re-list after closing a tab. Different profiles can run concurrently; serialize dependent commands within a tab. Local sockets are owner-only (directory 0700, socket 0600); processes under the same macOS account can control that profile. Snapshots and screenshots may contain personal information. Avoid embedding secrets in shell history or persisted logs.

Opening the Safarier manager synchronizes this guide to `.claude/skills`, `.claude-ifrr/skills` and `.agents/skills` under the user's home directory. Restart or reload your agent's skill discovery if needed. Other clients, including Cursor and OpenCode, may require importing the guide through their own supported configuration.

[safarier:skill] end of guide
