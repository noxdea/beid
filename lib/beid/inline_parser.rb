# frozen_string_literal: true

require "strscan"

module Beid
  # One left-to-right pass with the CommonMark delimiter and bracket stacks, so
  # the cost stays linear in the text. Offsets are bytes into that text; #range
  # maps them to the document.
  class InlineParser
    NEWLINE = /\r\n|\r|\n/
    ESCAPE = /\\([!-\/:-@\[-`{-~])/
    ENTITY = /&(?:#(\d{1,7})|#[Xx](\h{1,6})|([A-Za-z][A-Za-z0-9]{1,30}));/
    ESCAPE_OR_ENTITY = /#{ESCAPE}|#{ENTITY}/
    PLAIN = /[^\\`*_~\[\]!<\r\n]+/
    AUTOLINK = /<([A-Za-z][A-Za-z0-9.+-]{1,31}:[^\x00-\x20\x7f<>]*)>|<([A-Za-z0-9.!#$%&'*+\/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?)>/
    HTML_TAG = /<\/[A-Za-z][A-Za-z0-9-]*[ \t\r\n]*>|<[A-Za-z][A-Za-z0-9-]*(?:[ \t\r\n]+[A-Za-z_:][A-Za-z0-9_.:-]*(?:[ \t\r\n]*=[ \t\r\n]*(?:[^ \t\r\n"'=<>`]+|'[^']*'|"[^"]*"))?)*[ \t\r\n]*\/?>/
    HTML_SPANS = {
      "<!--" => /<!--(?:-?>|.*?-->)/m, "<?" => /<\?.*?\?>/m,
      "<![CDATA[" => /<!\[CDATA\[.*?\]\]>/m
    }.freeze
    HTML_DECLARATION = /<![A-Za-z][^>]*>/
    LINK_SPACE = /[ \t]*(?:(?:\r\n|\r|\n)[ \t]*)?/
    LINK_LABEL = /\[((?:[^\\\[\]]|\\.){0,999})\]/m
    LINK_TITLES = {
      "\"" => /"((?:[^"\\]|\\.)*+)"/m, "'" => /'((?:[^'\\]|\\.)*+)'/m, "(" => /\(((?:[^()\\]|\\.)*+)\)/m
    }.freeze
    MAX_DESTINATION_PARENTHESES = 32

    Text = Struct.new(:start, :finish)
    Bracket = Struct.new(:start, :finish, :image, :index, :nested)
    Delimiter = Struct.new(:character, :start, :length, :run_length, :can_open, :can_close, :index) do
      def finish = start + length
    end

    def self.scan_destination(scanner)
      if scanner.skip(/</)
        first = scanner.pos
        raw = scanner.scan(/(?:[^<>\\\r\n]|\\[^\r\n])*+/)
        return scanner.skip(/>/) && [raw, first...(first + raw.bytesize)]
      end

      first = scanner.pos
      depth = 0
      loop do
        scanner.skip(/(?:[^\\()\x00-\x20\x7f]|\\[()\\]|\\)+/)
        if scanner.skip(/\(/)
          depth += 1
          return if depth > MAX_DESTINATION_PARENTHESES
        elsif depth.positive? && scanner.skip(/\)/)
          depth -= 1
        else
          break
        end
      end
      depth.zero? && [scanner.string.byteslice(first...scanner.pos), first...scanner.pos]
    end

    def self.scan_title(scanner)
      pattern = LINK_TITLES[scanner.peek(1)]
      return unless pattern && scanner.skip(pattern)

      finish = scanner.pos - 1
      [scanner[1], (finish - scanner[1].bytesize)...finish]
    end

    def self.unescape(text)
      return text&.gsub(ESCAPE, "\\1") unless text&.include?("&")

      text.gsub(ESCAPE_OR_ENTITY) do |match|
        $1 || begin
          codepoint = $2 ? $2.to_i : $3&.hex
          character = codepoint ? [codepoint].pack("U") : ENTITIES.fetch($4, match)
          character = "\u{fffd}" if codepoint == 0 || !character.valid_encoding?
          character.encode(text.encoding)
        rescue EncodingError
          match
        end
      end
    end

    def self.normalize_label(label)
      label.gsub(/[[:space:]]+/, " ").strip.downcase(:fold)
    end

    # `lines` maps offsets back to the document when the text is not contiguous there.
    def initialize(source, base_offset, gfm: true, references: {}, lines: nil, table_cell: false)
      @source, @base_offset, @gfm, @references, @lines = source, base_offset, gfm, references, lines
      @table_cell = table_cell
      @pieces = []
      @brackets = []
      @inactive_brackets = 0
      @unclosed_html = []
    end

    def parse
      return [] unless @source && !@source.empty? && @source.valid_encoding?

      @scanner = StringScanner.new(@source)
      scan_piece until @scanner.eos?
      resolve_emphasis(@pieces)
    end

    private

    def scan_piece
      first = @scanner.pos
      if (plain = @scanner.scan(PLAIN))
        push_text(first)
        @previous = plain[-1]
        return
      end

      case @scanner.peek(1)
      when "\\" then scan_backslash(first)
      when "\r", "\n" then scan_newline(first)
      when "`" then scan_code(first)
      when "<" then scan_angle(first)
      when "[", "!" then scan_opening_bracket(first)
      when "]" then scan_closing_bracket(first)
      else scan_delimiter(first)
      end
      @previous = @source.byteslice(@scanner.pos - 1, 1)
    end

    def push_text(first)
      last = @pieces.last
      if last.is_a?(Text) && last.finish == first
        last.finish = @scanner.pos
      else
        @pieces << Text.new(first, @scanner.pos)
      end
    end

    def scan_backslash(first)
      if @scanner.skip(/\\(?:\r\n|\r|\n)[ \t]*/)
        @pieces << node(:linebreak, first, @scanner.pos, "\\")
      else
        @scanner.skip(ESCAPE) || @scanner.skip(/\\/)
        push_text(first)
      end
    end

    # The break owns the spaces around the newline, which CommonMark drops from the text.
    def scan_newline(first)
      @scanner.skip(/(?:\r\n|\r|\n)[ \t]*/)
      start = first
      if (text = @pieces.last).is_a?(Text)
        start -= 1 while start > text.start && @source.getbyte(start - 1) == 0x20
        text.finish = start
        @pieces.pop if text.start == start
      end
      hard = first - start >= 2
      @pieces << node(hard ? :linebreak : :softbreak, start, @scanner.pos, hard ? @source.byteslice(start...first) : nil)
    end

    def scan_code(first)
      length = @scanner.skip(/`+/)
      body = @scanner.pos
      closer = code_closer(length, body)
      return push_text(first) unless closer

      text = @source.byteslice(body...closer).gsub(NEWLINE, " ")
      text = text[1...-1] if text.start_with?(" ") && text.end_with?(" ") && text.match?(/[^ ]/)
      text = text.gsub("\\|", "|") if @table_cell
      @scanner.pos = closer + length
      @pieces << node(:code_span, first, @scanner.pos, "`" * length, { text: text })
    end

    def code_closer(length, position)
      @code_runs ||= begin
        runs = StringScanner.new(@source)
        starts = Hash.new { |hash, key| hash[key] = [] }
        while runs.skip_until(/`+/)
          starts[runs.matched_size] << (runs.pos - runs.matched_size)
        end
        starts
      end
      starts = @code_runs[length]
      starts.shift while starts.first && starts.first < position
      starts.first
    end

    def scan_angle(first)
      if @scanner.skip(AUTOLINK)
        push_autolink(first)
      elsif (html = scan_html)
        @pieces << node(:html_inline, first, @scanner.pos, nil, { text: html })
      else
        @scanner.skip(/</)
        push_text(first)
      end
    end

    def scan_html
      opening = @scanner.check(/<!--|<\?|<!\[CDATA\[|<![A-Za-z]/)
      return @scanner.scan(HTML_TAG) unless opening
      return if @unclosed_html.include?(opening)

      html = @scanner.scan(HTML_SPANS.fetch(opening, HTML_DECLARATION))
      @unclosed_html << opening unless html
      html
    end

    def push_autolink(first)
      email = @scanner[2]
      label = email || @scanner[1]
      last = @scanner.pos
      child = node(:text, first + 1, last - 1, nil, { text: label, literal: true })
      @pieces << node(:link, first, last, "<", {
        label: label, destination: email ? "mailto:#{label}" : label, title: nil, autolink: true,
        destination_range: range(first + 1, last - 1)
      }, [child])
    end

    def scan_opening_bracket(first)
      unless @scanner.skip(/!?\[/)
        @scanner.skip(/!/)
        return push_text(first)
      end

      @brackets.last&.nested = true
      bracket = Bracket.new(first, @scanner.pos, @scanner.matched_size == 2, @pieces.length, false)
      @brackets << bracket
      @pieces << bracket
    end

    def scan_closing_bracket(first)
      @scanner.skip(/\]/)
      opener = @brackets.pop
      active = opener && (opener.image || @brackets.length >= @inactive_brackets)
      @inactive_brackets = [@inactive_brackets, @brackets.length].min
      link = active && (inline_link(opener, first) || footnote_reference(opener, first) || reference(opener, first))
      return push_text(first) unless link

      type, attributes = link
      inner = @pieces.slice!(opener.index..).drop(1)
      if type == :footnote_reference
        @pieces << Text.new(opener.start, opener.start + 1) if opener.image
        @pieces << node(type, opener.finish - 1, @scanner.pos, "[^", attributes)
        return
      end

      @pieces << node(type, opener.start, @scanner.pos, opener.image ? "![" : "[", attributes, opener.image ? [] : resolve_emphasis(inner))
      # A link cannot contain another link, so brackets still open here can only start images.
      @inactive_brackets = @brackets.length unless opener.image
    end

    def inline_link(opener, label_finish)
      position = @scanner.pos
      if @scanner.skip(/\(/) && @scanner.skip(LINK_SPACE) &&
          (destination, destination_range = InlineParser.scan_destination(@scanner)) && destination
        spacing = @scanner.skip(LINK_SPACE)
        title, title_range = InlineParser.scan_title(@scanner) if spacing.positive?
        @scanner.skip(LINK_SPACE) if title
        if @scanner.skip(/\)/)
          return [opener.image ? :image : :link, {
            label: @source.byteslice(opener.finish...label_finish),
            destination: InlineParser.unescape(destination),
            title: InlineParser.unescape(title),
            destination_range: range(destination_range.begin, destination_range.end),
            title_range: title_range && range(title_range.begin, title_range.end),
            label_range: range(opener.finish, label_finish)
          }]
        end
      end
      @scanner.pos = position
      nil
    end

    def footnote_reference(opener, label_finish)
      return if !@gfm || opener.nested || @source.getbyte(opener.finish) != 0x5e || label_finish - opener.finish < 2

      [:footnote_reference, { identifier: @source.byteslice((opener.finish + 1)...label_finish) }]
    end

    def reference(opener, label_finish)
      return if @references.empty?

      position = @scanner.pos
      if @scanner.skip(LINK_LABEL) && !@scanner[1].empty?
        reference_label = @scanner[1]
      elsif opener.nested || !(1..999).cover?(label_finish - opener.finish)
        @scanner.pos = position
        return
      end
      label = @source.byteslice(opener.finish...label_finish)
      reference_label ||= label
      definition = @references[InlineParser.normalize_label(reference_label)]
      unless definition
        @scanner.pos = position
        return
      end

      [opener.image ? :image : :link, {
        label: label,
        destination: definition.attributes[:destination],
        title: definition.attributes[:title],
        reference_label: reference_label,
        definition_range: definition.range,
        destination_range: definition.attributes[:destination_range],
        label_range: range(opener.finish, label_finish)
      }]
    end

    def scan_delimiter(first)
      character = @scanner.peek(1)
      length = @scanner.skip(character == "*" ? /\*+/ : character == "_" ? /_+/ : /~+/)
      return push_text(first) if character == "~" && (!@gfm || length > 2)

      following = @scanner.check(/./m)
      left, right = flanking(@previous, following)
      underscore = character == "_"
      can_open = left && (!underscore || !right || punctuation?(@previous))
      can_close = right && (!underscore || !left || punctuation?(following))
      @pieces << Delimiter.new(character, first, length, length, can_open, can_close)
    end

    def flanking(before, after)
      before_space = before.nil? || before.match?(/\p{Space}/)
      after_space = after.nil? || after.match?(/\p{Space}/)
      before_punctuation = punctuation?(before)
      after_punctuation = punctuation?(after)
      [!after_space && (!after_punctuation || before_space || before_punctuation),
       !before_space && (!before_punctuation || after_space || after_punctuation)]
    end

    def punctuation?(character)
      character && character.match?(/[\p{P}\p{S}]/)
    end

    def resolve_emphasis(pieces)
      output = []
      openers = []
      unmatched = Hash.new(-1)
      pieces.each do |piece|
        unless piece.is_a?(Delimiter)
          output << piece
          next
        end

        while piece.can_close && piece.length.positive?
          key = [piece.character, piece.can_open, piece.run_length % 3]
          position = matching_opener(openers, piece, unmatched[key])
          unless position
            unmatched[key] = openers.last ? openers.last.start : -1
            break
          end
          openers.slice!((position + 1)..)
          wrap_emphasis(output, openers, piece)
        end
        next unless piece.length.positive?

        if piece.can_open
          piece.index = output.length
          openers << piece
        end
        output << piece
      end
      merge_text(output)
    end

    def matching_opener(openers, closer, searched)
      position = openers.length - 1
      while position >= 0 && openers[position].start > searched
        return position if delimiters_match?(openers[position], closer)

        position -= 1
      end
      nil
    end

    def delimiters_match?(opener, closer)
      return false unless opener.character == closer.character
      return opener.run_length == closer.run_length if closer.character == "~"

      !(opener.can_close || closer.can_open) || !((opener.run_length + closer.run_length) % 3).zero? ||
        ((opener.run_length % 3).zero? && (closer.run_length % 3).zero?)
    end

    def wrap_emphasis(output, openers, closer)
      opener = openers.last
      width = closer.character == "~" ? closer.length : (opener.length >= 2 && closer.length >= 2 ? 2 : 1)
      children = merge_text(output.slice!((opener.index + 1)..))
      opener.length -= width
      if opener.length.zero?
        openers.pop
        output.pop
      end
      type = closer.character == "~" ? :strikethrough : (width == 2 ? :strong : :emphasis)
      output << node(type, opener.finish, closer.start + width, closer.character * width,
                     { text: @source.byteslice((opener.finish + width)...closer.start) }, children)
      closer.start += width
      closer.length -= width
    end

    # Unmatched delimiters and brackets are text; adjacent text becomes one node.
    def merge_text(pieces)
      nodes = []
      first = last = nil
      pieces.each do |piece|
        if piece.is_a?(Node)
          nodes << text_node(first, last) if first
          first = nil
          nodes << piece
        else
          first ||= piece.start
          last = piece.finish
        end
      end
      nodes << text_node(first, last) if first
      nodes
    end

    def text_node(first, last)
      node(:text, first, last, nil, { text: InlineParser.unescape(@source.byteslice(first...last)) })
    end

    def node(type, first, last, marker, attributes = {}, children = [])
      Node.new(type: type, attributes: attributes, children: children, range: range(first, last), marker: marker)
    end

    def range(first, last)
      first += @base_offset
      last += @base_offset
      @lines ? @lines.source_range(first, last) : first...last
    end
  end
end
