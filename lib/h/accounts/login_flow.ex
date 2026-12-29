defmodule H.Accounts.LoginFlow do
  @moduledoc false

  alias H.Accounts.Codex

  @retention 60_000
  @max_receipts 32

  def prune_receipts(receipts, now) do
    Map.reject(receipts, fn {_, receipt} -> receipt.until <= now end)
  end

  def prepare_start(state, id, requested_source, now) do
    receipts = prune_receipts(state.receipts, now)
    state = %{state | receipts: receipts}
    busy = state.login
    previous = receipts[id] && receipts[id].view.source
    pending = if busy && busy.request_id == id, do: busy.source
    source = requested_source || previous || pending || state.active || "default"

    case {receipts[id], busy} do
      {%{view: %{source: ^source} = view}, _} ->
        {:existing, view, state}

      {%{}, _} ->
        {:error, :login_request_conflict, state}

      {nil, %{request_id: ^id, source: ^source} = login} ->
        {:existing, view(login, now), state}

      {nil, %{request_id: ^id}} ->
        {:error, :login_request_conflict, state}

      {nil, %{}} ->
        {:error, :login_busy, state}

      {nil, nil} ->
        cond do
          Map.has_key?(state.refreshes, source) ->
            {:error, :login_busy, state}

          map_size(receipts) >= @max_receipts ->
            {:error, :login_rate_limited, state}

          true ->
            {:begin, source, state}
        end
    end
  end

  def new_login(%{
        request_id: id,
        source: source,
        ref: ref,
        deadline: deadline,
        expiry: expiry_timer,
        job: job
      }) do
    %{
      ref: ref,
      request_id: id,
      source: source,
      deadline: deadline,
      expiry: expiry_timer,
      timer: nil,
      code: nil,
      phase: :request,
      job: job
    }
  end

  def lookup_operation(state, action, ref, now) when action in [:status, :cancel] do
    case state.login do
      %{ref: ^ref} = login when action == :status ->
        {:ok, view(login, now)}

      %{ref: ^ref} ->
        :cancel_active

      _ ->
        Enum.find_value(state.receipts, {:error, :login_not_found}, fn
          {_, %{until: until, view: %{operation: ^ref} = view}} when until > now -> {:ok, view}
          _ -> nil
        end)
    end
  end

  def step(%{phase: :request} = login, {:ok, code}, poll_cap) do
    next = %{login | code: code, phase: :poll}
    {:schedule_poll, next, min(code.interval_ms, poll_cap)}
  end

  def step(%{phase: :poll} = login, :pending, poll_cap) do
    {:schedule_poll, login, min(login.code.interval_ms, poll_cap)}
  end

  def step(%{phase: :poll} = login, :slow_down, poll_cap) do
    next_interval = min(login.code.interval_ms + 5_000, 120_000)
    next = put_in(login.code.interval_ms, next_interval)
    {:schedule_poll, next, min(next_interval, poll_cap)}
  end

  def step(%{phase: :poll} = login, {:ok, grant}, _poll_cap) do
    {:exchange, %{login | phase: :exchange, code: nil}, grant}
  end

  def step(%{phase: :exchange, source: source}, {:ok, record}, _poll_cap) do
    {:install, source, record}
  end

  def step(_login, {:error, :expired}, _poll_cap), do: {:finish, "expired", nil}
  def step(_login, {:error, reason}, _poll_cap), do: {:finish, "failed", reason}

  def build_receipt(login, status, reason \\ nil, now) do
    view_map = %{operation: login.ref, source: login.source, state: status}
    view_map = if reason, do: Map.put(view_map, :reason, Atom.to_string(reason)), else: view_map
    {view_map, %{view: view_map, until: now + @retention}}
  end

  def view(login, now \\ System.monotonic_time(:millisecond)) do
    base = %{
      operation: login.ref,
      source: login.source,
      state: if(login.phase == :request, do: "starting", else: "pending"),
      expires_in_ms: max(login.deadline - now, 0),
      poll_after_ms: 1000
    }

    if login.code do
      Map.merge(base, %{
        verification_url: Codex.verification_url(),
        user_code: login.code.user_code
      })
    else
      base
    end
  end
end
