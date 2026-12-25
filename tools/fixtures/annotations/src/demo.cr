require "json"

@[Link("m", ldflags: "-lm")]
lib LibDemo
  @[Raises]
  fun cos(x : Float64) : Float64
end

class Point
  include JSON::Serializable

  @[JSON::Field(key: "px", emit_null: true)]
  property x : Int32 = 0
end

require "yaml"

annotation FieldTag
end

@[Flags]
enum Access : UInt8
  Read
  Write
end

struct Manifest
  include YAML::Serializable

  @[YAML::Field(key: "label")]
  @[FieldTag(note: "primary")]
  getter label : String = "ok"
end

x = 1
