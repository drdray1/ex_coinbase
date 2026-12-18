defmodule ExCoinbase.Client do
  @moduledoc """
  HTTP client for Coinbase Advanced Trade API.

  Handles CDP JWT authentication (Ed25519/EdDSA or ECDSA/ES256) and
  request/response formatting. Every request is signed with a fresh JWT.

  ## API Key Format

  The API key should be in the format: `organizations/{org_id}/apiKeys/{key_id}`

  ## Private Key Format

  Either the base64 Ed25519 secret shown in the CDP portal (current default):

      "IY0DiD66MmUPtaqTUcy5cTZPfwHpKYKwtFctPNIa59c="

  or a PEM-encoded key (Ed25519 PKCS#8 or legacy EC P-256):

      -----BEGIN EC PRIVATE KEY-----
      ...
      -----END EC PRIVATE KEY-----

  ## Usage

      client = ExCoinbase.Client.new("organizations/abc/apiKeys/123", private_key)
      {:ok, accounts} = ExCoinbase.Accounts.list_accounts(client)

      # Unauthenticated client for the public market-data endpoints
      public = ExCoinbase.Client.public()
      {:ok, time} = ExCoinbase.Public.server_time(public)

  ## Error shapes

  Every endpoint funnels its result through `handle_response/1`, so
  failures arrive in one of these shapes:

    - `{:error, :unauthorized}` — HTTP 401 (bad key, wrong signature, or
      a revoked API key).
    - `{:error, :forbidden}` — HTTP 403.
    - `{:error, :not_found}` — HTTP 404.
    - `{:error, :rate_limited}` — HTTP 429.
    - `{:error, {:api_error, status, message}}` — any other 4xx/5xx.
    - `{:error, {:connection_error, reason}}` — the request never got an
      answer (DNS, TCP, TLS, receive timeout).
    - `{:error, {:invalid_private_key, reason}}` — the stored key could
      not be parsed.
    - `{:error, {:jwt_generation_failed, reason}}` — a request could not
      be signed with the stored key.
  """

  @type client :: Req.Request.t()
  @type response :: {:ok, map()} | {:error, term()}

  @doc """
  Creates a new Coinbase API client with CDP JWT authentication.

  ## Parameters

    - `api_key` - Coinbase API key (format: `organizations/{org_id}/apiKeys/{key_id}`)
    - `private_key_pem` - Ed25519 key (base64 or PEM) or EC P-256 PEM key

  ## Options

    - `:sandbox` - Use sandbox environment (default: false)
    - `:plug` - Test plug for `Req.Test` (default: nil)

  ## Examples

      client = ExCoinbase.Client.new("organizations/abc/apiKeys/123", pem_key)

      # Sandbox mode
      client = ExCoinbase.Client.new("organizations/abc/apiKeys/123", pem_key, sandbox: true)

      # Testing with Req.Test
      client = ExCoinbase.Client.new(api_key, pem, plug: {Req.Test, MyStub})
  """
  @spec new(String.t(), String.t(), keyword()) :: client()
  def new(api_key, private_key_pem, opts \\ []) do
    sandbox = Keyword.get(opts, :sandbox, false)

    opts
    |> public()
    |> ExCoinbase.Auth.attach(api_key, private_key_pem, sandbox: sandbox)
  end

  @doc """
  Creates an unauthenticated client for the public endpoints
  (`ExCoinbase.Public`: `/time` and `/market/*`).

  Accepts the same `:sandbox` and `:plug` options as `new/3`.

  ## Examples

      client = ExCoinbase.Client.public()
      {:ok, %{"products" => _}} = ExCoinbase.Public.list_products(client)
  """
  @spec public(keyword()) :: client()
  def public(opts \\ []) do
    sandbox = Keyword.get(opts, :sandbox, false)
    plug = Keyword.get(opts, :plug)

    [
      base_url: base_url(sandbox),
      headers: [{"content-type", "application/json"}],
      receive_timeout: timeout(),
      retry: :transient,
      max_retries: 3,
      retry_delay: fn attempt -> 500 * Integer.pow(2, max(0, attempt)) end
    ]
    |> maybe_add_plug(plug)
    |> Req.new()
  end

  @doc """
  Returns the base URL based on environment configuration.
  """
  @spec base_url(boolean()) :: String.t()
  def base_url(sandbox \\ false) do
    config = Application.get_env(:ex_coinbase, :config, [])

    if sandbox do
      Keyword.get(config, :sandbox_url, "https://api-sandbox.coinbase.com/api/v3/brokerage")
    else
      Keyword.get(config, :base_url, "https://api.coinbase.com/api/v3/brokerage")
    end
  end

  @doc """
  Returns the WebSocket URL for market data streaming.
  """
  @spec websocket_url() :: String.t()
  def websocket_url do
    config = Application.get_env(:ex_coinbase, :config, [])
    Keyword.get(config, :websocket_url, "wss://advanced-trade-ws.coinbase.com")
  end

  @doc """
  Returns the WebSocket URL for authenticated user data streaming.
  """
  @spec websocket_user_url() :: String.t()
  def websocket_user_url do
    config = Application.get_env(:ex_coinbase, :config, [])
    Keyword.get(config, :websocket_user_url, "wss://advanced-trade-ws-user.coinbase.com")
  end

  @doc """
  Returns the configured timeout in milliseconds.
  """
  @spec timeout() :: non_neg_integer()
  def timeout do
    config = Application.get_env(:ex_coinbase, :config, [])
    Keyword.get(config, :timeout, 30_000)
  end

  @doc """
  Validates that a private key can be parsed (Ed25519 base64/PEM or EC PEM).

  ## Returns

    - `{:ok, :valid}` if the key is valid
    - `{:error, reason}` if the key is invalid
  """
  @spec validate_private_key(String.t()) :: {:ok, :valid} | {:error, term()}
  def validate_private_key(private_key_pem) do
    case ExCoinbase.JWT.parse_private_key(private_key_pem) do
      {:ok, _jwk} -> {:ok, :valid}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Returns the permissions of the API key behind `client`
  (`GET /key_permissions`): `can_view`, `can_trade`, `can_transfer`,
  `portfolio_uuid`, `portfolio_type`.

  ## Examples

      iex> key_permissions(client)
      {:ok, %{"can_view" => true, "can_trade" => true, "can_transfer" => false, ...}}
  """
  @spec key_permissions(client()) :: response()
  def key_permissions(client) do
    client
    |> Req.get(url: "/key_permissions")
    |> handle_response()
  end

  @doc """
  Verifies credentials by calling `GET /key_permissions`.

  ## Returns

    - `{:ok, permissions}` - On successful authentication
    - `{:error, reason}` - On failure
  """
  @spec verify_credentials(String.t(), String.t(), boolean()) :: response()
  def verify_credentials(api_key, private_key_pem, sandbox \\ false) do
    require Logger

    case validate_private_key(private_key_pem) do
      {:ok, :valid} ->
        client = new(api_key, private_key_pem, sandbox: sandbox)

        case Req.get(client, url: "/key_permissions") do
          {:ok, %Req.Response{status: 200, body: body}} ->
            {:ok, body}

          {:ok, %Req.Response{status: 401, body: body}} ->
            Logger.warning("Coinbase 401 response: #{inspect(body)}")
            {:error, :unauthorized}

          {:ok, %Req.Response{status: 403, body: body}} ->
            Logger.warning("Coinbase 403 response: #{inspect(body)}")
            {:error, :forbidden}

          {:ok, %Req.Response{status: 0, body: {:jwt_generation_failed, reason}}} ->
            Logger.error("Coinbase JWT generation failed: #{inspect(reason)}")
            {:error, {:invalid_credentials, reason}}

          {:ok, %Req.Response{status: status, body: body}} ->
            {:error, {:api_error, status, extract_error_message(body)}}

          {:error, reason} ->
            {:error, {:connection_error, reason}}
        end

      {:error, reason} ->
        Logger.error("Coinbase private key validation failed: #{inspect(reason)}")
        {:error, {:invalid_private_key, reason}}
    end
  end

  @doc """
  Handles API response and normalizes to standard format.

  Status failures map to bare-atom tuples — `:unauthorized` (401),
  `:forbidden` (403), `:not_found` (404), `:rate_limited` (429) — with
  everything else arriving as `{:api_error, status, message}` or
  `{:connection_error, reason}`.
  """
  @spec handle_response({:ok, Req.Response.t()} | {:error, term()}) :: response()
  def handle_response({:ok, %Req.Response{status: status, body: body}}) when status in 200..299 do
    {:ok, body}
  end

  def handle_response({:ok, %Req.Response{status: 401}}) do
    {:error, :unauthorized}
  end

  def handle_response({:ok, %Req.Response{status: 403}}) do
    {:error, :forbidden}
  end

  def handle_response({:ok, %Req.Response{status: 404}}) do
    {:error, :not_found}
  end

  def handle_response({:ok, %Req.Response{status: 429}}) do
    {:error, :rate_limited}
  end

  def handle_response({:ok, %Req.Response{status: 0, body: {:jwt_generation_failed, reason}}}) do
    {:error, {:jwt_generation_failed, reason}}
  end

  def handle_response({:ok, %Req.Response{status: status, body: body}}) when status >= 400 do
    {:error, {:api_error, status, extract_error_message(body)}}
  end

  def handle_response({:error, reason}) do
    {:error, {:connection_error, reason}}
  end

  @doc """
  Performs a health check by validating credentials.
  """
  @spec healthcheck(client()) :: :ok | {:error, term()}
  def healthcheck(client) do
    case Req.get(client, url: "/key_permissions") do
      {:ok, %Req.Response{status: 200}} ->
        :ok

      {:ok, %Req.Response{status: 401}} ->
        {:error, :unauthorized}

      {:ok, %Req.Response{status: 403}} ->
        {:error, :forbidden}

      {:ok, %Req.Response{status: 0, body: {:jwt_generation_failed, reason}}} ->
        {:error, {:jwt_error, reason}}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:unexpected_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Coinbase 400s look like %{"error" => "unknown", "error_details" => "...", "message" => "..."};
  # the detail fields are the informative ones, so they win over the bare code.
  @spec extract_error_message(map() | term()) :: String.t()
  defp extract_error_message(%{"error_details" => details})
       when is_binary(details) and details != "",
       do: details

  defp extract_error_message(%{"message" => message}) when is_binary(message) and message != "",
    do: message

  defp extract_error_message(%{"error" => %{"message" => message}}) when is_binary(message),
    do: message

  defp extract_error_message(%{"error" => error}) when is_binary(error), do: error
  defp extract_error_message(_), do: "Unknown error"

  defp maybe_add_plug(opts, nil), do: opts
  defp maybe_add_plug(opts, plug), do: Keyword.put(opts, :plug, plug)
end
