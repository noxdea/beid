# frozen_string_literal: true

require "strscan"

module Beid
  class Parser
    # Containers nested deeper than this are read as paragraphs, which bounds
    # recursion and the rescanning of nested content.
    MAX_NESTING = 100
    HTML_BLOCK_TAGS = %w[
      address article aside base basefont blockquote body caption center col colgroup dd details dialog dir div dl dt
      fieldset figcaption figure footer form frame frameset h[1-6] head header hr html iframe legend li link main menu
      menuitem nav noframes ol optgroup option p param search section summary table tbody td tfoot th thead title tr
      track ul
    ].join("|").freeze
    HTML_BLOCK_START = %r{\A\ {0,3}<(?:!--|\?|!\[CDATA\[|![A-Z]|(?:script|pre|style|textarea)(?:[\ \t>]|\z)|/?(?:#{HTML_BLOCK_TAGS})(?:[\ \t]|/?>|\z))}i
    DIV = /\A {0,3}:::[ \t]*([^ \t]*)[ \t]*\z/
    FOOTNOTE = /\A {0,3}\[\^([^\]]+)\]:[ \t]*/
    FOOTNOTE_INDENT = 4
    HEADING = /\A {0,3}(\#{1,6})(?:[ \t]+|\z)/
    LIST_MARKER = /\A([ \t]*)([-+*]|\d{1,9}[.)])(?=[ \t]|\z)/
    NESTED_MARKERS = /\A(?: {0,3}(?:> ?|(?:[-+*]|\d{1,9}[.)])(?:[ \t]{1,4}(?![ \t])|[ \t]|\z)))*/
    COMMENT_LINE = /\A[ \t]*(<!--(?:(?!-->).)*-->)[ \t]*\z/
    TABLE_SEPARATOR = /\A[ \t]*\|?[ \t]*:?-+:?[ \t]*(?:\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*\z/
    DEFINITION_LABEL = /(?:[^\\\[\]]|\\.){1,999}/m
    LINE_END = /[ \t]*(?:\r\n|\r|\n|\z)/

    # start and finish are offsets into the text being parsed. origin is the
    # document offset of the line's text, past the pad columns left over from a
    # split tab. column is the width stripped before the text, and list_origin
    # also covers indentation that a parent list item stripped.
    Line = Struct.new(:text, :ending, :start, :finish, :origin, :list_origin, :column, :pad, :lazy, keyword_init: true) do
      def blank?
        text.match?(/\A[ \t]*\z/)
      end
    end
    Inline = Struct.new(:lines, :text, :offset, :table_cell)
    # A block whose inline content waits until every link definition is known.
    Draft = Struct.new(:type, :range, :marker, :attributes, :children, :inline, keyword_init: true)
    ParagraphState = Struct.new(:open, :fence_closing, :html_closing)

    def initialize(source, gfm: true, front_matter: true, parent: nil, lines: nil)
      @source, @gfm, @front_matter = source, gfm, front_matter
      @parent = parent
      @document_source = parent ? parent.document_source : source
      @definitions = parent ? parent.definitions : []
      @depth = parent ? parent.depth + 1 : 0
      @div_depth = 0
      @lines = lines || (source.valid_encoding? ? lines_for(source) : [])
    end

    def parse
      unless @source.valid_encoding?
        return [Node.new(type: :document, range: 0...@source.bytesize,
                         children: [Node.new(type: :text, range: 0...@source.bytesize,
                                             attributes: { text: @source })]), nil, ["Source is not valid UTF-8"]]
      end

      blocks = []
      front_matter = nil
      index = 0
      if @front_matter && @lines.first&.text == "---"
        finish = (1...@lines.length).find { |i| ["---", "..."].include?(@lines[i].text) }
        if finish
          first, last = @lines.first, @lines[finish]
          front_matter = @source.byteslice(first.finish...last.start)
          blocks << make(:front_matter, first.start, last.finish,
                         marker: first.text, attributes: { text: front_matter,
                                                          content_range: first.finish...last.start })
          index = finish + 1
        end
      end

      blocks.concat(parse_blocks(index))
      references = effective_definitions
      root = Node.new(type: :document, range: 0...@source.bytesize,
                      children: blocks.map { |block| build(block, references) })
      [root, front_matter, []]
    end

    # Maps offsets into the text being parsed to a document range.
    def source_range(first, last)
      return first...last unless @parent

      start = document_offset(line_at(first), first)
      start...(last > first ? document_offset(line_at(last - 1), last) : start)
    end

    protected

    attr_reader :document_source, :definitions, :depth

    def parse_blocks(index = 0)
      blocks = []
      while index < @lines.length
        if @lines[index].blank?
          index += 1
        else
          block, index = parse_block(index)
          blocks << block
        end
      end
      blocks
    end

    private

    def lines_for(source)
      offset = 0
      source.scan(/([^\r\n]*)(\r\n|\n|\r|\z)/).filter_map do |text, ending|
        next if text.empty? && ending.empty?

        start = offset
        offset += text.bytesize + ending.bytesize
        Line.new(text: text, ending: ending, start: start, finish: offset,
                 origin: start, list_origin: start, column: 0, pad: 0)
      end
    end

    def line_index(offset)
      (@lines.bsearch_index { |line| line.start > offset } || @lines.length) - 1
    end

    def line_at(offset)
      @lines[line_index(offset)]
    end

    def document_offset(line, offset)
      line.origin + [offset - line.start - line.pad, 0].max
    end

    # The first definition in the document wins, however deeply it is nested.
    def effective_definitions
      @definitions.sort_by { |definition| definition.range.begin }.each_with_object({}) do |definition, references|
        label = definition.attributes[:normalized_label]
        definition.attributes[:effective] = !references.key?(label)
        references[label] ||= definition
      end
    end

    def build(draft, references)
      children = draft.children.map { |child| build(child, references) }
      if (inline = draft.inline)
        children = InlineParser.new(inline.text, inline.offset, gfm: @gfm, references: references, lines: inline.lines,
                                    table_cell: inline.table_cell).parse + children
      end
      Node.new(type: draft.type, range: draft.range, marker: draft.marker, attributes: draft.attributes, children: children)
    end

    def parse_block(index)
      line = @lines[index]
      text = line.text
      return parse_paragraph_start(index) if line.lazy

      return parse_fence(index) if fence_opening(text)
      return parse_div(index) if nestable? && text.match?(DIV)
      return parse_quote(index) if nestable? && text.match?(/\A {0,3}>/)
      return [make(:thematic_break, line.start, line.finish, marker: text.strip), index + 1] if thematic_break?(text)
      return parse_list(index) if nestable? && list_marker(line)
      return parse_indented_code(index) if indented_code_start?(line)
      return [parse_comment_directive(index), index + 1] if directive_comment(text)
      return parse_html(index) if text.match?(HTML_BLOCK_START) || html_tag_line?(text)
      return parse_footnote(index) if @gfm && text.match?(FOOTNOTE)
      return [parse_heading(index), index + 1] if text.match?(HEADING)
      parse_paragraph_start(index)
    end

    # The first line after a task's checkbox, like a lazy one, starts no other block.
    def parse_paragraph_start(index)
      parse_link_definition(index) || (table_start?(index) ? parse_table(index) : parse_paragraph(index))
    end

    def nestable?
      @depth < MAX_NESTING
    end

    def parse_fence(index)
      opener = @lines[index]
      match = fence_opening(opener.text)
      fence, info = match[1], InlineParser.unescape(match[2].strip)
      indent = match.begin(1)
      closing = fence_closing(fence)
      close = (index + 1...@lines.length).find { |i| @lines[i].text.match?(closing) }
      last = close ? @lines[close] : @lines[-1]
      finish_index = close ? close + 1 : @lines.length
      content_end = close ? @lines[close].start : @source.bytesize
      content_lines = @lines[(index + 1)...(close || @lines.length)]
      content = content_lines.map { |line| strip_columns(line.text, indent, line.column).first + line.ending }.join
      [make(:code_block, opener.start, last.finish, marker: fence,
            attributes: { info: info, fence: fence, closed: !close.nil?,
                          text: content, content_range: source_range(opener.finish, content_end) }), finish_index]
    end

    def fence_opening(text)
      match = /\A {0,3}(`{3,}|~{3,})(.*)\z/.match(text)
      return if match && match[1].start_with?("`") && match[2].include?("`")

      match
    end

    def fence_closing(fence)
      /\A {0,3}#{Regexp.escape(fence[0])}{#{fence.length},}[ \t]*\z/
    end

    def parse_div(index)
      opener = @lines[index]
      children = []
      closed = false
      index += 1
      @depth += 1
      @div_depth += 1
      until closed || index >= @lines.length
        if (closed = div_closing?(@lines[index].text)) || @lines[index].blank?
          index += 1
        else
          child, index = parse_block(index)
          children << child
        end
      end
      @depth -= 1
      @div_depth -= 1
      [make(:directive, opener.start, @lines[index - 1].finish, marker: ":::",
            attributes: { kind: :div, name: DIV.match(opener.text)[1], closed: closed }, children: children), index]
    end

    def div_closing?(text)
      text.match?(/\A {0,3}:::[ \t]*\z/)
    end

    def parse_quote(index)
      first = index
      lines = []
      paragraph = ParagraphState.new(false)
      while index < @lines.length
        line = @lines[index]
        marker = /\A {0,3}>/.match(line.text) unless line.lazy
        if marker
          lines << strip_line(line, marker.end(0), marker.end(0), 1)
          track_paragraph(paragraph, lines.last.text)
        elsif line.lazy || (paragraph.open && lazy_continuation?(line))
          lines << lazy_line(line)
        else
          break
        end
        marker = nil
        index += 1
      end
      [make(:block_quote, @lines[first].start, @lines[index - 1].finish, marker: ">", children: parse_nested(lines)), index]
    end

    def parse_list(index)
      first = @lines[index]
      initial = list_marker(first)
      items = []
      while index < @lines.length
        line = @lines[index]
        break if line.lazy || thematic_break?(line.text) || !same_list?(list_marker(line), initial)

        item, index = parse_list_item(index, initial)
        items << item
      end
      ordered = initial[2]
      [Draft.new(type: ordered ? :ordered_list : :list, range: first.list_origin...items.last.range.end, marker: initial[1],
                 attributes: { ordered: ordered, start: initial[3], tight: !loose_list?(items) }, children: items), index]
    end

    def parse_list_item(index, initial)
      first = @lines[index]
      match = LIST_MARKER.match(first.text)
      marker = match[2]
      marker_width = indentation(match[1], first.column) + marker.length
      spacing = indentation(match.post_match[/\A[ \t]*/], first.column + marker_width)
      spacing = 1 if spacing > 4 || match.post_match.match?(/\A[ \t]*\z/)
      content_indent = marker_width + spacing

      line = strip_line(first, match.end(0), marker_width, spacing)
      line.list_origin = line.origin
      line.text = "" if line.blank?
      content_finish = line.origin + [line.text.bytesize - line.pad, 0].max
      task = @gfm && /\A\[([ xX])\](?:[ \t]+|\z)/.match(line.text)
      if task
        checkbox = Draft.new(type: :task_checkbox, range: line.origin...(line.origin + task.end(0)), marker: task[1],
                             attributes: { checked: task[1] != " " }, children: [])
        line.text = task.post_match
        line.lazy = !line.blank?
        line.origin = line.list_origin = checkbox.range.end
      end
      attributes = { content_range: line.origin...content_finish, ordered: initial[2],
                     start: marker[/\A\d+/]&.to_i, task: !!task, checked: task && task[1] != " " }

      lines = [line]
      index = collect_container(index + 1, lines, content_indent)
      finish = @lines[index - 1].finish
      following = index
      following += 1 while following < @lines.length && @lines[following].blank?
      index = following if following < @lines.length && same_list?(list_marker(@lines[following]), initial)

      children = [checkbox, *parse_nested(lines)].compact
      [make(:list_item, first.start, finish, marker: marker, attributes: attributes, children: children), index]
    end

    # Adds the lines that belong to a container indented by columns, up to its last line with content.
    def collect_container(index, lines, columns)
      paragraph = ParagraphState.new(lines.last.lazy)
      track_paragraph(paragraph, lines.last.text) unless paragraph.open
      while index < @lines.length
        line = @lines[index]
        if line.blank?
          following = index
          following += 1 while following < @lines.length && @lines[following].blank?
          break if following == @lines.length || leading_width(@lines[following]) < columns || lines.all?(&:blank?)

          lines.concat(@lines[index...following].map { |blank| strip_line(blank, 0, 0, columns) })
          track_paragraph(paragraph, "")
          index = following
          next
        end

        if line.lazy
          lines << lazy_line(line)
        elsif leading_width(line) >= columns
          lines << strip_line(line, 0, 0, columns)
          track_paragraph(paragraph, lines.last.text)
        elsif paragraph.open && lazy_continuation?(line)
          lines << lazy_line(line)
        else
          break
        end
        index += 1
      end
      index
    end

    def parse_nested(lines)
      offset = 0
      lines.each do |line|
        line.start = offset
        offset += line.text.bytesize + line.ending.bytesize
        line.finish = offset
      end
      source = lines.map { |line| line.text + line.ending }.join
      Parser.new(source, gfm: @gfm, front_matter: false, parent: self, lines: lines).parse_blocks
    end

    # Drops a container's prefix of from bytes and width columns, then up to columns of indentation.
    def strip_line(line, from, width, columns)
      text, consumed, pad, stripped = strip_columns(line.text.byteslice(from..), columns, line.column + width)
      consumed += from
      origin = document_offset(line, line.start + consumed)
      Line.new(text: text, ending: line.ending, origin: origin, list_origin: from.zero? ? line.list_origin : origin,
               column: line.column + width + stripped, pad: pad + [line.pad - consumed, 0].max)
    end

    def lazy_line(line)
      line.dup.tap { |copy| copy.lazy = true }
    end

    # Follows nested content far enough to know whether an unprefixed line can continue its paragraph.
    def track_paragraph(state, text)
      content = text.sub(NESTED_MARKERS, "")
      if state.fence_closing
        state.fence_closing = nil if content.match?(state.fence_closing)
        state.open = false
      elsif state.html_closing
        state.html_closing = nil if content.match?(state.html_closing)
        state.open = false
      elsif (fence = fence_opening(content))
        state.fence_closing = fence_closing(fence[1])
        state.open = false
      elsif content.match?(HTML_BLOCK_START) || (!state.open && html_tag_line?(content))
        closing = html_block_closing(content)
        state.html_closing = closing unless content.match?(closing)
        state.open = false
      elsif content.match?(/\A[ \t]*\z/) || (state.open && setext_level(content))
        state.open = false
      else
        state.open = state.open || !content.match?(/\A(?: {4}| {0,3}\t)/)
        state.open &&= !interrupting?(content)
      end
    end

    def parse_link_definition(index)
      line = @lines[index]
      scanner = StringScanner.new(@source)
      scanner.pos = line.start
      return unless scanner.skip(/ {0,3}\[/)

      label = scanner.scan(DEFINITION_LABEL)
      return unless label&.match?(/[^ \t\r\n]/) && scanner.skip(/\]:/)

      scanner.skip(InlineParser::LINK_SPACE)
      angled = scanner.check(/</)
      destination, destination_range = InlineParser.scan_destination(scanner)
      return unless destination && (angled || !destination.empty?)

      destination_finish = scanner.pos
      last = nil
      if scanner.skip(InlineParser::LINK_SPACE).positive? && (title, title_range = InlineParser.scan_title(scanner)) &&
          title && scanner.skip(LINE_END)
        last = definition_last_line(index, scanner.pos)
      end
      unless last
        title = title_range = nil
        scanner.pos = destination_finish
        return unless scanner.skip(LINE_END) && (last = definition_last_line(index, scanner.pos))
      end

      definition = make(:link_definition, line.start, @lines[last].finish, marker: "[", attributes: {
        label: label,
        normalized_label: InlineParser.normalize_label(label),
        destination: InlineParser.unescape(destination),
        title: InlineParser.unescape(title),
        destination_range: source_range(destination_range.begin, destination_range.end),
        title_range: title_range && source_range(title_range.begin, title_range.end)
      })
      @definitions << definition
      [definition, last + 1]
    end

    # A definition may only span lines that would otherwise belong to one paragraph.
    def definition_last_line(index, finish)
      last = line_index(finish - 1)
      last if ((index + 1)..last).all? { |i| continues_paragraph?(i) }
    end

    def parse_indented_code(index)
      first = index
      index += 1
      index += 1 while index < @lines.length && (indented_code_start?(@lines[index]) || @lines[index].blank?)
      index -= 1 while index > first && @lines[index - 1].blank?
      content = @lines[first...index].map { |line| strip_columns(line.text, 4, line.column).first + line.ending }.join
      [make(:code_block, @lines[first].start, @lines[index - 1].finish, marker: "    ",
            attributes: { info: "", fence: nil, text: content }), index]
    end

    def parse_html(index)
      first = index
      closing = html_block_closing(@lines[index].text)
      if closing == BLANK
        index += 1
        index += 1 until index >= @lines.length || @lines[index].blank? ||
          (@div_depth.positive? && div_closing?(@lines[index].text))
      else
        index += 1 until index >= @lines.length || @lines[index].text.match?(closing)
        index = [index + 1, @lines.length].min
      end
      text = @lines[first...index].map { |line| line.text + line.ending }.join
      [make(:html_block, @lines[first].start, @lines[index - 1].finish, attributes: { text: text }), index]
    end

    def parse_comment_directive(index)
      line = @lines[index]
      match = COMMENT_LINE.match(line.text)
      raw = match[1]
      comment_start = line.start + match.begin(1)
      make(:directive, line.start, line.finish, marker: raw,
           attributes: { kind: :html_comment, values: Directive.parse(raw),
                         comment_range: source_range(comment_start, comment_start + raw.bytesize) })
    end

    def table_start?(index)
      separator = @lines[index + 1]
      @gfm && separator && !separator.lazy && separator.text.include?("|") && !indented_code_start?(separator) &&
        !interrupting?(separator.text) &&
        separator.text.match?(TABLE_SEPARATOR) && table_cells(@lines[index]).length == table_cells(separator).length
    end

    def parse_table(index)
      first = @lines[index]
      separator = @lines[index + 1]
      aligns = table_cells(separator).map do |text, _start|
        left, right = text.start_with?(":"), text.end_with?(":")
        left && right ? :center : (left ? :left : (right ? :right : nil))
      end
      rows = [table_row(first, :header, aligns),
              make(:table_separator, separator.start, separator.finish, marker: separator.text)]
      index += 2
      while index < @lines.length && table_continues?(@lines[index])
        rows << table_row(@lines[index], :body, aligns)
        index += 1
      end
      [make(:table, first.start, @lines[index - 1].finish, marker: "|",
            attributes: { alignments: aligns }, children: rows), index]
    end

    # Unlike a paragraph, a table ends at every list marker and HTML tag.
    def table_continues?(line)
      !line.blank? && !line.lazy && !interrupting?(line.text) && !list_marker(line) && !html_tag_line?(line.text) &&
        !indented_code_start?(line)
    end

    # Returns each cell's text and its offset in the text being parsed.
    def table_cells(line)
      scanner = StringScanner.new(trim_end(line.text))
      scanner.skip(/[ \t]*\|?/)
      cells = []
      until scanner.eos?
        scanner.skip(/[ \t]*/)
        start = line.start + scanner.pos
        cells << [trim_end(scanner.scan(/(?:[^\\|]|\\.|\\)*/)), start]
        scanner.skip(/\|/)
      end
      cells
    end

    def table_row(line, kind, aligns)
      cells = table_cells(line).each_with_index.map do |(text, start), index|
        make(:table_cell, start, start + text.bytesize, marker: "|", attributes: { alignment: aligns[index] },
             inline: Inline.new(@parent && self, text, start, true))
      end
      make(:table_row, line.start, line.finish, marker: "|", attributes: { kind: kind }, children: cells)
    end

    def parse_footnote(index)
      line = @lines[index]
      match = FOOTNOTE.match(line.text)
      index += 1
      index += 1 while continues_paragraph?(index)
      start = line.start + match[0].bytesize
      content = trim_end(@source.byteslice(start...@lines[index - 1].finish))
      blocks = []
      if nestable? && @lines[index]&.blank?
        lines = @lines[(index - 1)..(index - 1)]
        index = collect_container(index, lines, FOOTNOTE_INDENT)
        blocks = parse_nested(lines.drop(1))
      end
      [make(:footnote_definition, line.start, @lines[index - 1].finish, marker: "[^#{match[1]}]:",
            attributes: { identifier: match[1], content_range: source_range(start, start + content.bytesize) },
            inline: Inline.new(@parent && self, content, start), children: blocks), index]
    end

    def parse_heading(index)
      line = @lines[index]
      match = HEADING.match(line.text)
      content = trim_end(match.post_match)
      if content.end_with?("#")
        opening = content[/\A.*[^#]/m].to_s
        content = trim_end(opening) if opening.empty? || opening.end_with?(" ", "\t")
      end
      marker_start = line.start + match.begin(1)
      start = line.start + match.end(0)
      make(:heading, line.start, line.finish, marker: match[1],
           attributes: { level: match[1].length, content_range: source_range(start, start + content.bytesize),
                         marker_range: source_range(marker_start, marker_start + match[1].length), style: :atx },
           inline: Inline.new(@parent && self, content, start))
    end

    def parse_paragraph(index)
      first = @lines[index]
      index += 1
      index += 1 while continues_paragraph?(index)
      start = first.start + first.text[/\A[ \t]*/].bytesize
      content = trim_end(@source.byteslice(start...@lines[index - 1].finish))
      content_range = source_range(start, start + content.bytesize)
      inline = Inline.new(@parent && self, content, start)
      if index < @lines.length && setext_underline?(index)
        last = @lines[index]
        marker = last.text.strip
        marker_start = last.start + last.text[/\A */].bytesize
        return [make(:heading, first.start, last.finish, marker: marker,
                     attributes: { level: setext_level(last.text), content_range: content_range,
                                   marker_range: source_range(marker_start, marker_start + marker.bytesize), style: :setext },
                     inline: inline), index + 1]
      end
      [make(:paragraph, start, @lines[index - 1].finish, attributes: { content_range: content_range }, inline: inline), index]
    end

    def continues_paragraph?(index)
      line = @lines[index]
      return false unless line
      return true if line.lazy

      !line.blank? && !setext_underline?(index) && !interrupting?(line.text) && !table_start?(index)
    end

    def lazy_continuation?(line)
      !line.blank? && !interrupting?(line.text) && !list_marker(line)
    end

    def make(type, first, last, marker: nil, attributes: {}, children: [], inline: nil)
      Draft.new(type: type, range: source_range(first, last), marker: marker, attributes: attributes,
                children: children, inline: inline)
    end

    def indented_code_start?(line)
      leading_width(line) >= 4
    end

    def leading_width(line)
      indentation(line.text[/\A[ \t]*/], line.column)
    end

    # Width of whitespace starting at a column; tab stops are every four columns of the document line.
    def indentation(whitespace, column)
      return whitespace.length unless whitespace.include?("\t")

      whitespace.each_char.reduce(column) { |width, char| char == "\t" ? (width / 4 + 1) * 4 : width + 1 } - column
    end

    # Returns the remaining text, the bytes and columns removed, and the columns padded back from a split tab.
    def strip_columns(text, columns, column)
      width = consumed = 0
      while width < columns && (byte = text.getbyte(consumed)) && (byte == 0x20 || byte == 0x09)
        width += byte == 0x09 ? 4 - (column + width) % 4 : 1
        consumed += 1
      end
      pad = [width - columns, 0].max
      [" " * pad + text.byteslice(consumed..), consumed, pad, width - pad]
    end

    def trim_end(text)
      text[/\A.*[^ \t\r\n]/m].to_s
    end

    def list_marker(line)
      match = LIST_MARKER.match(line.text)
      return nil unless match

      indent = indentation(match[1], line.column)
      return nil if indent > 3

      ordered = match[2].match?(/\A\d/)
      [indent, match[2], ordered, ordered ? match[2].to_i : 0]
    end

    def same_list?(left, right)
      return false unless left && right && left[2] == right[2]

      left[2] ? left[1][-1] == right[1][-1] : left[1] == right[1]
    end

    def loose_list?(items)
      items.each do |item|
        blocks = item.children.reject { |child| child.type == :task_checkbox }
        return true if blocks.each_cons(2).any? { |left, right| blank_line_between?(left.range.end, right.range.begin) }
      end
      items.each_cons(2).any? { |left, right| blank_line_between?(left.range.end, right.range.begin) }
    end

    def blank_line_between?(first, last)
      first < last && @document_source.byteslice(first...last).match?(/[\r\n]/)
    end

    def interrupting?(text)
      text.match?(/\A {0,3}(?:\#{1,6}(?:[ \t]|\z)|>|(?:[-+*]|0{0,8}1[.)])[ \t]+[^ \t])/) || text.match?(DIV) ||
        text.match?(HTML_BLOCK_START) || thematic_break?(text) || !fence_opening(text).nil? || (@gfm && text.match?(FOOTNOTE))
    end

    def thematic_break?(text)
      text.match?(/\A {0,3}(?:(?:\*[ \t]*){3,}|(?:-[ \t]*){3,}|(?:_[ \t]*){3,})\z/)
    end

    def setext_level(text)
      return 1 if text.match?(/\A {0,3}=+[ \t]*\z/)
      return 2 if text.match?(/\A {0,3}-+[ \t]*\z/)

      nil
    end

    def setext_underline?(index)
      !@lines[index].lazy && !setext_level(@lines[index].text).nil?
    end

    def html_tag_line?(text)
      match = /\A {0,3}(?=<)/.match(text)
      scanner = StringScanner.new(text)
      match && scanner.skip(/ {0,3}/) && scanner.skip(InlineParser::HTML_TAG) && scanner.skip(/[ \t]*\z/)
    end

    BLANK = /\A[ \t]*\z/
    private_constant :BLANK

    def html_block_closing(text)
      case text
      when /\A {0,3}<(?:script|pre|style|textarea)(?:[ \t>]|\z)/i then %r{</(?:script|pre|style|textarea)>}i
      when /\A {0,3}<!--/ then /-->/
      when /\A {0,3}<\?/ then /\?>/
      when /\A {0,3}<!\[CDATA\[/ then /\]\]>/
      when /\A {0,3}<![A-Z]/i then />/
      else BLANK
      end
    end

    def directive_comment(text)
      match = COMMENT_LINE.match(text)
      match && Directive.parse(match[1])
    end
  end
end
