defmodule SpectreGIP.Scope do
  @moduledoc false

  @spec key(map()) :: {:ok, SpectreGIP.Tool.scope()} | :error
  def key(%{subject: subject} = identity) do
    with false <- Enum.any?(~w(tenant organization org subject), &Map.has_key?(identity, &1)),
         {:ok, tenant} <- component(identity, :tenant),
         {:ok, organization} <- component(identity, :organization),
         {:ok, org} <- component(identity, :org),
         true <- is_nil(org) or is_nil(organization) or org == organization,
         true <- valid?(subject) and is_binary(subject) do
      {:ok, scope(tenant, organization || org, subject)}
    else
      _ -> :error
    end
  end

  def key(_), do: :error

  defp component(identity, name) do
    case Map.fetch(identity, name) do
      :error -> {:ok, nil}
      {:ok, value} when is_binary(value) and value != "" -> {:ok, value}
      _ -> :error
    end
  end

  defp scope(nil, nil, subject), do: subject
  defp scope(tenant, nil, subject), do: {tenant, subject}
  defp scope(nil, org, subject), do: {:organization, org, subject}
  defp scope(tenant, org, subject), do: {tenant, org, subject}

  @spec valid?(term()) :: boolean()
  def valid?({tenant, subject}), do: names?([tenant, subject])
  def valid?({:organization, org, subject}), do: names?([org, subject])
  def valid?({tenant, org, subject}), do: names?([tenant, org, subject])
  def valid?(name), do: names?([name])

  defp names?(names), do: Enum.all?(names, &(is_binary(&1) and &1 != ""))

  @spec wire(SpectreGIP.Tool.scope()) :: String.t() | list()
  def wire({tenant, subject}), do: ["tenant", tenant, subject]
  def wire({:organization, org, subject}), do: ["organization", org, subject]
  def wire({tenant, org, subject}), do: ["tenant", tenant, "organization", org, subject]
  def wire(subject), do: subject
end
