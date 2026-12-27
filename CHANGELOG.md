# Changelog

## 0.2.1 - 2026-12-28

- Read the text after a task's checkbox as a paragraph, as GitHub does. `- [ ] 1. buy` gave a nested list.
- End a table at any list marker or HTML tag, accept a one-column header without a pipe, and leave a separator outside the block quote or list item alone.
- Link bare `ftp://` URLs, `mailto:` and `xmpp:` addresses, hosts such as `www._a.b.com`, addresses after a `/`, and addresses in brackets that do not form a link.

## 0.2.0 - 2026-12-24

- Parse inline Markdown in linear time. Long paragraphs, unmatched brackets, and nested emphasis no longer take seconds to parse, and containers nested more than 100 levels deep no longer exhaust the stack.
- Match the reference output of all 652 CommonMark 0.31.2 examples, up from 620: nested emphasis, tabs in containers, lazy continuation lines, and link definitions inside block quotes and lists.
- Exclude the spaces around a soft or hard line break from the neighboring text nodes, end lines at a lone carriage return, and unescape only ASCII punctuation.
- Follow GFM for escaped pipes, table column counts, tables after a paragraph line, wrapped footnote definitions, and strikethrough with a single `~`.
- Keep the indented blocks after a blank line in a footnote definition, as children after its first paragraph.
- Recognize comment directives directly after a paragraph line, and end raw HTML at the closing marker of its fenced div.
- Add `Document#each_node` to walk nodes by type.
- Add `Document#offset_at` and `Document#utf16_offset_at` to convert editor positions to byte offsets.
- Add `Editing.batch` to apply many edits of one document at once, such as rewriting every link, with a single parse.
- Add `Editing.set_attribute` support for a task item's `:checked` and a link definition's `:destination`.
- Keep `Editing.replace_text` replacements literal at the start of a block, in table cells, and in code spans that begin or end with a backtick, and keep the target of shortcut reference links.
- Write destinations with spaces in angle brackets instead of an escape that Markdown does not support.
- Recognize bare `http://`, `https://`, and `www.` URLs and e-mail addresses as links when `gfm` is on.
- Decode numeric character references, the HTML 4 names, and `&apos;` in text, destinations, titles, and info strings, and unescape info strings.
- Part blocks with a blank line when `Editing.move` would merge them, and keep moves inside a block quote or list item in their container.
- Remove the quote markers and indentation of a removed block with it, and keep the line of a list marker. The next line used to run into what was left.
- Keep insertions inside their list item or block quote, and separate them from a final line without a line ending.

## 0.1.0 - 2026-09-23

- Initial release.
