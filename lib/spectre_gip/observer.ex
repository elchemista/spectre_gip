defmodule SpectreGIP.Observer do
  @moduledoc "Runs one scoped observation in a supervised Spectre Activity."
  use Spectre.Activity

  alias Spectre.Server.Context

  @doc "Starts a scoped pull for the request reference supplied in the Activity input."
  @impl Spectre.Activity
  @spec handle_start(term(), Context.t()) :: Context.t()
  def handle_start(%{request_ref: ref}, ctx),
    do: handle_start(%{"request_ref" => ref}, ctx)

  def handle_start(%{"request_ref" => ref}, ctx) when is_binary(ref),
    do: call_tool(ctx, {:gip, :observe}, %{request_ref: ref}, on_result: :observed)

  def handle_start(_input, ctx), do: fail(ctx, :invalid_request_ref)

  @doc "Completes with the verified projection or returns a portable error."
  @impl Spectre.Server
  @spec handle_result(term(), term(), Context.t()) :: Context.t()
  def handle_result(:observed, {:ok, observation}, ctx), do: complete(ctx, observation)
  def handle_result(tag, result, ctx), do: super(tag, result, ctx)
end
