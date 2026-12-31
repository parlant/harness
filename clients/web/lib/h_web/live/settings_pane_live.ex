defmodule HWeb.SettingsPaneLive do
  @moduledoc """
  Child LiveView (`live_render/3`) hosting global Settings (provider/model
  catalogue, API-key profiles, Codex device accounts, and in-place custom
  provider editor) inside a dynamic workbench `"settings"` pane without
  exporting `handle_params/3`.
  """

  use HWeb, :live_view

  alias HWeb.AccountsLive.Components
  alias HWeb.{AccountsLive, ProviderEditLive}

  @impl true
  def mount(:not_mounted_at_router, session, socket) do
    params = %{
      "tab" => session["tab"],
      "provider" => session["provider"]
    }

    socket =
      socket
      |> AccountsLive.init_socket(params)
      |> assign(
        view_mode: :accounts,
        return_to: session["return_to"],
        provider_editor: nil
      )

    {:ok, socket}
  end

  @impl true
  def terminate(reason, socket) do
    AccountsLive.terminate(reason, socket)
  end

  @impl true
  def handle_info(msg, socket) do
    AccountsLive.handle_info(msg, socket)
  end

  @impl true
  def handle_event("open_provider_edit", params, socket) do
    provider_id =
      case params["provider_id"] do
        id when is_binary(id) and id != "" -> id
        _ -> nil
      end

    action = if is_binary(provider_id), do: :edit, else: :new
    editor_state = ProviderEditLive.load_editor_state(provider_id, action)

    {:noreply,
     assign(socket,
       view_mode: {:provider_edit, provider_id},
       provider_editor: editor_state
     )}
  end

  @impl true
  def handle_event("close_provider_edit", _params, socket) do
    {:noreply,
     socket
     |> assign(view_mode: :accounts, provider_editor: nil)
     |> AccountsLive.refresh()}
  end

  @impl true
  def handle_event(event, params, socket) do
    AccountsLive.handle_event(event, params, socket)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="wb-settings-pane">
      <%= case @view_mode do %>
        <% :accounts -> %>
          <Components.accounts_body
            embedded?={true}
            return_to={@return_to}
            active_tab={@active_tab}
            provider_count={@provider_count}
            configured_key_count={@configured_key_count}
            key_count={@key_count}
            signed_in_codex_count={@signed_in_codex_count}
            source_count={@source_count}
            provider_catalog={@provider_catalog}
            catalogue_note={@catalogue_note}
            providers={@providers}
            keys_note={@keys_note}
            key_rows={@key_rows}
            selected_key_provider={@selected_key_provider}
            login_note={@login_note}
            allow_credits={@allow_credits}
            provider_status_note={@provider_status_note}
            codex_credits_error={@codex_credits_error}
            add_account_form={@add_account_form}
            sources={@sources}
            flow={@flow}
          />
        <% {:provider_edit, _id} -> %>
          <Components.provider_edit_body
            :if={@provider_editor}
            embedded?={true}
            return_to={@return_to}
            catalog={@provider_editor.catalog}
            running={@provider_editor.running}
            selected={@provider_editor.selected}
            key_profile={@provider_editor.key_profile}
            missing?={@provider_editor.missing?}
            editor={@provider_editor.editor}
          />
      <% end %>
    </div>
    """
  end
end
