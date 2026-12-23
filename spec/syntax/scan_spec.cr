require "../spec_helper"

include ClearLS

describe Syntax::Scan do
  it "skips strings, char literals, comments, percent literals, and regexes" do
    s = %q("a\"b#{"c"}d")
    Syntax::Scan.skip_double_quoted(s.to_slice, 0).should eq s.bytesize
    Syntax::Scan.skip_double_quoted(%("unterminated).to_slice, 0).should be_nil
    Syntax::Scan.skip_char_literal(%q('\'').to_slice, 0).should eq 4
    Syntax::Scan.skip_char_literal(%q('').to_slice, 0).should be_nil
    Syntax::Scan.skip_line_comment("# hello\nworld".to_slice, 0).should eq 8
    Syntax::Scan.skip_percent_literal(%q|%q(a (b) \) c)x|.to_slice, 0).should eq 14
    pct = %q(%Q[a #{"[b]"} c])
    Syntax::Scan.skip_percent_literal(pct.to_slice, 0).should eq pct.bytesize
    Syntax::Scan.skip_percent_literal("a%(b)".to_slice, 1).should be_nil
    Syntax::Scan.skip_regex_literal(%q(/a[b/c]#{"/"}d/i).to_slice, 0).should eq 15
  end

  it "matches delimiters while skipping comments and percent literals" do
    s = %q|(1, # )
 %q(a(x)b), "c)")|
    Syntax::Scan.matching_delimiter(s, 0, '('.ord.to_u8, ')'.ord.to_u8).should eq(s.bytesize - 1)
  end

  it "finds standalone keywords outside literals, comments, symbols, and calls" do
    Syntax::Scan.contains_keyword?("yield 1", "yield").should be_true
    Syntax::Scan.contains_keyword?("with x yield", "yield").should be_true
    Syntax::Scan.contains_keyword?("# does not yield", "yield").should be_false
    Syntax::Scan.contains_keyword?(%("yield"), "yield").should be_false
    Syntax::Scan.contains_keyword?(%q(%q(yield)), "yield").should be_false
    Syntax::Scan.contains_keyword?("x = :yield", "yield").should be_false
    Syntax::Scan.contains_keyword?("obj.yield", "yield").should be_false
    Syntax::Scan.contains_keyword?("foo(yield: 1)", "yield").should be_false
    Syntax::Scan.contains_keyword?("return 1", "return").should be_true
    Syntax::Scan.contains_keyword?("# no return\n\"return\"", "return").should be_false
  end

  it "finds macro tag closes across nested braces, literals, and comments" do
    s = %({% if x == "%}" %}body)
    Syntax::Scan.find_macro_tag_close(s.to_slice, 2, expr: false).should eq({16, 18})

    e = %({{ {"a" => "}}"} }}tail)
    Syntax::Scan.find_macro_tag_close(e.to_slice, 2, expr: true).should eq({17, 19})

    c = "{% # %}\n x %}"
    Syntax::Scan.find_macro_tag_close(c.to_slice, 2, expr: false).should eq({11, 13})
  end

  it "truncates large collections safely across escapes, brackets in strings, and comments" do
    items = (0...200).map { |i| %("item_#{i}") }
    big_arr = "[\n  \"a\\\"b, [not_bracket]\",\n  # [comment_bracket\n  '(',\n  " + items.join(",\n  ") + "\n]"
    prefix = Syntax::Scan.truncate_collection_prefix(big_arr)
    prefix.should_not be_nil
    prefix = prefix.not_nil!
    prefix.starts_with?("[").should be_true
    prefix.ends_with?("]").should be_true
    Syntax::Parser.new.parse("x = #{prefix}").has_error?.should be_false

    big_hash = "Hash(String, Int32){" + (0...200).map { |i| %("k[#{i}]" => #{i}) }.join(", ") + "}"
    hprefix = Syntax::Scan.truncate_collection_prefix(big_hash)
    hprefix.should_not be_nil
    hprefix.not_nil!.ends_with?("}").should be_true
    Syntax::Parser.new.parse("x = #{hprefix.not_nil!}").has_error?.should be_false

    big_words = "%w(" + (0...400).map { |i| "word_#{i}" }.join(" ") + ")"
    wprefix = Syntax::Scan.truncate_collection_prefix(big_words)
    wprefix.should_not be_nil
    wprefix.not_nil!.ends_with?(")").should be_true
    Syntax::Parser.new.parse("x = #{wprefix.not_nil!}").has_error?.should be_false
  end

  it "computes line_start offsets for both Strings and Bytes" do
    s = "first\n  second\nthird"
    Syntax::Scan.line_start(s, 0_u32).should eq 0_u32
    Syntax::Scan.line_start(s, 3_u32).should eq 0_u32
    Syntax::Scan.line_start(s, 6_u32).should eq 6_u32
    Syntax::Scan.line_start(s, 10_u32).should eq 6_u32
    Syntax::Scan.line_start(s.to_slice, 18_u32).should eq 15_u32
  end
end
