defmodule SpectreGIP.Demo.Listener do
  @moduledoc "Serves the sample public contracts and hands signed packets to the gateway."
  @behaviour Plug

  alias ExGIP.Service.Card
  alias SpectreGIP.Demo.Domain.Service

  @manifest "/.well-known/gip-manifest"

  @doc "Starts an HTTPS listener and returns its origin and the sample trust anchor."
  @spec start_link(GenServer.server()) :: {:ok, pid(), String.t(), binary()}
  def start_link(gateway) do
    key_options = [digest: :sha256, key: {:rsa, 2048, 65_537}]
    root = :public_key.pkix_test_root_cert(~c"Spectre GIP demo CA", key_options)
    loopback_san = {:Extension, {2, 5, 29, 17}, false, [{:iPAddress, <<127, 0, 0, 1>>}]}

    certificate =
      :public_key.pkix_test_data(%{root: root, peer: [extensions: [loopback_san]] ++ key_options})

    {:ok, listener} =
      Bandit.start_link(
        plug: {__MODULE__, gateway: gateway},
        ip: {127, 0, 0, 1},
        port: 0,
        scheme: :https,
        startup_log: false,
        thousand_island_options: [
          transport_options: [cert: certificate[:cert], key: certificate[:key]]
        ]
      )

    {:ok, {{127, 0, 0, 1}, port}} = ExGIP.HTTP.address(listener)
    {:ok, listener, "https://127.0.0.1:#{port}", root.cert}
  end

  @impl Plug
  def init(opts), do: ExGIP.Plug.init(opts)

  @impl Plug
  def call(%{method: "GET", request_path: path} = conn, gateway) do
    case published_document(conn, path) do
      nil -> ExGIP.Plug.call(conn, gateway)
      document -> send_document(conn, document)
    end
  end

  def call(conn, gateway), do: ExGIP.Plug.call(conn, gateway)

  defp published_document(_conn, "/.well-known/gip-service.json") do
    interfaces = [
      %{"protocol" => "gip", "transport" => "https", "url" => "/gip"},
      %{"protocol" => "gip", "transport" => "websocket", "url" => "/gip/ws"}
    ]

    Card.build(Service, manifest: @manifest, interfaces: interfaces)
  end

  defp published_document(conn, @manifest) do
    on_listener = &to_loopback(conn, &1)

    Service.manifest()
    |> update_in(["endpoint", "url"], on_listener)
    |> update_in(["capabilities", Access.all(), "input"], on_listener)
    |> update_in(["capabilities", Access.all(), "output"], on_listener)
  end

  defp published_document(conn, "/schemas/" <> _ = path) do
    Service.schemas()
    |> Enum.find(&(URI.parse(&1["$id"]).path == path))
    |> then(fn
      nil -> nil
      schema -> Map.update!(schema, "$id", &to_loopback(conn, &1))
    end)
  end

  defp published_document(_conn, _path), do: nil

  # The sample uses a temporary TCP port. Serve each contract on that same origin.
  defp to_loopback(conn, url), do: "https://127.0.0.1:#{conn.port}" <> URI.parse(url).path

  defp send_document(conn, document) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, JSON.encode!(document))
  end
end
