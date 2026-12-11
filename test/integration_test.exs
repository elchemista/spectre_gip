defmodule SpectreGIP.IntegrationTest do
  use ExUnit.Case, async: true

  alias ExGIP.{Client, Request, Transport}
  alias Spectre.{Integration, Server}
  alias Spectre.Server.Context
  alias Spectre.Stack.Installable
  alias SpectreGIP.Demo.{Agent, Listener, Session}
  alias SpectreGIP.Demo.Domain, as: Example
  alias SpectreGIP.{Discovery, Observer, Package, Tool}

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @subject "operator-1"
  @other_subject "operator-2"
  @expiry ~U[2030-06-01 12:00:00Z]
  @moduletag tmp_dir: System.pid()

  setup %{tmp_dir: directory} do
    keys = Example.keys()

    beta = gateway(Example.options(@beta, keys, directory, store: :ets))
    :ok = ExGIP.put_relation(beta, Example.relation())

    alpha = gateway(Example.options(@alpha, keys, directory, store: :ets))
    client = Client.new(alpha, {Transport.Local, beta})
    runtime = runtime(%{@subject => client, @other_subject => client})
    server = server(runtime, @subject)

    %{alpha: alpha, beta: beta, keys: keys, runtime: runtime, server: server}
  end

  test "requires actual GAM consent before sending, then observes the receiver's independent decision",
       c do
    ref = "alpha-consent"
    request = approve_receiver(c.beta, ref, "sample-unit")
    {:ok, interaction} = Server.input(c.server, "submit #{ref} sample-unit")

    Session.decide(c.server, interaction, :confirm, fn material ->
      assert is_binary(material["presentation_ref"])
      assert material["rendered_payload"] =~ @beta
      assert material["rendered_payload"] =~ "capacity_planning"
      assert {:error, :unknown_request} = ExGIP.status(c.beta, :inbound, @alpha, request.id)
    end)

    assert Session.reply(c.server) == "Submitted"
    assert {:ok, %{"status" => "received"}} = ExGIP.status(c.beta, :inbound, @alpha, request.id)

    assert %{"sequence" => 1, "status" => "received"} = observe(c.server, ref)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, request.id)

    assert %{
             "sequence" => 3,
             "status" => "completed",
             "output" => %{"allocation_ref" => "ref-sample-unit"}
           } = observe(c.server, ref)
  end

  test "rejecting the presentation leaves both GIP gateways without a request", c do
    ref = "rejected"
    request = prepare(@subject, ref, "sample-unit")
    {:ok, interaction} = Server.input(c.server, "submit #{ref} sample-unit")
    :ok = Session.decide(c.server, interaction, :reject)
    assert Session.reply(c.server) == "Consent refused"
    assert {:error, :unknown_request} = ExGIP.status(c.beta, :inbound, @alpha, request.id)
    assert {:error, :unknown_request} = ExGIP.status(c.alpha, :outbound, @beta, request.id)
  end

  test "a second subject cannot observe another subject's interaction by reference", c do
    ref = "shared-label"
    request = approve_receiver(c.beta, ref, "sample-unit")
    submit(c.server, ref, "sample-unit")

    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, request.id)

    other_server = server(c.runtime, @other_subject)
    assert observe(other_server, ref) == "Observation unavailable"
    assert %{"status" => "completed"} = observe(c.server, ref)
    refute request.id == Tool.handle(Session.config(), @other_subject, ref).id
  end

  test "approved GIP submission cannot waive policy at Beta", c do
    ref = "revoked"
    request = approve_receiver(c.beta, ref, "sample-unit")
    submit(c.server, ref, "sample-unit")
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)

    :ok =
      ExGIP.put_relation(c.beta, Map.put(Example.relation(), "state", "closed"))

    assert {:ok, %{"status" => "declined", "reason" => "inactive_relation"}} =
             ExGIP.advance(c.beta, @alpha, request.id)

    assert %{"status" => "declined", "reason" => "inactive_relation"} = observe(c.server, ref)
  end

  test "a supervised observation Activity reads the same verified journal", c do
    ref = "supervised"
    request = approve_receiver(c.beta, ref, "sample-unit")
    submit(c.server, ref, "sample-unit")

    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, request.id)

    server = c.server
    {:ok, _} = Server.input(server, "activity #{ref}")
    assert_receive {Server, ^server, {:activity, %{ref: activity_ref}, :started}}, 5_000

    assert_receive {Server, ^server,
                    {:activity, %{ref: ^activity_ref},
                     {:completed, %{"status" => "completed", "sequence" => 3}}}},
                   5_000
  end

  test "the observation Activity reports invalid input and a missing observation as failures" do
    ctx = %Context{}

    assert %{commands: [%{kind: :fail_activity, args: [:invalid_request_ref]}]} =
             Observer.handle_start(%{}, ctx)

    assert %{commands: [%{kind: :fail_activity, args: [:observation_unavailable]}]} =
             Observer.handle_result(:observed, {:error, :observation_unavailable}, ctx)
  end

  test "GAM confirmation cannot override Alpha's current disclosure policy", %{
    beta: beta,
    tmp_dir: dir,
    keys: keys
  } do
    denied_dir = Path.join(dir, "denied")
    File.mkdir!(denied_dir)

    alpha =
      gateway(
        Example.options(@alpha, keys, denied_dir, store: :ets, context: %{peers: []}),
        :denied
      )

    client = Client.new(alpha, {Transport.Local, beta})
    own_runtime = runtime(%{@subject => client}, :denied_runtime)
    denied_server = server(own_runtime, @subject, :denied_server)
    ref = "disclosure-denied"
    request = prepare(@subject, ref, "sample-unit")
    {:ok, interaction} = Server.input(denied_server, "submit #{ref} sample-unit")
    :ok = Session.decide(denied_server, interaction, :confirm)
    assert Session.reply(denied_server) == "Submission refused"
    assert {:error, :unknown_request} = ExGIP.status(beta, :inbound, @alpha, request.id)
  end

  test "imports signed service routes, submits over HTTPS and observes over WSS", c do
    {:ok, listener, origin, ca} = Listener.start_link(c.beta)
    Process.unlink(listener)
    on_exit(fn -> Supervisor.stop(listener) end)

    assert {:ok, service} =
             Discovery.fetch(origin, expected_identity: @beta, transport_opts: [cacerts: [ca]])

    assert {:ok, %{status: 404}} =
             Req.get(origin <> "/schemas/unpublished.json",
               connect_options: [transport_opts: [cacerts: [ca]]]
             )

    route_options = [peer: @beta, origin: origin] ++ Map.to_list(Map.new(Session.config()))

    assert_untrusted_route_options(service, route_options)

    assert {:ok, http_route} =
             Discovery.route(
               service,
               "allocation.request",
               "1.0",
               route_options ++ [transport_options: [transport_opts: [cacerts: [ca]]]]
             )

    websocket_first = %{service | interfaces: Enum.reverse(service.interfaces)}

    assert {:ok, websocket_route} =
             Discovery.route(
               websocket_first,
               "allocation.request",
               "1.0",
               route_options ++ [transport_options: [cacerts: [ca]]]
             )

    assert Map.new(http_route.stack) == Map.new(Session.config())
    assert http_route.manifests == [service.manifest]
    assert Enum.sort(http_route.payload_schemas) == Enum.sort(service.schemas)
    assert {Transport.HTTP, _} = http_route.transport
    assert {Transport.WebSocket, _} = websocket_route.transport

    caller =
      gateway(
        Example.options(@alpha, c.keys, c.tmp_dir,
          store: :ets,
          manifests: http_route.manifests,
          payload_schemas: http_route.payload_schemas
        ),
        :advertised_contracts
      )

    http = Client.new(caller, http_route.transport)
    socket = Client.new(caller, websocket_route.transport)

    http_runtime = runtime(%{@subject => http}, :http_runtime)
    websocket_runtime = runtime(%{@subject => socket}, :socket_runtime)
    sending_server = server(http_runtime, @subject, :http_conversation)
    observing_server = server(websocket_runtime, @subject, :socket_conversation)

    ref = "multi-carrier"
    request = approve_receiver(c.beta, ref, "sample-unit")
    submit(sending_server, ref, "sample-unit")
    assert {:ok, %{"status" => "received"}} = ExGIP.status(c.beta, :inbound, @alpha, request.id)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert %{"status" => "completed", "sequence" => 3} = observe(observing_server, ref)
  end

  defp assert_untrusted_route_options(service, route_options) do
    assert {:error, :no_trusted_native_interface} =
             Discovery.route(
               service,
               "allocation.request",
               "1.0",
               Keyword.put(route_options, :origin, @beta)
             )

    assert {:error, :unexpected_peer} =
             Discovery.route(%{service | card: %{}}, "allocation.request", "1.0", route_options)

    for opts <- [
          [origin: nil],
          [peer: @alpha],
          [from: nil],
          [from: @beta],
          [relation: %{"id" => "alpha-beta-partners", "generation" => 9_007_199_254_740_992}],
          [evidence_refs: [123]]
        ] do
      assert {:error, _} =
               Discovery.route(
                 service,
                 "allocation.request",
                 "1.0",
                 Keyword.merge(route_options, opts)
               )
    end

    rest_only = %{service | interfaces: [%{"protocol" => "rest"}]}

    assert {:error, :no_trusted_native_interface} =
             Discovery.route(rest_only, "allocation.request", "1.0", route_options)

    assert {:error, :capability_not_advertised} =
             Discovery.route(service, "allocation.request", "2.0", route_options)

    missing_caps = update_in(service.card, &Map.delete(&1, "capabilities"))

    assert {:error, :capability_not_advertised} =
             Discovery.route(missing_caps, "allocation.request", "1.0", route_options)
  end

  test "the registered effect rejects a changed approval binding or missing subject scope" do
    config = Map.new(Session.config())

    assert {:ok, %{id: :gip}} = Installable.verify(Package)
    assert %Integration{} = config |> Package.integration() |> Integration.validate!()

    assert %{gip_submit: %{side_effect: :idempotent, partition: [:subject]}} =
             Package.effects(config)

    input = %{
      request_ref: "prepared",
      input: %{"unit_ref" => "sample-unit"},
      expires_at: "2030-06-01T12:00:00Z"
    }

    assert {:ok, args} = Tool.prepare(:submit, input, %{config: config})
    assert {:error, :invalid_request_ref} = Tool.prepare(:observe, %{request_ref: 123}, %{})
    assert {:ok, installation} = Spectre.Stack.installation(Agent, :gip)

    assert {:error, :invalid_gip_clients} =
             Package.child_specs(installation, clients: [{@subject, :bad}])

    assert {:error, :invalid_gip_clients} =
             Package.child_specs(installation, clients: %{@subject => :bad})

    assert {:error, :observation_unavailable} = Tool.invoke(:observe, %{}, %{})

    assert {:error, :definitive_no_effect, :missing_execution_scope} =
             Tool.execute_effect(:submit, args, %{})

    for binding <- [config, %{config | purpose: "different-purpose"}] do
      assert {:error, :definitive_no_effect, :missing_execution_scope} =
               Tool.execute_effect(:submit, args, %{effect_config: binding})
    end
  end

  test "a repeated approved proposal resolves to the same GIP request and effect", c do
    ref = "stable-reference"
    request = approve_receiver(c.beta, ref, "sample-unit")
    submit(c.server, ref, "sample-unit")
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"} = outcome} = ExGIP.advance(c.beta, @alpha, request.id)
    submit(c.server, ref, "sample-unit")
    assert {:ok, ^outcome} = ExGIP.advance(c.beta, @alpha, request.id)
    assert %{"status" => "completed", "sequence" => 3} = observe(c.server, ref)
  end

  defmodule LostAcknowledgement do
    @moduledoc false
    @behaviour ExGIP.Transport

    @impl true
    @spec exchange(binary(), GenServer.server()) ::
            {:ok, :accepted | binary()} | {:error, term()}
    def exchange(bytes, gateway) do
      case ExGIP.dispatch(gateway, bytes) do
        {:ok, :accepted} -> {:error, :link_interrupted}
        response -> response
      end
    end
  end

  test "equal subject and reference in two tenants produce independent proposals", c do
    client = Client.new(c.alpha, {Transport.Local, c.beta})
    keys = [{"a", @subject}, {"b", @subject}]
    runtime = runtime(Map.new(keys, &{&1, client}), :tenants)

    [first, second] =
      for {tenant, subject} <- keys do
        options = Session.options(runtime, subject)
        options = Keyword.put(options, :identity, %{subject: subject, tenant: tenant})
        start_supervised!(Supervisor.child_spec({Server, options}, id: tenant))
      end

    submit(first, "one", "first")
    assert observe(second, "one") != %{"status" => "received", "sequence" => 1}
    submit(second, "one", "second")
    [a, b] = Enum.map(keys, &Tool.handle(Session.config(), &1, "one"))
    refute a.id == b.id

    for h <- [a, b] do
      assert {:ok, %{"status" => "received"}} = ExGIP.status(c.beta, :inbound, @alpha, h.id)
    end

    assert :error = SpectreGIP.Scope.key(%{subject: @subject, tenant: nil})
    assert :error = SpectreGIP.Scope.key(%{subject: @subject, organization: "a", org: "b"})
  end

  test "reconciles an accepted proposal after the carrier loses its acknowledgement", c do
    client = Client.new(c.alpha, {LostAcknowledgement, c.beta})
    lossy_runtime = runtime(%{@subject => client}, :lossy_runtime)

    reviewer =
      Task.async(fn ->
        receive do
          {:review, server, duty, receipt} ->
            Spectre.GAM.resolve_duty(server, duty, :ratify, supporting_refs: [receipt])
        after
          20_000 -> :expired
        end
      end)

    options =
      Session.options(lossy_runtime, @subject)
      |> Keyword.put(:identity, %{subject: @subject, conversation: "lossy"})
      |> Keyword.update!(
        :gam,
        &Keyword.merge(&1,
          storage: {:disk, Path.join(c.tmp_dir, "agent")},
          reviewer: [identity: %{subject: "independent-reviewer"}, consumer: reviewer.pid]
        )
      )

    child = Supervisor.child_spec({Server, options}, id: :lossy_conversation)
    lossy_server = start_supervised!(child)

    ref = "lost-ack"
    request = approve_receiver(c.beta, ref, "sample-unit")
    {:ok, interaction} = Server.input(lossy_server, "submit #{ref} sample-unit")
    :ok = Session.decide(lossy_server, interaction, :confirm)

    assert Session.reply(lossy_server) == "Check delivery"
    assert {:ok, before} = Server.gam_view(lossy_server)
    assert %{attempt_ref: attempt} = Enum.find(before.outcomes, &(&1.status == :ambiguous))

    stop_supervised!(:lossy_conversation)
    lossy_server = start_supervised!(child)

    assert {:ok, %{status: :succeeded, attempt_ref: ^attempt} = receipt} =
             Spectre.GAM.reconcile(lossy_server, attempt)

    assert {:ok, ^receipt} = Spectre.GAM.reconcile(lossy_server, attempt)
    assert {:ok, after_lookup} = Server.gam_view(lossy_server)
    assert after_lookup.attempts == before.attempts
    assert [%{status: :open} = duty] = after_lookup.duties

    assert {:error, :untrusted_reviewer_transport} =
             Spectre.GAM.resolve_duty(lossy_server, duty.ref, :ratify,
               supporting_refs: [receipt.ref]
             )

    send(reviewer.pid, {:review, lossy_server, duty.ref, receipt.ref})
    assert {:ok, %{primary: %{decision: %{outcome: :admitted}}}} = Task.await(reviewer, 5000)
    assert {:ok, %{duties: [%{status: :disposed}]}} = Server.gam_view(lossy_server)
    assert {:ok, %{"status" => "received"}} = ExGIP.status(c.beta, :inbound, @alpha, request.id)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert {:ok, %{"status" => "completed"}} = ExGIP.advance(c.beta, @alpha, request.id)
    assert %{"status" => "completed", "sequence" => 3} = observe(lossy_server, ref)
  end

  defmodule ObservationReply do
    @moduledoc false
    @behaviour ExGIP.Transport

    @impl true
    @spec exchange(binary(), ExGIP.Transport.response()) :: ExGIP.Transport.response()
    def exchange(_bytes, response), do: response
  end

  test "retains the last verified observation through transport failure", c do
    ref = "offline"
    submit(c.server, ref, "sample-unit")
    assert %{"status" => "received", "sequence" => 1} = observe(c.server, ref)

    unsent = prepare(@subject, "not-delivered", "sample-unit")
    assert {:ok, _} = ExGIP.send_request(c.alpha, Request.encode(unsent))
    assert %{"status" => "pending"} = observe(c.server, "not-delivered")

    for {id, response, expected} <- [
          {:disconnected, {:error, {:connection, :closed}},
           %{"status" => "received", "sequence" => 1}},
          {:timed_out, {:error, :timeout}, %{"status" => "received", "sequence" => 1}},
          {:invalid_reply, {:ok, "invalid packet"}, "Observation unavailable"}
        ] do
      client = Client.new(c.alpha, {ObservationReply, response})
      observing_server = server(runtime(%{@subject => client}, {:runtime, id}), @subject, id)
      assert observe(observing_server, ref) == expected
      assert observe(observing_server, "unknown-ref") == "Observation unavailable"
      assert observe(observing_server, "not-delivered") == "Observation unavailable"
    end
  end

  test "invalid references, extra authority fields and invalid deadlines never become proposals" do
    asserts = [
      %{request_ref: "../../foreign", input: %{}, expires_at: "2030-01-01T12:00:00Z"},
      %{request_ref: "local", input: %{}, expires_at: "2030-01-01T12:00:00Z", to: "other"},
      %{request_ref: "local", input: %{}, expires_at: "no-time"},
      %{
        request_ref: "local",
        input: %{"unit" => {"in", "tuple"}},
        expires_at: "2030-01-01T12:00:00Z"
      },
      %{request_ref: "local", input: %{"unit" => 1, unit: 2}, expires_at: "2030-01-01T12:00:00Z"}
    ]

    for payload <- asserts do
      assert {:error, :invalid_request_arguments} =
               Tool.prepare(:submit, payload, %{config: Session.config()})
    end
  end

  defp submit(server, ref, unit) do
    {:ok, interaction} = Server.input(server, "submit #{ref} #{unit}")
    :ok = Session.decide(server, interaction, :confirm)
    assert Session.reply(server) == "Submitted"
  end

  defp observe(server, ref) do
    {:ok, _} = Server.input(server, "observe #{ref}")
    response = Session.reply(server)

    case JSON.decode(response) do
      {:ok, observation} -> observation
      {:error, _} -> response
    end
  end

  defp approve_receiver(beta, ref, unit) do
    request = prepare(@subject, ref, unit)
    :ok = ExGIP.put_review(beta, Request.encode(request), Example.facts())
    request
  end

  defp prepare(subject, ref, unit) do
    Tool.build_request(
      Session.config(),
      subject,
      %{"request_ref" => ref, "input" => %{"unit_ref" => unit}},
      @expiry
    )
  end

  defp gateway(options, id \\ nil) do
    start_supervised!(Supervisor.child_spec({ExGIP, options}, id: id || options[:owner]))
  end

  defp runtime(clients, id \\ :stack) do
    start_supervised!(%{id: id, start: {Session, :start_runtime, [clients]}, type: :supervisor})
  end

  defp server(runtime, subject, id \\ nil) do
    options = Session.options(runtime, subject)

    options =
      Keyword.update!(options, :identity, &Map.put(&1, :conversation, to_string(id || subject)))

    start_supervised!(Supervisor.child_spec({Server, options}, id: id || subject))
  end
end
