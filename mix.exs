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
        {:ex_gip, path: System.get_env("SPECTRE_GIP_EX_GIP_PATH", "../ex_gip")},
        {:spectre, "== 0.5.0"},
        {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
        {:dialyxir, "~> 1.4", only: :dev, runtime: false}
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp elixirc_paths(:test), do: ["lib", "examples/support"]
  defp elixirc_paths(_), do: ["lib"]
end
