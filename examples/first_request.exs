unless Code.ensure_loaded?(SpectreGIP.Demo.Domain) do
  for file <- ["domain.ex", "stack.ex", "session.ex", "listener.ex"] do
    Code.require_file("support/" <> file, __DIR__)
  end
end

defmodule SpectreGIP.Demo.FirstRequest do
  @moduledoc "Runs both gateways and follows one request from consent to verified result."

  alias ExGIP.{Client, Request}
  alias Spectre.Server
  alias SpectreGIP.Demo.{Domain, Listener, Session}
  alias SpectreGIP.{Discovery, Tool}

  @caller "https://alpha.example"
  @receiver "https://beta.example"
  @subject "operator-1"
  @reference "example"
  @unit "sample-unit"
  @deadline ~U[2030-06-01 12:00:00Z]

  @doc "Starts a local demo that needs no API key or external services."
  @spec run(:confirm | :reject) :: :ok
  def run(decision) do
    Logger.configure(level: :warning)
    {client, receiver} = open_route()
    {:ok, runtime} = Session.start_runtime(%{@subject => client})
    {:ok, server} = Server.start_link(Session.options(runtime, @subject))
    request = sample_request()

    {:ok, interaction} = Server.input(server, "submit #{@reference} #{@unit}")
    :ok = Session.decide(server, interaction, decision, &show_proposal(receiver, request, &1))
    continue_demo(decision, server, client, receiver, request)
  end

  defp continue_demo(:reject, server, client, receiver, request) do
    "Consent refused" = Session.reply(server)
    {:error, :unknown_request} = ExGIP.status(client.gateway, :outbound, @receiver, request.id)
    {:error, :unknown_request} = ExGIP.status(receiver, :inbound, @caller, request.id)
    IO.puts("3. The operator refused consent. Both journals report this reference as unknown.")
  end

  defp continue_demo(:confirm, server, _client, receiver, request) do
    "Submitted" = Session.reply(server)
    IO.puts("The demo operator confirmed the proposal. Alpha sent it to Beta.")

    {:ok, _} = Server.input(server, "observe #{@reference}")

    %{"status" => "received", "sequence" => 1} =
      receipt = server |> Session.reply() |> JSON.decode!()

    IO.puts("3. Beta registered the request. The signed receipt is #{JSON.encode!(receipt)}")

    :ok = ExGIP.put_review(receiver, Request.encode(request), Domain.facts())
    {:ok, %{"status" => "admitted"}} = ExGIP.advance(receiver, @caller, request.id)
    {:ok, %{"status" => "completed"}} = ExGIP.advance(receiver, @caller, request.id)
    IO.puts("4. Beta checked the relationship and its own evidence, then allocated the unit.")

    {:ok, _} = Server.input(server, "activity #{@reference}")
    observation = await_observation(server)
    IO.puts("5. The Spectre Activity verified the signed result #{JSON.encode!(observation)}")
  end

  defp open_route do
    {:ok, _listener, origin, root_certificate} = Listener.start_link(Domain.Service)
    tls = [cacerts: [root_certificate]]
    {:ok, service} = Discovery.fetch(origin, expected_identity: @receiver, transport_opts: tls)

    {:ok, route} =
      Discovery.route(service, "allocation.request", "1.0",
        from: @caller,
        peer: @receiver,
        origin: origin,
        purpose: "capacity_planning",
        relation: %{"id" => "alpha-beta-partners", "generation" => 3},
        evidence_refs: ["attestation-482"],
        transport_options: [transport_opts: tls]
      )

    true = Map.new(Session.config()) == Map.new(route.stack)
    IO.puts("1. Alpha discovered #{route.stack[:capability]} in Beta's Service Card over HTTPS.")

    keys = Domain.keys()
    common = [store: :ets, manifests: route.manifests, payload_schemas: route.payload_schemas]
    {:ok, caller} = ExGIP.start_link(Domain.options(@caller, keys, System.tmp_dir!(), common))

    receiver_options = Keyword.put(common, :name, Domain.Service)

    {:ok, receiver} =
      ExGIP.start_link(Domain.options(@receiver, keys, System.tmp_dir!(), receiver_options))

    :ok = ExGIP.put_relation(receiver, Domain.relation())
    {Client.new(caller, route.transport), receiver}
  end

  defp sample_request do
    Tool.build_request(
      Session.config(),
      @subject,
      %{"request_ref" => @reference, "input" => %{"unit_ref" => @unit}},
      @deadline
    )
  end

  defp show_proposal(receiver, request, material) do
    {:error, :unknown_request} = ExGIP.status(receiver, :inbound, @caller, request.id)
    IO.puts("2. GAM shows what Alpha plans to send and waits for the operator's decision.")
    IO.puts(material["rendered_payload"])
  end

  defp await_observation(server) do
    receive do
      {Server, ^server,
       {:activity, _,
        {:completed,
         %{
           "status" => "completed",
           "sequence" => 3,
           "output" => %{"allocation_ref" => "ref-sample-unit"}
         } = outcome}}} ->
        outcome
    after
      5_000 -> raise "The observation activity did not report the expected verified allocation"
    end
  end
end

case System.argv() do
  [] -> SpectreGIP.Demo.FirstRequest.run(:confirm)
  ["--reject"] -> SpectreGIP.Demo.FirstRequest.run(:reject)
  _ -> Mix.raise("Usage: mix run examples/first_request.exs [--reject]")
end
