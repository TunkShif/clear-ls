# Shared AST shape inspector macros for tools/macros/parity/ast_roundtrip.py.
# Both `crystal build --no-codegen` and `bin/probes/macro_eval_batch` run these
# macros and emit `@CASE\t<id>\t<TAG>\t<payload>` lines for diffing.

macro ast_shape(id, node)
  {% __cls = node.class_name.id %}
  {% if node.is_a?(ArrayLiteral) %}
    {% __shape = "#{__cls}|size=#{node.size}|of=#{node.of.class_name.id}:#{node.of.stringify}|elems=[#{node.map { |e| "#{e.class_name.id}:#{e.stringify}" }.join(", ")}]" %}
  {% elsif node.is_a?(TupleLiteral) %}
    {% __shape = "#{__cls}|size=#{node.size}|elems=[#{node.map { |e| "#{e.class_name.id}:#{e.stringify}" }.join(", ")}]" %}
  {% elsif node.is_a?(HashLiteral) %}
    {% __shape = "#{__cls}|size=#{node.size}|of_k=#{node.of_key.class_name.id}:#{node.of_key.stringify}|of_v=#{node.of_value.class_name.id}:#{node.of_value.stringify}|entries=[#{node.map { |k, v| "#{k.class_name.id}:#{k.stringify}=>#{v.class_name.id}:#{v.stringify}" }.join(", ")}]" %}
  {% elsif node.is_a?(NamedTupleLiteral) %}
    {% __shape = "#{__cls}|size=#{node.size}|keys=[#{node.keys.map { |k| "#{k.class_name.id}:#{k.stringify}" }.join(", ")}]|vals=[#{node.values.map { |v| "#{v.class_name.id}:#{v.stringify}" }.join(", ")}]|dsplat=#{node.double_splat.stringify}" %}
  {% elsif node.is_a?(RangeLiteral) %}
    {% __shape = "#{__cls}|excl=#{node.excludes_end?}|beg=#{node.begin.class_name.id}:#{node.begin.stringify}|end=#{node.end.class_name.id}:#{node.end.stringify}" %}
  {% elsif node.is_a?(StringInterpolation) %}
    {% __shape = "#{__cls}|exprs=[#{node.expressions.map { |e| "#{e.class_name.id}:#{e.stringify}" }.join(", ")}]" %}
  {% elsif node.is_a?(Call) %}
    {% __na = node.named_args.is_a?(Nop) ? "Nop" : "[#{node.named_args.map { |na| "#{na.name.stringify}=#{na.value.class_name.id}:#{na.value.stringify}" }.join(", ")}]" %}
    {% __blk = node.block.is_a?(Nop) ? "Nop" : "Block(args=[#{node.block.args.map(&.stringify).join(",")}],splat=#{node.block.splat_index},body=#{node.block.body.class_name.id}:#{node.block.body.stringify})" %}
    {% __shape = "#{__cls}|recv=#{node.receiver.class_name.id}:#{node.receiver.stringify}|name=#{node.name.stringify}|args=[#{node.args.map { |a| "#{a.class_name.id}:#{a.stringify}" }.join(", ")}]|named=#{__na}|blk=#{__blk}|blk_arg=#{node.block_arg.class_name.id}:#{node.block_arg.stringify}" %}
  {% elsif node.is_a?(Def) %}
    {% __shape = "#{__cls}|name=#{node.name.stringify}|recv=#{node.receiver.class_name.id}:#{node.receiver.stringify}|vis=#{node.visibility}|abs=#{node.abstract?}|splat=#{node.splat_index}|dsplat=#{node.double_splat.class_name.id}:#{node.double_splat.stringify}|blk=#{node.block_arg.class_name.id}:#{node.block_arg.stringify}|acc_blk=#{node.accepts_block?}|ret=#{node.return_type.class_name.id}:#{node.return_type.stringify}|free=[#{node.free_vars.map(&.stringify).join(",")}]|args=[#{node.args.map { |a| "#{a.name.stringify}/#{a.internal_name.stringify}:#{a.restriction.class_name.id}:#{a.restriction.stringify}=#{a.default_value.class_name.id}:#{a.default_value.stringify}" }.join(", ")}]|body=#{node.body.class_name.id}" %}
  {% elsif node.is_a?(VisibilityModifier) %}
    {% __shape = "#{__cls}|vis=#{node.visibility}|exp=#{node.exp.class_name.id}:#{node.exp.is_a?(Def) ? node.exp.name.stringify : node.exp.stringify}" %}
  {% elsif node.is_a?(Annotation) %}
    {% __shape = "#{__cls}|name=#{node.name.class_name.id}:#{node.name.stringify}|args=#{node.args.class_name.id}:#{node.args.stringify}|named=#{node.named_args.class_name.id}:#{node.named_args.stringify}|i0=#{node[0].class_name.id}:#{node[0].stringify}" %}
  {% elsif node.is_a?(TypeDeclaration) %}
    {% __shape = "#{__cls}|var=#{node.var.class_name.id}:#{node.var.stringify}|type=#{node.type.class_name.id}:#{node.type.stringify}|val=#{node.value.class_name.id}:#{node.value.stringify}" %}
  {% elsif node.is_a?(Path) %}
    {% __shape = "#{__cls}|global=#{node.global?}|names=[#{node.names.map(&.stringify).join(",")}]" %}
  {% elsif node.is_a?(Generic) %}
    {% __shape = "#{__cls}|name=#{node.name.class_name.id}:#{node.name.stringify}|tvars=[#{node.type_vars.map { |t| "#{t.class_name.id}:#{t.stringify}" }.join(", ")}]" %}
  {% elsif node.is_a?(Union) %}
    {% __shape = "#{__cls}|types=[#{node.types.map { |t| "#{t.class_name.id}:#{t.stringify}" }.join(", ")}]" %}
  {% elsif node.is_a?(Assign) %}
    {% __shape = "#{__cls}|target=#{node.target.class_name.id}:#{node.target.stringify}|val=#{node.value.class_name.id}:#{node.value.stringify}" %}
  {% elsif node.is_a?(If) %}
    {% __shape = "#{__cls}|cond=#{node.cond.class_name.id}:#{node.cond.stringify}|then=#{node.then.class_name.id}:#{node.then.stringify}|else=#{node.else.class_name.id}:#{node.else.stringify}" %}
  {% elsif node.is_a?(While) %}
    {% __shape = "#{__cls}|cond=#{node.cond.class_name.id}:#{node.cond.stringify}|body=#{node.body.class_name.id}:#{node.body.stringify}" %}
  {% elsif node.is_a?(BinaryOp) %}
    {% __shape = "#{__cls}|left=#{node.left.class_name.id}:#{node.left.stringify}|right=#{node.right.class_name.id}:#{node.right.stringify}" %}
  {% elsif node.is_a?(UnaryExpression) %}
    {% __shape = "#{__cls}|exp=#{node.exp.class_name.id}:#{node.exp.stringify}" %}
  {% elsif node.is_a?(ControlExpression) %}
    {% __shape = "#{__cls}|exp=#{node.exp.class_name.id}:#{node.exp.stringify}" %}
  {% elsif node.is_a?(UninitializedVar) %}
    {% __shape = "#{__cls}|var=#{node.var.class_name.id}:#{node.var.stringify}|type=#{node.type.class_name.id}:#{node.type.stringify}" %}
  {% elsif node.is_a?(Yield) %}
    {% __shape = "#{__cls}|exps=[#{node.expressions.map { |e| "#{e.class_name.id}:#{e.stringify}" }.join(", ")}]" %}
  {% elsif node.is_a?(TypeOf) %}
    {% __shape = "#{__cls}|args=[#{node.args.map { |a| "#{a.class_name.id}:#{a.stringify}" }.join(", ")}]" %}
  {% elsif node.is_a?(ExceptionHandler) %}
    {% __shape = "#{__cls}|body=#{node.body.class_name.id}:#{node.body.stringify}|rescues=#{node.rescues.size}" %}
  {% elsif node.is_a?(Expressions) %}
    {% __shape = "#{__cls}|exprs=[#{node.expressions.map { |e| "#{e.class_name.id}:#{e.stringify}" }.join(", ")}]" %}
  {% elsif node.is_a?(InstanceVar) || node.is_a?(ClassVar) || node.is_a?(Global) %}
    {% __shape = "#{__cls}|name=#{node.name.stringify}" %}
  {% else %}
    {% __shape = "#{__cls}|val=#{node.stringify}" %}
  {% end %}
  {% puts "@CASE\t#{id.id}\tSHAPE\t#{__shape}" %}
  {% puts "@CASE\t#{id.id}\tEMIT\t#{node.stringify}" %}
end

# Inspects the `type` child of a TypeDeclaration directly (no re-parse into
# expression position, so `Union`, `Metaclass`, `ProcNotation`, `Int32?`, and
# `Int32*` retain their exact type-position AST classes).
macro ast_type(id, decl)
  {% node = decl.type %}
  {% __cls = node.class_name.id %}
  {% if node.is_a?(Path) %}
    {% __shape = "#{__cls}|global=#{node.global?}|names=[#{node.names.map(&.stringify).join(",")}]" %}
  {% elsif node.is_a?(Generic) %}
    {% __shape = "#{__cls}|name=#{node.name.class_name.id}:#{node.name.stringify}|tvars=[#{node.type_vars.map { |t| "#{t.class_name.id}:#{t.stringify}" }.join(", ")}]" %}
  {% elsif node.is_a?(Union) %}
    {% __shape = "#{__cls}|types=[#{node.types.map { |t| "#{t.class_name.id}:#{t.stringify}" }.join(", ")}]" %}
  {% else %}
    {% __shape = "#{__cls}|val=#{node.stringify}" %}
  {% end %}
  {% puts "@CASE\t#{id.id}\tSHAPE\t#{__shape}" %}
  {% puts "@CASE\t#{id.id}\tEMIT\t#{node.stringify}" %}
end

# Inspects keyword / named-argument binding into `**opts`.
macro ast_named(id, **opts)
  {% puts "@CASE\t#{id.id}\tSHAPE\tNamedArgs|size=#{opts.size}|keys=[#{opts.keys.map { |k| "#{k.class_name.id}:#{k.stringify}" }.join(", ")}]|vals=[#{opts.values.map { |v| "#{v.class_name.id}:#{v.stringify}" }.join(", ")}]|dsplat=#{opts.double_splat.stringify}" %}
  {% puts "@CASE\t#{id.id}\tEMIT\t#{opts.stringify}" %}
end

# Inspects a macro call with a trailing block.
macro ast_block(id, *args, &block)
  {% __blk = block.is_a?(Nop) ? "Nop" : "Block|args=[#{block.args.map(&.stringify).join(",")}]|splat=#{block.splat_index}|body=#{block.body.class_name.id}:#{block.body.stringify}" %}
  {% puts "@CASE\t#{id.id}\tSHAPE\tCallBlock|args=#{args.size}|blk=#{__blk}" %}
  {% puts "@CASE\t#{id.id}\tEMIT\t#{block.stringify}" %}
end

# Inspects index-style macro calls: `AstIndex[id, arg1, arg2, key: val]`.
module AstIndex
  macro [](id, *args, **opts)
    {% puts "@CASE\t#{id.id}\tSHAPE\tIndexMacro|args=[#{args.map { |a| "#{a.class_name.id}:#{a.stringify}" }.join(", ")}]|opts=[#{opts.keys.map { |k| "#{k.stringify}=#{opts[k].class_name.id}:#{opts[k].stringify}" }.join(", ")}]" %}
    {% puts "@CASE\t#{id.id}\tEMIT\t#{args.stringify}" %}
  end
end
