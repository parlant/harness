defmodule H.SchemaTest do
  use ExUnit.Case, async: true

  alias H.Schema

  describe "validate_map/2" do
    test "validates string-keyed JSON maps, applies defaults, and omits unknown keys without creating atoms" do
      unique_unknown = "never_interned_atom_#{System.unique_integer([:positive])}"

      input = %{
        "request_id" => "req-1",
        "version" => 1,
        "conversation_id" => "1",
        unique_unknown => "ignored"
      }

      specs = [
        {:request_id, :non_empty_string, required: true},
        {:version, {:literal, 1}, required: true},
        {:when_busy, {:enum, ["follow_up", "steer", "reject"]}, default: "follow_up"},
        {:conversation_id, :id_string, required: false},
        {:limit, {:int, min: 1, max: 200}, default: 50}
      ]

      assert {:ok,
              %{
                request_id: "req-1",
                version: 1,
                when_busy: "follow_up",
                conversation_id: "1",
                limit: 50
              }} = Schema.validate_map(input, specs)

      assert_raise ArgumentError, fn ->
        String.to_existing_atom(unique_unknown)
      end
    end

    test "accepts atom keys from internal Elixir callers" do
      specs = [
        {:session_id, :session_id, required: true},
        {:cwd, :abs_path, required: true},
        {:active, :boolean, default: false}
      ]

      assert {:ok, %{session_id: "demo", cwd: "/tmp/work", active: false}} =
               Schema.validate_map(%{session_id: "demo", cwd: "/tmp/work"}, specs)
    end

    test "validates int bounds, nested maps, lists, and nullable fields" do
      specs = [
        {:limit, {:int, min: 1, max: 200}, required: true},
        {:title, :string, nullable: true},
        {:tags, {:list, :non_empty_string}, default: []},
        {:args, {:map, [{:text, :non_empty_string, required: true}]}}
      ]

      assert {:ok, %{limit: 200, title: nil, tags: ["a", "b"], args: %{text: "hi"}}} =
               Schema.validate_map(
                 %{
                   "limit" => 200,
                   "title" => nil,
                   "tags" => ["a", "b"],
                   "args" => %{"text" => "hi"}
                 },
                 specs
               )

      assert {:error, "limit: must be <= 200"} = Schema.validate_map(%{"limit" => 201}, specs)
      assert {:error, "limit: must be >= 1"} = Schema.validate_map(%{"limit" => 0}, specs)

      assert {:error, "args: text is required"} =
               Schema.validate_map(%{"limit" => 10, "args" => %{}}, specs)
    end

    test "rejects missing required fields, bad types, and non-map inputs" do
      specs = [
        {:request_id, :non_empty_string, required: true},
        {:version, {:literal, 1}, required: true},
        {:when_busy, {:enum, ["follow_up", "steer", "reject"]}, default: "follow_up"}
      ]

      assert {:error, "request_id is required"} = Schema.validate_map(%{"version" => 1}, specs)

      assert {:error, "request_id: must be a non-empty string"} =
               Schema.validate_map(%{"request_id" => "   ", "version" => 1}, specs)

      assert {:error, "version: must equal 1"} =
               Schema.validate_map(%{"request_id" => "r1", "version" => 2}, specs)

      assert {:error, "when_busy: must be one of [\"follow_up\", \"steer\", \"reject\"]"} =
               Schema.validate_map(
                 %{"request_id" => "r1", "version" => 1, "when_busy" => "abort"},
                 specs
               )

      assert {:error, "expected a map"} = Schema.validate_map(["not", "a", "map"], specs)
    end
  end

  describe "validate_session_id/1" do
    test "accepts valid alphanumeric, dot, underscore, and hyphen IDs" do
      assert {:ok, "a"} = Schema.validate_session_id("a")
      assert {:ok, "demo_session-1.2"} = Schema.validate_session_id("demo_session-1.2")
      max_id = String.duplicate("x", 128)
      assert {:ok, ^max_id} = Schema.validate_session_id(max_id)
    end

    test "rejects path traversal, slashes, leading punctuation, overlong IDs, and non-strings" do
      assert {:error, _} = Schema.validate_session_id("../escape")
      assert {:error, _} = Schema.validate_session_id("a/b")
      assert {:error, _} = Schema.validate_session_id(".hidden")
      assert {:error, _} = Schema.validate_session_id("-dash")
      assert {:error, _} = Schema.validate_session_id("")
      assert {:error, _} = Schema.validate_session_id(String.duplicate("x", 129))
      assert {:error, _} = Schema.validate_session_id(123)
    end
  end

  describe "parse_pos_int/1" do
    test "parses positive integers from integers and digit strings" do
      assert {:ok, 1} = Schema.parse_pos_int(1)
      assert {:ok, 42} = Schema.parse_pos_int(42)
      assert {:ok, 42} = Schema.parse_pos_int("42")
    end

    test "rejects zero, negative values, signs, whitespace, and non-integers" do
      assert {:error, _} = Schema.parse_pos_int(0)
      assert {:error, _} = Schema.parse_pos_int("0")
      assert {:error, _} = Schema.parse_pos_int(-5)
      assert {:error, _} = Schema.parse_pos_int("-5")
      assert {:error, _} = Schema.parse_pos_int("+42")
      assert {:error, _} = Schema.parse_pos_int("42abc")
      assert {:error, _} = Schema.parse_pos_int(" 42")
      assert {:error, _} = Schema.parse_pos_int(nil)
    end
  end

  describe "normalize_title/1" do
    test "normalizes whitespace/newlines, converts blank strings to nil, and rejects invalid titles" do
      assert {:ok, nil} = Schema.normalize_title(nil)
      assert {:ok, nil} = Schema.normalize_title("")
      assert {:ok, nil} = Schema.normalize_title("  \r\n\t ")
      assert {:ok, "Hello World"} = Schema.normalize_title("  Hello\r\nWorld\t ")
      assert {:ok, "Café 🚀"} = Schema.normalize_title("Café 🚀")

      max_title = String.duplicate("a", 200)
      assert {:ok, ^max_title} = Schema.normalize_title(max_title)

      assert {:error, _} = Schema.normalize_title(String.duplicate("a", 201))
      assert {:error, _} = Schema.normalize_title("bad\0title")
      assert {:error, _} = Schema.normalize_title("bad\e[31mtitle")
      assert {:error, _} = Schema.normalize_title(123)
    end
  end

  describe "cast_struct/3, extract_fields/3, fetch_field/3, and to_json_map/2" do
    test "cast_struct/3 casts untrusted maps directly into enforced structs with richer types and field options" do
      specs = [
        {:id, {:pos_int, max: 100}, required: true},
        {:conversation_id, :pos_int, default: 1, blank_as_missing: true},
        {:kind, {:enum, ["user", "assistant"]}, required: true},
        {:data,
         {:map,
          [
            {:title, :title, nullable: true},
            {:role, :role, nullable: true},
            {:enabled, :query_bool, default: false},
            {:cost, {:float, gt: 0}, nullable: true}
          ]}, default: %{}}
      ]

      assert {:ok,
              %H.Entry{
                id: 7,
                conversation_id: 1,
                kind: "user",
                data: %{title: "Clean Title", role: "reviewer", enabled: false, cost: 1.5}
              }} =
               Schema.cast_struct(
                 H.Entry,
                 %{
                   "id" => "7",
                   "conversation_id" => "",
                   "kind" => "user",
                   "data" => %{
                     "title" => "  Clean\nTitle ",
                     "role" => " reviewer ",
                     "enabled" => "0",
                     "cost" => 1.5
                   }
                 },
                 specs
               )

      assert {:error, "id: must be <= 100"} =
               Schema.cast_struct(H.Entry, %{"id" => 101, "kind" => "user"}, specs)
    end

    test "extract_fields/3 and fetch_field/3 preserve false and nil, omit absent or omit_nil keys, and avoid atom creation" do
      raw = %{
        "request_id" => "r-1",
        "title" => nil,
        "reason" => nil,
        "active" => false,
        "count" => nil,
        "untrusted_extra_key_xyz_987" => "ignored"
      }

      projected =
        Schema.extract_fields(raw, [
          :request_id,
          :title,
          {:reason, omit_nil: true},
          {:active, default: true},
          {:count, default: 0, nil_as_default: true},
          :missing_optional
        ])

      assert projected == %{
               request_id: "r-1",
               title: nil,
               active: false,
               count: 0
             }

      assert {:ok, false} = Schema.fetch_field(raw, :active)
      assert {:ok, nil} = Schema.fetch_field(raw, :title)
      assert :error = Schema.fetch_field(raw, :missing_optional)

      assert_raise ArgumentError, fn ->
        String.to_existing_atom("untrusted_extra_key_xyz_987")
      end
    end

    test "to_json_map/2 stringifies nested structs/maps, redacts %H.Credentials.Redacted{}, and supports omit_nil" do
      secret = %H.Credentials.Redacted{value: "sk-super-secret"}
      entry = %H.Entry{id: 1, conversation_id: 1, kind: "user", data: %{token: secret, note: nil}}

      assert %{
               "id" => 1,
               "conversation_id" => 1,
               "kind" => "user",
               "data" => %{"token" => "[REDACTED]", "note" => nil}
             } = Schema.to_json_map(entry)

      assert %{
               "id" => 1,
               "conversation_id" => 1,
               "kind" => "user",
               "data" => %{"token" => "[REDACTED]"}
             } = Schema.to_json_map(entry, omit_nil: true)
    end
  end
end
