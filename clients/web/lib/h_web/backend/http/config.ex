defmodule HWeb.Backend.HTTP.Config do
  @moduledoc """
  Resolved transport and authentication configuration for `HWeb.Backend.HTTP`
  and `HWeb.Backend.HTTP.SSEBridge`.
  """

  @enforce_keys [:base_url, :token, :host]
  defstruct [
    :base_url,
    :unix_socket,
    :token,
    :host,
    timeout_ms: 15_000,
    subscribe_timeout_ms: 10_000,
    sse_sup: HWeb.Backend.HTTP.SSESupervisor,
    sse_registry: HWeb.Backend.HTTP.Registry,
    req_opts: []
  ]

  @type t :: %__MODULE__{
          base_url: String.t(),
          unix_socket: nil | String.t(),
          token: H.Credentials.Redacted.t(),
          host: String.t(),
          timeout_ms: pos_integer(),
          subscribe_timeout_ms: pos_integer(),
          sse_sup: atom() | pid(),
          sse_registry: atom(),
          req_opts: keyword()
        }
end
