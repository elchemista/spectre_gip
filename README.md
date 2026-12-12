# Spectre GIP

Spectre GIP lets a Spectre agent ask another service to do a specific job. In the example, Alpha needs one unit of capacity and Beta manages the available units. Alpha asks for `sample-unit`. Beta decides whether it can allocate it and signs the result.

A **Service Card** is a public list of the jobs Beta offers. A **capability** is one job on that list, such as `allocation.request@1.0`. **GAM** is the part of Spectre that asks the person using Alpha for permission to send the request. **GIP** carries the signed request and answers. The signature lets Alpha verify that each answer came from Beta and belongs to the right request.

## Run your first request

Use Elixir 1.19 or later. This review branch pins the matching Spectre and
ExGIP commits. For local work, set `SPECTRE_PATH` and
`SPECTRE_GIP_EX_GIP_PATH` to the corresponding checkouts before running Mix.

From the `spectre_gip` directory, run the example.

```sh
mix deps.get
mix run examples/first_request.exs
```

The example starts both gateways and an HTTPS listener on a temporary local port. It creates a certificate and signing keys, uses in-memory journals and fixes the gateway clocks for repeatable proposal deadlines. Commands use Spectre's regex router, so the example works without an API key or a language model. The script confirms the GAM prompt automatically after checking that Beta's journal is empty for this request.

1. **Find a job.** Alpha downloads Beta's Service Card, manifest and schemas over HTTPS. The card gives Alpha the address and version. The manifest and schemas describe what it can send and what it can expect back.
2. **Ask before sending.** GAM shows the exact destination, purpose, relationship and unit. The script plays the operator and confirms the proposal. Alpha's gateway checks what it may share and signs the request.
3. **Keep the receipt.** Beta verifies the signature and records the request. The signed `received` status means that Beta has registered it.
4. **Give Beta its own decision.** The example supplies evidence and records approval at Beta. Beta checks the relationship and its policy, then allocates the unit.
5. **Come back for the answer.** A supervised Spectre Activity looks up the same `request_ref`, `example`. Alpha verifies the sequence and signature before showing the allocation.

The last line includes this result.

```json
{"output":{"allocation_ref":"ref-sample-unit"},"sequence":3,"status":"completed"}
```

The [script](examples/first_request.exs) shows the whole sequence. The [sample Stack](examples/support/stack.ex) turns the example commands into tool calls. The [receiver policy](examples/support/domain.ex) checks which parties may communicate and records the allocation. The [local listener](examples/support/listener.ex) serves the contracts and hands signed packets to ExGIP.

Run the same example with the refusal option to see what the operator can stop at the GAM prompt.

```sh
mix run examples/first_request.exs --reject
```

The final line reports the refusal after the script checks that both journals have no record of the request.

## Use the same pattern in an app

The host chooses the peer, installs a scoped tool and supplies a caller gateway for each authenticated subject. In the host application's dependencies, pin the ExGIP revision with a top-level dependency override.

### Discover and provision a service

Start with an origin you trust. Pin `peer` to the identity that may receive GIP proposals and `origin` to the HTTPS address that may receive their bytes. Use `from`, `purpose` and `relation` from your own service configuration.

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

### Install the package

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

### Submit and resume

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

### What to do with each status

| Status | What happened | What Alpha can do |
| --- | --- | --- |
| `received` | Beta registered the proposal | Save the local reference and observe it again later |
| `awaiting_approval` or `needs_information` | Beta is waiting for consent or evidence | Give Beta time or follow its evidence procedure |
| `completed` | Beta ran the job and supplied a verified result | Read `output` and continue the agent's work |
| An ambiguous delivery | The local transport lost its reply | Observe the original reference and reconcile the existing Attempt |
| `uncertain` | Beta has released an effect and is awaiting proof | Wait for Beta to reconcile the provider result |
| `declined` | Beta declined the business request | Report the refusal even if Alpha verified delivery |

## Verify the library and example

```sh
mix deps.get
mix run examples/first_request.exs
mix run examples/first_request.exs --reject
mix format --check-formatted
mix test --warnings-as-errors --cover
mix credo --strict
mix dialyzer
```

The tests use real Spectre servers, managed GAM and signed ExGIP gateways. The HTTPS test downloads the example's public contracts through the same listener the script starts. It submits over HTTPS and reads signed observations over secure WebSocket. The rest of the suite covers consent, local disclosure, peer refusal, subject isolation, idempotency and lost acknowledgements.

Credo checks the library, tests and example source for style, complexity and common mistakes. Dialyzer checks the compiled Elixir library for type inconsistencies. Dialyxir builds a cache of dependency types on its first run so subsequent checks can reuse it. [Credo overview](https://hexdocs.pm/credo/overview.html) · [Dialyxir task](https://hexdocs.pm/dialyxir/Mix.Tasks.Dialyzer.html)


## Recovering a submission

After a lost acknowledgement, keep the original request reference. Use
`Spectre.Server.gam_inspect(server, interaction: interaction_id)` to read
the interaction's records, following the cursor through every page. Group
Outcomes by Attempt. A historical ambiguous Outcome may already have a
definitive successor. For an unresolved Attempt, the root consumer can call
`Spectre.GAM.reconcile(server, outcome.attempt_ref)`. The adapter rebuilds the
original request from frozen material and asks ExGIP for a verified receipt.
A verified event proves submission, including a request subsequently declined
by the recipient. Continue observing the remote handle for its business result.
A lookup with no proof leaves the Attempt uncertain. The independent reviewer
decides disposition of the original Duty.

**Keep recovery separate from submission.** Repeating `reconcile/2` returns
the existing definitive Outcome. Approving `:submit` again can consume the
proposal budget again, even if GIP deduplicates the wire request. For example,
two approvals of the same €60 proposal can exhaust a €120 proposal budget
while the recipient stores only one request.

Choose a terminal retention period on both gateways longer than the expected
outage and catch-up time. ExGIP retains terminal transcripts for 24 hours by
default. After pruning, the retained key prevents duplicate processing but
cannot supply missing evidence. If the receipt is unavailable, keep the
obligation open for review and consult the provider's records.

The integration test stops the root after the acknowledgement is lost,
reopens its disk store, looks up the receipt twice, verifies there is only one
original Attempt and has a separate reviewer record a disposition.

## Client identity

Use trusted identity fields from the authenticated session. Register clients
by tenant and subject when a subject identifier can repeat across tenants.

```elixir
clients = %{{"hotel-a", "operator-1"} => first, {"hotel-b", "operator-1"} => second}
identity = %{tenant: "hotel-a", subject: "operator-1"}
```

With only a subject, the existing binary key and wire ID remain stable.
With an organization, use `{:organization, organization, subject}` or
`{tenant, organization, subject}`. The identity accepts `:org` as an alias
for `:organization`. Empty or conflicting values fail closed. A scoped lookup
never falls back to a bare subject. The same key scopes submission, observation,
late receipts and `SpectreGIP.Tool.handle/3`. Conversation IDs remain separate
from the durable request namespace.

## Booking refund exercise

Run `MIX_ENV=test mix test test/refund_recovery_test.exs` for the YAT fixture.
A tenant-scoped operator approves a €60 request with a €100 proposal budget.
A lost transport reply triggers a delivery lookup. The receiving gateway
restarts after handing off the external effect. Its worker recovers the key
from SQLite and reconciles the recorded provider result. The test uses a
simulated provider and performs no financial transactions.

This policy caps the value of submitted proposals. A later refusal at the
receiving service is a separate business event. Do not silently restore the
budget on a timeout or treat a signed intake receipt as a payment receipt.
