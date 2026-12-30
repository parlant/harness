defmodule HWeb.AccountsLive.Components do
  @moduledoc """
  Stateless function components for `HWeb.AccountsLive`.
  """

  use HWeb, :html

  attr :profile, :map, required: true
  attr :meta, :map, required: true

  def key_provider_header(assigns) do
    ~H"""
    <header class="api-key-provider-header">
      <div class="api-key-provider-ident">
        <span class="provider-mark provider-mark-sm" aria-hidden="true">
          <img :if={@meta.icon} src={@meta.icon} alt="" />
          <span :if={is_nil(@meta.icon)}>{@meta.mark}</span>
        </span>
        <div>
          <h3>{@meta.name}</h3>
          <code class="muted">{@profile.provider}</code>
        </div>
      </div>
      <span class={["badge", @profile.active && "badge-ok"]}>
        {if @profile.active, do: "active: #{@profile.active}", else: "no stored key"}
      </span>
    </header>
    """
  end
end
