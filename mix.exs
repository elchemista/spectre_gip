defmodule SpectreGIP.MixProject do
  use Mix.Project

  def project do
    [
      app: :spectre_gip,
      version: "0.1.0",
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      dialyzer: [plt_add_apps: [:mnesia]],
      deps: [
        source(:ex_gip, "SPECTRE_GIP_EX_GIP_PATH", "9fa2a6e5a1ce2a3bd79d4f18be137ab74166c466"),
        source(:spectre, "SPECTRE_PATH", "a028dcdd5ff5d5b3cc94a65fdb35ea91642040fa"),
        {:exqlite, "~> 0.43.0", only: :test},
        {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
        {:dialyxir, "~> 1.4", only: :dev, runtime: false}
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp source(app, env, revision) do
    case System.get_env(env) do
      nil -> {app, git: "https://github.com/elchemista/#{app}.git", ref: revision}
      path -> {app, path: Path.expand(path, __DIR__)}
    end
  end

  defp elixirc_paths(:test), do: ["lib", "examples/support"]
  defp elixirc_paths(_), do: ["lib"]
end
