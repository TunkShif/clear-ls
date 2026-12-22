require "../spec_helper"

include ClearLS
include ClearLS::LSP

describe IDE::AnnotationContext do
  it "tells the name from the arguments" do
    ctx = IDE::AnnotationContext.at("@[JSON::Fi", 10_u32).as(IDE::AnnotationContext::Name)
    {ctx.qualifier, ctx.prefix, ctx.start}.should eq({"JSON", "Fi", 8_u32})
    text = "@[Link(\"m\", ldflags: \"x, y\", pk"
    args = IDE::AnnotationContext.at(text, text.bytesize.to_u32).as(IDE::AnnotationContext::Args)
    {args.name, args.prefix, args.written, args.positional}.should eq({"Link", "pk", ["ldflags"], 1})
    interp = %q|@[Link("a#{"b, )"}", pk|
    iargs = IDE::AnnotationContext.at(interp, interp.bytesize.to_u32).as(IDE::AnnotationContext::Args)
    {iargs.name, iargs.prefix, iargs.positional}.should eq({"Link", "pk", 1})
  end

  it "is nil once the annotation is closed or inside a value" do
    IDE::AnnotationContext.at("@[Link] x", 9_u32).should be_nil
    IDE::AnnotationContext.at("@[Link(\"ab", 10_u32).should be_nil
    IDE::AnnotationContext.at("@[Link(ldflags: \"a", 18_u32).should be_nil
  end
end
