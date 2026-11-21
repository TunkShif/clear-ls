require "./pack"
require "../workspace/compiler_facts"

module ClearLS::Cache
  # Payload encoding of one set of compiler facts (local `facts.pack`
  # entries and the global stdlib facts pack).
  def self.write_facts(p : Payload, f : Workspace::CompilerFacts) : Nil
    p.u32(f.methods.size.to_u32)
    f.methods.each do |m|
      p.str(m.owner); p.bool(m.class_level); p.str(m.visibility); p.str(m.file)
      p.u32(m.line.to_u32); p.u32(m.column.to_u32); p.str(m.header)
      p.str(m.body); p.bool(m.abstract)
    end
    p.u32(f.ivars.size.to_u32)
    f.ivars.each { |v| p.str(v.owner); p.str(v.name); p.str(v.type) }
    p.u32(f.digests.size.to_u32)
    f.digests.each { |path, d| p.str(path); p.u64(d) }
  end

  def self.read_facts(r : Reader) : Workspace::CompilerFacts
    methods = Array(Compiler::Exporter::MethodFact).new(r.u32) do
      Compiler::Exporter::MethodFact.new(r.str!, r.bool, r.str!, r.str!, r.u32.to_i32, r.u32.to_i32, r.str!, r.str, r.bool)
    end
    ivars = Array(Compiler::Exporter::IvarFact).new(r.u32) do
      Compiler::Exporter::IvarFact.new(r.str!, r.str!, r.str!)
    end
    digests = {} of String => UInt64
    r.u32.times { digests[r.str!] = r.u64 }
    Workspace::CompilerFacts.new(methods, ivars, digests)
  end
end
