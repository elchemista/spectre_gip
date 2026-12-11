defmodule SpectreGIP.Demo.Domain do
  @moduledoc "Defines the sample service, relationship and receiver policy."
  @behaviour ExGIP.Governance
  @alpha "https://alpha.example"
  @beta "https://beta.example"

  defmodule Service do
    @moduledoc false
    use ExGIP.Service

    identity("https://beta.example", name: "Capacity allocation")

    capability "allocation.request" do
      description("Allocate a unit of capacity")

      input(%{
        type: "object",
        properties: %{unit_ref: %{type: "string", minLength: 1}},
        required: ["unit_ref"],
        additionalProperties: false
      })

      output(%{
        type: "object",
        properties: %{allocation_ref: %{type: "string", minLength: 1}},
        required: ["allocation_ref"],
        additionalProperties: false
      })

      governance do
        purpose(:capacity_planning)
        relation("resource.partner")
        effect("capacity.allocated")
        evidence(["resource.verified"])
        approval(:conditional)
      end
    end
  end

  def keys do
    Map.new([@alpha, @beta], &{&1, :crypto.generate_key(:eddsa, :ed25519)})
  end

  def options(domain, keys, dir, overrides \\ []) do
    peers = keys |> Map.delete(domain) |> Map.new(fn {id, {public, _}} -> {id, public} end)

    [
      database: Path.join(dir, URI.parse(domain).host <> ".sqlite3"),
      owner: domain,
      secret: elem(keys[domain], 1),
      peers: peers,
      manifests: [Service.manifest()],
      payload_schemas: Service.schemas(),
      adapter: __MODULE__,
      context: %{peers: Map.keys(peers)},
      clock: fn -> ~U[2029-01-01 00:00:00Z] end
    ]
    |> Keyword.merge(overrides)
  end

  def relation do
    %{
      "id" => "alpha-beta-partners",
      "generation" => 3,
      "kind" => "resource.partner",
      "parties" => [@alpha, @beta],
      "state" => "active"
    }
  end

  def facts do
    evidence = %{
      "id" => "attestation-482",
      "issuer" => @alpha,
      "kind" => "resource.verified",
      "subject_ref" => "alpha-beta-821",
      "content_digest" => ExGIP.Wire.digest("unit evidence"),
      "expires_at" => "2030-06-01T12:00:00Z"
    }

    %{"permit" => true, "approval" => "approved", "evidence" => [evidence]}
  end

  @impl true
  def disclose?(doc, context) do
    doc["to"] in context.peers and
      (doc["type"] in ["outcome", "event_request"] or doc["purpose"] == "capacity_planning")
  end

  @impl true
  def execute(%{"input" => %{"unit_ref" => unit}}, resources, _context) do
    if Map.has_key?(resources, unit) do
      {:error, :already_allocated}
    else
      result = %{"allocation_ref" => "ref-" <> unit}
      {:ok, result, Map.put(resources, unit, result)}
    end
  end
end
