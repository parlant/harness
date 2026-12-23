defmodule HWeb.FilePane.Representation do
  @moduledoc """
  Contract for trusted, source-build file representations.

  Representations are stateful LiveComponents selected only from the compile-time
  registry. They receive one bounded document map and a plain read-only context;
  workspace data and client input can never select a runtime module. This narrow
  surface is not part of the runtime `H.Extensions.Web` contract and is not a
  general plugin system.
  """

  @callback id() :: String.t()
  @callback label() :: String.t()
  @callback extensions() :: [String.t()]
end
