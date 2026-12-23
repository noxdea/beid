# Changelog

## Unreleased

- Parse inline Markdown in linear time. Long paragraphs, unmatched brackets, and nested emphasis no longer take seconds to parse, and containers nested more than 100 levels deep no longer exhaust the stack.
- Match the reference output of all 652 CommonMark 0.31.2 examples, up from 620: nested emphasis, tabs in containers, lazy continuation lines, and link definitions inside block quotes and lists.
- Exclude the spaces around a soft or hard line break from the neighboring text nodes, end lines at a lone carriage return, and unescape only ASCII punctuation.
- Follow GFM for escaped pipes, table column counts, tables after a paragraph line, wrapped footnote definitions, and strikethrough with a single `~`.
- Recognize comment directives directly after a paragraph line, and end raw HTML at the closing marker of its fenced div.
- Add `Document#each_node` to walk nodes by type.
- Add `Document#offset_at` and `Document#utf16_offset_at` to convert editor positions to byte offsets.

## 0.1.0 - 2026-09-23

- Initial release.
