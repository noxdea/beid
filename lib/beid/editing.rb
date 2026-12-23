# frozen_string_literal: true

module Beid
  module Editing
    INLINE_CONTAINERS = %i[paragraph heading footnote_definition table_cell].freeze
    BLOCK_MARKER = /\#{1,6}(?:\s|\z)|[-+](?:\s|\z)|:::|=+[ \t]*(?:[\r\n]|\z)|(?=[|: \t]*-)[|:-][|: \t-]*(?:[\r\n]|\z)/
    private_constant :INLINE_CONTAINERS, :BLOCK_MARKER

    def self.replace(document, node, markdown)
      document.range_of(node)
      raise TypeError, "markdown must be a String" unless markdown.is_a?(String)
      terminator = document.source.byteslice(node.range.end - 2...node.range.end).to_s
      terminator = document.source.byteslice(node.range.end - 1...node.range.end).to_s unless ["\r\n", "\n", "\r"].include?(terminator)
      markdown += terminator if !markdown.empty? && ["\r\n", "\n", "\r"].include?(terminator) && !markdown.end_with?("\r", "\n")
      edit_range(document, node, node.range, markdown)
    end

    def self.replace_text(document, node, text)
      raise TypeError, "text must be a String" unless text.is_a?(String)
      if node.type == :code_span
        marker_size = [node.marker.length, text.scan(/`+/).map(&:length).max.to_i + 1].max
        marker = "`" * marker_size
        padding = text.match?(/\A`|`\z|\A .*[^ ].* \z/m) ? " " : ""
        text = text.gsub("|", "\\|") if inside_table?(document, node)
        return edit(document, node, "#{marker}#{padding}#{text}#{padding}#{marker}")
      end
      range = case node.type
      when :text
        document.range_of(node)
      when :heading, :paragraph, :footnote_definition
        node.attributes.fetch(:content_range)
      when :link, :image
        node.attributes.fetch(:label_range)
      when :emphasis, :strong, :strikethrough
        node.range.begin + node.marker.bytesize...(node.range.end - node.marker.bytesize)
      else
        raise ArgumentError, "#{node.type} does not have replaceable text"
      end
      return edit_range(document, node, range, text) if node.attributes[:literal]

      escaped = escape_text(text)
      escaped = escaped.gsub("|", "\\|") if inside_table?(document, node)
      ancestors = document.nodes_at(range.begin)
      if ancestors.any? { |entry| entry.attributes[:style] == :atx && entry.attributes[:content_range].end == range.end }
        escaped = escaped.sub(/(?<![^ \t])(#+[ \t]*)\z/) { "\\#{$1}" }
      end
      block_start = ancestors.any? do |entry|
        (entry.type == :paragraph || entry.attributes[:style] == :setext) &&
          (entry.attributes[:content_range].begin == range.begin || entry.children.any? do |child|
            %i[softbreak linebreak].include?(child.type) && child.range.end == range.begin
          end)
      end
      escaped = escape_block_markers(escaped, block_start)
      if node.attributes[:reference_label] && document.source.byteslice(range.end...node.range.end).match?(/\A\](?:\[\])?\z/)
        # The label doubles as the reference here, so keep the reference explicit.
        return edit_range(document, node, range.begin...node.range.end, "#{escaped}][#{node.attributes[:reference_label]}]")
      end
      edit_range(document, node, range, escaped)
    end

    def self.insert_after(document, node, markdown)
      insert(document, node, markdown, after: true)
    end

    def self.insert_before(document, node, markdown)
      insert(document, node, markdown, after: false)
    end

    def self.remove(document, node)
      edit(document, node, "")
    end

    def self.set_attribute(document, node, key, value)
      document.range_of(node)
      case [node.type, key.to_sym]
      when [:heading, :level]
        level = Integer(value)
        raise ArgumentError, "heading level must be between 1 and 6" unless (1..6).cover?(level)

        if node.attributes[:style] == :atx
          range = node.attributes.fetch(:marker_range)
          edit_range(document, node, range, "#" * level)
        else
          edit_range(document, node, node.attributes.fetch(:marker_range), (level == 1 ? "=" : "-") * [node.marker.length, 3].max)
        end
      when [:link, :destination], [:image, :destination], [:link_definition, :destination]
        range = node.attributes.fetch(:destination_range)
        edit_range(document, node, range, escape_destination(document, node, range, value.to_s))
      when [:list_item, :checked]
        checkbox = node.children.first
        raise ArgumentError, "list item is not a task" unless checkbox&.type == :task_checkbox
        raise TypeError, "checked must be true or false" unless value == true || value == false

        mark = checkbox.range.begin + 1
        edit_range(document, node, mark...(mark + 1), value ? "x" : " ")
      else
        raise ArgumentError, "unsupported attribute #{key.inspect} for #{node.type}"
      end
    end

    def self.set_directive(document, node, key, value)
      document.range_of(node)
      raise ArgumentError, "node is not an HTML directive" unless node.type == :directive && node.attributes[:kind] == :html_comment

      values = Directive.parse(document.source.byteslice(node.range)) || {}
      values[key.to_s] = value.to_s
      edit_range(document, node, node.attributes.fetch(:comment_range), Directive.render(values))
    end

    def self.move(document, node, before: nil, after: nil)
      document.range_of(node)
      raise ArgumentError, "specify exactly one of before or after" unless (!!before ^ !!after)
      target = before || after
      target_range = document.range_of(target)
      source_range = node.range
      raise ArgumentError, "cannot move a node relative to itself" if node.equal?(target)
      raise ArgumentError, "move ranges overlap" if source_range.begin < target_range.end && target_range.begin < source_range.end

      source = document.source.b
      moved = source.byteslice(source_range)
      remainder = source.byteslice(0...source_range.begin) + source.byteslice(source_range.end..-1).to_s
      destination = before ? target_range.begin : target_range.end
      destination -= source_range.size if source_range.end <= destination
      result = remainder.byteslice(0...destination) + moved + remainder.byteslice(destination..-1).to_s
      parse_result(document, result)
    end

    def self.insert(document, node, markdown, after:)
      document.range_of(node)
      raise TypeError, "markdown must be a String" unless markdown.is_a?(String)
      markdown = adapt_list_marker(markdown, node.marker) if node.type == :list_item
      source = document.source.b
      range = node.range
      newline = newline_for(document.source)
      prefix = container_prefix(document, node)
      blank = prefix.rstrip + newline
      markdown = markdown.gsub(/(\r\n|\r(?!\n)|\n)(?:(?=([\r\n]))|(?=.))/) { $1 + ($2 ? prefix.rstrip : prefix) }
      if after
        offset = range.end
        unterminated = offset == source.bytesize && !source.end_with?("\r", "\n")
        insertion = (unterminated ? newline : "") + (node.type == :list_item ? "" : blank) + prefix + markdown
        insertion += newline if offset < source.bytesize
      else
        offset = range.begin
        insertion = markdown + newline + (node.type == :list_item ? "" : blank) + prefix
      end
      result = source.byteslice(0...offset) + insertion.b + source.byteslice(offset..-1).to_s
      parse_result(document, result)
    end

    def self.edit(document, node, markdown)
      document.range_of(node)
      raise TypeError, "markdown must be a String" unless markdown.is_a?(String)
      edit_range(document, node, node.range, markdown)
    end

    def self.edit_range(document, node, range, replacement)
      document.range_of(node)
      unless range.is_a?(Range) && range.begin >= node.range.begin && range.end <= node.range.end
        raise ArgumentError, "edit range must be within the node"
      end

      source = document.source.b
      result = source.byteslice(0...range.begin) + replacement.b + source.byteslice(range.end..-1).to_s
      parse_result(document, result)
    end

    def self.parse_result(document, source)
      result = Document.parse(source.force_encoding(document.source.encoding), **document.options)
      raise Error, "edit produced invalid Markdown" unless result.valid?

      result
    end
    private_class_method :parse_result

    def self.escape_text(text)
      text.gsub(/[\\`*_{}\[\]<>!~]|&(?=#?[A-Za-z0-9]+;)/) { |character| "\\#{character}" }
    end
    private_class_method :escape_text

    # Text at the start of a line would otherwise begin a heading, list, div, table separator, or setext underline.
    def self.escape_block_markers(text, block_start)
      text = text.sub(/\A\s+/, "") if block_start
      text.gsub(/(#{"\\A|" if block_start}(?<=[\r\n]))([ \t]*)(?:(\d{1,9})(?=[.)](?:\s|\z))|(?=#{BLOCK_MARKER}))/) do
        "#{$2}#{$3}\\"
      end
    end
    private_class_method :escape_block_markers

    def self.inside_table?(document, node)
      document.nodes_at(node.range.begin).any? { |entry| entry.type == :table_cell }
    end
    private_class_method :inside_table?

    # The quote markers and indentation that keep a new line inside the node's containers.
    def self.container_prefix(document, node)
      ancestors = document.nodes_at(node.range.begin).take_while { |entry| !entry.equal?(node) }
      return "" if ancestors.any? { |entry| INLINE_CONTAINERS.include?(entry.type) }
      return "" unless ancestors.any? { |entry| %i[block_quote list_item].include?(entry.type) }

      line = document.source.byteslice(0...node.range.begin)[/[^\r\n]*\z/]
      line.gsub(/[^>\s]/, " ")
    end
    private_class_method :container_prefix

    def self.escape_destination(document, node, range, value)
      raise ArgumentError, "destination cannot contain newlines or angle brackets" if value.match?(/[\r\n<>]/)
      if node.attributes[:autolink]
        raise ArgumentError, "autolink destination cannot contain spaces" if value.match?(/\s/)

        return value
      end

      escaped = value.gsub(/\\(?=[!-\/:-@\[-`{-~]|\z)|&(?=#?[A-Za-z0-9]+;)/) { |character| "\\#{character}" }
      angled = document.source.getbyte(range.begin - 1) == 0x3c
      return escaped if angled
      return "<#{escaped}>" if value.empty? || value.match?(/[\x00-\x20\x7f]/)

      escaped.gsub(/[()]/) { |character| "\\#{character}" }
    end
    private_class_method :escape_destination

    def self.adapt_list_marker(markdown, marker)
      return markdown unless marker && (match = /\A( {0,3})(?:[-+*]|\d{1,9}[.)])(?=[ \t])/.match(markdown))

      markdown.sub(/\A( {0,3})(?:[-+*]|\d{1,9}[.)])(?=[ \t])/, "\\1#{marker}")
    end
    private_class_method :adapt_list_marker

    def self.newline_for(source)
      source[/\r\n|\n|\r/] || "\n"
    end
    private_class_method :newline_for
  end
end
