defmodule HWeb.SessionLive.FolderNav do
  @moduledoc """
  Cohesive sidebar folder-navigation and Inbox neighbor caret state for `HWeb.SessionLive`.
  """

  alias HWeb.InboxFilter

  @type neighbors :: %{previous: map() | nil, next: map() | nil}

  @type t :: %__MODULE__{
          groups: [map()],
          filter: InboxFilter.t(),
          subsessions_count: non_neg_integer(),
          show_subsessions?: boolean(),
          inbox_neighbors: neighbors() | nil
        }

  defstruct groups: [],
            filter: %InboxFilter{},
            subsessions_count: 0,
            show_subsessions?: false,
            inbox_neighbors: nil
end
