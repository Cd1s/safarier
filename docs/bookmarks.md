# Bookmarks

Each persistent environment has its own bookmarks, and one more collection is shared by all environments. A temporary environment shows the shared bookmarks and has none of its own: nothing about it is written to disk unless you add a page to the shared collection yourself.

## In the browser

- **`⇧⌘D`**, the star in the address bar, or **Bookmarks → Add Bookmark…** saves the current page. When the page is saved already, the star is filled and the same command edits its bookmark. (`⌘D` adds a [startup tab](startup-tabs.md).)
- The **Bookmarks** menu lists the bookmarks of the environment and the shared ones, with folders as submenus. Hold `⌘` to open one in a background tab.
- **Favorites** in that menu are the favorites of the start page. They stay where they are and are edited on the start page.
- The address bar suggests bookmarks and history while you type. Title and host count most, then the rest of the address; Chinese titles are also found by pinyin. `↑` `↓` choose a suggestion, `Esc` closes the list, and `↩` without a choice opens what you typed.

## The Bookmarks window

**`⌥⌘B`** in a browser window or in the manager. Drag to sort or to move between folders and environments, hold `⌥` to copy, select several rows at once, and undo with `⌘Z`. Undo stops with a message when another window has changed the same bookmarks since.

The edit form shows the actual host of an address, because a title can claim to be any site.

## Import and export

**Import…** reads a file that you choose; Safarier never looks for the data of other browsers on its own.

| From | File |
|---|---|
| Any browser | Its bookmarks export (HTML) |
| Chrome, Edge, Brave | `Bookmarks` in the browser's profile folder |
| Safari | `Bookmarks.plist`. If macOS does not let Safarier read it, use **File → Export** in Safari and import the HTML file |

A summary shows what will be added before anything is saved. Folders with the same name are merged, and an address is kept once per folder. Entries that are not web addresses, such as `javascript:`, `data:` and `file:`, are left out and counted in the summary. Limits: 32 MB, 20,000 items and 32 levels of folders; a file beyond them is refused as a whole.

**Export…** writes a collection or folder as HTML that other browsers can import.

## Files

`bookmarks/shared.json` and `bookmarks/<PROFILE_ID>.json` in the data folder, readable only by you. Duplicating an environment copies its bookmarks; deleting it deletes them. Start page favorites are in `start-page.json`.
