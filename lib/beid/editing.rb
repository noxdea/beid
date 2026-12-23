# frozen_string_literal: true

require "delegate"

module Beid
  module Editing
    INLINE_TYPES = %i[
      text softbreak linebreak code_span html_inline link image emphasis strong strikethrough footnote_reference
      task_checkbox table_cell
    ].freeze
    BLOCK_MARKER = /\#{1,6}(?:\s|\z)|[-+](?:\s|\z)|:::|=+[ \t]*(?:[\r\n]|\z)|(?=[|: \t]*-)[|:-][|: \t-]*(?:[\r\n]|\z)/
    private_constant :INLINE_TYPES, :BLOCK_MARKER

    # Collects edits of one document. Each edit sees the original source, whatever was collected before it.
    class Batch
      # Stands in for the document, and takes the splices that an edit would otherwise parse.
      class Recorder < SimpleDelegator
        attr_reader :splices

        def splice(first, last, replacement) = (@splices ||= []) << [first, last, replacement.b]
      end
      private_constant :Recorder

      def initialize(document) = @document = Recorder.new(document)

      %i[replace replace_text insert_before insert_after remove set_attribute set_directive].each do |name|
        define_method(name) do |*arguments|
          Editing.public_send(name, @document, *arguments)
          self
        end
      end

      def apply
        document = @document.__getobj__
        source, position = "".b, 0
        splices = (@document.splices || []).sort_by.with_index { |(first, last, _), index| [first, last, index] }
        return document if splices.empty?

        original = document.source.b
        splices.each do |first, last, replacement|
          raise ArgumentError, "batch edits overlap at byte #{first}" if first < position

          source << original.byteslice(position...first)
          # An insertion after the last line leaves the end of its own line open.
          source << Editing.send(:newline_for, original) if first == original.bytesize && original.end_with?("\r", "\n") && !source.end_with?("\r", "\n")
          source << replacement
          position = last
        end
        Editing.send(:parse_result, document, source << original.byteslice(position..))
      end
    end

    # Applies many edits of one document at once, and parses the result once.
    def self.batch(document)
      batch = Batch.new(document)
      yield batch
      batch.apply
    end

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
      escaped = escape_bare_links(document, escaped, range.end) if document.options[:gfm]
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
      document.range_of(node)
      first, last = node.range.begin, node.range.end
      ending = document.source.byteslice(node.range)[/(?:\r\n|\r|\n)\z/] unless INLINE_TYPES.include?(node.type)
      if ending && line_prefix(document, node).match?(/[^ \t>]/)
        # The list marker keeps its line, and only one blank line may follow it inside the item.
        blank = document.source.byteslice(last..)[/\A[ \t>]*(?=[\r\n])/]
        last += blank ? blank.bytesize : -ending.bytesize
      elsif ending
        first = [first, line_start(document, node)].min
      end
      splice(document, first, last, "")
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

      return document if in_place?(document, node, target, after: !before)

      source = document.source.b
      moved = source.byteslice(source_range)
      remainder = source.byteslice(0...source_range.begin) + source.byteslice(source_range.end..-1).to_s
      destination = before ? target_range.begin : target_range.end
      destination -= source_range.size if source_range.end <= destination
      result = remainder.byteslice(0...destination) + moved + remainder.byteslice(destination..-1).to_s
      return parse_result(document, result) if INLINE_TYPES.include?(node.type) || INLINE_TYPES.include?(target.type)

      exact = Document.parse(result.force_encoding(document.source.encoding), **document.options)
      return exact if exact.valid? && blocks_kept?(document, exact, node, target)

      parse_result(document, move_with_separators(document, node, target, after: !before))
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
      splice(document, offset, offset, insertion)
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

      splice(document, range.begin, range.end, replacement)
    end

    def self.splice(document, first, last, replacement)
      return document.splice(first, last, replacement) if document.respond_to?(:splice)

      source = document.source.b
      parse_result(document, source.byteslice(0...first) + replacement.b + source.byteslice(last..))
    end
    private_class_method :splice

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

    # A bare link takes every character up to the next space literally, so one that would take in
    # an escape or the Markdown after the text is kept from becoming a link.
    def self.escape_bare_links(document, escaped, finish)
      following = document.source.byteslice(finish..)[/\A[^[:space:]<]*/]
      InlineParser.bare_links(escaped + following).reverse.reduce(escaped) do |text, (range, prefix)|
        link = escaped.byteslice(range).to_s
        next text if range.begin >= escaped.bytesize
        next text if range.end <= escaped.bytesize && !link.include?("\\") && escaped.byteslice([range.begin - 2, 0].max, 2) != "\\_"

        mark = range.begin + link.index({ "" => ":", "http://" => ".", "mailto:" => "@" }.fetch(prefix))
        text.byteslice(0...mark) + "\\" + text.byteslice(mark..)
      end
    end
    private_class_method :escape_bare_links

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

    def self.ancestors_of(document, node)
      document.nodes_at(node.range.begin).take_while { |entry| !entry.equal?(node) }
    end
    private_class_method :ancestors_of

    # Whether a move left every block as it was, apart from the containers it took place in.
    def self.blocks_kept?(document, result, node, target)
      containers = [ancestors_of(document, node), ancestors_of(document, target)]
      expected = block_outline(document, document.root, 0, except: [node, *containers.flatten(1)]) +
        block_outline(document, node, containers.last.length)
      found = block_outline(result, result.root, 0).tally
      expected.tally.all? { |block, count| found.fetch(block, 0) >= count }
    end
    private_class_method :blocks_kept?

    def self.block_outline(document, root, depth, except: [])
      pending = [[root, depth]]
      outline = []
      while (node, depth = pending.pop)
        next if INLINE_TYPES.include?(node.type) || node.equal?(except.first)

        outline << [depth, node.type, document.source.byteslice(node.range)] if except.none? { |entry| entry.equal?(node) }
        node.children.each { |child| pending << [child, depth + 1] }
      end
      outline
    end
    private_class_method :block_outline

    def self.in_place?(document, node, target, after:)
      left, right = after ? [target, node] : [node, target]
      left.range.end <= right.range.begin && !INLINE_TYPES.include?(node.type) &&
        ancestors_of(document, node).last.equal?(ancestors_of(document, target).last) &&
        document.source.byteslice(left.range.end...content_start(right)).match?(/\A[ \t>\r\n]*\z/)
    end
    private_class_method :in_place?

    # Moves whole lines, and parts the blocks that meet with a blank line where there is none yet.
    def self.move_with_separators(document, node, target, after:)
      newline = newline_for(document.source)
      source = document.source.b
      source += newline unless source.end_with?("\r", "\n")
      last, target_last = [node, target].map do |entry|
        entry.range.end == document.source.bytesize ? source.bytesize : entry.range.end
      end
      prefix, node_prefix = [target, node].map { |entry| container_prefix(document, entry) }
      blank, node_blank = [[target, prefix], [node, node_prefix]].map do |entry, entry_prefix|
        [node, entry].all? { |item| %i[list_item table_row].include?(item.type) } ? "" : entry_prefix.rstrip + newline
      end
      first = line_start(document, node)
      slot = after ? target_last : line_start(document, target)
      moved = source.byteslice(content_start(node)...last)
      gap = first == content_start(node) ? ->(text) { fill_marker(text, node_prefix, newline) } : :itself.to_proc

      # A target on the line of its list marker leaves that line to the moved block.
      beside_marker = !after && slot == content_start(target) && !prefix.empty?
      moved = prefix + moved unless beside_marker
      opening = beside_marker ? prefix : ""
      parts = if slot <= first
        [[source.byteslice(0...slot), blank], [moved, blank], [opening + source.byteslice(slot...first), blank],
         [gap.call(source.byteslice(last..)), node_blank]]
      else
        [[source.byteslice(0...first), blank], [gap.call(source.byteslice(last...slot)), node_blank], [moved, blank],
         [opening + source.byteslice(slot..), blank]]
      end
      parts.reduce("".b) { |left, (right, separator)| join_lines(left, right, separator) }
    end
    private_class_method :move_with_separators

    # The text after a block that shared its line with a list marker, which the next block now fills.
    def self.fill_marker(text, prefix, newline)
      return text if prefix.empty?

      following = text.sub(/\A(?:[ \t>]*(?:\r\n|\r|\n))+/n, "")
      following.start_with?(prefix) ? following.byteslice(prefix.bytesize..) : newline + text
    end
    private_class_method :fill_marker

    # A left part that does not end its line is a list marker waiting for its content.
    def self.join_lines(left, right, blank)
      last_line = left.byteslice(((left.chomp.rindex(/[\r\n]/n) || -1) + 1)..)
      apart = [last_line, right].any? { |text| text.match?(/\A[ \t>]*(?:[\r\n]|\z)/n) }
      apart || !left.end_with?("\r", "\n") ? left + right : left + blank + right
    end
    private_class_method :join_lines

    def self.line_start(document, node)
      prefix = line_prefix(document, node)
      prefix.match?(/\A[ \t>]*\z/) ? content_start(node) - prefix.bytesize : content_start(node)
    end
    private_class_method :line_start

    def self.line_prefix(document, node)
      document.source.byteslice(0...content_start(node))[/[^\r\n]*\z/]
    end
    private_class_method :line_prefix

    # The range of a nested list covers the indentation before its first marker.
    def self.content_start(node)
      node = node.children.first if %i[list ordered_list].include?(node.type)
      node.range.begin
    end
    private_class_method :content_start

    # The quote markers and indentation that keep a new line inside the node's containers.
    def self.container_prefix(document, node)
      return "" if INLINE_TYPES.include?(node.type)
      return "" unless ancestors_of(document, node).any? { |entry| %i[block_quote list_item footnote_definition].include?(entry.type) }

      line_prefix(document, node).gsub(/[^>\s]/, " ")
    end
    private_class_method :container_prefix

    def self.escape_destination(document, node, range, value)
      raise ArgumentError, "destination cannot contain newlines or angle brackets" if value.match?(/[\r\n<>]/)
      if node.attributes[:autolink]
        raise ArgumentError, "autolink destination cannot contain spaces" if value.match?(/\s/)

        bare = InlineParser.bare_links(value).first&.first == (0...value.bytesize)
        return node.marker || bare ? value : "<#{value}>"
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
