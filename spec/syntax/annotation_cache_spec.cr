require "../spec_helper"

describe "Syntax::AnnotationCache" do
  it "parses annotation texts once and serves repeated queries from cache" do
    ClearLS::Syntax::AnnotationCache.clear
    before = ClearLS::Syntax::AnnotationCache.parse_count

    first = ClearLS::Syntax::AnnotationCache.get("JSON::Field(key: \"id\")").not_nil!
    first.node.kind.should eq ClearLS::Syntax::Kind::AnnotationNode
    first.const_name.should eq "JSON::Field"
    ClearLS::Syntax::AnnotationCache.parse_count.should eq before + 1

    second = ClearLS::Syntax::AnnotationCache.get("JSON::Field(key: \"id\")").not_nil!
    second.node.text.should eq "@[JSON::Field(key: \"id\")]"
    second.const_name.should eq "JSON::Field"
    ClearLS::Syntax::AnnotationCache.parse_count.should eq before + 1
  end

  it "caches nil for non-annotation text without leaking transient trees" do
    ClearLS::Syntax::AnnotationCache.clear
    trees_before = ClearLS::Syntax::Tree.live_count
    parses_before = ClearLS::Syntax::AnnotationCache.parse_count

    ClearLS::Syntax::AnnotationCache.get("]").should be_nil
    ClearLS::Syntax::Tree.live_count.should eq trees_before
    ClearLS::Syntax::AnnotationCache.parse_count.should eq parses_before + 1

    ClearLS::Syntax::AnnotationCache.get("]").should be_nil
    ClearLS::Syntax::AnnotationCache.parse_count.should eq parses_before + 1
  end
end
