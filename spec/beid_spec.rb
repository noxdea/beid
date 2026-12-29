# frozen_string_literal: true

RSpec.describe Beid do
  describe Beid::Document do
    it "has a version number" do
      expect(Beid::VERSION).to eq("0.2.1")
    end

    it "round trips representative Markdown without normalizing bytes" do
      samples = [
        "",
        "# Heading\r\n\r\nParagraph with *emphasis*, **strong**, `code`, [link](https://example.test/a_(b) \"title\"), and ![image](a.png).\r\n",
        "Title\n=====\n\n> quoted **text**\n> next line\n\n---\n",
        "- one\n- two\n\n1. first\n2. second\n\n```ruby\nputs :ok\n```\n",
        "| left | right |\n| :--- | ---: |\n| a | b |\n",
        "---\ntitle: sample\n---\n\n<!-- layout: two-column -->\n\n::: columns\n## Content\nbody\n:::\n",
        "<div>raw HTML</div>\n\nA paragraph with ~~deleted~~ text.\n",
        "[^note]: footnote body\n\nAn indented code block follows:\n\n    puts :code\n"
      ]

      samples.each do |source|
        document = described_class.parse(source)
        expect(document.to_s).to eq(source)
        expect(document.valid?).to be(true)
      end
    end

    it "keeps unsupported custom HTML blocks as raw source nodes" do
      source = "<x-card data-kind='demo'>\n*unparsed* content\n</x-card>\n\nAfter.\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      raw_block = document.root.children.first

      expect(raw_block.type).to eq(:html_block)
      expect(raw_block.attributes[:text]).to eq("<x-card data-kind='demo'>\n*unparsed* content\n</x-card>\n")
      expect(document.to_s).to eq(source)
    end

    it "parses block and inline nodes with byte ranges" do
      source = "# 見出し *強調*\n\nA [link](https://example.test) and `code`.\n\n- first\n- second\n\n> quote\n\n```rb\nx\n```\n\n***\n"
      document = described_class.parse(source)
      heading, paragraph, list, quote, code, rule = document.root.children

      expect([heading.type, paragraph.type, list.type, quote.type, code.type, rule.type]).to eq(
        %i[heading paragraph list block_quote code_block thematic_break]
      )
      expect(heading.range).to eq(0..."# 見出し *強調*\n".bytesize)
      expect(heading.children.map(&:type)).to eq(%i[text emphasis])
      expect(paragraph.children.map(&:type)).to eq(%i[text link text code_span text])
      expect(list.children.map(&:type)).to eq(%i[list_item list_item])
      expect(document.range_of(heading)).to eq(heading.range)
      expect(document.source.byteslice(paragraph.children[1].range)).to eq("[link](https://example.test)")

      setext_document = described_class.parse("A *setext* heading\n===\n")
      setext = setext_document.root.children.first
      expect([setext.type, setext.attributes[:style], setext.attributes[:level]]).to eq([:heading, :setext, 1])
      expect(Beid::Editing.set_attribute(setext_document, setext, :level, 2).to_s).to eq("A *setext* heading\n---\n")
    end

    it "exposes inline constructs and nested source ranges beside punctuation" do
      source = "日本語 *emphasis*, **strong**! ~~deleted~~. [**linked**](https://example.test). ![alt](image.png). `code`."
      document = described_class.parse(source)
      paragraph = document.root.children.first
      constructs = paragraph.children.select { |node| %i[emphasis strong strikethrough link image code_span].include?(node.type) }

      expect(constructs.map(&:type)).to eq(%i[emphasis strong strikethrough link image code_span])
      expect(constructs.map { |node| document.source.byteslice(node.range) }).to eq([
        "*emphasis*", "**strong**", "~~deleted~~", "[**linked**](https://example.test)",
        "![alt](image.png)", "`code`"
      ])
      nested_strong = constructs[3].children.first
      expect(nested_strong.type).to eq(:strong)
      expect(document.source.byteslice(nested_strong.range)).to eq("**linked**")
      expect(document.to_s).to eq(source)
    end

    it "matches exact CommonMark code-span delimiter runs and normalizes their text" do
      # The first four samples cover CommonMark 0.31.2 examples 330, 331, 340, and 349.
      [
        ["` `` `\n", "``", "` `` `"],
        ["`  ``  `\n", " `` ", "`  ``  `"],
        ["` foo `` bar `\n", "foo `` bar", "` foo `` bar `"],
        ["`foo``bar``\n", "bar", "``bar``"],
        ["`line\nbreak`\n", "line break", "`line\nbreak`"]
      ].each do |source, expected_text, expected_source|
        document = Beid::Document.parse(source, gfm: false, front_matter: false)
        code_spans = document.root.children.flat_map(&:children).select { |node| node.type == :code_span }

        expect(code_spans.map { |node| node.attributes[:text] }).to eq([expected_text])
        expect(document.source.byteslice(code_spans.first.range)).to eq(expected_source)
      end
    end

    it "recognizes tab-indented code and preserves its semantic code text" do
      [
        ["  \tfoo\tbaz\t\tbim\n", "foo\tbaz\t\tbim\n"],
        ["\t\tbar\n", "\tbar\n"],
        ["  \tfoo\n", "foo\n"]
      ].each do |source, expected_text|
        document = described_class.parse(source, gfm: false, front_matter: false)
        code = document.root.children.fetch(0)

        expect(code.type).to eq(:code_block)
        expect(code.attributes[:text]).to eq(expected_text)
        expect(document.source.byteslice(code.range)).to eq(source)
        expect(document.to_s).to eq(source)
      end
    end

    it "recognizes thematic breaks before list markers" do
      ["- - -\n", "-     -      -      -\n", "*\t*\t*\t\n"].each do |source|
        document = described_class.parse(source, gfm: false, front_matter: false)

        expect(document.root.children.map(&:type)).to eq([:thematic_break])
        expect(document.to_s).to eq(source)
      end
    end

    it "treats escaped punctuation as text and exposes CommonMark line breaks" do
      source = "\\*not emphasized*\nfoo\\\nbar\nspace  \nbaz\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      paragraph = document.root.children.fetch(0)

      expect(paragraph.children.map(&:type)).to eq([
        :text, :softbreak, :text, :linebreak, :text, :softbreak, :text, :linebreak, :text
      ])
      expect(paragraph.children.map { |node| node.attributes[:text] }.compact).to eq([
        "*not emphasized*", "foo", "bar", "space", "baz"
      ])
      expect(document.source.byteslice(paragraph.children[3].range)).to eq("\\\n")
      expect(document.source.byteslice(paragraph.children[7].range)).to eq("  \n")
      expect(document.to_s).to eq(source)
    end

    it "recognizes inline HTML without parsing markup as Markdown text" do
      source = "<span>*emphasis*</span> and <br />\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      paragraph = document.root.children.fetch(0)

      expect(paragraph.children.map(&:type)).to eq([:html_inline, :emphasis, :html_inline, :text,
                                                    :html_inline])
      expect(paragraph.children.values_at(0, 2, 4).map { |node| node.attributes[:text] }).to eq([
        "<span>", "</span>", "<br />"
      ])
      expect(paragraph.children.all? do |node|
        paragraph.range.begin <= node.range.begin && node.range.end <= paragraph.range.end
      end).to be(true)
      expect(document.to_s).to eq(source)
    end

    it "applies CommonMark delimiter flanking and nested emphasis cases" do
      [
        ["a * foo bar*\n", []],
        ["a*\"foo\"*\n", []],
        ["** foo bar**\n", []],
        ["__ foo bar__\n", []],
        ["__\nfoo bar__\n", []],
        ["foo*bar*\n", [:emphasis]],
        ["5*6*78\n", [:emphasis]],
        ["*foo*bar\n", [:emphasis]],
        ["**foo**bar\n", [:strong]],
        ["foo *\\**\n", [:emphasis]],
        ["foo **\\***\n", [:strong]],
        ["foo _\\__\n", [:emphasis]],
        ["foo __\\___\n", [:strong]],
        ["*foo**\n", [:emphasis]],
        ["***foo**\n", [:strong]],
        ["*a `*`*\n", [:emphasis]],
        ["foo_bar_\n", []],
        ["_foo_bar_baz_\n", [:emphasis]],
        ["*(*foo*)*\n", %i[emphasis emphasis]]
      ].each do |source, expected_emphasis|
        document = described_class.parse(source, gfm: false, front_matter: false)
        emphasis_nodes = document.root.children.flat_map do |block|
          stack = block.children.dup
          found = []
          until stack.empty?
            node = stack.pop
            found << node.type if %i[emphasis strong].include?(node.type)
            stack.concat(node.children)
          end
          found
        end

        expect(emphasis_nodes.sort).to eq(expected_emphasis.sort)
        expect(document.to_s).to eq(source)
      end
    end

    it "resolves reference links, collapsed references, images, and autolinks" do
      source = "[Guide][docs], [reference][], [shortcut], ![badge][img], <https://example.test/a?q=1>, <dev+bot@example.test>\n\n[DOCS]: /guides \"Quick guide\"\n[reference]: /reference\n[shortcut]: /short\n[img]: /badge.png\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      paragraph = document.root.children.first
      links = paragraph.children.select { |node| %i[link image].include?(node.type) }

      expect(links.map { |node| [node.type, node.attributes[:destination], node.attributes[:title]] }).to eq([
        [:link, "/guides", "Quick guide"],
        [:link, "/reference", nil],
        [:link, "/short", nil],
        [:image, "/badge.png", nil],
        [:link, "https://example.test/a?q=1", nil],
        [:link, "mailto:dev+bot@example.test", nil]
      ])
      expect(links.map { |node| document.source.byteslice(node.range) }).to eq([
        "[Guide][docs]", "[reference][]", "[shortcut]", "![badge][img]",
        "<https://example.test/a?q=1>", "<dev+bot@example.test>"
      ])
      expect(links.all? do |node|
        child = node.children.first
        child.nil? || (node.range.begin <= child.range.begin && child.range.end <= node.range.end)
      end).to be(true)
      definitions = document.root.children.select { |node| node.type == :link_definition }
      expect(definitions.map { |node| node.attributes[:normalized_label] }).to eq(%w[docs reference shortcut img])
    end

    it "keeps an autolink that crosses a malformed inline-link candidate" do
      source = "[foo<https://example.com/?search=](uri)>\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      paragraph = document.root.children.first
      link = paragraph.children.find { |node| node.type == :link }

      expect(link.attributes[:autolink]).to be(true)
      expect(link.attributes[:destination]).to eq("https://example.com/?search=](uri)")
      expect(document.to_s).to eq(source)
    end

    it "keeps nested list levels as nested nodes with contained byte ranges" do
      source = "- parent\n  - child\n    - grandchild\n  - sibling\n- root sibling\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      list = document.root.children.first
      parent_item = list.children.first
      child_list = parent_item.children.find { |node| node.type == :list }
      grandchild_list = child_list.children.first.children.find { |node| node.type == :list }

      expect(list.children.length).to eq(2)
      expect(child_list.children.length).to eq(2)
      expect(grandchild_list.children.length).to eq(1)
      expect(document.source.byteslice(child_list.range)).to eq("  - child\n    - grandchild\n  - sibling\n")
      expect(document.source.byteslice(grandchild_list.range)).to eq("    - grandchild\n")
      expect(document.to_s).to eq(source)
    end

    it "parses list-item continuation paragraphs into source-nested blocks" do
      source = "- a\n  continuation\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      list = document.root.children.fetch(0)
      item = list.children.fetch(0)
      paragraph = item.children.fetch(0)
      text, softbreak, continuation = paragraph.children

      expect(list.type).to eq(:list)
      expect(item.type).to eq(:list_item)
      expect(item.children.map(&:type)).to eq([:paragraph])
      expect([text.attributes[:text], softbreak.type, continuation.attributes[:text]]).to eq(["a", :softbreak, "continuation"])
      expect(item.range.begin).to be <= paragraph.range.begin
      expect(paragraph.range.end).to be <= item.range.end
      expect(paragraph.range.begin).to be <= text.range.begin
      expect(continuation.range.end).to be <= paragraph.range.end
      expect(document.source.byteslice(item.range)).to eq(source)
      expect(document.to_s).to eq(source)
    end

    it "keeps multiple indented blocks inside one list item" do
      source = "- a\n  continuation\n\n  > quoted\n  >\n  > body\n\n  ```rb\n  puts :ok\n  ```\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      item = document.root.children.fetch(0).children.fetch(0)

      expect(item.children.map(&:type)).to eq(%i[paragraph block_quote code_block])
      expect(item.children[0].children.map(&:type)).to eq(%i[text softbreak text])
      expect(item.children[0].children.map { |node| node.attributes[:text] }.compact.join).to eq("acontinuation")
      expect(item.children[1].children.map(&:type)).to eq(%i[paragraph paragraph])
      expect(item.children[1].children.map { |node| node.children.first.attributes[:text] }).to eq(["quoted", "body"])
      expect(item.children[2].attributes[:info]).to eq("rb")
      expect(item.children.all? do |node|
        item.range.begin <= node.range.begin && node.range.end <= item.range.end
      end).to be(true)
      expect(document.source.byteslice(item.range)).to eq(source)
      expect(document.to_s).to eq(source)
    end

    it "parses empty list markers with indented continuation blocks" do
      source = "-\n  foo\n-\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      list = document.root.children.first

      expect(list.type).to eq(:list)
      expect(list.children.map { |item| item.children.map(&:type) }).to eq([[:paragraph], []])
      expect(list.children.first.children.first.children.first.attributes[:text]).to eq("foo")
      expect(document.to_s).to eq(source)
    end

    it "parses block quote headings and lazy paragraph continuations" do
      source = "> # Foo\n> bar\nbaz\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      quote = document.root.children.fetch(0)
      heading, paragraph = quote.children

      expect(quote.type).to eq(:block_quote)
      expect(heading.type).to eq(:heading)
      expect(heading.attributes[:level]).to eq(1)
      expect(heading.children.map { |node| node.attributes[:text] }.join).to eq("Foo")
      expect(paragraph.type).to eq(:paragraph)
      expect(paragraph.children.map(&:type)).to eq(%i[text softbreak text])
      expect(paragraph.children.map { |node| node.attributes[:text] }.compact.join).to eq("barbaz")
      [heading, paragraph].each do |child|
        expect(quote.range.begin).to be <= child.range.begin
        expect(child.range.end).to be <= quote.range.end
        child.children.each do |inline|
          expect(child.range.begin).to be <= inline.range.begin
          expect(inline.range.end).to be <= child.range.end
        end
      end
      expect(document.source.byteslice(quote.range)).to eq(source)
      expect(document.to_s).to eq(source)
    end

    it "keeps a lazy setext-looking line in a block quote paragraph" do
      source = "> foo\nbar\n===\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      quote = document.root.children.fetch(0)
      paragraph = quote.children.fetch(0)

      expect(document.root.children.map(&:type)).to eq([:block_quote])
      expect(quote.children.map(&:type)).to eq([:paragraph])
      expect(paragraph.children.map(&:type)).to eq(%i[text softbreak text softbreak text])
      expect(document.to_s).to eq(source)
    end

    it "uses the first reference definition and ignores definitions inside code fences" do
      source = "[item][key]\n\n[key]: /first\n[key]: /second\n\n```\n[hidden]: /code\n```\n\n[hidden]\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      links = document.root.children.flat_map { |node| node.children.select { |child| child.type == :link } }
      definitions = document.root.children.select { |node| node.type == :link_definition }

      expect(links.map { |node| node.attributes[:destination] }).to eq(["/first"])
      expect(definitions.map { |node| node.attributes[:effective] }).to eq([true, false])
      expect(document.to_s).to eq(source)
    end

    it "does not treat a link definition as interrupting a paragraph" do
      source = "Foo\n[bar]: /baz\n\n[bar]\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      paragraphs = document.root.children.select { |node| node.type == :paragraph }

      expect(document.root.children.map(&:type)).to eq(%i[paragraph paragraph])
      expect(document.root.children.flat_map(&:children).none? { |node| node.type == :link_definition }).to be(true)
      expect(paragraphs.map { |node| document.source.byteslice(node.range) }).to eq(["Foo\n[bar]: /baz\n", "[bar]\n"])
      expect(document.root.children.last.children.map(&:type)).to eq([:text])
      expect(document.to_s).to eq(source)
    end

    it "prefers valid inline links but falls back to a shortcut reference after an invalid inline form" do
      source = "[foo]() [foo](not a link)\n\n[foo]: /reference\n"
      document = described_class.parse(source, gfm: false, front_matter: false)
      links = document.root.children.first.children.select { |node| node.type == :link }

      expect(links.map { |node| [node.attributes[:destination], document.source.byteslice(node.range)] }).to eq([
        ["", "[foo]()"], ["/reference", "[foo]"]
      ])
      expect(document.to_s).to eq(source)
    end

    it "parses multiline reference destinations and titles without losing their ranges" do
      samples = [
        ["   [foo]: \n      /url  \n           'the title'  \n\n[foo]\n", "/url", "the title", "/url"],
        ["[Foo bar]:\n<my url>\n\'title\'\n\n[Foo bar]\n", "my url", "title", "my url"],
        ["[Foo\n  bar]: /url\n\n[Baz][Foo bar]\n", "/url", nil, "/url"],
        ["[foo]: /url '\ntitle\nline1\nline2\n'\n\n[foo]\n", "/url", "\ntitle\nline1\nline2\n", "/url"],
        ["[foo]:\n/url\n\n[foo]\n", "/url", nil, "/url"]
      ]

      samples.each do |source, destination, title, raw_destination|
        document = described_class.parse(source, gfm: false, front_matter: false)
        definition = document.root.children.find { |node| node.type == :link_definition }
        link = document.root.children.flat_map(&:children).find { |node| node.type == :link }

        expect([definition.attributes[:destination], definition.attributes[:title]]).to eq([destination, title])
        expect(document.source.byteslice(definition.attributes[:destination_range])).to eq(raw_destination)
        expect(link.attributes.values_at(:destination, :title)).to eq([destination, title])
        expect(document.source.byteslice(link.attributes[:definition_range])).to eq(document.source.byteslice(definition.range))
        expect(document.to_s).to eq(source)
      end
    end

    it "recognizes GFM nodes and respects parser options" do
      document = described_class.parse("- [x] done\n\n~~old~~ and [^id]\n\n[^id]: note\n\n| a | b |\n| --- | --- |\n| c | d |\n")
      item = document.root.children.first.children.first

      expect(item.attributes.values_at(:task, :checked)).to eq([true, true])
      expect(item.children.first.type).to eq(:task_checkbox)
      expect(document.root.children.find { |node| node.type == :paragraph }.children.map(&:type)).to include(:strikethrough)
      expect(document.root.children.find { |node| node.type == :paragraph }.children.map(&:type)).to include(:footnote_reference)
      expect(document.root.children.map(&:type)).to include(:footnote_definition, :table)
      table = document.root.children.find { |node| node.type == :table }
      expect(table.children[1].marker).to eq("| --- | --- |")
      expect(described_class.parse("~~text~~", gfm: false).root.children.first.children.map(&:type)).to eq([:text])
      expect(described_class.parse("---\ntitle: x\n---\n", front_matter: false).front_matter).to be_nil

      div = described_class.parse("::: columns\n## Inside\ntext\n:::\n").root.children.first
      expect(div.attributes.values_at(:kind, :name, :closed)).to eq([:div, "columns", true])
      expect(div.children.map(&:type)).to eq(%i[heading paragraph])
    end

    it "keeps bold and emphasized lines inside the surrounding paragraph" do
      paragraph = described_class.parse("one\n***two*** three\n").root.children

      expect(paragraph.map(&:type)).to eq([:paragraph])
      expect(paragraph.first.children.map(&:type)).to eq(%i[text softbreak emphasis text])
    end

    it "drops the spaces around a line break from the text" do
      paragraph = described_class.parse("one \n   two\r\n\tthree\n").root.children.first

      expect(paragraph.children.map(&:text).compact).to eq(%w[one two three])
      expect(paragraph.children.map(&:type)).to eq(%i[text softbreak text softbreak text])
    end

    it "treats a lone carriage return as a line ending" do
      document = described_class.parse("# One\rtwo\r")

      expect(document.root.children.map(&:type)).to eq(%i[heading paragraph])
      expect(document.position_at(6)).to eq([1, 0])
    end

    it "only unescapes ASCII punctuation" do
      expect(described_class.parse("\\\u3002 \\*\n").root.children.first.children.first.text).to eq("\\\u3002 *")
    end

    it "decodes character references in text, destinations, titles, and info strings" do
      source = "a&amp;b &copy;&#65;&#x1F600;&lt; \\&amp; &nope; &amp `&amp;` <b title='&amp;'>\n\n" \
        "[x](/a?b&amp;c \"&quot;t&quot;\") <https://a.test/?b&amp;c>\n\n``` a&amp;b\n&amp;\n```\n\n<p>&amp;</p>\n"
      document = described_class.parse(source)
      text, code, html_text, html = document.root.children.first.children

      expect(text.text).to eq("a&b \u00a9A\u{1F600}< &amp; &nope; &amp ")
      expect(source.byteslice(text.range)).to eq("a&amp;b &copy;&#65;&#x1F600;&lt; \\&amp; &nope; &amp ")
      expect([code.text, html_text.text, html.text]).to eq(["&amp;", " ", "<b title='&amp;'>"])
      link, autolink = document.each_node(:link).map(&:attributes)
      expect(link).to include(destination: "/a?b&c", title: '"t"')
      expect(autolink).to include(destination: "https://a.test/?b&amp;c")
      expect(document.each_node(:code_block).first.attributes).to include(info: "a&b", text: "&amp;\n")
      expect(document.each_node(:html_block).first.text).to eq("<p>&amp;</p>\n")
      expect(described_class.parse("&#0;&#xD800;&#x110000;&#12345678;").each_node(:text).first.text)
        .to eq("\u{fffd}\u{fffd}\u{fffd}&#12345678;")
    end

    it "keeps a character reference that the source encoding cannot hold" do
      text = described_class.parse("\xE9t\xE9 &copy; &lt;".dup.force_encoding(Encoding::BINARY)).each_node(:text).first.text
      expect(text).to eq("\xE9t\xE9 &copy; <".b)
    end

    it "resolves definitions nested in containers, first in the document winning" do
      source = "[a]\n\n> [a]: /quoted\n\n- [a]: /listed\n\n[a]: /last\n"
      document = described_class.parse(source)
      link = document.each_node(:link).first
      definitions = document.each_node(:link_definition).to_a

      expect(link.attributes[:destination]).to eq("/quoted")
      expect(source.byteslice(link.attributes[:destination_range])).to eq("/quoted")
      expect(definitions.map { |node| node.attributes[:effective] }).to eq([true, false, false])
    end

    it "interrupts a paragraph with a comment directive but not with an empty list item" do
      expect(described_class.parse("text\n<!-- layout: wide -->\n").root.children.map(&:type)).to eq(%i[paragraph directive])
      expect(described_class.parse("text\n+ \nmore\n").root.children.map(&:type)).to eq([:paragraph])
    end

    it "does not read past the end of a comment directive" do
      line = "<!-- a: 1 --> text <!-- b: 2 -->"

      expect(described_class.parse("#{line}\n").root.children.map(&:type)).to eq([:html_block])
      expect(Beid::Directive.parse(line)).to be_nil
    end

    it "keeps text after a fenced block in a list item out of the block" do
      document = described_class.parse("- ```\n  code\nafter\n")

      expect(document.root.children.map(&:type)).to eq(%i[list paragraph])
      expect(document.each_node(:code_block).first.text).to eq("code\n")
    end

    it "keeps tabs in code nested in list items" do
      code = described_class.parse("- item\n\n  ```make\n  all:\n  \techo\n  ```\n").each_node(:code_block).first

      expect(code.text).to eq("all:\n\techo\n")
    end

    it "ends raw HTML at the closing marker of its fenced div" do
      source = "::: left\n<div>x</div>\n:::\nafter\n"
      div, paragraph = described_class.parse(source).root.children

      expect(div.attributes[:closed]).to be(true)
      expect(div.children.map(&:text)).to eq(["<div>x</div>\n"])
      expect(paragraph.type).to eq(:paragraph)
    end

    it "ignores closing markers inside a code block in a fenced div" do
      div = described_class.parse("::: left\n```\n:::\n```\n:::\n").root.children

      expect(div.map { |node| node.children.map(&:type) }).to eq([[:code_block]])
    end

    it "splits table cells only at unescaped pipes" do
      document = described_class.parse("text\n | a \\| b | `c \\| d` |  \n|:-|-|\n| e\nf\n\n")
      table = document.root.children.last
      cells = table.children.map { |row| row.children.map { |cell| cell.children.map(&:text).join } }

      expect(document.root.children.map(&:type)).to eq(%i[paragraph table])
      expect(cells).to eq([["a | b", "c | d"], [], ["e"], ["f"]])
      expect(document.source.byteslice(table.children.first.children.first.range)).to eq("a \\| b")
    end

    it "requires as many separator cells as header cells in a table" do
      expect(described_class.parse("| a | b |\n| --- |\n").root.children.map(&:type)).to eq([:paragraph])
    end

    it "reads front matter only at the start and only when it is closed" do
      source = "---\r\ntitle: x\r\n...\r\n# A\r\n"
      document = described_class.parse(source)
      front_matter, heading = document.root.children

      expect(document.front_matter).to eq("title: x\r\n")
      expect([front_matter.type, heading.type]).to eq(%i[front_matter heading])
      expect(source.byteslice(front_matter.range)).to eq("---\r\ntitle: x\r\n...\r\n")
      expect(source.byteslice(front_matter.attributes[:content_range])).to eq("title: x\r\n")
      ["---\ntitle: x\n", "a\n\n---\nb\n---\n"].each do |other|
        expect(described_class.parse(other).front_matter).to be_nil
      end
    end

    it "reads the alignment of table columns" do
      table = described_class.parse("| a | b | c | d |\n|:--|:-:|--:|---|\n| 1 | 2 | 3 | 4 |\n").root.children.first

      expect(table.attributes[:alignments]).to eq([:left, :center, :right, nil])
      expect(table.children.last.children.map { |cell| cell.attributes[:alignment] }).to eq([:left, :center, :right, nil])
    end

    it "tells checked tasks from open ones" do
      items = described_class.parse("- [x] a\n- [X] b\n- [ ] c\n- d\n").each_node(:list_item)

      expect(items.map { |item| item.attributes.values_at(:task, :checked) })
        .to eq([[true, true], [true, true], [true, false], [false, nil]])
      expect(items.first(3).map { |item| item.children.first.attributes[:checked] }).to eq([true, true, false])
    end

    it "keeps the exclamation mark before a footnote reference as text" do
      source = "x ![^1] [^]\n"
      children = described_class.parse(source).root.children.first.children

      expect(children.map { |node| [node.type, source.byteslice(node.range)] })
        .to eq([[:text, "x !"], [:footnote_reference, "[^1]"], [:text, " [^]"]])
      expect(children[1].attributes[:identifier]).to eq("1")
    end

    it "continues a paragraph lazily after a code or HTML block, but not the block itself" do
      children = ->(source) { described_class.parse(source).root.children.map { |node| [node.type, node.children.map(&:type)] } }

      ["> ```\n> a\n> ```\n", "> <!-- a\n> b -->\n", "> <!-- a -->\n"].each do |block|
        expect(children.call("#{block}> b\nlazy\n").map(&:first)).to eq([:block_quote]), block
      end
      ["> ```\n> a\n", "> <!-- a\n", "> <!-- a\n> b\n"].each do |block|
        expect(children.call("#{block}lazy\n").map(&:first)).to eq(%i[block_quote paragraph]), block
      end
    end

    it "keeps wrapped lines of a footnote definition" do
      footnotes = described_class.parse("[^a]: one\n    two\n[^b]: three\n").root.children

      expect(footnotes.map { |node| [node.type, node.children.map(&:text)] })
        .to eq([[:footnote_definition, ["one", nil, "two"]], [:footnote_definition, ["three"]]])
    end

    it "keeps blocks indented after a blank line in their footnote definition" do
      source = "[^a]: one\n\n    two\n    three\n\n    - x\n\n        code\n\nafter\n"
      footnote, after = described_class.parse(source).root.children

      expect(footnote.children.map(&:type)).to eq(%i[text paragraph list])
      expect(source.byteslice(footnote.range)).to eq(source.delete_suffix("\nafter\n"))
      expect(source.byteslice(footnote.attributes[:content_range])).to eq("one")
      expect(footnote.children[1].children.map(&:text)).to eq(["two", nil, "three"])
      expect(after.type).to eq(:paragraph)
      expect(described_class.parse(source, gfm: false).root.children.map(&:type)).to eq(%i[link_definition code_block paragraph])
    end

    it "starts the next item of a list after an empty item" do
      list = described_class.parse("*\n\n  * a\n").root.children
      expect(list.map { |node| [node.type, node.children.length] }).to eq([[:list, 2]])
    end

    it "recognizes strikethrough with one or two matching tildes" do
      paragraph = described_class.parse("~a~ ~~b~~ ~c~~ ~~~d~~~ x\n").root.children.first

      expect(paragraph.children.select { |node| node.type == :strikethrough }.map { |node| [node.marker, node.children.first.text] })
        .to eq([%w[~ a], %w[~~ b]])
    end

    it "links bare URLs and e-mail addresses with GFM's rules" do
      links = lambda do |source, **options|
        described_class.parse(source, **options).each_node(:link).map { |node| node.attributes.values_at(:label, :destination) }
      end
      urls = ->(source) { links.call(source).map(&:first) }

      expect(links.call("See https://a.test/x_y_z*q*r, www.b.test, and c.d+e@f.test."))
        .to eq([%w[https://a.test/x_y_z*q*r https://a.test/x_y_z*q*r], %w[www.b.test http://www.b.test], %w[c.d+e@f.test mailto:c.d+e@f.test]])
      expect(urls.call("https://a.test/b; https://a.test/?a&b;; www.a.test/1;)")).to eq(%w[https://a.test/b https://a.test/?a www.a.test/1])
      expect(urls.call("(https://a.test/b_(c)) https://a.test/?q=1&copy; https://a.test/d<b>")).to eq(%w[https://a.test/b_(c) https://a.test/?q=1 https://a.test/d])
      emphasized = described_class.parse("a _b_ https://a.test")
      expect(emphasized.each_node(:emphasis).count).to eq(1)
      expect(urls.call("[https://a.test/ b")).to eq([])
      expect(urls.call("**https://a.test** _http://localhost:3000/x_ \u898bhttps://b.test\u3000c")).to eq(%w[https://a.test http://localhost:3000/x https://b.test])
      expect(urls.call("xhttps://a.test xwww.a.test http://a_b.test www. a@b a@b.c- xmpp:a@b `www.a.test`")).to eq([])
      expect(urls.call("ftp://a.test/b. www._a.b.test http://\u{1f344}.test/ /a@b.test a@b@c.test")).to eq(["ftp://a.test/b", "www._a.b.test", "http://\u{1f344}.test/", "a@b.test", "b@c.test"])
      expect(links.call("\u898bmailto:a@b.test. xmpp:a@b.test/c@d/e xmailto:a@b.test")).to eq([%w[mailto:a@b.test mailto:a@b.test], %w[xmpp:a@b.test/c@d xmpp:a@b.test/c@d], %w[a@b.test mailto:a@b.test]])
      expect(links.call("[www.a.test](/u) [1] www.b.test")).to eq([%w[www.a.test /u], %w[www.b.test http://www.b.test]])
      expect(links.call("| a |\n| - |\n| www.a.test/b\\|c |\n")).to eq([%w[www.a.test/b|c http://www.a.test/b|c]])
      expect(links.call("https://a.test a@b.test", gfm: false)).to eq([])
      expect(links.call("[to a@b.test, www.a.test] [c@d.test")).to eq([%w[a@b.test mailto:a@b.test], %w[c@d.test mailto:c@d.test]])
      labeled = described_class.parse("[to a@b.test *now*](/u)").each_node(:link).to_a
      expect(labeled.map { |link| link.attributes[:destination] }).to eq(["/u"])
      expect(labeled.first.children.map(&:type)).to eq(%i[text emphasis])

      source = "\u898b www.a.test.\n"
      link = described_class.parse(source).each_node(:link).first
      expect(source.byteslice(link.range)).to eq("www.a.test")
      expect(link.marker).to be_nil
      expect(link.children.map(&:text)).to eq(["www.a.test"])
      expect(described_class.parse("\xE9 www.a.test".b).each_node(:link).to_a).to eq([])
    end

    it "starts and ends tables where GitHub does" do
      types = ->(source) { described_class.parse(source).root.children.map(&:type) }
      expect(types.call("a\n|:-|\nb\n")).to eq(%i[table])
      expect(types.call("a\n- |\n")).to eq(%i[paragraph list])
      expect(types.call("a | b\n    --- | ---\n")).to eq(%i[paragraph])
      expect(types.call("> | a |\n|---|\n")).to eq(%i[block_quote])
      expect(described_class.parse("> | a |\n|---|\n").each_node(:table).to_a).to eq([])
      ["2. b\n", "- \n", "<b>\n"].zip(%i[ordered_list list html_block]).each do |source, type|
        expect(types.call("| a |\n|---|\n| 1 |\n#{source}")).to eq([:table, type])
      end
    end

    it "gives list items the content of their first line" do
      {
        "- a" => [false, 2...3], "1. a" => [true, 3...4], "-   \n" => [false, 2...2], "-\t\t" => [false, 2...2], "-\t\tfoo" => [false, 2...6]
      }.each do |source, expected|
        item = described_class.parse(source).each_node(:list_item).first
        expect(item.attributes.values_at(:ordered, :content_range)).to eq(expected), source.inspect
      end
      nested = described_class.parse("   > - a\n   >\t  b\n")
      expect(nested.each_node(:text).map { |text| nested.source.byteslice(text.range) }).to eq(%w[a b])
    end

    it "reads the first line after a task's checkbox as a paragraph" do
      types = ->(source) { described_class.parse(source).each_node(:list_item).first.children.map(&:type) }
      ["- [ ] 1. buy\nmore\n", "- [x] # a\n", "- [ ] > a\n", "- [ ] ---\n", "* [ ]     a\n"].each do |source|
        expect(types.call(source)).to eq(%i[task_checkbox paragraph]), source
      end
      expect(types.call("- [ ] - a\n  - b\n")).to eq(%i[task_checkbox paragraph list])
      expect(types.call("- [ ] a\n  ===\n")).to eq(%i[task_checkbox heading])
      expect(types.call("- 1. buy\n")).to eq(%i[ordered_list])
    end

    def tree(node)
      shown = node.attributes.slice(:content_range, :destination_range, :label_range, :marker_range, :comment_range,
                                    :text, :label, :identifier, :title, :start, :checked, :closed, :literal)
      head = ["#{node.type} #{node.range}", node.marker&.inspect, *shown.map { |key, value| "#{key.to_s.delete_suffix("_range")}=#{value.inspect}" }]
      head.compact.join(" ") + (node.children.empty? ? "" : " [#{node.children.map { |child| tree(child) }.join(", ")}]")
    end

    def trees(source, **options) = described_class.parse(source, **options).root.children.map { |node| tree(node) }

    it "gives blocks the ranges and contents that their markers leave" do
      {
        "---\n---\nb" => [
          'front_matter 0...8 "---" content=4...4 text=""',
          'paragraph 8...9 content=8...9 [text 8...9 text="b"]'
        ],
        "  <!-- k: v -->  \na" => [
          'directive 0...18 "<!-- k: v -->" comment=2...15',
          'paragraph 18...19 content=18...19 [text 18...19 text="a"]'
        ],
        "  # a" => ["heading 0...5 \"#\" content=4...5 marker=2...3 [text 4...5 text=\"a\"]"],
        "a\n ==" => ['heading 0...5 "==" content=0...1 marker=3...5 [text 0...1 text="a"]'],
        "> |a|\n> |-|" => ['block_quote 0...11 ">" [table 2...11 "|" [table_row 2...6 "|" [table_cell 3...4 "|" [text 3...4 text="a"]], table_separator 8...11 "|-|"]]'],
        "::: a\n:::\n\n<div>\n:::\nx" => [
          'directive 0...10 ":::" closed=true',
          "html_block 11...22 text=\"<div>\\n:::\\nx\""
        ],
        "::: a\n:::\n\n::: b\n<div>\n:::\nx" => [
          'directive 0...10 ":::" closed=true',
          "directive 11...27 \":::\" closed=true [html_block 17...23 text=\"<div>\\n\"]",
          'paragraph 27...28 content=27...28 [text 27...28 text="x"]'
        ],
        ":::a" => ['directive 0...4 ":::" closed=false'],
        "  <x-y>\n*a*" => ["html_block 0...11 text=\"  <x-y>\\n*a*\""],
        "[a]: /u\n'x' y" => [
          'link_definition 0...8 "[" destination=5...7 label="a" title=nil',
          "paragraph 8...13 content=8...13 [text 8...13 text=\"'x' y\"]"
        ],
        "[a]:\nb" => ['link_definition 0...6 "[" destination=5...6 label="a" title=nil'],
        "[a]: /b|c\n-|-" => [
          'link_definition 0...10 "[" destination=5...9 label="a" title=nil',
          'paragraph 10...13 content=10...13 [text 10...13 text="-|-"]'
        ],
        "[^1]: n" => ['footnote_definition 0...7 "[^1]:" content=6...7 identifier="1" [text 6...7 text="n"]'],
        "[^1]: n\n===" => [
          'footnote_definition 0...8 "[^1]:" content=6...7 identifier="1" [text 6...7 text="n"]',
          'paragraph 8...11 content=8...11 [text 8...11 text="==="]'
        ],
        "> a\n> b\nc" => ['block_quote 0...9 ">" [paragraph 2...9 content=2...9 [text 2...3 text="a", softbreak 3...4, text 6...7 text="b", softbreak 7...8, text 8...9 text="c"]]'],
        "> a\nb|c\n> -|-" => ['block_quote 0...13 ">" [paragraph 2...13 content=2...13 [text 2...3 text="a", softbreak 3...4, text 4...7 text="b|c", softbreak 7...8, text 10...13 text="-|-"]]'],
        "> ``` r\n> a\n> ```\n> c\nd" => ["block_quote 0...23 \">\" [code_block 2...18 \"```\" content=10...12 text=\"a\\n\" closed=true, paragraph 20...23 content=20...23 [text 20...21 text=\"c\", softbreak 21...22, text 22...23 text=\"d\"]]"],
        "> ```\n> ```" => ['block_quote 0...11 ">" [code_block 2...11 "```" content=8...8 text="" closed=true]'],
        "  ```a`b" => ['paragraph 2...8 content=2...8 [text 2...8 text="```a`b"]']
      }.each { |source, expected| expect(trees(source)).to eq(expected), source.inspect }
    end

    it "measures list items and quotes in columns, across tabs" do
      {
        "-\n" => ['list 0...2 "-" start=0 [list_item 0...2 "-" content=1...1 start=nil checked=nil]'],
        "1) a" => ['ordered_list 0...4 "1)" start=1 [list_item 0...4 "1)" content=3...4 start=1 checked=nil [paragraph 3...4 content=3...4 [text 3...4 text="a"]]]'],
        "- [x] a" => ['list 0...7 "-" start=0 [list_item 0...7 "-" content=6...7 start=nil checked=true [task_checkbox 2...6 "x" checked=true, paragraph 6...7 content=6...7 [text 6...7 text="a"]]]'],
        "-\t\tx" => ['list 0...4 "-" start=0 [list_item 0...4 "-" content=2...4 start=nil checked=nil [code_block 2...4 "    " text="  x"]]'],
        "-  \ta\n\n  b" => [
          'list 0...6 "-" start=0 [list_item 0...6 "-" content=4...5 start=nil checked=nil [paragraph 4...6 content=4...5 [text 4...5 text="a"]]]',
          'paragraph 9...10 content=9...10 [text 9...10 text="b"]'
        ],
        "- a\n\n      b\n  \t\t\n      c" => ["list 0...25 \"-\" start=0 [list_item 0...25 \"-\" content=2...3 start=nil checked=nil [paragraph 2...4 content=2...3 [text 2...3 text=\"a\"], code_block 7...25 \"    \" text=\"b\\n  \\nc\"]]"],
        "- a\n\n      c\nb" => [
          "list 0...13 \"-\" start=0 [list_item 0...13 \"-\" content=2...3 start=nil checked=nil [paragraph 2...4 content=2...3 [text 2...3 text=\"a\"], code_block 7...13 \"    \" text=\"c\\n\"]]",
          'paragraph 13...14 content=13...14 [text 13...14 text="b"]'
        ],
        "100. a\n\n\tb" => [
          'ordered_list 0...7 "100." start=100 [list_item 0...7 "100." content=5...6 start=100 checked=nil [paragraph 5...7 content=5...6 [text 5...6 text="a"]]]',
          'code_block 8...10 "    " text="b"'
        ],
        ">\t\tcode" => ['block_quote 0...7 ">" [code_block 2...7 "    " text="  code"]'],
        " >\t\tx" => ['block_quote 0...5 ">" [code_block 3...5 "    " text=" x"]'],
        "> - a\n>\n>  \t    c" => ['block_quote 0...17 ">" [list 2...17 "-" start=0 [list_item 2...17 "-" content=4...5 start=nil checked=nil [paragraph 4...6 content=4...5 [text 4...5 text="a"], code_block 12...17 "    " text="c"]]]']
      }.each { |source, expected| expect(trees(source)).to eq(expected), source.inspect }
    end

    it "gives inline nodes the ranges and texts that their delimiters leave" do
      {
        "a  \nb" => 'text 0...1 text="a", linebreak 1...4 "  ", text 4...5 text="b"',
        "*a* <http://a.b>" => 'emphasis 0...3 "*" text="a" [text 1...2 text="a"], text 3...4 text=" ", link 4...16 "<" destination=5...15 label="http://a.b" title=nil [text 5...15 text="http://a.b" literal=true]',
        "![a](/u)" => 'image 0...8 "![" destination=5...7 label=2...3 label="a" title=nil',
        "[^a [b] c]" => 'text 0...10 text="[^a [b] c]"',
        "[www.a.b _c_](/u)" => 'link 0...17 "[" destination=14...16 label=1...12 label="www.a.b _c_" title=nil [text 1...9 text="www.a.b ", emphasis 9...12 "_" text="c" [text 10...11 text="c"]]',
        "www.a.b/*, c*" => 'link 0...8 destination=0...8 label="www.a.b/" title=nil [text 0...8 text="www.a.b/" literal=true], emphasis 8...13 "*" text=", c" [text 9...12 text=", c"]',
        "[*a* x@y.zz b](/u)" => 'link 0...18 "[" destination=15...17 label=1...13 label="*a* x@y.zz b" title=nil [emphasis 1...4 "*" text="a" [text 2...3 text="a"], text 4...13 text=" x@y.zz b"]',
        "ab@c.dd" => 'link 0...7 destination=0...7 label="ab@c.dd" title=nil [text 0...7 text="ab@c.dd" literal=true]',
        "._@a.bb" => 'text 0...7 text="._@a.bb"',
        "http://a.b/c&x&;" => 'link 0...15 destination=0...15 label="http://a.b/c&x&" title=nil [text 0...15 text="http://a.b/c&x&" literal=true], text 15...16 text=";"',
        "http://a.b/c))" => 'link 0...12 destination=0...12 label="http://a.b/c" title=nil [text 0...12 text="http://a.b/c" literal=true], text 12...14 text="))"',
        "a**b*c***d" => 'text 0...1 text="a", strong 1...9 "**" text="b*c*" [text 3...4 text="b", emphasis 4...7 "*" text="c" [text 5...6 text="c"]], text 9...10 text="d"',
        "a**b*c*****d" => 'text 0...1 text="a", strong 1...8 "**" text="b*c" [text 3...6 text="b*c"], text 8...12 text="***d"',
        "x <!--a--><!--b-->" => 'text 0...2 text="x ", html_inline 2...10 text="<!--a-->", html_inline 10...18 text="<!--b-->"'
      }.each do |source, expected|
        expect(trees(source)).to eq(["paragraph 0...#{source.bytesize} content=0...#{source.bytesize} [#{expected}]"]), source.inspect
      end
      expect(trees("[^1]", gfm: false)).to eq(['paragraph 0...4 content=0...4 [text 0...4 text="[^1]"]'])
    end

    it "limits nested containers, link parentheses, and reference labels" do
      limit = Beid::Parser::MAX_NESTING
      ["> ", "- ", "::: a\n"].each do |marker|
        containers = %i[block_quote list directive]
        [limit, limit + 1].each do |count|
          expect(described_class.parse(marker * count + "a").each_node(*containers).count).to eq(limit), marker
        end
      end
      mixed = described_class.parse("::: a\n" * (limit - 1) + "> > b")
      expect(mixed.each_node(:block_quote).count).to eq(1)
      siblings = described_class.parse("::: a\n:::\n" * (limit + 1) + "> b")
      expect(siblings.root.children.last.type).to eq(:block_quote)
      after = described_class.parse("::: a\n:::\n" + "> " * (limit + 1) + "b")
      expect(after.each_node(:block_quote).count).to eq(limit)

      links = [32, 33].map { |depth| described_class.parse("[a](#{"(" * depth}#{")" * depth})").each_node(:link).count }
      expect(links).to eq([1, 0])
      label = "b" * 999
      expect(described_class.parse("#{"a" * 1_000} [#{label}]\n\n[#{label}]: /u").each_node(:link).count).to eq(1)
    end

    it "refuses sources and nodes of other types" do
      expect { described_class.parse(nil) }.to raise_error(TypeError, /String/)
      expect { described_class.parse("a").range_of("a") }.to raise_error(TypeError, /Node/)
      expect(described_class.parse("a").include_node?("a")).to be(false)
    end

    it "keeps node attributes frozen" do
      table, directive = described_class.parse("|a|\n|:-|\n\n<!-- k: v -->").root.children
      expect([table.attributes[:alignments], directive.attributes[:values], directive.attributes[:values].values.first]).to all(be_frozen)
    end

    it "parses hostile nesting and delimiter runs in linear time" do
      size = 2_000
      ["*a " * size, "a **b" * size, "[" * size + "a" + "]" * size, "![[]()" * size, "[a](" * size,
       "a *b* `c` [d](e) **f** <g@h.i> x\n" * size,
       "http://a.b www.c.d e@f.g " * size, "www.x_" * size, "a@" * size, "http://a.b/" + "&a;)" * size, "> " * size + "a", "- " * size + "a", "::: a\n" * size,
       "[a]: /u \"x\n" * size, (0...size).map { |i| "[a#{i}]: /u\n[a#{i}]\n\n" }.join].each do |source|
        started = Process.times.utime
        document = described_class.parse(source)

        expect(document.to_s).to eq(source)
        expect(Process.times.utime - started).to be < 10
      end
    end

    it "keeps node ranges nested and ordered for generated Markdown" do
      random = Random.new(42)
      fragments = ["- ", "1. ", "> ", " ", "    ", "\t", "\n", "\r\n", "\n\n", "a", "\u00e9", "# ", "```", "~~~", "---", "===",
                   ":::", "::: x", "|", "|-|\n", "[^a]: ", "[r]: /u", "[r]", "<div>", "<!-- c", "-->", "*", "**", "_", "`", "](/u)", "\\", "~",
                   "https://a.b", "www.", "a@b.c", "(", ")", "&amp;", "    x"]
      3_000.times do
        source = Array.new(random.rand(1..12)) { fragments.sample(random: random) }.join
        document = described_class.parse(source)
        expect(document.to_s).to eq(source)
        document.each_node do |node|
          node.children.each_cons(2) { |left, right| expect(left.range.end).to be <= right.range.begin, source.inspect }
          node.children.each do |child|
            expect(child.range.begin).to be_between(node.range.begin, child.range.end), source.inspect
            expect(child.range.end).to be <= node.range.end, source.inspect
          end
          expect(source.byteslice(node.range)).to be_valid_encoding
        end
      end
    end

    it "provides codepoint and UTF-16 positions and rejects split characters" do
      document = described_class.parse("a😀b\r\n次")
      expect(document.position_at("a😀".bytesize)).to eq([0, 2])
      expect(document.utf16_position_at("a😀".bytesize)).to eq([0, 3])
      expect(document.position_at("a😀b\r\n次".bytesize)).to eq([1, 1])
      expect { document.utf16_position_at(2) }.to raise_error(RangeError)
    end

    it "converts codepoint and UTF-16 positions back to byte offsets" do
      document = described_class.parse("a\u{1F600}b\r\n\u6b21\n")
      offsets = [0, 1, 5, 6, 8, 11, 12]

      expect(offsets.map { |offset| document.offset_at(*document.position_at(offset)) }).to eq(offsets)
      expect(offsets.map { |offset| document.utf16_offset_at(*document.utf16_position_at(offset)) }).to eq(offsets)
      expect { document.offset_at(0, 4) }.to raise_error(RangeError)
      expect { document.offset_at(3, 0) }.to raise_error(RangeError)
      expect { document.offset_at(-1, 0) }.to raise_error(RangeError)
      expect { document.offset_at(0, -1) }.to raise_error(RangeError)
      expect { document.utf16_offset_at(0, 5) }.to raise_error(RangeError, /outside the line/)
      expect { document.utf16_offset_at(0, 2) }.to raise_error(RangeError, /surrogate/)
    end

    it "walks nodes in source order, optionally by type" do
      document = described_class.parse("# a *b*\n\n- [c](d)\n")

      expect(document.each_node.map(&:type))
        .to eq(%i[document heading text emphasis text list list_item paragraph link text])
      expect(document.each_node(:link, :emphasis).map(&:type)).to eq(%i[emphasis link])
      expect(document.each_node(:image) { raise "none expected" }).to equal(document)
    end

    it "returns nodes from outermost to innermost at a source byte" do
      document = described_class.parse("# **bold**\n")
      offset = document.source.index("bold")
      expect(document.nodes_at(offset).map(&:type)).to eq(%i[document heading strong text])
      expect(document.node_at(offset).type).to eq(:text)
      expect(document.node_at(document.source.bytesize)).to be_nil
      expect { document.nodes_at(document.source.bytesize + 1) }.to raise_error(RangeError)
      expect { document.nodes_at(-1) }.to raise_error(RangeError)
      expect(described_class.parse("").nodes_at(0).map(&:type)).to eq([:document])
    end

    it "keeps the source immutable and safely retains invalid UTF-8 bytes" do
      source = String.new("# title\n")
      document = described_class.parse(source)
      source.replace("changed")
      expect(document.to_s).to eq("# title\n")

      invalid = String.new("bad\xFF").force_encoding(Encoding::UTF_8)
      fallback = described_class.parse(invalid)
      expect(fallback.to_s.b).to eq(invalid.b)
      expect(tree(fallback.root)).to eq('document 0...4 [text 0...4 text="bad\\xFF"]')
      expect(described_class.parse("\xFF\u3042").node_at(2).type).to eq(:text)
      expect(fallback.valid?).to be(false)
      expect { fallback.position_at(0) }.to raise_error(EncodingError)
      expect { fallback.offset_at(0, 0) }.to raise_error(EncodingError)
    end
  end

  describe Beid::Directive do
    it "parses and renders a single safe HTML-comment directive" do
      source = "<!-- layout: two-column -->"
      expect(described_class.parse(source)).to eq("layout" => "two-column")
      expect(described_class.render("layout" => "two-column")).to eq(source)
      expect(described_class.parse("<!-- ordinary comment -->")).to be_nil
      expect(described_class.render(layout: :wide)).to eq("<!-- layout: wide -->")
      ["wide --> unsafe", "wide\nunsafe"].each do |value|
        expect { described_class.render("layout" => value) }.to raise_error(ArgumentError, /value/)
      end
      expect { described_class.render("1layout" => "x") }.to raise_error(ArgumentError, /key/)
      expect { described_class.render("a" => "x", "b" => "y") }.to raise_error(ArgumentError, /one key-value pair/)
      expect { described_class.render("layout") }.to raise_error(TypeError)
    end
  end

  describe Beid::Editing do
    describe ".batch" do
      it "applies edits of the original nodes in any order" do
        document = Beid::Document.parse("# [A](/a)\r\n\r\n- [ ] é [b](/b)\r\n\r\n<!-- layout: x -->\r\n\r\nold\r\n")
        paragraph = document.root.children.last
        updated = described_class.batch(document) do |edits|
          edits.replace(paragraph, "new").insert_after(paragraph, "one").insert_after(paragraph, "two").insert_before(paragraph, "zero")
          document.each_node(:link) { |link| edits.set_attribute(link, :destination, "/x#{link.attributes[:destination]}") }
          edits.set_attribute(document.each_node(:list_item).first, :checked, true)
          edits.set_attribute(document.root.children.first, :level, 2)
          edits.set_directive(document.each_node(:directive).first, :layout, "y")
        end
        expect(updated.to_s).to eq("## [A](/x/a)\r\n\r\n- [x] é [b](/x/b)\r\n\r\n<!-- layout: y -->\r\n\r\nzero\r\n\r\nnew\r\n\r\none\r\n\r\ntwo")
        expect(document.each_node(:link).first.attributes[:destination]).to eq("/a")
      end

      it "gives the result of a single edit" do
        document = Beid::Document.parse("> - a *b*\n>\n> text `c`\n", gfm: false)
        document.each_node do |node|
          [[:remove], [:insert_after, "x"], [:insert_before, "x"], [:replace, "x"], [:replace_text, "x"]].each do |name, *arguments|
            single = described_class.public_send(name, document, node, *arguments)
          rescue ArgumentError
            expect { described_class.batch(document) { |edits| edits.public_send(name, node, *arguments) } }.to raise_error(ArgumentError)
          else
            batched = described_class.batch(document) { |edits| edits.public_send(name, node, *arguments) }
            expect([batched.to_s, batched.options]).to eq([single.to_s, single.options])
          end
        end
      end

      it "parses once" do
        document = Beid::Document.parse("[a](/a)\n" * 50)
        expect(Beid::Document).to receive(:parse).once.and_call_original
        described_class.batch(document) { |edits| document.each_node(:link) { |link| edits.set_attribute(link, :destination, "/b") } }
      end

      it "rejects overlapping edits and foreign nodes, and returns the document when there is nothing to do" do
        document = Beid::Document.parse("See [a](/a).\n")
        paragraph, link = document.root.children.first, document.each_node(:link).first
        [[paragraph, link], [link, paragraph], [link, link]].each do |nodes|
          expect { described_class.batch(document) { |edits| nodes.each { |node| edits.replace(node, "x") } } }
            .to raise_error(ArgumentError, /overlap/)
        end
        foreign = Beid::Document.parse("x\n").root.children.first
        expect { described_class.batch(document) { |edits| edits.remove(foreign) } }.to raise_error(ArgumentError, /belong/)
        expect(described_class.batch(document) { nil }).to equal(document)
      end
    end

    let(:source) { "# Title\n\nA **bold** paragraph.\n\n- first\n- second\n\n[link](https://old.test)\n\n<!-- layout: one -->\n" }
    let(:document) { Beid::Document.parse(source) }

    it "replaces a node without reserializing neighboring Markdown" do
      paragraph = document.root.children.find { |node| node.type == :paragraph }
      edited = described_class.replace(document, paragraph, "A _changed_ paragraph.")

      expect(edited.to_s).to eq(source.sub("A **bold** paragraph.", "A _changed_ paragraph."))
      expect(document.to_s).to eq(source)
    end

    it "ends a replacement as the replaced node ended" do
      block = Beid::Document.parse("a\n\nb\n")
      inline = Beid::Document.parse("[a](/u) b\n")
      expect(described_class.replace(block, block.root.children.first, "").to_s).to eq("\nb\n")
      expect(described_class.replace(inline, inline.each_node(:link).first, "x").to_s).to eq("x b\n")
      expect { described_class.replace(block, block.root.children.first, "\xFF") }.to raise_error(Beid::Error, /invalid Markdown/)
    end

    it "replaces text while keeping the heading marker and line endings" do
      heading = document.root.children.first
      edited = described_class.replace_text(document, heading, "New title")
      expect(edited.to_s).to start_with("# New title\n\n")
    end

    it "inserts into lists using the existing marker" do
      list = document.root.children.find { |node| node.type == :list }
      edited = described_class.insert_after(document, list.children.first, "* inserted")

      expect(edited.to_s).to include("- first\n- inserted\n- second")

      no_final_newline = Beid::Document.parse("- last")
      inserted = described_class.insert_after(no_final_newline, no_final_newline.root.children.first.children.first, "+ next")
      expect(inserted.to_s).to eq("- last\n- next")
    end

    it "removes a block with the quote markers and indentation before it" do
      {
        "> a\n>\n> b\n>\n> c\n" => "> a\n>\n>\n> c\n",
        "> a\n> # b\n> c\n" => "> a\n> c\n",
        "- a\r\n\r\n  b\r\n\r\n  c\r\n" => "- a\r\n\r\n\r\n  c\r\n",
        "> - a\n> - b\n> - c\n" => "> - a\n> - \n> - c\n",
        "- b\n\n  c\n" => "- \n  c\n",
        "> - b\n>\n>   c\n" => "> - \n>   c\n",
        "- b" => "- ",
      }.each do |markdown, expected|
        parsed = Beid::Document.parse(markdown)
        block = parsed.each_node(:paragraph, :heading).find { |node| parsed.source.byteslice(node.range).match?(/\A(?:# )?b/) }
        expect(described_class.remove(parsed, block).to_s).to eq(expected)
      end
    end

    it "inserts before a node, removes a node, and moves a node" do
      heading, paragraph = document.root.children.first(2)
      inserted = described_class.insert_before(document, paragraph, "## New")
      expect(inserted.to_s).to include("# Title\n\n## New\n\nA **bold** paragraph.")

      removed = described_class.remove(document, heading)
      expect(removed.to_s).to eq(source.sub("# Title\n", ""))

      moved = described_class.move(document, heading, after: paragraph)
      expect(moved.to_s).to include("A **bold** paragraph.\n# Title\n")
    end

    def moved(source, type, index, **target)
      parsed = Beid::Document.parse(source)
      blocks = parsed.each_node(type).to_a
      described_class.move(parsed, blocks[index], **target.transform_values { |position| blocks[position] }).to_s
    end

    it "keeps moved blocks apart from the blocks they meet" do
      expect(moved("a\n\nb\n\nc", :paragraph, 0, after: 2)).to eq("\nb\n\nc\n\na\n")
      expect(moved("a\r\n\r\nb", :paragraph, 1, before: 0)).to eq("b\r\n\r\na\r\n\r\n")
      expect(moved("- a\n- b", :list_item, 1, before: 0)).to eq("- b\n- a\n")
      expect(moved("| a |\n| - |\n| 1 |\n| 2 |", :table_row, 2, before: 1)).to eq("| a |\n| - |\n| 2 |\n| 1 |\n")

      parsed = Beid::Document.parse("a\n# h\nb\n")
      first, heading, = parsed.root.children
      expect(described_class.move(parsed, heading, before: first).to_s).to eq("# h\n\na\n\nb\n")
    end

    it "moves a block within its quote or list item" do
      expect(moved("> a\n>\n> b\n>\n> c\n", :paragraph, 2, before: 0)).to eq("> c\n>\n> a\n>\n> b\n>\n")
      expect(moved("- a\n\n  b\n\n  c\n", :paragraph, 0, after: 1)).to eq("- b\n\n  a\n\n  c\n")
      expect(moved("- a\n\n  b\n", :paragraph, 1, before: 0)).to eq("- b\n\n  a\n\n")
      expect(moved("- a\n  - b\n  - c\n", :list_item, 2, before: 1)).to eq("- a\n  - c\n  - b\n")
      expect(moved("- a\n\nb\n", :paragraph, 0, after: 1)).to eq("- \n\nb\n\na\n")
      parsed = Beid::Document.parse("- a\n# b\n")
      item, heading = parsed.each_node(:paragraph, :heading).to_a
      expect(described_class.move(parsed, heading, after: item).to_s).to eq("- a\n\n  # b\n")
      expect(moved("[^f]: a\n\n    b\n\n    c", :paragraph, 1, before: 0)).to eq("[^f]: a\n\n    c\n\n    b\n\n")
    end

    it "moves inline nodes" do
      parsed = Beid::Document.parse("*a* **b** c\n")
      emphasis, _, strong = parsed.root.children.first.children

      expect(described_class.move(parsed, emphasis, after: strong).to_s).to eq(" **b***a* c\n")
      expect(described_class.move(parsed, strong, before: emphasis).to_s).to eq("**b***a*  c\n")

      parsed = Beid::Document.parse("*a*`b`")
      emphasis, code = parsed.root.children.first.children
      expect(described_class.move(parsed, emphasis, after: code).to_s).to eq("`b`*a*")
      expect(described_class.move(parsed, emphasis, before: code).to_s).to eq("*a*`b`")

      parsed = Beid::Document.parse("a\n*b*- c\n\n    d\n")
      emphasis, last = parsed.root.children.first.children.values_at(2, 3)
      expect(described_class.move(parsed, emphasis, after: last).to_s).to eq("a\n- c*b*\n\n    d\n")

      parsed = Beid::Document.parse("a *b* c\n\nd\n")
      first, last = parsed.root.children
      emphasis = first.children[1]
      expect(described_class.move(parsed, emphasis, after: last).to_s).to eq("a  c\n\nd\n*b*")
      expect(described_class.move(parsed, last, before: emphasis).to_s).to eq("a d\n*b* c\n\n")
    end

    it "rejects a move without one target outside the node" do
      parsed = Beid::Document.parse("> a\n>\n> b\n\nc\n")
      quote, last = parsed.root.children

      expect { described_class.move(parsed, quote) }.to raise_error(ArgumentError, /exactly one/)
      expect { described_class.move(parsed, quote, before: last, after: last) }.to raise_error(ArgumentError, /exactly one/)
      expect { described_class.move(parsed, quote, after: quote) }.to raise_error(ArgumentError, /itself/)
      expect { described_class.move(parsed, quote, after: quote.children.first) }.to raise_error(ArgumentError, /overlap/)
    end

    it "leaves a block that is already in place" do
      expect(moved("a\n\nb", :paragraph, 1, after: 0)).to eq("a\n\nb")
      expect(moved("a\n\nb", :paragraph, 0, before: 1)).to eq("a\n\nb")
    end

    it "sets heading, link, and directive attributes by replacing only their ranges" do
      heading = document.root.children.first
      link = document.root.children.flat_map(&:children).find { |node| node.type == :link }
      directive = document.root.children.find { |node| node.type == :directive }

      expect(described_class.set_attribute(document, heading, :level, 2).to_s).to start_with("## Title\n")
      expect(described_class.set_attribute(document, link, :destination, "https://new.test").to_s).to include("[link](https://new.test)")
      expect(described_class.set_directive(document, directive, :layout, "wide").to_s).to include("<!-- layout: wide -->")
    end

    it "keeps the underline of a setext heading and accepts the levels of an ATX heading" do
      parsed = Beid::Document.parse("# a\n\nb\n=\n")
      atx, setext = parsed.root.children

      expect([1, 6].map { |level| described_class.set_attribute(parsed, atx, :level, level).to_s.lines.first }).to eq(["# a\n", "###### a\n"])
      expect([1, 2].map { |level| described_class.set_attribute(parsed, setext, :level, level).to_s.lines.last }).to eq(["===\n", "---\n"])
      expect { described_class.set_attribute(parsed, atx, :level, 0) }.to raise_error(ArgumentError)
    end

    def replaced(source, type, text)
      parsed = Beid::Document.parse(source)
      described_class.replace_text(parsed, parsed.each_node(type).first, text)
    end

    it "keeps replacement text literal at the start of a block" do
      ["# a", "- a", "1. a", "---", "::: a", "    a", "a\n===", "a\n- b", "a|b\n-|-", "~~a~~", "&amp;"].each do |text|
        edited = replaced("text\n\nmore\n", :paragraph, text)

        expect(edited.root.children.map(&:type)).to eq(%i[paragraph paragraph]), edited.to_s.inspect
      end
      expect(replaced("# a\n", :heading, "C #").to_s).to eq("# C \\#\n")
      expect(replaced("# a\n", :heading, "1. Intro").to_s).to eq("# 1. Intro\n")
      expect(replaced("&copy; a\n", :text, "&copy; &#65;").each_node(:text).first.text).to eq("&copy; &#65;")
      expect(replaced("a\nb\n", :text, "- x").to_s).to eq("\\- x\nb\n")
      parsed = Beid::Document.parse("*a* b\nc")
      middle, following = parsed.root.children.first.children.values_at(1, 3)
      expect(described_class.replace_text(parsed, middle, "- x").to_s).to eq("*a*- x\nc")
      expect(described_class.replace_text(parsed, following, "- x").to_s).to eq("*a* b\n\\- x")
    end

    it "keeps a URL in replacement text from taking in escapes or the Markdown after it" do
      expect(replaced("a\n", :paragraph, "See https://a.test/b.").to_s).to eq("See https://a.test/b.\n")
      expect(replaced("a\n", :paragraph, "www.a.test/b_c d_e@f.test").to_s).to eq("www\\.a.test/b\\_c d\\_e\\@f.test\n")
      edited = replaced("a**b**\n", :text, "https://a.test")
      expect(edited.to_s).to eq("https\\://a.test**b**\n")
      expect(edited.each_node(:text).map(&:text)).to eq(%w[https://a.test b])
      expect(replaced("a\n", :paragraph, "http://b.c").to_s).to eq("http://b.c\n")
      expect(replaced("a\n", :paragraph, "_www.b.c").to_s).to eq("\\_www\\.b.c\n")
      expect(replaced("*a*(http://b.c)\n", :text, "d").to_s).to eq("*d*(http://b.c)\n")
      expect(replaced("a (http://b.c)\n", :text, "d (").to_s).to eq("d (http://b.c)\n")
      expect(replaced("<http://a.b> c\n", :text, "http://d_e").to_s).to eq("<http://d_e> c\n")
    end

    it "changes the destination of a bare link" do
      parsed = Beid::Document.parse("See www.a.test.\n")
      link = parsed.each_node(:link).first
      expect(described_class.set_attribute(parsed, link, :destination, "https://b.test/c").to_s).to eq("See https://b.test/c.\n")
      expect(described_class.set_attribute(parsed, link, :destination, "irc://b.test").to_s).to eq("See <irc://b.test>.\n")
    end

    it "keeps replacement text within its table cell, code span, and reference" do
      table = "| `a` | b |\n| - | - |\n"
      expect(replaced(table, :code_span, "x|y").each_node(:code_span).first.text).to eq("x|y")
      expect(replaced(table, :code_span, "x|y").to_s).to eq("| `x\\|y` | b |\n| - | - |\n")
      expect(replaced("| *a* | b |\n| - | - |\n", :emphasis, "x|y").to_s).to eq("| *x\\|y* | b |\n| - | - |\n")
      expect(replaced("`a`\n", :code_span, "x|y").to_s).to eq("`x|y`\n")
      expect(replaced("**a** b\n", :strong, "x").to_s).to eq("**x** b\n")
      expect(replaced("`a`\n", :code_span, "`x").each_node(:code_span).first.text).to eq("`x")
      expect(replaced("[a]\n\n[a]: /u\n", :link, "new").to_s).to eq("[new][a]\n\n[a]: /u\n")
    end

    it "writes destinations that parse back to the requested value" do
      ["my file.png", "a(b)c", "a\\b", "a\\", "", "\u00e9 (1).png", "?a&lt;=b&c"].each do |value|
        ["![a](b)\n", "[a](<b> 'c')\n", "[a]: b\n"].each do |source|
          parsed = Beid::Document.parse(source)
          node = parsed.each_node(:image, :link, :link_definition).first
          edited = described_class.set_attribute(parsed, node, :destination, value)

          expect(edited.each_node(node.type).first.attributes[:destination]).to eq(value), edited.to_s
        end
      end
    end

    it "checks and unchecks task list items" do
      parsed = Beid::Document.parse("- [ ] a\n- [X] b\n- c\n")
      first, second, third = parsed.each_node(:list_item).to_a

      expect(described_class.set_attribute(parsed, first, :checked, true).to_s).to eq("- [x] a\n- [X] b\n- c\n")
      expect(described_class.set_attribute(parsed, second, :checked, false).to_s).to eq("- [ ] a\n- [ ] b\n- c\n")
      expect { described_class.set_attribute(parsed, third, :checked, true) }.to raise_error(ArgumentError)
      expect { described_class.set_attribute(parsed, first, :checked, "yes") }.to raise_error(TypeError)
    end

    it "inserts into nested containers with their prefix" do
      parsed = Beid::Document.parse("- a\n  - b\n\n> c\n")
      nested = parsed.each_node(:list_item).to_a.last
      quoted = parsed.each_node(:block_quote).first.children.first

      expect(described_class.insert_after(parsed, nested, "* x\n  y").to_s).to eq("- a\n  - b\n  - x\n    y\n\n> c\n")
      expect(described_class.insert_before(parsed, nested, "* x").to_s).to eq("- a\n  - x\n  - b\n\n> c\n")
      expect(described_class.insert_after(parsed, quoted, "d\n\ne").to_s).to eq("- a\n  - b\n\n> c\n>\n> d\n>\n> e")
      expect(described_class.insert_before(parsed, quoted, "d").to_s).to eq("- a\n  - b\n\n> d\n>\n> c\n")
    end

    it "keeps an insertion beside a nested list inside its list item" do
      parsed = Beid::Document.parse("- a\n  - b\n")
      list = parsed.each_node(:list).to_a.last

      expect(described_class.insert_after(parsed, list, "c").to_s).to eq("- a\n  - b\n\n  c")
    end

    it "separates an insertion from a final line without a line ending" do
      parsed = Beid::Document.parse("last")

      expect(described_class.insert_after(parsed, parsed.root.children.first, "new").to_s).to eq("last\n\nnew")
      parsed = Beid::Document.parse("  indented\n")
      expect(described_class.insert_after(parsed, parsed.root.children.first, "new").to_s).to eq("  indented\n\nnew")
    end

    it "rejects foreign nodes, unsupported attributes, and invalid heading levels" do
      paragraph = document.root.children.find { |node| node.type == :paragraph }
      foreign = Beid::Document.parse("paragraph").root.children.first

      [[:remove], [:replace, "x"], [:replace_text, "x"], [:insert_before, "x"], [:insert_after, "x"], [:edit, "x"],
       [:edit_range, 0...1, "x"], [:set_attribute, :level, 1], [:set_directive, :a, "x"]].each do |name, *arguments|
        expect { described_class.public_send(name, document, foreign, *arguments) }.to raise_error(ArgumentError, /belong/), name.to_s
      end
      expect { described_class.move(document, foreign, after: paragraph) }.to raise_error(ArgumentError, /belong/)
      expect { described_class.move(document, paragraph, after: foreign) }.to raise_error(ArgumentError, /belong/)
      expect { document.range_of("x") }.to raise_error(TypeError)
      expect { described_class.set_attribute(document, document.root.children.first, :level, 7) }.to raise_error(ArgumentError)
      expect { described_class.set_attribute(document, paragraph, :unknown, "x") }.to raise_error(ArgumentError)
      expect { described_class.set_directive(document, paragraph, :layout, "x") }.to raise_error(ArgumentError)
      parsed = Beid::Document.parse("::: a\n:::\n\n<https://a.test>\n")
      expect { described_class.set_directive(parsed, parsed.root.children.first, :layout, "x") }.to raise_error(ArgumentError, /HTML directive/)
      expect { described_class.set_attribute(parsed, parsed.each_node(:link).first, :destination, "a b") }.to raise_error(ArgumentError, /spaces/)
      expect { described_class.edit_range(document, paragraph, 0...paragraph.range.end, "x") }.to raise_error(ArgumentError)
      link = document.each_node(:link).first
      expect { described_class.set_attribute(document, link, :destination, "a\nb") }.to raise_error(ArgumentError)
      %i[replace replace_text insert_before insert_after edit].each do |name|
        expect { described_class.public_send(name, document, paragraph, nil) }.to raise_error(TypeError), name.to_s
      end
    end
  end
end
