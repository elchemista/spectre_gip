defmodule SpectreGIP.RefundRecoveryTest do
  use ExUnit.Case, async: true
  alias ExGIP.{Client, Request}
  alias Spectre.{GAM, Server}
  alias SpectreGIP.Demo.{Domain, Session}
  alias SpectreGIP.Tool

  @alpha "https://alpha.example"
  @beta "https://beta.example"
  @expiry ~U[2030-06-01 12:00:00Z]

  defmodule Payments do
    @moduledoc false
    use ExGIP.Service
    identity("https://beta.example", name: "Fixture payments")

    capability "booking.refund" do
      description("Refund a booking in EUR cents")

      input(%{
        type: "object",
        properties: %{
          booking: %{type: "string", minLength: 1},
          cents: %{type: "integer", minimum: 1},
          currency: %{type: "string", enum: ["EUR"]}
        },
        required: ["booking", "cents", "currency"],
        additionalProperties: false
      })

      output(%{
        type: "object",
        properties: %{refund_ref: %{type: "string", minLength: 1}},
        required: ["refund_ref"],
        additionalProperties: false
      })

      governance do
        purpose(:refund)
        relation("resource.partner")
        effect("booking.refunded")
        evidence(["resource.verified"])
        approval(:conditional)
      end
    end
  end

  defmodule Provider do
    @moduledoc false
    @behaviour ExGIP.Governance
    @impl true
    def disclose?(doc, context),
      do:
        doc["to"] in context.peers and
          (doc["type"] in ["outcome", "event_request"] or doc["purpose"] == "refund")

    @impl true
    def execute(_, _, _), do: :external
  end

  defmodule LoseReply do
    @moduledoc false
    @behaviour ExGIP.Transport
    @impl true
    def exchange(bytes, gateway) do
      case ExGIP.dispatch(gateway, bytes) do
        {:ok, :accepted} -> {:error, :link_interrupted}
        reply -> reply
      end
    end
  end

  defmodule Stack do
    use Spectre.Stack

    install(SpectreGIP.Package,
      from: "https://alpha.example",
      to: "https://beta.example",
      capability: "booking.refund@1.0",
      purpose: "refund",
      relation: %{"id" => "alpha-beta-partners", "generation" => 3},
      evidence_refs: ["attestation-482"]
    )
  end

  defmodule App do
    use Spectre.Server

    def handle_flow({:refund, :request}, _, ctx) do
      call_tool(
        ctx,
        {:gip, :submit},
        %{
          request_ref: "YAT-42",
          input: %{"booking" => "YAT-42", "cents" => 6000, "currency" => "EUR"},
          expires_at: "2030-06-01T12:00:00Z"
        },
        on_result: :refund
      )
    end

    def handle_flow(key, input, ctx), do: super(key, input, ctx)

    def handle_result(:refund, {:governed, %{outcome: %{status: :ambiguous}}}, ctx),
      do: respond(ctx, "Check delivery")

    def handle_result(tag, result, ctx), do: super(tag, result, ctx)
  end

  defmodule BookingAgent do
    use Spectre.Agent, stack: Stack, server: App
    router(strategies: [:regex])

    flow :refund do
      on(:request, regex: ~r/^refund$/)
    end
  end

  @tag :tmp_dir
  test "YAT refund in cents survives a lost ack and provider restart", %{tmp_dir: dir} do
    keys = Domain.keys()

    options = [
      manifests: [Payments.manifest()],
      payload_schemas: Payments.schemas(),
      adapter: Provider
    ]

    alpha_opts = Domain.options(@alpha, keys, dir, options)
    beta_opts = Domain.options(@beta, keys, dir, [external_worker: self()] ++ options)
    alpha = start_supervised!({ExGIP, alpha_opts}, id: :alpha)
    beta = start_supervised!({ExGIP, beta_opts}, id: :beta)
    :ok = ExGIP.put_relation(beta, Domain.relation())
    client = Client.new(alpha, {LoseReply, beta})
    clients = %{{"hotel", "operator"} => client}

    runtime =
      start_supervised!(%{
        id: :stack,
        start:
          {Spectre.Stack.Runtime, :start_link, [Stack, [packages: [gip: [clients: clients]]]]},
        type: :supervisor
      })

    rule = [
      confirm: true,
      meter: :refunds,
      amount: {:field, ["input", "cents"]},
      require_fields: %{["input", "currency"] => "EUR"},
      max_amount: 8000,
      risk: "Refund"
    ]

    opts = [
      agent: BookingAgent,
      consumer: self(),
      identity: %{tenant: "hotel", subject: "operator"},
      stack_runtime: runtime,
      gam: [
        storage: {:disk, Path.join(dir, "root")},
        meters: %{refunds: 10_000},
        operations: %{gip_submit: rule}
      ]
    ]

    server = start_supervised!({Server, opts})
    {:ok, install} = Spectre.Stack.installation(BookingAgent, :gip)

    args = %{
      "request_ref" => "YAT-42",
      "input" => %{"booking" => "YAT-42", "cents" => 6000, "currency" => "EUR"}
    }

    request = Tool.build_request(install.config, {"hotel", "operator"}, args, @expiry)
    :ok = ExGIP.put_review(beta, Request.encode(request), Domain.facts())
    {:ok, interaction} = Server.input(server, "refund")

    :ok =
      Session.decide(server, interaction, :confirm, fn material ->
        assert material["rendered_payload"] =~ "Refunds: 6000"
        assert ExGIP.store_stats(beta).requests == 0
      end)

    assert Session.reply(server) == "Check delivery"
    assert {:ok, before} = Server.gam_view(server)
    ambiguous = Enum.find(before.outcomes, &(&1.status == :ambiguous))
    act = Enum.find(before.acts, &(&1.ref == ambiguous.act_ref))
    assert act.consequence["meter_requests"] == %{"refunds" => 6000}
    assert {:ok, %{status: :succeeded}} = GAM.reconcile(server, ambiguous.attempt_ref)
    assert {:ok, %{"status" => "received"}} = ExGIP.status(beta, :inbound, @alpha, request.id)
    assert {:ok, %{"status" => "admitted"}} = ExGIP.advance(beta, @alpha, request.id)

    assert {:ok, %{effect_id: key, request: frozen}} =
             ExGIP.release_external(beta, @alpha, request.id)

    assert frozen["input"] == args["input"]
    # One simulated provider posting. Only a lookup is possible after restart.
    provider = %{key => %{"refund_ref" => "refund-YAT-42"}}
    stop_supervised!(:beta)
    recovered = start_supervised!({ExGIP, beta_opts}, id: :beta)
    assert {:error, :invalid_transition} = ExGIP.release_external(recovered, @alpha, request.id)
    assert [pending] = ExGIP.uncertain(recovered)

    assert {:ok, %{"request_digest" => ^key}} =
             ExGIP.status(recovered, :inbound, pending.peer, pending.id)

    assert {:ok, %{"status" => "completed"}} =
             ExGIP.reconcile_external(
               recovered,
               pending.peer,
               pending.id,
               key,
               {:ok, Map.fetch!(provider, key)}
             )

    handle = Tool.handle(install.config, {"hotel", "operator"}, "YAT-42")

    assert {:ok, %{"status" => "completed", "output" => %{"refund_ref" => "refund-YAT-42"}}} =
             Client.sync(Client.new(alpha, {ExGIP.Transport.Local, recovered}), handle)

    assert {:ok, %{attempts: attempts, duties: [%{status: :open}]}} = Server.gam_view(server)
    assert attempts == before.attempts
  end
end
