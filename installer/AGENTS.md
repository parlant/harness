# H Setup Archive (`installer`)

- `:h_setup` is a **zero-runtime-dependency** Mix archive (`elixir: "~> 1.18"`), using only Erlang/Elixir stdlib (`:crypto`, `:public_key`, `:inets`, `:ssl`, `JSON`); `:ex_doc` is `only: :docs`. Never add Hex runtime or `:dev`/:test dependencies here.
- Run checks with `cwd` set to `installer` and `MIX_BUILD_PATH=/private/tmp/<unique-installer-build>`: `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix test`, and `MIX_ENV=docs mix docs --warnings-as-errors`.
