defmodule H.Tool do
  @moduledoc """
  Behaviour and JSON Schema validation helper for durable tools in `H`.

  The coordinator binds the built-in coding tools' working directory before
  acquiring a lease or calling `execute/2`. Workers use the bound `context.env`.
  Read [Security boundaries on hiness.dev](https://hiness.dev/docs/security/)
  before exposing host tools to external context.
  """

  @type context :: %{
          required(:env) => H.ExecutionEnv.t(),
          required(:session_id) => String.t(),
          required(:conversation_id) => pos_integer(),
          optional(:task_id) => pos_integer(),
          optional(:scan_entries) => (map() -> {:ok, map()} | {:error, term()}),
          optional(:on_output) => (String.t(), non_neg_integer() -> any()),
          optional(:timeout_ms) => pos_integer()
        }

  @type tool_output :: %{
          content: [map()],
          details: map(),
          is_error: boolean(),
          diagnostic: nil | String.t()
        }

  @callback name() :: String.t()
  @callback description() :: String.t()
  @callback parameters_schema() :: map()
  @callback replay() :: :safe | :unsafe
  @callback mutating?() :: boolean()
  @callback execute(args :: map(), context()) :: {:ok, tool_output()} | {:error, tool_output()}

  @doc """
  Opts an already registered, trusted tool into Code Mode discovery and plans.

  Metadata is static installation data, never supplied by a model or workspace.
  The ID must be namespaced and unique; increment `version` when execution
  semantics change. Argument schema, replay policy and mutation facts come from
  the ordinary tool callbacks. No module name or runtime handle is serialized.
  Removing or changing the contract fences persisted operations at dispatch.
  This callback must be pure and bounded, like `parameters_schema/0`.
  """
  @callback code_mode() :: %{
              required(:id) => String.t(),
              required(:summary) => String.t(),
              required(:version) => pos_integer(),
              optional(:aliases) => [String.t()],
              optional(:tags) => [String.t()]
            }

  @optional_callbacks [code_mode: 0]

  @doc false
  def cwd_schema do
    %{
      "type" => "string",
      "pattern" => "^/",
      "description" =>
        "Existing absolute directory in this environment. When working entirely in an independent subproject or Git worktree, pass its root here on each call. Use a shared root for work that touches shared files or spans projects; do not pick a different directory to bypass a wait on overlapping work. Omit only when the session workspace is the intended directory. This does not change the default for later calls."
    }
  end

  @doc false
  def selected?(name, selected) do
    if is_list(selected) and Enum.all?(selected, &is_binary/1),
      do: name in selected,
      else: true
  end

  @doc "Validates decoded JSON tool arguments against `tool_mod.parameters_schema/0` via cached `JSV` root."
  @spec validate_args(module(), term()) :: {:ok, map()} | {:error, String.t()}
  def validate_args(tool_mod, args) when is_atom(tool_mod) do
    if is_map(args) do
      schema = tool_mod.parameters_schema()
      cache_key = {__MODULE__, tool_mod, :erlang.phash2(schema)}

      root =
        case :persistent_term.get(cache_key, nil) do
          nil ->
            built = JSV.build!(schema)
            :persistent_term.put(cache_key, built)
            built

          cached ->
            cached
        end

      case JSV.validate(args, root) do
        {:ok, validated} ->
          {:ok, validated}

        {:error, validation_error} ->
          {:error, Exception.message(validation_error)}
      end
    else
      {:error, "tool arguments must be a JSON object"}
    end
  end
end
