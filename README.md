# Spectre GIP

Spectre GIP connects a Spectre Stack to versioned GIP capabilities. The host chooses the service, installs a scoped tool and supplies a caller gateway per authenticated subject. Spectre GAM governs submission. ExGIP signs the proposal, enforces the caller gateway's disclosure policy and verifies the remote observations. The recipient applies its own policy before execution.

This library requires Spectre `0.5.0`, Elixir 1.19 or later and the ExGIP `feat/governed-service-interface` branch. Its Mix project defaults to a sibling `../ex_gip` checkout. Set `SPECTRE_GIP_EX_GIP_PATH` to use another local checkout. In a consuming app, pin the corresponding ExGIP revision with a top-level dependency override.

## Discover and provision a service

Use the remote Service Card to select a native carrier and obtain contracts. Pin the expected identity and the authority allowed to receive signed packets. These settings are host configuration.

```elixir
alias SpectreGIP.Discovery

{:ok, service} =
  Discovery.fetch("https://beta.example", expected_identity: "https://beta.example")

{:ok, route} =
  Discovery.route(service, "allocation.request", "1.0",
    peer: "https://beta.example",
    origin: "https://beta.example",
    from: "https://alpha.example",
    purpose: "capacity_planning",
    relation: %{"id" => "alpha-beta-partners", "generation" => 3},
    evidence_refs: ["attestation-482"]
  )
```

Review and pin `route.manifests` and `route.payload_schemas` in the ExGIP caller gateway. The host provisions the peer's signing key separately and supplies its own disclosure policy. `route.transport` uses the first compatible HTTPS or secure WebSocket entry at the approved origin, in card order. [ExGIP](https://github.com/elchemista/ex_gip)

## Install the package

Use the verified `route.stack` values in your Stack installation. This scopes the package to one peer and capability version. Other routes can have their own Stacks.

```elixir
defmodule MyApp.Stack do
  use Spectre.Stack

  install(SpectreGIP.Package,
    from: "https://alpha.example",
    to: "https://beta.example",
    capability: "allocation.request@1.0",
    purpose: "capacity_planning",
    relation: %{"id" => "alpha-beta-partners", "generation" => 3},
    evidence_refs: ["attestation-482"]
  )

  activity(:gip_observer, SpectreGIP.Observer,
    tools: [{:gip, :observe}],
    requires: [{:gip, :observe}]
  )
end
```

Start the Stack runtime with clients keyed by authenticated subject. Keep live clients and credentials in the supervised host resources. Configure your Spectre Server with the runtime and a submission policy such as explicit confirmation.

```elixir
client = ExGIP.Client.new(caller_gateway, route.transport)

{:ok, runtime} =
  Spectre.Stack.Runtime.start_link(MyApp.Stack,
    packages: [gip: [clients: %{authenticated_subject => client}]]
  )

{:ok, server} =
  Spectre.Server.start_link(
    agent: MyApp.Agent,
    identity: %{subject: authenticated_subject, conversation: conversation_id},
    consumer: self(),
    stack_runtime: runtime,
    gam: [operations: %{gip_submit: [confirm: true]}]
  )
```

## Submit and resume

From a Spectre Server callback, supply the application input, a stable local `request_ref` and a UTC deadline. Present the GAM confirmation to the authenticated operator when the configured policy requires it.

```elixir
call_tool(ctx, {:gip, :submit}, %{
  request_ref: "allocation-57",
  input: %{"unit_ref" => "available-12"},
  expires_at: "2030-06-01T12:00:00Z"
}, on_result: :submitted)
```

Successful submission reports transport acceptance. Use `:observe` to read the verified result and preserve the original reference across timeouts and conversations. With a durable ExGIP caller journal, the same authenticated subject and Stack binding can resume after a restart. Changed input or a changed deadline needs a fresh reference.

```elixir
call_tool(ctx, {:gip, :observe}, %{request_ref: "allocation-57"}, on_result: :observed)
```

`SpectreGIP.Observer` can pull the same projection in a supervised Activity with only the observation tool. The host controls when to poll again. Local transport uncertainty can be resolved by observing the original request. A receiver's signed `uncertain` state represents an effect awaiting reconciliation. [GIP lifecycle](https://github.com/elchemista/gip/blob/main/SPECIFICATION.md#5-observable-lifecycle)

## Verify

```sh
mix deps.get
mix format --check-formatted
mix test --warnings-as-errors
mix credo --strict
```

The tests use real Spectre servers, managed GAM and signed ExGIP gateways. They cover consent, local disclosure, peer refusal, subject isolation, idempotency, lost acknowledgements and verified observations across HTTPS and secure WebSocket.
