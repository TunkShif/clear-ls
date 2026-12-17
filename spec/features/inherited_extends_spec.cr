require "../support/feature_client"
require "../support/prelude"

describe "inherited extend modules" do
  files = {
    "shard.yml"  => "name: app\ntargets:\n  app:\n    main: src/app.cr\n",
    "src/app.cr" => <<-CR,
      module Store
        class QuerySet(M)
          def to_a : Array(M)
            [] of M
          end
        end

        module QueryHelpers
          # Counts matching rows.
          def count_rows : Int32
            0
          end
        end

        module Querying
          macro included
            extend ClassMethods
          end

          module ClassMethods
            include QueryHelpers

            # Returns all records for the type.
            def all : QuerySet(self)
              QuerySet(self).new
            end

            private def secret_query : Int32
              1
            end
          end
        end

        module Table
          macro included
            extend ClassMethods
          end

          module ClassMethods
            # Configures the table name.
            def db_table(name : String) : Nil
            end
          end
        end

        class BaseRecord
          include Querying
          include Table
        end
      end

      class Session < Store::BaseRecord
        db_table "sessions"

        macro check_meta
          {% if @type.class.has_method?(:all) %}
            1
          {% else %}
            "no"
          {% end %}
        end

        def probe
          check_meta
        end
      end

      def run
        qs = Session.all
        cnt = Session.count_rows
        res = Session.new.probe
      end
      CR
  }

  it "resolves definition, hover, return type, completion, and macro reflection for inherited extended methods" do
    with_client(files, PRELUDE_FILES) do |c|
      c.open("src/app.cr")

      # Explicit receiver calls: Session.all and Session.count_rows.
      all_defs = c.locations("textDocument/definition", "src/app.cr", "Session.all", 8)
      all_defs.map(&.line).should eq [24]

      cnt_defs = c.locations("textDocument/definition", "src/app.cr", "Session.count_rows", 8)
      cnt_defs.map(&.line).should eq [10]

      all_hover = c.hover!("src/app.cr", "Session.all", 8)
      all_hover.should contain("Store::Querying::ClassMethods#all")
      all_hover.should contain("Returns all records for the type.")
      all_hover.should contain("Store::QuerySet(Session)")

      qs_hover = c.hover!("src/app.cr", "qs = Session.all", 0)
      qs_hover.should contain("qs : Store::QuerySet(Session)")

      # Class-body implicit receiver call: db_table.
      tbl_defs = c.locations("textDocument/definition", "src/app.cr", "db_table \"sessions\"", 2)
      tbl_defs.map(&.line).should eq [41]

      tbl_hover = c.hover!("src/app.cr", "db_table \"sessions\"", 2)
      tbl_hover.should contain("Store::Table::ClassMethods#db_table")
      tbl_hover.should contain("Configures the table name.")

      # Dot completion on subclass includes inherited extended methods and excludes private ones.
      pos = c.pos("src/app.cr", "Session.all", 8)
      items = c.completion_items("src/app.cr", pos).map(&.["label"].as_s)
      items.should contain("all")
      items.should contain("count_rows")
      items.should contain("db_table")
      items.should_not contain("secret_query")

      # Class-body bare identifier completion offers inherited extended methods.
      body_pos = c.pos("src/app.cr", "db_table \"sessions\"", 4)
      body_items = c.completion_items("src/app.cr", body_pos).map(&.["label"].as_s)
      body_items.should contain("db_table")

      # MacroTypeRef (`@type.class.has_method?(:all)`) sees inherited extended methods.
      res_hover = c.hover!("src/app.cr", "res = Session.new.probe", 0)
      res_hover.should contain("res : Int32")
    end
  end
end
