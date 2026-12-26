require "../spec_helper"

describe "Syntax::AnnotationCache" do
  it "parses annotation texts once and serves repeated queries from cache" do
    Opal::Syntax::AnnotationCache.clear
    before = Opal::Syntax::AnnotationCache.parse_count

    first = Opal::Syntax::AnnotationCache.get("JSON::Field(key: \"id\")").not_nil!
    first.node.kind.should eq Opal::Syntax::Kind::AnnotationNode
    first.const_name.should eq "JSON::Field"
    Opal::Syntax::AnnotationCache.parse_count.should eq before + 1

    second = Opal::Syntax::AnnotationCache.get("JSON::Field(key: \"id\")").not_nil!
    second.node.text.should eq "@[JSON::Field(key: \"id\")]"
    second.const_name.should eq "JSON::Field"
    Opal::Syntax::AnnotationCache.parse_count.should eq before + 1
  end

  it "caches nil for non-annotation text without leaking transient trees" do
    Opal::Syntax::AnnotationCache.clear
    trees_before = Opal::Syntax::Tree.live_count
    parses_before = Opal::Syntax::AnnotationCache.parse_count

    Opal::Syntax::AnnotationCache.get("]").should be_nil
    Opal::Syntax::Tree.live_count.should eq trees_before
    Opal::Syntax::AnnotationCache.parse_count.should eq parses_before + 1

    Opal::Syntax::AnnotationCache.get("]").should be_nil
    Opal::Syntax::AnnotationCache.parse_count.should eq parses_before + 1
  end
end
