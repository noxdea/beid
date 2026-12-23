# frozen_string_literal: true

module Beid
  class Document
    attr_reader :source, :root, :front_matter, :options, :diagnostics

    def self.parse(text, gfm: true, front_matter: true)
      raise TypeError, "source must be a String" unless text.is_a?(String)

      source = text.dup.freeze
      options = { gfm: gfm, front_matter: front_matter }.freeze
      root, raw_front_matter, diagnostics = Parser.new(source, **options).parse
      new(source, root, raw_front_matter, options, diagnostics)
    end

    def initialize(source, root, front_matter, options, diagnostics)
      @source, @root, @front_matter = source, root, front_matter&.freeze
      @options, @diagnostics = options, diagnostics.freeze
    end

    # Yields the nodes of the given types, or every node, in source order.
    def each_node(*types)
      return enum_for(:each_node, *types) unless block_given?

      pending = [@root]
      while (node = pending.pop)
        yield node if types.empty? || types.include?(node.type)
        pending.concat(node.children.reverse)
      end
      self
    end

    def nodes_at(offset)
      check_offset(offset)
      return [@root] if @source.empty? && offset.zero?
      return [] unless @root.range.cover?(offset)

      result = [@root]
      current = @root
      loop do
        child = current.children.find { |entry| entry.range.cover?(offset) }
        break unless child

        result << child
        current = child
      end
      result
    end

    def node_at(offset)
      nodes_at(offset).last
    rescue RangeError
      nil
    end

    def range_of(node)
      raise TypeError, "node must be a Beid::Node" unless node.is_a?(Node)
      raise ArgumentError, "node does not belong to this document" unless include_node?(node)

      node.range
    end

    # Returns zero-based [line, Unicode-codepoint column] for a UTF-8 byte offset.
    def position_at(offset)
      check_offset(offset)
      raise EncodingError, "positions require valid UTF-8" unless @source.valid_encoding?

      line_index = line_index_at(offset)
      start = line_starts[line_index]
      prefix = @source.byteslice(start...offset).to_s.sub(/(?:\r\n|\r|\n)\z/, "")
      [line_index, prefix.length]
    end

    # Returns zero-based LSP [line, UTF-16 code-unit column].
    def utf16_position_at(offset)
      line, = position_at(offset)
      start = line_starts[line]
      prefix = @source.byteslice(start...offset).to_s.sub(/(?:\r\n|\r|\n)\z/, "")
      [line, prefix.encode("UTF-16LE").bytesize / 2]
    end

    # Returns the byte offset of a zero-based line and Unicode-codepoint column, the inverse of position_at.
    def offset_at(line, column)
      text = line_text(line)
      check_column(column, text.length)
      line_starts[line] + text[0, column].bytesize
    end

    # Returns the byte offset of a zero-based LSP line and UTF-16 code-unit column, the inverse of utf16_position_at.
    def utf16_offset_at(line, column)
      text = line_text(line).encode("UTF-16LE")
      check_column(column, text.bytesize / 2)
      prefix = text.byteslice(0, column * 2)
      raise RangeError, "Column splits a UTF-16 surrogate pair" unless prefix.valid_encoding?

      line_starts[line] + prefix.encode("UTF-8").bytesize
    end

    def valid?
      @source.valid_encoding? && @diagnostics.empty?
    end

    def to_s
      @source
    end

    def include_node?(node)
      return false unless node.is_a?(Node)

      @nodes ||= each_node.with_object({}.compare_by_identity) { |entry, nodes| nodes[entry] = true }
      @nodes.key?(node)
    end

    private

    def line_text(line)
      raise EncodingError, "positions require valid UTF-8" unless @source.valid_encoding?
      raise RangeError, "Line is outside the document" unless line.is_a?(Integer) && line.between?(0, line_starts.length - 1)

      @source.byteslice(line_starts[line]...(line_starts[line + 1] || @source.bytesize)).sub(/(?:\r\n|\r|\n)\z/, "")
    end

    def check_column(column, width)
      raise RangeError, "Column is outside the line" unless column.is_a?(Integer) && column.between?(0, width)
    end

    def check_offset(offset)
      unless offset.is_a?(Integer) && (0..@source.bytesize).cover?(offset)
        raise RangeError, "Byte offset is outside the document"
      end
      if @source.valid_encoding? && offset < @source.bytesize && (@source.getbyte(offset) & 0xc0) == 0x80
        raise RangeError, "Byte offset splits a UTF-8 character"
      end
    end

    def line_index_at(offset)
      (line_starts.bsearch_index { |start| start > offset } || line_starts.length) - 1
    end

    def line_starts
      @line_starts ||= begin
        starts = [0]
        @source.b.to_enum(:scan, /\r\n|\r|\n/n).each { starts << Regexp.last_match.end(0) }
        starts
      end
    end
  end
end
