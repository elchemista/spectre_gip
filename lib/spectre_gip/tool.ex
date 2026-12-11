defmodule SpectreGIP.Tool do
  @moduledoc """
  Translates Spectre tool arguments into immutable GIP requests for the bound capability.

  Peer identity, purpose, relationship and capability come from the Stack. The
  authenticated Spectre subject selects a runtime client and scopes every request
  reference. This keeps observation calls within the interaction namespace of the
  subject who originated them.
  """

  @behaviour Spectre.Server.GAM.EffectAdapter

  alias ExGIP.{Client, Handle, Request, Wire}
  alias Spectre.Stack.Runtime

  @type scope ::
          String.t()
          | {String.t(), String.t()}
          | {:organization, String.t(), String.t()}
          | {String.t(), String.t(), String.t()}

  @typedoc "Portable arguments prepared for a Spectre tool or a frozen GAM effect."
  @type prepared :: %{required(String.t()) => term()}

  @typedoc "The status information available for a locally scoped request."
  @type observation_result :: {:ok, ExGIP.document()} | {:error, atom()}

  @binding_keys [:from, :to, :capability, :relation, :purpose, :evidence_refs]

  @doc """
  Validates the local request reference and, for submissions, the JSON input
  and UTC deadline. Adds the Stack's authority binding to the proposal that
  Spectre presents for consent.
  """
  @spec prepare(:submit | :observe, term(), map()) :: {:ok, prepared()} | {:error, atom()}
  def prepare(:submit, %{request_ref: ref, input: input, expires_at: expiry} = args, trusted)
      when map_size(args) == 3,
      do:
        prepare(
          :submit,
          %{"request_ref" => ref, "input" => input, "expires_at" => expiry},
          trusted
        )

  def prepare(
        :submit,
        %{"request_ref" => ref, "input" => input, "expires_at" => expiry} = args,
        %{config: config}
      )
      when map_size(args) == 3 and is_map(input) and is_binary(expiry) do
    with :ok <- validate_ref(ref),
         {:ok, _} <- encode_input(input),
         {:ok, timestamp, 0} <- DateTime.from_iso8601(expiry),
         true <- Request.format_time(timestamp) == expiry do
      {:ok, Map.put(args, "binding", binding_material(config))}
    else
      _ -> {:error, :invalid_request_arguments}
    end
  end

  def prepare(:observe, %{request_ref: ref} = args, trusted) when map_size(args) == 1,
    do: prepare(:observe, %{"request_ref" => ref}, trusted)

  def prepare(:observe, %{"request_ref" => ref} = args, _trusted) when map_size(args) == 1 do
    with :ok <- validate_ref(ref), do: {:ok, args}
  end

  def prepare(_operation, _args, _trusted), do: {:error, :invalid_request_arguments}

  @doc """
  Submits a frozen proposal after checking its authority binding, the runtime's
  client for the authenticated subject and the caller gateway's disclosure policy.
  A lost carrier reply returns `:ambiguous` so the same reference can be observed.
  """
  @impl Spectre.Server.GAM.EffectAdapter
  @spec execute_effect(atom() | String.t(), map(), map()) ::
          Spectre.Server.GAM.EffectAdapter.result()
  def execute_effect(operation, args, context) do
    case prepare_execution(operation, args, context) do
      {:ok, client, request} -> submit(request, client, args["request_ref"])
      {:error, reason} -> {:error, :definitive_no_effect, reason}
    end
  end

  @doc "Recovers the receipt of a submission. Completion of the remote service is a separate observation."
  @impl Spectre.Server.GAM.EffectAdapter
  @spec observe_effect(atom() | String.t(), map(), map()) ::
          {:ok, :succeeded, map()} | {:error, term()}
  def observe_effect(operation, args, context) do
    with {:ok, client, request} <- prepare_execution(operation, args, context),
         {:ok, receipt} <- Client.delivery_receipt(client, request) do
      {:ok, :succeeded, Map.put(receipt, "request_ref", args["request_ref"])}
    end
  end

  defp prepare_execution(
         :submit,
         %{"binding" => binding, "expires_at" => expiry, "input" => input, "request_ref" => ref} =
           args,
         %{effect_config: config} = context
       )
       when is_binary(expiry) and is_map(input) and (is_map(config) or is_list(config)) do
    with true <- binding == binding_material(config),
         :ok <- validate_ref(ref),
         {:ok, _} <- encode_input(input),
         {:ok, client, subject} <- scoped_client(context),
         {:ok, expires_at, 0} <- DateTime.from_iso8601(expiry),
         true <- Request.format_time(expires_at) == expiry do
      {:ok, client, build_request(config, subject, args, expires_at)}
    else
      _ -> {:error, :missing_execution_scope}
    end
  end

  defp prepare_execution(_, _, _), do: {:error, :missing_execution_scope}

  @doc """
  Synchronizes the subject's request and returns its verified status projection.
  If the peer is unreachable, returns the last verified observation from the
  caller journal when one is available.
  """
  @spec invoke(:observe, prepared(), map()) :: observation_result()
  def invoke(:observe, %{"request_ref" => ref}, %{service_context: context, config: config}) do
    with :ok <- validate_ref(ref), {:ok, client, subject} <- scoped_client(context) do
      observe(client, handle(config, subject, ref))
    end
  end

  def invoke(:observe, _args, _context), do: {:error, :observation_unavailable}

  @doc "Passes the portable observation result to the Spectre tool consumer."
  @spec project(:observe, observation_result()) :: {:ok, observation_result()}
  def project(:observe, result), do: {:ok, result}

  defp observe(client, handle) do
    case Client.sync(client, handle) do
      {:ok, nil} ->
        {:ok, %{"status" => "pending"}}

      {:ok, outcome} ->
        observation(outcome)

      {:error, reason} ->
        if transport_unavailable?(reason),
          do: last_observation(client, handle),
          else: {:error, :observation_unavailable}
    end
  catch
    :exit, _ -> {:error, :observation_unavailable}
  end

  defp transport_unavailable?(reason) when reason in [:timeout, :gateway_unavailable], do: true
  defp transport_unavailable?({kind, _}) when kind in [:connection, :transport_exit], do: true
  defp transport_unavailable?(_), do: false

  defp last_observation(client, handle) do
    case Client.status(client, handle) do
      {:ok, outcome} when is_map(outcome) -> observation(outcome)
      _ -> {:error, :observation_unavailable}
    end
  end

  defp observation(outcome), do: {:ok, Map.take(outcome, ~w(status sequence reason output))}

  defp encode_input(input) do
    input |> JSON.encode!() |> Wire.decode()
  rescue
    _ in [ArgumentError, Protocol.UndefinedError] -> {:error, :invalid_input}
  end

  defp validate_ref(ref) when is_binary(ref) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/, ref) do
      :ok
    else
      {:error, :invalid_request_ref}
    end
  end

  defp validate_ref(_), do: {:error, :invalid_request_ref}

  defp scoped_client(%{agent: agent, identity: identity, options: opts}) do
    with {:ok, subject} <- SpectreGIP.Scope.key(identity),
         runtime when not is_nil(runtime) <- opts[:stack_runtime],
         {:ok, %{stack: stack}} <- Spectre.Definition.fetch(agent),
         {:ok, ref} <- Spectre.Stack.resolve(stack, :resource, :gip_clients),
         {:ok, resource} <- Runtime.resolve(runtime, ref),
         %Client{} = client <- Agent.get(resource, &Map.get(&1, subject)) do
      {:ok, client, subject}
    else
      _ -> {:error, :missing_execution_scope}
    end
  catch
    :exit, _ -> {:error, :missing_execution_scope}
  end

  defp scoped_client(_), do: {:error, :missing_execution_scope}

  @doc "Builds the exact proposal for a validated subject and prepared tool arguments."
  @spec build_request(map() | keyword(), scope(), prepared(), DateTime.t()) :: Request.t()
  def build_request(config, subject, args, expiry) do
    Request.new(
      id: handle(config, subject, args["request_ref"]).id,
      from: option(config, :from),
      to: option(config, :to),
      capability: option(config, :capability),
      relation: option(config, :relation),
      purpose: option(config, :purpose),
      evidence_refs: option(config, :evidence_refs) || [],
      input: args["input"],
      expires_at: expiry
    )
  end

  @doc "Derives the stable GIP handle for a local subject and request reference."
  @spec handle(map() | keyword(), scope(), String.t()) :: Handle.t()
  def handle(config, subject, ref) do
    peer = option(config, :to)

    id =
      [
        option(config, :from),
        peer,
        option(config, :capability),
        SpectreGIP.Scope.wire(subject),
        ref
      ]
      |> JSON.encode!()
      |> Wire.digest()

    %Handle{peer: peer, id: id}
  end

  # Present the complete public binding at consent time and compare it before sending.
  defp binding_material(config) do
    Map.new(@binding_keys, fn key -> {Atom.to_string(key), option(config, key)} end)
  end

  defp option(config, key) when is_map(config) do
    Map.get(config, key) || Map.get(config, Atom.to_string(key))
  end

  defp option(config, key), do: Keyword.get(config, key)

  defp submit(request, client, ref) do
    case Client.submit(client, request) do
      {:ok, %Handle{id: wire_id}} ->
        {:ok, %{"request_ref" => ref, "request_id" => wire_id, "status" => "submitted"}}

      # A carrier failure can occur after the receiver durably accepts the proposal.
      {:error, {:delivery_failed, _, _}} ->
        {:error, :ambiguous, :submission_unconfirmed}

      {:error, _} ->
        {:error, :definitive_no_effect, :submission_refused}
    end
  catch
    # Client.submit/2 handles carrier exits as delivery failures. An exit
    # before it invokes the carrier leaves the remote service untouched.
    :exit, _ -> {:error, :definitive_no_effect, :submission_refused}
  end
end
