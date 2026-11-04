defmodule AshTailscale.Example.APIRequest do
  @moduledoc false
  # Consumer-owned guard for this JSON-only API, not library authentication.
  # Do not add permissive CORS middleware: Serve identity is ambient in browsers.
  @behaviour Plug
  import Plug.Conn
  alias Plug.Conn.Utils

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    cond do
      not trusted_origin?(conn) -> conn |> send_resp(403, "Forbidden") |> halt()
      not json?(conn) -> conn |> send_resp(415, "Expected application/json") |> halt()
      true -> conn
    end
  end

  defp trusted_origin?(conn) do
    case get_req_header(conn, "origin") do
      [] -> true
      [origin] -> origin == Phoenix.Controller.endpoint_module(conn).url()
      _ -> false
    end
  end

  defp json?(conn) do
    case get_req_header(conn, "content-type") do
      [type] -> match?({:ok, "application", "json", _}, Utils.content_type(type))
      _ -> false
    end
  end
end

defmodule AshTailscale.Example.APIController do
  @moduledoc false
  use Phoenix.Controller, formats: [:json]
  alias AshTailscale.Example.Report

  @spec create(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def create(%{body_params: %{"title" => title}} = conn, _params) when is_binary(title) do
    actor = Ash.PlugHelpers.get_actor(conn)

    case Ash.create(Report, %{title: title}, actor: actor) do
      {:ok, report} ->
        conn
        |> put_status(:created)
        |> json(%{id: report.id, title: report.title, login: actor.login})

      {:error, %Ash.Error.Forbidden{}} ->
        conn |> put_status(:forbidden) |> json(%{error: "Forbidden"})

      {:error, %Ash.Error.Invalid{}} ->
        conn |> put_status(:unprocessable_entity) |> json(%{error: "Invalid report"})

      {:error, _} ->
        conn |> put_status(:internal_server_error) |> json(%{error: "Internal server error"})
    end
  end

  def create(conn, _params) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Expected a JSON object with a string title"})
  end
end
