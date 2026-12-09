defmodule Convergence.Sync.AgentSchemaValidatorTest do
  use ExUnit.Case, async: true

  alias Convergence.Sync.AgentSchemaValidator

  describe "validate_schema/1" do
    test "requires an object root while allowing unions below it" do
      assert :ok = AgentSchemaValidator.validate_schema(%{"type" => ["object"]})

      assert :ok =
               AgentSchemaValidator.validate_schema(%{
                 "type" => "object",
                 "title" => "Example",
                 "description" => "A collection of examples.",
                 "properties" => %{"value" => %{"type" => ["array", "null"]}}
               })

      for schema <- [true, %{}, %{"type" => "array"}, %{"type" => ["object", "null"]}] do
        assert {:error, %{code: "invalid_schema"}} =
                 AgentSchemaValidator.validate_schema(schema)
      end
    end

    test "rejects unsupported keywords at any depth and escapes paths" do
      schema = %{
        "type" => "object",
        "properties" => %{"a~/b" => %{"items" => %{"$ref" => "https://example.test/schema"}}}
      }

      assert {:error, %{path: "/properties/a~0~1b/items/$ref", code: "unsupported_keyword"}} =
               AgentSchemaValidator.validate_schema(schema)
    end

    test "rejects malformed keyword values" do
      for {keyword, value} <- [
            {"type", ["string", "string"]},
            {"type", ["string", "timestamp"]},
            {"properties", []},
            {"required", ["first", "first"]},
            {"additionalProperties", %{}},
            {"items", [%{}]},
            {"enum", []},
            {"enum", [:not_json]},
            {"minimum", "1"},
            {"maxItems", -1},
            {"minLength", 2.5},
            {"title", 12},
            {"description", nil},
            {"readOnly", "true"}
          ] do
        schema = %{
          "type" => "object",
          "properties" => %{"field" => %{keyword => value}}
        }

        assert {:error, %{path: path, code: "invalid_schema"}} =
                 AgentSchemaValidator.validate_schema(schema)

        assert path == "/properties/field/#{keyword}"
      end
    end

    test "allows readOnly only on direct root property schemas" do
      assert {:error, %{path: "/readOnly", code: "unsupported_keyword"}} =
               AgentSchemaValidator.validate_schema(%{"type" => "object", "readOnly" => true})

      schema = %{
        "type" => "object",
        "properties" => %{"nested" => %{"properties" => %{"value" => %{"readOnly" => false}}}}
      }

      assert {:error,
              %{path: "/properties/nested/properties/value/readOnly", code: "unsupported_keyword"}} =
               AgentSchemaValidator.validate_schema(schema)

      assert :ok =
               AgentSchemaValidator.validate_schema(%{
                 "type" => "object",
                 "properties" => %{"value" => %{"readOnly" => true}}
               })
    end

    test "bounds nested schema definitions and enum values" do
      deep_schema =
        Enum.reduce(1..20, %{}, fn _, nested -> %{"items" => nested} end)
        |> Map.put("type", "object")

      assert {:error, %{code: "schema_too_deep"}} =
               AgentSchemaValidator.validate_schema(deep_schema)

      deep_value = Enum.reduce(1..20, nil, fn _, nested -> [nested] end)

      assert {:error, %{path: "/enum", code: "invalid_schema"}} =
               AgentSchemaValidator.validate_schema(%{"type" => "object", "enum" => [deep_value]})
    end
  end

  describe "validate_data/2" do
    test "applies object, array, number, enum, string, and union rules" do
      schema = %{
        "type" => "object",
        "required" => ["list"],
        "additionalProperties" => false,
        "properties" => %{
          "list" => %{
            "type" => "array",
            "minItems" => 1.0,
            "maxItems" => 2,
            "items" => %{
              "type" => ["integer", "null"],
              "minimum" => 2,
              "maximum" => 4,
              "enum" => [2, 4.0, nil]
            }
          },
          "n/~ame" => %{"type" => "string", "minLength" => 2, "maxLength" => 2}
        }
      }

      assert :ok =
               AgentSchemaValidator.validate_data(schema, %{
                 "list" => [2.0, nil],
                 "n/~ame" => "e\u0301"
               })

      assert :ok = AgentSchemaValidator.validate_data(schema, %{"list" => [4]})

      for {data, path, code} <- [
            {[], "", "type"},
            {%{}, "/list", "required"},
            {%{"list" => []}, "/list", "minItems"},
            {%{"list" => [2, nil, 4]}, "/list", "maxItems"},
            {%{"list" => [2.5]}, "/list/0", "type"},
            {%{"list" => [1]}, "/list/0", "minimum"},
            {%{"list" => [5]}, "/list/0", "maximum"},
            {%{"list" => [3]}, "/list/0", "enum"},
            {%{"list" => [2], "n/~ame" => "é"}, "/n~1~0ame", "minLength"},
            {%{"list" => [2], "n/~ame" => "e\u0301a"}, "/n~1~0ame", "maxLength"},
            {%{"list" => [2], "private user input" => 1}, "", "additionalProperties"}
          ] do
        assert {:error, %{path: ^path, code: ^code}} =
                 AgentSchemaValidator.validate_data(schema, data)
      end
    end

    test "compares nested enum values using JSON number equality" do
      schema = %{"type" => "object", "enum" => [%{"x" => [1, false]}]}

      assert :ok = AgentSchemaValidator.validate_data(schema, %{"x" => [1.0, false]})

      assert {:error, %{path: "", code: "enum"}} =
               AgentSchemaValidator.validate_data(schema, %{"x" => [1, 0]})
    end
  end

  describe "validate_write/3" do
    test "blocks creation, changes, and removal of readOnly properties" do
      schema = %{
        "type" => "object",
        "properties" => %{
          "server" => %{"readOnly" => true},
          "client" => %{"readOnly" => false}
        }
      }

      assert :ok = AgentSchemaValidator.validate_write(schema, %{"client" => true}, nil)

      assert :ok =
               AgentSchemaValidator.validate_write(
                 schema,
                 %{"server" => %{"x" => [1.0, nil]}, "client" => false},
                 %{"server" => %{"x" => [1, nil]}, "client" => true}
               )

      for {data, old_data} <- [
            {%{"server" => nil}, nil},
            {%{"server" => nil}, %{}},
            {%{}, %{"server" => nil}},
            {%{"server" => "changed"}, %{"server" => "original"}}
          ] do
        assert {:error, %{path: "/server", code: "readOnly"}} =
                 AgentSchemaValidator.validate_write(schema, data, old_data)
      end
    end
  end
end
