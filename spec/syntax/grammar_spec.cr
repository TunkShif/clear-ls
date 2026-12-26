require "../spec_helper"

describe Opal::Syntax::Grammar do
  it "links a compatible grammar" do
    Opal::Syntax::Grammar.abi_version.should eq 15
  end

  it "maps every generated kind to a grammar symbol" do
    mapped = (0_u16..0xFFFE_u16).map { |s| Opal::Syntax::Grammar.kind(s) }.to_set
    Opal::Syntax::Kind.each do |kind|
      next if kind.anonymous? || kind.unknown? || kind.error?
      mapped.should contain(kind)
    end
    Opal::Syntax::Grammar.kind(0xFFFF_u16).should eq Opal::Syntax::Kind::Error
  end

  it "maps every generated field to a grammar field id" do
    Opal::Syntax::Field.each do |field|
      next if field.none?
      id = Opal::Syntax::Grammar.field_id(field)
      id.should_not eq 0
      Opal::Syntax::Grammar.field(id).should eq field
    end
  end
end
