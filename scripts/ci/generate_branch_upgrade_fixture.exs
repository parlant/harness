# Run with `mix run --no-start` on the tagged release, not with the current writer.
# See test/fixtures/branch_upgrade/README.md.
alias H.{Daemon, Provider.Fake}
alias H.Daemon.Instance

[version, output, cwd] = System.argv()
true = version in ["v0.5.3", "v0.6.0"]
false = File.exists?(output)
true = File.dir?(cwd)

{:ok, fake} = Fake.start_link(script: [{:error, %{code: "bad_request", retryable: false}}])

{:ok, daemon} =
  Instance.start_link(
    data_dir: output,
    stop_dir: cwd,
    provider: Fake,
    provider_config: %{server: fake},
    default_model: "fake:coder",
    no_extensions: true,
    storage_opts: [snapshot_every: if(version == "v0.5.3", do: 3, else: 200)]
  )

opts = Daemon.instance_options()
sid = "legacy-fork"

command = fn request_id, cid, name, args ->
  Daemon.execute_command(
    sid,
    %{version: 1, request_id: request_id, conversation_id: cid, command: name, args: args},
    opts
  )
end

{:ok, _} = Daemon.create_session(%{session_id: sid, title: "Legacy fork", cwd: cwd}, opts)
{:ok, _} = command.("root-note", "1", "submit", %{type: "write", content: "Shared note"})
{:ok, %{items: [anchor]}} = Daemon.scan_entries(sid, "1", %{}, opts)

{:ok, %{conversation_id: fork}} =
  command.("fork", "1", "fork", %{at_entry_id: anchor.id})

{:ok, _} = command.("fork-note", fork, "submit", %{type: "write", content: "Fork-only note"})

case version do
  "v0.5.3" ->
    {:ok, _} = Daemon.triage_session(sid, %{tags: ["legacy"]}, opts)
    {:ok, %{session: %{archived: true}}} = Daemon.archive_session(sid, %{}, opts)

  "v0.6.0" ->
    {:ok, _} =
      command.("failed-input", fork, "submit", %{type: "input", content: "Failed prompt"})

    case Daemon.watch_submission(sid, "failed-input", self(), opts) do
      {:ok, {:settled, %{status: "unanswered"}}} ->
        :ok

      {:ok, {:pending, _}} ->
        receive do
          {:submission_settled, %{status: "unanswered"}} -> :ok
        after
          5_000 -> raise "legacy run did not settle"
        end
    end

    # The settlement signal can arrive before the catalog report. Archive to
    # synchronize with the coordinator, then unarchive without waking it.
    {:ok, %{session: %{archived: true}}} = Daemon.archive_session(sid, %{}, opts)

    {:ok, %{session: %{archived: false, needs_attention: false}}} =
      Daemon.archive_session(sid, %{archived: false, needs_attention: false}, opts)

    {:ok, %{session: %{attention: "error", needs_attention: false}}} =
      Daemon.triage_session(sid, %{tags: ["legacy"]}, opts)
end

# Stop the old supervision tree without propagating its shutdown exit to Mix.
Process.flag(:trap_exit, true)
:ok = Supervisor.stop(daemon)
IO.puts("#{version}: fork #{fork}. Keep only catalog/sessions.json and sessions/legacy-fork/.")
