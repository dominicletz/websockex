defmodule WebSockex.Conn do
  @moduledoc """
  Handles establishing and controlling the TCP connection.

  Dispatches to the correct module for the underlying connection. (`:gen_tcp` or `:ssl`)

  Supports HTTP CONNECT proxy tunneling for WebSocket connections.
  """

  @compile {:no_warn_undefined, CAStore}
  @compile {:no_warn_undefined, {:public_key, :cacerts_get, 0}}

  @socket_connect_timeout_default 6000
  @socket_recv_timeout_default 5000

  defstruct conn_mod: nil,
            host: nil,
            connect_host: nil,
            port: nil,
            path: nil,
            query: nil,
            extra_headers: [],
            transport: nil,
            socket: nil,
            socket_connect_timeout: @socket_connect_timeout_default,
            socket_recv_timeout: @socket_recv_timeout_default,
            cacerts: nil,
            insecure: false,
            resp_headers: [],
            ssl_options: nil,
            socket_options: nil,
            inet_family: :inet,
            proxy: nil

  @type socket :: :gen_tcp.socket() | :ssl.sslsocket()
  @type header :: {field :: String.t(), value :: String.t()}
  @type transport :: :tcp | :ssl

  @type certification :: :public_key.der_encoded()

  @type proxy_config :: %{
          host: String.t(),
          port: non_neg_integer(),
          username: String.t() | nil,
          password: String.t() | nil
        }

  @typedoc """
  Options used when establishing a tcp or ssl connection.

  - `:connect_host` - Hostname or IP address to dial instead of the URL host.
    The WebSocket `Host` header, TLS server name indication, and TLS hostname
    verification still use the URL host when that host is a DNS name. An IP
    literal is not sent as a server name (RFC 6066). _Defaults to `nil`_, which
    dials the URL host. When `:proxy` is set, the TCP socket is still opened to
    the proxy; `:connect_host` is the authority in the `CONNECT` request, so the
    proxy dials that address and does not resolve the URL host. `:inet_family`
    follows the socket that is opened: `:connect_host` when there is no proxy,
    and the proxy host when there is one.
  - `:extra_headers` - defines other headers to be send in the opening request.
  - `:insecure` - Disables certificate and hostname verification in an SSL
    connection when `true`. _Defaults to `false`_. By default, the OS trust
    store is used on OTP 25+, falling back to `:castore` when available.
  - `:cacerts` - The CA certificates for use in a secure connection, as a list
    of DER-encoded binaries. Overrides the default trust store. Has no effect
    when `:insecure` is `true` or `:ssl_options` is provided. See the
    [Erlang `:public_key` module][public_key] for more information.
  - `:socket_connect_timeout` - Timeout in ms for creating a TCP connection,
    default #{@socket_connect_timeout_default} ms.
  - `:socket_recv_timeout` - Timeout in ms for receiving a HTTP response header
    from socket, default #{@socket_recv_timeout_default} ms.
  - `:ssl_options` - Options for an SSL connection. When provided, these control
    TLS verification and override `:insecure`, `:cacerts`, and the default
    trust store.
  - `:socket_options` - extra options for the TCP part of the connection.
    This is merged as a keyword list, so it cannot carry the bare `:inet` or
    `:inet6` atom. Set `:inet_family` instead.
  - `:inet_family` - address family of the socket that is opened, `:inet` or
    `:inet6`. _Defaults to `:inet`_ for a hostname. An IPv4 or IPv6 literal
    selects its own family when this option is omitted. When `:proxy` is set,
    the family is the one used to reach the proxy, not the WebSocket target.
    A family that disagrees with a literal address is an error.
  - `:proxy` - HTTP CONNECT proxy configuration map with `:host`, `:port`,
    and optional `:username`/`:password` for basic auth, or a URL such as
    `"http://host:port"`. An invalid proxy is an error from `new/2` and is
    never ignored in favor of a direct connection.

  [public_key]: http://erlang.org/doc/apps/public_key/using_public_key.html
  """
  @type connection_option ::
          {:connect_host, String.t()}
          | {:extra_headers, [header]}
          | {:cacerts, [certification]}
          | {:insecure, boolean}
          | {:socket_connect_timeout, non_neg_integer}
          | {:socket_recv_timeout, non_neg_integer}
          | {:ssl_options, [:ssl.tls_client_option()]}
          | {:socket_options, [:gen_tcp.option()]}
          | {:inet_family, :inet | :inet6}
          | {:proxy, proxy_config() | String.t()}

  @type t :: %__MODULE__{
          conn_mod: :gen_tcp | :ssl,
          host: String.t(),
          connect_host: String.t() | nil,
          port: non_neg_integer,
          path: String.t(),
          query: String.t() | nil,
          extra_headers: [header],
          transport: transport,
          socket: socket | nil,
          socket_connect_timeout: non_neg_integer,
          socket_recv_timeout: non_neg_integer,
          resp_headers: [header],
          inet_family: :inet | :inet6,
          proxy: proxy_config() | nil
        }

  @doc """
  Returns a new `WebSockex.Conn` struct from a uri and options.

  An invalid `:proxy`, `:connect_host`, or `:inet_family` returns
  `{:error, %WebSockex.ConnError{}}`.
  """
  @spec new(url :: String.t() | URI.t(), [connection_option]) ::
          __MODULE__.t() | {:error, %WebSockex.URLError{} | %WebSockex.ConnError{}}
  def new(url, opts \\ [])

  def new(%URI{} = uri, opts) do
    with {:ok, proxy} <- parse_proxy_option(Keyword.get(opts, :proxy, nil)),
         {:ok, connect_host} <- parse_connect_host(Keyword.get(opts, :connect_host)),
         {:ok, inet_family} <-
           resolve_inet_family(dial_host(uri, proxy, connect_host), opts) do
      mod = conn_module(uri.scheme)

      %WebSockex.Conn{
        host: uri.host,
        connect_host: connect_host,
        port: uri.port,
        path: uri.path,
        query: uri.query,
        conn_mod: mod,
        transport: transport(mod),
        extra_headers: Keyword.get(opts, :extra_headers, []),
        cacerts: Keyword.get(opts, :cacerts, nil),
        insecure: Keyword.get(opts, :insecure, false),
        socket_connect_timeout:
          Keyword.get(opts, :socket_connect_timeout, @socket_connect_timeout_default),
        socket_recv_timeout:
          Keyword.get(opts, :socket_recv_timeout, @socket_recv_timeout_default),
        ssl_options: Keyword.get(opts, :ssl_options, nil),
        socket_options: Keyword.get(opts, :socket_options, nil),
        inet_family: inet_family,
        proxy: proxy
      }
    end
  end

  def new(url, opts) do
    case parse_url(url) do
      {:ok, %URI{} = uri} -> new(uri, opts)
      {:error, _} = error -> error
    end
  end

  # The family belongs to the socket that is opened. A proxy dials the proxy
  # host; the WebSocket target is only a name in the CONNECT request.
  # Without a proxy, that socket is opened to connect_host when the caller
  # pinned one, and to the URL host otherwise.
  defp dial_host(_uri, %{host: host}, _connect_host) when is_binary(host), do: host

  defp dial_host(%URI{}, _proxy, connect_host) when is_binary(connect_host), do: connect_host

  defp dial_host(%URI{host: host}, _proxy, _connect_host), do: host

  defp parse_connect_host(nil), do: {:ok, nil}

  defp parse_connect_host(host) when is_binary(host) and host != "" do
    case strip_ipv6_brackets(host) do
      "" -> invalid_connect_host(host)
      normalized -> {:ok, normalized}
    end
  end

  defp parse_connect_host(other), do: invalid_connect_host(other)

  defp invalid_connect_host(host) do
    {:error, %WebSockex.ConnError{original: {:invalid_connect_host, host}}}
  end

  # URI.parse stores IPv6 literals without brackets. Accept either form so a
  # pinned address selects the same family as the same address in a URL.
  defp strip_ipv6_brackets("[" <> rest) do
    case String.trim_trailing(rest, "]") do
      ^rest -> "[" <> rest
      inner -> inner
    end
  end

  defp strip_ipv6_brackets(host), do: host

  defp resolve_inet_family(host, opts) do
    case Keyword.fetch(opts, :inet_family) do
      :error ->
        {:ok, implied_inet_family(host)}

      {:ok, family} when family in [:inet, :inet6] ->
        case literal_family(host) do
          nil -> {:ok, family}
          ^family -> {:ok, family}
          actual -> {:error, inet_family_mismatch(family, actual)}
        end

      {:ok, family} ->
        {:error, %WebSockex.ConnError{original: {:invalid_inet_family, family}}}
    end
  end

  defp implied_inet_family(host) do
    case literal_family(host) do
      nil -> :inet
      family -> family
    end
  end

  defp literal_family(host) when is_binary(host) do
    case parse_host(host) do
      {_, _, _, _} -> :inet
      {_, _, _, _, _, _, _, _} -> :inet6
      _ -> nil
    end
  end

  defp literal_family(_host), do: nil

  defp inet_family_mismatch(requested, actual) do
    %WebSockex.ConnError{original: {:inet_family_mismatch, requested, actual}}
  end

  # Parse proxy option - can be a map or URL string like "http://host:port".
  # Invalid values are an error so a misconfigured proxy cannot fail open.
  defp parse_proxy_option(nil), do: {:ok, nil}

  defp parse_proxy_option(%{host: _, port: _} = proxy), do: {:ok, proxy}

  defp parse_proxy_option(proxy_url) when is_binary(proxy_url) do
    case URI.parse(proxy_url) do
      %URI{host: host, port: port, userinfo: userinfo}
      when not is_nil(host) and not is_nil(port) ->
        {:ok, proxy_map(host, port, userinfo)}

      %URI{host: host, scheme: scheme, userinfo: userinfo} when not is_nil(host) ->
        port = if scheme == "https", do: 443, else: 80
        {:ok, proxy_map(host, port, userinfo)}

      _ ->
        invalid_proxy_error(proxy_url)
    end
  end

  defp parse_proxy_option(other), do: invalid_proxy_error(other)

  defp invalid_proxy_error(proxy) do
    {:error, %WebSockex.ConnError{original: {:invalid_proxy, proxy}}}
  end

  defp proxy_map(host, port, userinfo) do
    {username, password} = split_userinfo(userinfo)
    %{host: host, port: port, username: username, password: password}
  end

  defp split_userinfo(nil), do: {nil, nil}
  defp split_userinfo(""), do: {nil, nil}

  defp split_userinfo(userinfo) do
    case String.split(userinfo, ":", parts: 2) do
      [username, password] -> {decode_userinfo(username), decode_userinfo(password)}
      [username] -> {decode_userinfo(username), nil}
    end
  end

  defp decode_userinfo(""), do: nil
  defp decode_userinfo(value), do: URI.decode(value)

  @doc """
  Parses a url string for a valid URI
  """
  @spec parse_url(String.t()) :: {:ok, URI.t()} | {:error, %WebSockex.URLError{}}
  def parse_url(url) do
    case URI.parse(url) do
      %URI{port: port, scheme: protocol} when protocol in ["ws", "wss"] and is_nil(port) ->
        # Someone may have deleted the URI config but I'm going to assume it's
        # just that the application didn't get them registered.
        {:error, %WebSockex.ApplicationError{reason: :not_started}}

      # This is confusing to look at. But it's just a match with multiple guards
      %URI{host: host, port: port, scheme: protocol}
      when is_nil(host)
      when is_nil(port)
      when protocol not in ["ws", "wss", "http", "https"] ->
        {:error, %WebSockex.URLError{url: url}}

      %URI{path: nil} = uri ->
        {:ok, %{uri | path: "/"}}

      %URI{} = uri ->
        {:ok, uri}
    end
  end

  @doc """
  Parses a URI host
  Host can be "x.y.z.t" or "some.name.domain". If "x.y.z.t", the function
  will return a valid :inet.ip_address() which __MODULE__.open_socket
  accepts. This will prevent extra DNS operations which can time out
  in some contexts
  """
  @spec parse_host(String.t()) :: charlist() | :inet.ip_address()
  def parse_host(host) do
    parsed =
      host
      |> to_charlist()
      |> :inet.parse_address()

    case parsed do
      {:error, :einval} -> to_charlist(host)
      {:ok, addr} -> addr
    end
  end

  @doc """
  Sends data using the `conn_mod` module.
  """
  @spec socket_send(__MODULE__.t(), binary) :: :ok | {:error, reason :: term}
  def socket_send(conn, message) do
    case conn.conn_mod.send(conn.socket, message) do
      :ok -> :ok
      {:error, error} -> {:error, %WebSockex.ConnError{original: error}}
    end
  end

  @doc """
  Opens a socket to a uri and returns a conn struct.

  When a proxy is configured, first connects to the proxy, sends HTTP CONNECT,
  then upgrades to SSL if the target is a secure WebSocket (wss://).
  """
  @spec open_socket(__MODULE__.t()) :: {:ok, __MODULE__.t()} | {:error, term}
  def open_socket(conn)

  # Tunnel any TCP target through an HTTP CONNECT proxy, then upgrade to TLS
  # when the WebSocket itself is secure.
  def open_socket(%{proxy: %{host: proxy_host, port: proxy_port}} = conn) do
    case :gen_tcp.connect(
           parse_host(proxy_host),
           proxy_port,
           socket_connection_options(conn),
           conn.socket_connect_timeout
         ) do
      {:ok, tcp_socket} ->
        open_proxy_tunnel(tcp_socket, conn)

      {:error, error} ->
        {:error, %WebSockex.ConnError{original: error}}
    end
  end

  # A proxy that is not a host/port map must not fall through to a direct connection.
  def open_socket(%{proxy: proxy}) when not is_nil(proxy) do
    invalid_proxy_error(proxy)
  end

  # Non-proxy TCP connection
  def open_socket(%{conn_mod: :gen_tcp} = conn) do
    case :gen_tcp.connect(
           parse_host(socket_host(conn)),
           conn.port,
           socket_connection_options(conn),
           conn.socket_connect_timeout
         ) do
      {:ok, socket} ->
        {:ok, Map.put(conn, :socket, socket)}

      {:error, error} ->
        {:error, %WebSockex.ConnError{original: error}}
    end
  end

  # Non-proxy SSL connection
  def open_socket(%{conn_mod: :ssl} = conn) do
    with {:ok, options} <- ssl_connection_options(conn),
         options = pin_server_name(options, conn),
         {:ok, socket} <-
           :ssl.connect(
             parse_host(socket_host(conn)),
             conn.port,
             options,
             conn.socket_connect_timeout
           ) do
      {:ok, Map.put(conn, :socket, socket)}
    else
      {:error, error} ->
        {:error, %WebSockex.ConnError{original: error}}
    end
  end

  defp open_proxy_tunnel(tcp_socket, conn) do
    with :ok <- send_connect_request(tcp_socket, conn),
         {:ok, _headers} <- receive_connect_response(tcp_socket, conn.socket_recv_timeout),
         {:ok, socket} <- tunnel_socket(tcp_socket, conn) do
      {:ok, Map.put(conn, :socket, socket)}
    else
      {:error, error} ->
        # conn.socket is only assigned after the tunnel succeeds, so close the
        # proxy TCP socket here or the descriptor leaks in the caller.
        :gen_tcp.close(tcp_socket)
        {:error, %WebSockex.ConnError{original: error}}
    end
  end

  defp tunnel_socket(tcp_socket, %{conn_mod: :ssl} = conn) do
    with {:ok, options} <- ssl_connection_options(conn) do
      :ssl.connect(
        tcp_socket,
        ensure_server_name_indication(options, conn.host),
        conn.socket_connect_timeout
      )
    end
  end

  defp tunnel_socket(tcp_socket, %{conn_mod: :gen_tcp}), do: {:ok, tcp_socket}

  # A socket upgrade has no Host argument, so OTP will not set SNI or check the
  # certificate against the destination unless we pass it explicitly.
  # IP literals are not legal SNI names (RFC 6066), so leave the option unset.
  defp ensure_server_name_indication(options, host) do
    cond do
      Keyword.has_key?(options, :server_name_indication) ->
        options

      ip_literal?(host) ->
        options

      true ->
        Keyword.put(options, :server_name_indication, String.to_charlist(host))
    end
  end

  defp ip_literal?(host), do: literal_family(host) != nil

  # :ssl.connect uses its Host argument for SNI and for hostname verification.
  # That argument is the dial address, so a pinned connect_host would replace
  # the URL host. server_name_indication keeps both on the URL host. An option
  # the caller already set is left alone.
  defp pin_server_name(options, %{connect_host: host} = conn) when is_binary(host) do
    ensure_server_name_indication(options, conn.host)
  end

  defp pin_server_name(options, _conn), do: options

  # Address the connection is made to. With a proxy this is the CONNECT target;
  # the proxy socket itself is opened to the proxy host. Without a proxy this
  # is the TCP or TLS peer. The URL host stays on the WebSocket Host header.
  defp socket_host(%{connect_host: host}) when is_binary(host), do: host
  defp socket_host(%{host: host}), do: host

  # Send HTTP CONNECT request to proxy
  defp send_connect_request(socket, conn) do
    host_port = connect_authority(socket_host(conn), conn.port)

    request = [
      "CONNECT #{host_port} HTTP/1.1\r\n",
      "Host: #{host_port}\r\n",
      "Proxy-Connection: Keep-Alive\r\n",
      proxy_authorization_header(conn.proxy),
      "\r\n"
    ]

    :gen_tcp.send(socket, request)
  end

  # IPv6 literals must be bracketed in the CONNECT request-target and Host header.
  # URI.parse stores them without brackets (`"::1"`), which would produce
  # `CONNECT ::1:443 HTTP/1.1`.
  defp connect_authority(host, port) do
    "#{bracket_ipv6_host(host)}:#{port}"
  end

  defp bracket_ipv6_host("[" <> _ = host), do: host

  defp bracket_ipv6_host(host) do
    if String.contains?(host, ":"), do: "[#{host}]", else: host
  end

  defp proxy_authorization_header(%{username: username} = proxy)
       when is_binary(username) and username != "" do
    credentials = Base.encode64(username <> ":" <> proxy_password(proxy))
    "Proxy-Authorization: Basic #{credentials}\r\n"
  end

  defp proxy_authorization_header(_proxy), do: ""

  defp proxy_password(%{password: password}) when is_binary(password), do: password
  defp proxy_password(_proxy), do: ""

  # Receive and validate HTTP CONNECT response
  defp receive_connect_response(socket, timeout) do
    receive_connect_response(socket, timeout, "")
  end

  defp receive_connect_response(socket, timeout, buffer) do
    case Regex.match?(~r/\r\n\r\n/, buffer) do
      true ->
        # Parse the response
        case :erlang.decode_packet(:http_bin, buffer, []) do
          {:ok, {:http_response, _version, 200, _message}, rest} ->
            # Parse headers (we don't really need them but should consume them)
            parse_connect_headers(rest)

          {:ok, {:http_response, _, code, message}, _} ->
            {:error, {:proxy_error, code, message}}

          {:error, error} ->
            {:error, error}
        end

      false ->
        case :gen_tcp.recv(socket, 0, timeout) do
          {:ok, data} ->
            receive_connect_response(socket, timeout, buffer <> data)

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp parse_connect_headers(rest, headers \\ []) do
    case :erlang.decode_packet(:httph_bin, rest, []) do
      {:ok, {:http_header, _len, field, _res, value}, rest} ->
        parse_connect_headers(rest, [{field, value} | headers])

      {:ok, :http_eoh, _body} ->
        {:ok, headers}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Closes the socket and returns the Conn map without the socket.

  When the `:socket` field is `nil` in the struct, the function just returns
  the struct as is.
  """
  @spec close_socket(__MODULE__.t()) :: %WebSockex.Conn{socket: nil}
  def close_socket(conn)
  def close_socket(%{socket: nil} = conn), do: conn

  def close_socket(%{socket: socket} = conn) do
    conn.conn_mod.close(socket)
    %{conn | socket: nil}
  end

  @doc """
  Builds the request to be sent along the newly opened socket.

  The key parameter is part of the websocket handshake process.
  """
  @spec build_request(__MODULE__.t(), key :: String.t()) :: {:ok, String.t()}
  def build_request(conn, key) do
    host = handshake_host(conn.host, conn.port)

    headers =
      ([
         {"Host", host},
         {"Connection", "Upgrade"},
         {"Upgrade", "websocket"},
         {"Sec-WebSocket-Version", "13"},
         {"Sec-WebSocket-Key", key}
       ] ++ conn.extra_headers)
      |> Enum.map(&format_header/1)

    # Build the request
    request =
      ["GET #{build_full_path(conn)} HTTP/1.1" | headers]
      |> Enum.join("\r\n")

    {:ok, request <> "\r\n\r\n"}
  end

  @doc """
  Waits for the request response, decodes the packet, and returns the response
  headers.

  Sends any access information in the buffer back to the process as a message
  to be processed.
  """
  @spec handle_response(__MODULE__.t(), pid()) :: {:ok, [header]} | {:error, reason :: term}
  def handle_response(conn, owner_pid) do
    with {:ok, buffer} <- wait_for_response(conn),
         {:ok, headers, buffer} <- decode_response(buffer) do
      # Send excess buffer back to the process
      if buffer != "" do
        send(owner_pid, {transport(conn.conn_mod), conn.socket, buffer})
      end

      {:ok, headers}
    end
  end

  @doc """
  Sets the socket to active.
  """
  @spec set_active(__MODULE__.t(), true | false) :: :ok | {:error, reason :: term}
  def set_active(conn, val \\ true)

  def set_active(%{conn_mod: :gen_tcp} = conn, val) do
    :inet.setopts(conn.socket, active: val)
  end

  def set_active(%{conn_mod: :ssl} = conn, val) do
    :ssl.setopts(conn.socket, active: val)
  end

  @doc """
  Set the socket's controlling process.
  """
  @spec controlling_process(__MODULE__.t(), new_owner :: pid) :: :ok | {:error, term}
  def controlling_process(conn, new_owner) do
    conn.conn_mod.controlling_process(conn.socket, new_owner)
  end

  defp transport(:gen_tcp), do: :tcp
  defp transport(:ssl), do: :ssl
  defp transport(_), do: nil

  defp conn_module("ws"), do: :gen_tcp
  defp conn_module("http"), do: :gen_tcp
  defp conn_module("wss"), do: :ssl
  defp conn_module("https"), do: :ssl
  defp conn_module(_), do: nil

  defp wait_for_response(conn, buffer \\ "") do
    case Regex.match?(~r/\r\n\r\n/, buffer) do
      true ->
        {:ok, buffer}

      false ->
        with {:ok, data} <- conn.conn_mod.recv(conn.socket, 0, conn.socket_recv_timeout) do
          wait_for_response(conn, buffer <> data)
        else
          {:error, reason} -> {:error, %WebSockex.ConnError{original: reason}}
        end
    end
  end

  defp handshake_host(host, port) when port in [80, 443], do: bracket_ipv6_host(host)

  defp handshake_host(host, port) do
    "#{bracket_ipv6_host(host)}:#{port}"
  end

  defp format_header({field, value}) do
    "#{field}: #{value}"
  end

  defp build_full_path(%__MODULE__{path: path, query: query}) do
    struct(URI, %{path: path, query: query})
    |> URI.to_string()
  end

  defp decode_response(response) do
    case :erlang.decode_packet(:http_bin, response, []) do
      {:ok, {:http_response, _version, 101, _message}, rest} ->
        decode_headers(rest)

      {:ok, {:http_response, _, code, message}, _} ->
        {:error, %WebSockex.RequestError{code: code, message: message}}

      {:error, error} ->
        {:error, error}
    end
  end

  defp decode_headers(rest, headers \\ []) do
    case :erlang.decode_packet(:httph_bin, rest, []) do
      {:ok, {:http_header, _len, field, _res, value}, rest} ->
        decode_headers(rest, [{field, value} | headers])

      {:ok, :http_eoh, body} ->
        {:ok, headers, body}
    end
  end

  defp minimal_socket_connection_options(inet_family) do
    [
      inet_family,
      mode: :binary,
      active: false,
      packet: 0
    ]
  end

  defp socket_connection_options(%{socket_options: socket_options} = conn)
       when not is_nil(socket_options) do
    merge_socket_options(conn.inet_family, socket_options)
  end

  defp socket_connection_options(conn) do
    minimal_socket_connection_options(conn.inet_family)
  end

  # Keyword.merge/2 rejects a bare atom, so the family stays outside the merge.
  defp merge_socket_options(inet_family, extra) do
    [family | base] = minimal_socket_connection_options(inet_family)
    [family | Keyword.merge(base, extra)]
  end

  defp ssl_connection_options(%{ssl_options: ssl_options} = conn) when not is_nil(ssl_options) do
    {:ok, merge_socket_options(conn.inet_family, ssl_options)}
  end

  defp ssl_connection_options(%{insecure: true} = conn) do
    {:ok, minimal_socket_connection_options(conn.inet_family) ++ [verify: :verify_none]}
  end

  defp ssl_connection_options(%{cacerts: cacerts} = conn) when cacerts != nil do
    {:ok,
     minimal_socket_connection_options(conn.inet_family) ++
       ssl_verification_options() ++ [cacerts: cacerts]}
  end

  defp ssl_connection_options(conn) do
    with {:ok, ca_options} <- default_ca_options() do
      {:ok,
       minimal_socket_connection_options(conn.inet_family) ++
         ssl_verification_options() ++ ca_options}
    end
  end

  defp ssl_verification_options do
    [
      verify: :verify_peer,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end

  defp default_ca_options do
    if Code.ensure_loaded?(:public_key) and function_exported?(:public_key, :cacerts_get, 0) do
      try do
        {:ok, [cacerts: :public_key.cacerts_get()]}
      rescue
        _ -> castore_options()
      end
    else
      castore_options()
    end
  end

  defp castore_options do
    if Code.ensure_loaded?(CAStore) do
      {:ok, [cacertfile: CAStore.file_path()]}
    else
      {:error,
       "No CA trust store is available; WebSockex verifies TLS peers by default. " <>
         "Pass cacerts: or ssl_options:, add :castore to your dependencies, run OTP 25+, " <>
         "or pass insecure: true to disable verification."}
    end
  end
end
