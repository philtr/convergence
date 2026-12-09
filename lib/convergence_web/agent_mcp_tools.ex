defmodule ConvergenceWeb.AgentMcpTools do
  @moduledoc false

  alias Convergence.Sync.AgentGrants

  @default_limit 10
  @max_limit 25
  @record_key %{
    "collection" => %{type: "string", minLength: 1, maxLength: 100},
    "record_id" => %{type: "string", format: "uuid"}
  }
  @mutation_fields Map.merge(@record_key, %{
                     "mutation_id" => %{
                       type: "string",
                       format: "uuid",
                       description:
                         "Generate a UUID for each new change. Reuse it with the same arguments when retrying."
                     },
                     "expected_revision" => %{
                       type: ["integer", "null"],
                       minimum: 1,
                       description: "Use the revision you read, or null to create a record."
                     }
                   })
  @read_annotations %{readOnlyHint: true, openWorldHint: false}
  @write_annotations %{destructiveHint: true, idempotentHint: true, openWorldHint: false}

  def definitions(grant) do
    tools = [
      tool(
        "describe_schema",
        "Read the dataset's published schema before writing records. Optionally select one collection.",
        %{"collection" => @record_key["collection"]},
        [],
        @read_annotations
      ),
      tool(
        "list_records",
        "List current records and deletion markers by revision. Pass the returned cursor to continue.",
        %{
          "cursor" => %{type: "integer", minimum: 0, default: 0},
          "limit" => %{type: "integer", minimum: 1, maximum: @max_limit, default: @default_limit}
        },
        [],
        @read_annotations
      ),
      tool(
        "get_record",
        "Fetch a record or its deletion marker by collection and record ID.",
        @record_key,
        ~w(collection record_id),
        @read_annotations
      ),
      tool(
        "put_record",
        "Create a record or replace its data at the expected revision. Use describe_schema first to check required and read-only fields.",
        Map.put(@mutation_fields, "data", %{type: "object"}),
        ~w(collection record_id mutation_id expected_revision data),
        @write_annotations
      )
    ]

    if grant.allow_delete do
      tools ++
        [
          tool(
            "delete_record",
            "Delete a record at the expected revision and leave a deletion marker.",
            @mutation_fields,
            ~w(collection record_id mutation_id expected_revision),
            @write_annotations
          )
        ]
    else
      tools
    end
  end

  def call(grant, "describe_schema", args) when map_size(args) == 0 do
    AgentGrants.describe_schema(grant, nil)
  end

  def call(grant, "describe_schema", %{"collection" => collection} = args)
      when map_size(args) == 1 and is_binary(collection) do
    AgentGrants.describe_schema(grant, collection)
  end

  def call(grant, "list_records", args) do
    cursor = Map.get(args, "cursor", 0)
    limit = Map.get(args, "limit", @default_limit)

    if Map.drop(args, ~w(cursor limit)) == %{} and is_integer(cursor) and
         is_integer(limit) and limit in 1..@max_limit do
      AgentGrants.pull(grant, %{"cursor" => cursor, "limit" => limit})
    else
      {:error, :invalid_request}
    end
  end

  def call(grant, "get_record", %{"collection" => collection, "record_id" => id} = args)
      when map_size(args) == 2,
      do: AgentGrants.fetch(grant, collection, id)

  def call(
        grant,
        "put_record",
        %{
          "collection" => _,
          "record_id" => _,
          "mutation_id" => _,
          "expected_revision" => _,
          "data" => _
        } = args
      )
      when map_size(args) == 5,
      do: push(grant, args, "put")

  def call(
        grant,
        "delete_record",
        %{
          "collection" => _,
          "record_id" => _,
          "mutation_id" => _,
          "expected_revision" => _
        } = args
      )
      when map_size(args) == 4,
      do: push(grant, args, "delete")

  def call(_grant, name, _args)
      when name in ~w(describe_schema get_record put_record delete_record),
      do: {:error, :invalid_request}

  def call(_grant, _name, _args), do: {:error, :unknown_tool}

  defp push(grant, args, operation) do
    mutation = Map.put(args, "operation", operation)
    AgentGrants.push(grant, %{"mutations" => [mutation]})
  end

  defp tool(name, description, properties, required, annotations) do
    %{
      name: name,
      description: description,
      inputSchema: %{
        type: "object",
        properties: properties,
        required: required,
        additionalProperties: false
      },
      annotations: annotations
    }
  end
end
