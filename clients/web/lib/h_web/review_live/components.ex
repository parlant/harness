defmodule HWeb.ReviewLive.Components do
  @moduledoc """
  Stateless function components for `HWeb.ReviewLive` file trees, Git change
  rows, and directory/history pagers.
  """

  use HWeb, :html

  alias HWeb.ReviewLive.State

  attr :dir, :string, required: true
  attr :dirs, :map, required: true
  attr :file, :any, default: nil
  attr :target, :any, default: nil
  attr :id_prefix, :string, default: "review"

  def file_tree(assigns) do
    node = Map.get(assigns.dirs, assigns.dir)

    entries_empty? =
      case node do
        %{listing: %{entries: []}} -> true
        _ -> false
      end

    has_listing? = not is_nil(node) and not is_nil(node.listing)

    assigns =
      assign(assigns,
        node: node,
        dom_id: tree_id(assigns.id_prefix, assigns.dir),
        entries_empty?: entries_empty?,
        has_listing?: has_listing?
      )

    ~H"""
    <div :if={@node} id={@dom_id}>
      <p :if={@node.error} class="review-hint muted" role="status">{@node.error}</p>
      <p :if={@entries_empty?} class="review-hint muted">
        No reviewable files on this page.
      </p>
      <ul :if={@has_listing?} class={["review-list", @dir != "" && "review-subtree"]}>
        <li :for={entry <- @node.listing.entries}>
          <.tree_entry
            entry={entry}
            dirs={@dirs}
            file={@file}
            target={@target}
            id_prefix={@id_prefix}
            expanded?={entry.type == "dir" and Map.has_key?(@dirs, entry.path)}
            current?={entry.type != "dir" and not is_nil(@file) and @file.path == entry.path}
          />
        </li>
      </ul>
      <.pager
        page={@node.page}
        listing={@node.listing}
        event="review_page"
        dir={@dir}
        target={@target}
      />
    </div>
    """
  end

  attr :entry, :map, required: true
  attr :dirs, :map, required: true
  attr :file, :any, default: nil
  attr :target, :any, default: nil
  attr :id_prefix, :string, default: "review"
  attr :expanded?, :boolean, default: false
  attr :current?, :boolean, default: false

  def tree_entry(%{entry: %{type: "dir"} = entry} = assigns) do
    controls_id = if assigns.expanded?, do: tree_id(assigns.id_prefix, entry.path)
    assigns = assign(assigns, :controls_id, controls_id)

    ~H"""
    <button
      type="button"
      class="review-file review-folder mono"
      phx-click="review_dir"
      phx-target={@target}
      phx-value-dir={@entry.path}
      aria-expanded={to_string(@expanded?)}
      aria-controls={@controls_id}
      title={@entry.path}
    ><span aria-hidden="true">{if @expanded?, do: "▾", else: "▸"}</span>{@entry.name}/</button>
    <.file_tree
      :if={@expanded?}
      dir={@entry.path}
      dirs={@dirs}
      file={@file}
      target={@target}
      id_prefix={@id_prefix}
    />
    """
  end

  def tree_entry(assigns) do
    ~H"""
    <button
      type="button"
      class="review-file review-tree-file mono"
      phx-click="review_open"
      phx-target={@target}
      phx-value-path={@entry.path}
      aria-current={if @current?, do: "true"}
      title={@entry.path}
    >{@entry.name}</button>
    """
  end

  attr :entry, :map, required: true
  attr :commit, :any, default: nil
  attr :current?, :boolean, default: false
  attr :target, :any, default: nil

  def change_entry(assigns) do
    assigns = assign(assigns, :deleted?, State.deleted?(assigns.entry))

    ~H"""
    <button
      type="button"
      class="review-file mono"
      phx-click="review_open"
      phx-target={@target}
      phx-value-path={@entry.path}
      phx-value-deleted={to_string(@deleted?)}
      phx-value-changed="true"
      aria-current={if @current?, do: "true"}
    >
      <span :if={@commit} class="badge" title="Change in this commit">{@entry.status}</span>
      <span :if={is_nil(@commit)} class="badge" title="Staged / working tree">{@entry[:staged] ||
        "·"}{@entry[:working] || @entry[:untracked] || "·"}</span>
      {@entry.path}
    </button>
    """
  end

  attr :page, :integer, required: true
  attr :listing, :any, default: nil
  attr :event, :string, required: true
  attr :dir, :string, default: nil
  attr :target, :any, default: nil

  def pager(assigns) do
    has_next? = not is_nil(assigns.listing) and assigns.listing.next? == true
    show? = assigns.page > 0 or has_next?
    assigns = assign(assigns, has_next?: has_next?, show?: show?)

    ~H"""
    <div :if={@show?} class="review-toolbar review-pager">
      <button
        type="button"
        class="btn btn-sm"
        phx-click={@event}
        phx-target={@target}
        phx-value-dir={@dir}
        phx-value-direction="prev"
        disabled={@page == 0}
      >
        Previous
      </button>
      <small class="muted">Page {@page + 1}</small>
      <button
        type="button"
        class="btn btn-sm"
        phx-click={@event}
        phx-target={@target}
        phx-value-dir={@dir}
        phx-value-direction="next"
        disabled={not @has_next?}
      >
        Next
      </button>
    </div>
    """
  end

  defp tree_id(prefix, dir), do: "#{prefix}-dir-" <> Base.url_encode64(dir, padding: false)
end
