defmodule SpectreGIP.Discovery do
  @moduledoc """
  Imports a service and prepares its signed GIP route for a Spectre host.

  The host supplies the expected peer identity, an approved transport origin,
  and the caller's relationship and purpose. It configures local trust and the
  Spectre Stack before allowing an agent to submit proposals.
  """

  alias ExGIP.Service.Discovery, as: ServiceDiscovery
  alias ExGIP.Transport.{HTTP, WebSocket}

  @native_transports %{"https" => {"https", HTTP}, "websocket" => {"wss", WebSocket}}

  @typedoc "Card, manifest, contracts and resolved interfaces returned by ExGIP discovery."
  @type service :: %{
          card: map(),
          manifest: map(),
          schemas: [map()],
          interfaces: [map()]
        }

  @typedoc "Options for the Stack, the carrier and the caller gateway's contract catalog."
  @type route :: %{
          stack: keyword(),
          transport: ExGIP.Transport.t(),
          manifests: [map()],
          payload_schemas: [map()]
        }

  @doc "Fetches the Service Card and its related contracts using ExGIP discovery."
  @spec fetch(String.t(), keyword()) :: {:ok, service()} | {:error, term()}
  def fetch(origin, opts \\ []), do: ServiceDiscovery.fetch(origin, opts)

  @doc """
  Prepares a versioned advertised capability for installation.

  Set `:peer` to the canonical identity and `:origin` to the HTTPS origin that
  the host has approved for sending signed packets. Supply `:from`, `:purpose`
  and `:relation` from local configuration. `:evidence_refs` defaults to `[]`.
  The first approved compatible carrier in the Service Card order is selected.
  `:transport_options` configures the transport without changing its endpoint.
  """
  @spec route(service(), String.t(), String.t(), keyword()) :: {:ok, route()} | {:error, atom()}
  def route(service, id, version, opts) do
    with {:ok, peer} <- verified_peer(service, opts),
         {:ok, cap} <- advertised_capability(service, id, version),
         {:ok, stack} <- stack_binding(peer, cap, opts),
         {:ok, transport} <- transport(service.interfaces, opts) do
      {:ok,
       %{
         stack: stack,
         transport: transport,
         manifests: [service.manifest],
         payload_schemas: service.schemas
       }}
    end
  end

  defp verified_peer(%{card: %{"id" => peer}, manifest: %{"identity" => %{"id" => peer}}}, opts) do
    if opts[:peer] == peer, do: {:ok, peer}, else: {:error, :unexpected_peer}
  end

  defp verified_peer(_, _), do: {:error, :unexpected_peer}

  defp advertised_capability(service, id, version) do
    matches? = &match?(%{"id" => ^id, "version" => ^version}, &1)

    with true <- Enum.any?(service.card["capabilities"], matches?),
         %{} = cap <- Enum.find(service.manifest["capabilities"], matches?) do
      {:ok, cap}
    else
      _ -> {:error, :capability_not_advertised}
    end
  end

  defp stack_binding(peer, capability, opts) do
    from = opts[:from]
    purpose = opts[:purpose]
    refs = Keyword.get(opts, :evidence_refs, [])

    with true <- valid_identity?(from),
         true <- purpose in capability["governance"]["purposes"],
         %{"id" => id, "generation" => generation} = relation <- opts[:relation],
         true <-
           map_size(relation) == 2 and token?(id) and is_integer(generation) and generation > 0,
         true <- is_list(refs) and Enum.all?(refs, &token?/1) and Enum.uniq(refs) == refs do
      {:ok,
       [
         from: from,
         to: peer,
         capability: capability["id"] <> "@" <> capability["version"],
         purpose: purpose,
         relation: relation,
         evidence_refs: refs
       ]}
    else
      _ -> {:error, :invalid_stack_binding}
    end
  end

  defp transport(interfaces, opts) do
    transport_opts = Keyword.get(opts, :transport_options, [])

    with true <- Keyword.keyword?(transport_opts),
         {:ok, %{path: path} = origin} when path in [nil, "", "/"] <- url(opts[:origin], "https"),
         {module, endpoint} <-
           Enum.find_value(interfaces, &native_endpoint(&1, authority(origin))) do
      {:ok, {module, Keyword.put(transport_opts, :url, endpoint)}}
    else
      _ -> {:error, :no_trusted_native_interface}
    end
  end

  defp native_endpoint(
         %{"protocol" => "gip", "transport" => mode, "url" => endpoint} = iface,
         origin
       ) do
    with "gip.detached.v1" <- Map.get(iface, "profile", "gip.detached.v1"),
         {scheme, module} <- @native_transports[mode],
         {:ok, uri} <- url(endpoint, scheme),
         true <- authority(uri) == origin do
      {module, endpoint}
    else
      _ -> nil
    end
  end

  defp native_endpoint(_, _), do: nil

  defp url(value, scheme) when is_binary(value) do
    case URI.new(value) do
      {:ok, %URI{scheme: ^scheme, host: host, userinfo: nil, query: nil, fragment: nil} = uri}
      when is_binary(host) and host != "" ->
        {:ok, uri}

      _ ->
        {:error, :invalid_url}
    end
  end

  defp url(_, _), do: {:error, :invalid_url}

  defp authority(uri), do: {String.downcase(uri.host), uri.port || 443}

  defp valid_identity?(value) when is_binary(value),
    do: Regex.match?(~r/\Ahttps:\/\/[a-z0-9]+([.-][a-z0-9]+)*\z/, value)

  defp valid_identity?(_), do: false

  defp token?(value) when is_binary(value),
    do: Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z/, value)

  defp token?(_), do: false
end
