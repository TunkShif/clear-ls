require "json"

module ClearLS::LSP
  # Strongly typed LSP protocol payloads serialized via `JSON::Serializable`.
  # Optional fields use `emit_null: false` so absent values are omitted rather
  # than serialized as `null` (many LSP clients reject unexpected `null`s).

  # -- primitives -------------------------------------------------------------

  struct Position
    include JSON::Serializable

    getter line : UInt32
    getter character : UInt32

    def initialize(@line : UInt32, @character : UInt32)
    end
  end

  struct Range
    include JSON::Serializable

    getter start : Position
    @[JSON::Field(key: "end")]
    getter end_pos : Position

    def initialize(@start : Position, @end_pos : Position)
    end
  end

  struct Location
    include JSON::Serializable

    getter uri : String
    getter range : Range

    def initialize(@uri : String, @range : Range)
    end
  end

  struct TextEdit
    include JSON::Serializable

    getter range : Range
    @[JSON::Field(key: "newText")]
    getter new_text : String

    def initialize(@range : Range, @new_text : String)
    end
  end

  struct WorkspaceEdit
    include JSON::Serializable

    getter changes : Hash(String, Array(TextEdit))

    def initialize(@changes : Hash(String, Array(TextEdit)))
    end
  end

  struct MarkupContent
    include JSON::Serializable

    getter kind : String
    getter value : String

    def initialize(@value : String, @kind : String = "markdown")
    end
  end

  # -- window / progress ------------------------------------------------------

  alias ProgressToken = String | Int64

  struct WorkDoneProgressCreateParams
    include JSON::Serializable

    getter token : ProgressToken

    def initialize(@token : ProgressToken)
    end
  end

  struct ProgressParams(T)
    include JSON::Serializable

    getter token : ProgressToken
    getter value : T

    def initialize(@token : ProgressToken, @value : T)
    end
  end

  struct WorkDoneProgressBegin
    include JSON::Serializable

    getter kind : String = "begin"
    getter title : String
    getter? cancellable : Bool = false
    @[JSON::Field(emit_null: false)]
    getter message : String?
    @[JSON::Field(emit_null: false)]
    getter percentage : Int32?

    def initialize(
      @title : String,
      @message : String? = nil,
      @percentage : Int32? = nil,
      @cancellable : Bool = false,
    )
    end
  end

  struct WorkDoneProgressReport
    include JSON::Serializable

    getter kind : String = "report"
    @[JSON::Field(emit_null: false)]
    getter message : String?
    @[JSON::Field(emit_null: false)]
    getter percentage : Int32?

    def initialize(@message : String? = nil, @percentage : Int32? = nil)
    end
  end

  struct WorkDoneProgressEnd
    include JSON::Serializable

    getter kind : String = "end"
    @[JSON::Field(emit_null: false)]
    getter message : String?

    def initialize(@message : String? = nil)
    end
  end

  struct MessageParams
    include JSON::Serializable

    getter type : Int32
    getter message : String

    def initialize(@type : Int32, @message : String)
    end
  end

  # -- diagnostics ------------------------------------------------------------

  struct DiagnosticRelatedInformation
    include JSON::Serializable

    getter location : Location
    getter message : String

    def initialize(@location : Location, @message : String)
    end
  end

  struct Diagnostic
    include JSON::Serializable

    getter range : Range
    getter severity : Int32
    getter source : String
    getter message : String
    @[JSON::Field(key: "relatedInformation")]
    getter related_information : Array(DiagnosticRelatedInformation)

    def initialize(
      @range : Range,
      @severity : Int32,
      @source : String,
      @message : String,
      @related_information : Array(DiagnosticRelatedInformation) = [] of DiagnosticRelatedInformation,
    )
    end
  end

  struct PublishDiagnosticsParams
    include JSON::Serializable

    getter uri : String
    getter diagnostics : Array(Diagnostic)

    def initialize(@uri : String, @diagnostics : Array(Diagnostic))
    end
  end

  # -- language features ------------------------------------------------------

  struct DocumentSymbol
    include JSON::Serializable

    getter name : String
    @[JSON::Field(emit_null: false)]
    getter detail : String?
    getter kind : Int32
    getter range : Range
    @[JSON::Field(key: "selectionRange")]
    getter selection_range : Range
    getter children : Array(DocumentSymbol)

    def initialize(
      @name : String,
      @kind : Int32,
      @range : Range,
      @selection_range : Range,
      @children : Array(DocumentSymbol) = [] of DocumentSymbol,
      @detail : String? = nil,
    )
    end
  end

  struct WorkspaceSymbol
    include JSON::Serializable

    getter name : String
    getter kind : Int32
    @[JSON::Field(key: "containerName", emit_null: false)]
    getter container_name : String?
    getter location : Location

    def initialize(@name : String, @kind : Int32, @container_name : String?, @location : Location)
    end
  end

  struct FoldingRange
    include JSON::Serializable

    @[JSON::Field(key: "startLine")]
    getter start_line : UInt32
    @[JSON::Field(key: "endLine")]
    getter end_line : UInt32
    @[JSON::Field(emit_null: false)]
    getter kind : String?

    def initialize(@start_line : UInt32, @end_line : UInt32, @kind : String? = nil)
    end
  end

  class SelectionRange
    include JSON::Serializable

    getter range : Range
    @[JSON::Field(emit_null: false)]
    getter parent : SelectionRange?

    def initialize(@range : Range, @parent : SelectionRange? = nil)
    end
  end

  struct Hover
    include JSON::Serializable

    getter contents : MarkupContent
    getter range : Range

    def initialize(@contents : MarkupContent, @range : Range)
    end
  end

  struct DocumentLink
    include JSON::Serializable

    getter range : Range
    getter target : String

    def initialize(@range : Range, @target : String)
    end
  end

  struct DocumentHighlight
    include JSON::Serializable

    getter range : Range
    getter kind : Int32

    def initialize(@range : Range, @kind : Int32)
    end
  end

  struct PrepareRenameResult
    include JSON::Serializable

    getter range : Range
    getter placeholder : String

    def initialize(@range : Range, @placeholder : String)
    end
  end

  struct SemanticTokens
    include JSON::Serializable

    getter data : Array(UInt32)

    def initialize(@data : Array(UInt32))
    end
  end

  struct CompletionItem
    include JSON::Serializable

    getter label : String
    getter kind : Int32
    @[JSON::Field(emit_null: false)]
    getter detail : String?
    @[JSON::Field(emit_null: false)]
    getter documentation : MarkupContent?
    @[JSON::Field(key: "sortText", emit_null: false)]
    getter sort_text : String?
    @[JSON::Field(key: "filterText", emit_null: false)]
    getter filter_text : String?
    @[JSON::Field(key: "textEdit", emit_null: false)]
    getter text_edit : TextEdit?
    @[JSON::Field(key: "insertText", emit_null: false)]
    getter insert_text : String?
    @[JSON::Field(key: "insertTextFormat", emit_null: false)]
    getter insert_text_format : Int32?
    @[JSON::Field(key: "insertTextMode", emit_null: false)]
    getter insert_text_mode : Int32?

    def initialize(
      @label : String,
      @kind : Int32,
      @detail : String? = nil,
      @documentation : MarkupContent? = nil,
      @sort_text : String? = nil,
      @filter_text : String? = nil,
      @text_edit : TextEdit? = nil,
      @insert_text : String? = nil,
      @insert_text_format : Int32? = nil,
      @insert_text_mode : Int32? = nil,
    )
    end
  end

  struct CompletionList
    include JSON::Serializable

    @[JSON::Field(key: "isIncomplete")]
    getter? is_incomplete : Bool
    getter items : Array(CompletionItem)

    def initialize(@is_incomplete : Bool, @items : Array(CompletionItem))
    end
  end

  struct CallHierarchyItemData
    include JSON::Serializable

    getter start : Int64

    def initialize(@start : Int64)
    end
  end

  struct CallHierarchyItem
    include JSON::Serializable

    getter name : String
    getter kind : Int32
    getter detail : String
    getter uri : String
    getter range : Range
    @[JSON::Field(key: "selectionRange")]
    getter selection_range : Range
    getter data : CallHierarchyItemData

    def initialize(
      @name : String,
      @kind : Int32,
      @detail : String,
      @uri : String,
      @range : Range,
      @selection_range : Range,
      @data : CallHierarchyItemData,
    )
    end
  end

  struct CallHierarchyOutgoingCall
    include JSON::Serializable

    getter to : CallHierarchyItem
    @[JSON::Field(key: "fromRanges")]
    getter from_ranges : Array(Range)

    def initialize(@to : CallHierarchyItem, @from_ranges : Array(Range))
    end
  end

  struct CallHierarchyIncomingCall
    include JSON::Serializable

    getter from : CallHierarchyItem
    @[JSON::Field(key: "fromRanges")]
    getter from_ranges : Array(Range)

    def initialize(@from : CallHierarchyItem, @from_ranges : Array(Range))
    end
  end

  struct TypeHierarchyItemData
    include JSON::Serializable

    getter name : String
    getter file : UInt32

    def initialize(@name : String, @file : UInt32)
    end
  end

  struct TypeHierarchyItem
    include JSON::Serializable

    getter name : String
    getter kind : Int32
    @[JSON::Field(emit_null: false)]
    getter detail : String?
    getter uri : String
    getter range : Range
    @[JSON::Field(key: "selectionRange")]
    getter selection_range : Range
    getter data : TypeHierarchyItemData

    def initialize(
      @name : String,
      @kind : Int32,
      @detail : String?,
      @uri : String,
      @range : Range,
      @selection_range : Range,
      @data : TypeHierarchyItemData,
    )
    end
  end

  struct ParameterInformation
    include JSON::Serializable

    getter label : Tuple(Int32, Int32)

    def initialize(@label : Tuple(Int32, Int32))
    end
  end

  struct SignatureInformation
    include JSON::Serializable

    getter label : String
    @[JSON::Field(emit_null: false)]
    getter documentation : MarkupContent?
    getter parameters : Array(ParameterInformation)
    @[JSON::Field(key: "activeParameter", emit_null: true)]
    getter active_parameter : Int32?

    def initialize(
      @label : String,
      @parameters : Array(ParameterInformation),
      @documentation : MarkupContent? = nil,
      @active_parameter : Int32? = nil,
    )
    end
  end

  struct SignatureHelp
    include JSON::Serializable

    getter signatures : Array(SignatureInformation)
    @[JSON::Field(key: "activeSignature")]
    getter active_signature : Int32
    @[JSON::Field(key: "activeParameter", emit_null: true)]
    getter active_parameter : Int32?

    def initialize(
      @signatures : Array(SignatureInformation),
      @active_signature : Int32,
      @active_parameter : Int32? = nil,
    )
    end
  end

  struct InlayHint
    include JSON::Serializable

    getter position : Position
    getter label : String
    getter kind : Int32
    @[JSON::Field(key: "paddingLeft")]
    getter? padding_left : Bool

    def initialize(@position : Position, @label : String, @kind : Int32 = 1, @padding_left : Bool = false)
    end
  end

  # -- code actions -----------------------------------------------------------

  struct CodeActionDisabled
    include JSON::Serializable

    getter reason : String

    def initialize(@reason : String)
    end
  end

  struct CodeAction
    include JSON::Serializable

    getter title : String
    getter kind : String
    @[JSON::Field(emit_null: false)]
    getter diagnostics : Array(JSON::Any)?
    @[JSON::Field(key: "isPreferred", emit_null: false)]
    getter? is_preferred : Bool?
    @[JSON::Field(emit_null: false)]
    getter disabled : CodeActionDisabled?
    @[JSON::Field(emit_null: false)]
    getter edit : WorkspaceEdit?

    def initialize(
      @title : String,
      @kind : String,
      @diagnostics : Array(JSON::Any)? = nil,
      @is_preferred : Bool? = nil,
      @disabled : CodeActionDisabled? = nil,
      @edit : WorkspaceEdit? = nil,
    )
    end
  end
end
