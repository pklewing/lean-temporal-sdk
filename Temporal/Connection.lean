/-!
# Connection options: server address, TLS, API key

Workers (`WorkerOptions.connection`) and clients (`Client.connect`) take a
`ConnectionOptions`. A plain address string converts to one, so
`Client.connect "http://localhost:7233"` keeps working.

`ConnectionOptions.fromEnv` reads the variables the `temporal` CLI uses:

| Variable | Meaning |
|---|---|
| `TEMPORAL_ADDRESS` | `host:port` or a URL (default `localhost:7233`) |
| `TEMPORAL_TLS` | `true` or `false`; default: on if any other TLS variable or an API key is set |
| `TEMPORAL_TLS_CA_PATH` | PEM file of the CA that signed the server certificate (default: the system's roots) |
| `TEMPORAL_TLS_SERVER_NAME` | name to check the server certificate against (default: the address's host) |
| `TEMPORAL_TLS_CERT_PATH`, `TEMPORAL_TLS_KEY_PATH` | PEM client certificate and key, for mutual TLS |
| `TEMPORAL_API_KEY` | API key, sent as `Authorization: Bearer …` (Temporal Cloud) |

Keys and certificates are only passed to Core: `toString` shows which are
set, never their content.
-/

namespace Temporal

/-- TLS settings; `none` fields take Core's defaults. -/
structure TlsOptions where
  /-- PEM of the CA that signed the server certificate; `none` = the system's roots. -/
  serverRootCa : Option String := none
  /-- Name to check the server certificate against; `none` = the address's host. -/
  serverName : Option String := none
  /-- PEM client certificate, for mutual TLS (needs `clientKey`). -/
  clientCert : Option String := none
  /-- PEM private key of `clientCert`. -/
  clientKey : Option String := none
  deriving Inhabited

/-- Where and how to connect to the server. -/
structure ConnectionOptions where
  /-- `host:port` or a URL. Without a scheme, `https://` with TLS, `http://` without. -/
  target : String := "localhost:7233"
  /-- TLS; `none` = plain text (the dev server). -/
  tls : Option TlsOptions := none
  /-- API key (Temporal Cloud), sent as `Authorization: Bearer …`. Usually with TLS. -/
  apiKey : Option String := none
  deriving Inhabited

instance : Coe String ConnectionOptions := ⟨fun target => { target }⟩

namespace ConnectionOptions

/-- The URL handed to Core: a scheme is added if missing; with TLS an
`http://` target becomes `https://`. -/
def url (c : ConnectionOptions) : String :=
  let scheme := if c.tls.isSome then "https://" else "http://"
  match c.target.splitOn "://" with
  | [hostPort] => scheme ++ hostPort
  | ["http", rest] => if c.tls.isSome then "https://" ++ rest else c.target
  | _ => c.target

/-- A description without secrets, for logs. -/
def describe (c : ConnectionOptions) : String :=
  let tls := match c.tls with
    | none => ""
    | some t =>
      let parts := (if t.serverRootCa.isSome then ["CA"] else []) ++
        (match t.serverName with | some n => [s!"server name {n}"] | none => []) ++
        (if t.clientCert.isSome then ["client certificate"] else [])
      if parts.isEmpty then " (TLS)" else s!" (TLS: {String.intercalate ", " parts})"
  c.url ++ tls ++ (if c.apiKey.isSome then " (API key)" else "")

instance : ToString ConnectionOptions := ⟨describe⟩

/-- The options from the `temporal` CLI's environment variables (see the
module doc). Certificate and key files are read here. -/
def fromEnv : IO ConnectionOptions := do
  let get := fun (v : String) => do
    return (← IO.getEnv v).bind fun s => if s.isEmpty then none else some s
  let file := fun (v : String) => do
    match ← get v with
    | some p => return some (← IO.FS.readFile p)
    | none => return none
  let target := (← get "TEMPORAL_ADDRESS").getD "localhost:7233"
  let apiKey ← get "TEMPORAL_API_KEY"
  let tls : TlsOptions := { serverRootCa := ← file "TEMPORAL_TLS_CA_PATH"
                            serverName := ← get "TEMPORAL_TLS_SERVER_NAME"
                            clientCert := ← file "TEMPORAL_TLS_CERT_PATH"
                            clientKey := ← file "TEMPORAL_TLS_KEY_PATH" }
  let anyTls := tls.serverRootCa.isSome || tls.serverName.isSome || tls.clientCert.isSome ||
    tls.clientKey.isSome || apiKey.isSome
  let on := match (← get "TEMPORAL_TLS").map String.toLower with
    | some "true" | some "1" => true
    | some "false" | some "0" => false
    | _ => anyTls
  return { target, tls := if on then some tls else none, apiKey }

end ConnectionOptions

end Temporal
