defmodule HWeb.Extension do
  @moduledoc """
  Shared UI helpers for `HWeb` extension pages and components.
  """
  use HWeb, :html

  alias HWeb.Layouts

  attr :title, :string, required: true
  attr :section, :any, required: true
  attr :inbox_path, :string, default: nil
  slot :leading
  slot :before_title
  slot :after_title
  slot :actions
  slot :menu_actions
  slot :inner_block, required: true

  @doc """
  Renders a standard `hiweb` chrome shell around an extension page body, or a
  compact embedded toolbar when mounted inside a workbench pane
  (`section: {:embedded_pane, slug}`).
  """
  def shell(%{section: {:embedded_pane, _slug}} = assigns) do
    ~H"""
    <div class="workbench-shell wb-ext-embedded-shell">
      <div :if={@actions != []} class="wb-ext-shell-toolbar">
        {render_slot(@actions)}
      </div>
      <div class="ext-page-main">
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  def shell(assigns) do
    ~H"""
    <div class="workbench-shell">
      <Layouts.app_bar title={@title} section={@section} inbox_path={@inbox_path}>
        <:leading :if={@leading != []}>{render_slot(@leading)}</:leading>
        <:before_title :if={@before_title != []}>{render_slot(@before_title)}</:before_title>
        <:after_title :if={@after_title != []}>{render_slot(@after_title)}</:after_title>
        <:actions :if={@actions != []}>{render_slot(@actions)}</:actions>
        <:menu_actions :if={@menu_actions != []}>{render_slot(@menu_actions)}</:menu_actions>
      </Layouts.app_bar>
      <main class="ext-page-main">
        {render_slot(@inner_block)}
      </main>
    </div>
    """
  end
end
