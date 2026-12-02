import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/elia start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :elia, EliaWeb.Endpoint, server: true
end

# The test env picks its own port (config/test.exs, BROWSER-3), where the dev
# server's default 7000 is in use.
if config_env() != :test do
  config :elia, EliaWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "7000"))]
end

# SERVE-1, SERVE-2: the host a project's files are served at — a hostname of
# their own, so a browser runs what a project builds without the app's own origin
# ever serving a file that carries script (specs/preview-host.md). A host without
# a port is reached over HTTPS, one with a port over plain HTTP; behind a tunnel
# this is the one public hostname that points at the app's own port. Unset: no
# preview host, and nothing changes.
config :elia, EliaWeb.PreviewHost, host: System.get_env("ELIA_PREVIEW_HOST")

# VOICE-7: the voice app the header's panel frames (specs/voice-panel.md) —
# Stem, unless ELIA_VOICE_URL names another; set to nothing, the panel is off
# and the header draws no control (VOICE-8).
config :elia, EliaWeb.Voice, url: System.get_env("ELIA_VOICE_URL")

config :elia, Elia.LLM.Anthropic, api_key: System.get_env("ANTHROPIC_API_KEY")
config :elia, Elia.LLM.OpenRouter, api_key: System.get_env("OPENROUTER_API_KEY")

# SOCK-1, SOCK-4: the origin a socket handshake is judged by, in every
# environment (specs/socket-origin.md). It is `:conn` — the host binding: the
# handshake's Origin must name the same host, scheme and port the handshake
# itself arrived at — unless ELIA_ALLOWED_ORIGINS names the origins the app is
# reached at, which is what an install behind a proxy that terminates TLS or
# rewrites the hostname needs.
config :elia, EliaWeb.Endpoint, check_origin: EliaWeb.SocketOrigin.check_origin()

# SOCK-6: the peers whose X-Forwarded-Proto and X-Forwarded-Host are read — the
# proxy an install sits behind, so that a /recover POST's origin (RECOVER-13) and
# the preview's host (SERVE-5) see the address the browser used. A
# comma-separated list of addresses and CIDR blocks, empty by default: with
# nothing named, no forwarded header is read at all.
config :elia, EliaWeb.TrustedProxy,
  trusted_proxies:
    "ELIA_TRUSTED_PROXIES"
    |> System.get_env("")
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

# PUSH-18: the contact a push service can reach the operator at, which some of
# them insist on in the VAPID JWT. `mailto:` by default.
config :elia, Elia.Push, subject: System.get_env("PUSH_SUBJECT")

# Reload browser tabs when matching files change. Every environment the server
# runs in gets it, not just the dev Mix env (HOT-7): the live reload and the
# in-VM code reloader (HOT-2, HOT-5) are part of the deploy. It stays in
# config/runtime.exs because it calls into Elia.Deploy, which config/config.exs
# is loaded before the project compiles.
config :elia, EliaWeb.Endpoint,
  live_reload: [
    web_console_logger: true,
    # Never reloads on notification; only a deploy loads code (DEPLOY-8).
    reloader: {Elia.Deploy, :reload, [[]]},
    patterns: Elia.Deploy.static_reload_patterns()
  ]

if config_env() == :prod do
  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :elia, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :elia, EliaWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :elia, EliaWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :elia, EliaWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
