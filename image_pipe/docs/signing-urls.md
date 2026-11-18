# Signing URLs and rotating keys

Require signed URLs, so the server serves only the URLs your application
generated, and replace the signing key later without breaking URLs in use.
This assumes ImagePipe running in your app or as `image_pipe_server`, with
URLs built by `ImagePipe.URL`. [Signing and source concealment](urls.md)
explains what a signature covers.

## Generate a key

A signing key is a hex string of at least 64 digits (32 bytes). A shorter key
stops `image_pipe_server` at startup and raises `ArgumentError` when ImagePipe
is configured in your app. Generate 32 random bytes:

```sh
openssl rand -hex 32
```

Store the result as a secret, for example in an environment variable named
`IMAGE_PIPE_SIGNING_KEY`. Keep the key on your servers.

Give each image service its own key. The hostname is outside the signature
([what a signature covers](urls.md#what-a-signature-covers)), so services
that share a key accept each other's URLs.

## Configure the server

<!-- tabs-open -->

### image_pipe_server

Pass the key in `IPS_URL__KEYS`, or in a file named by `IPS_URL__KEYS_FILE`
for Docker and Kubernetes secrets:

```sh
IPS_URL__KEYS=0123abcd…
```

The server reads it at startup. See
[`[url]`](../../image_pipe_server/docs/server-configuration.md#url).

### Plug

Give the instance the key. `base_url`, the path the router forwards to
`ImagePipe.Plug`, lets the builder in the next step produce full URLs:

```elixir
# lib/my_app/application.ex
{ImagePipe,
 name: MyApp.Images,
 base_url: "/images",
 keys: [System.fetch_env!("IMAGE_PIPE_SIGNING_KEY")],
 sources: [...]}
```

<!-- tabs-close -->

From now on, the server answers unsigned URLs with `403` and the body
`invalid signature`.

## Sign URLs in the builder

In an app that serves its own URLs, build them from the instance's URL
configuration, which already has the key:

```elixir
url_config = ImagePipe.url_config(MyApp.Images)
```

An application that builds URLs for a separate server uses the same key:

```elixir
url_config =
  ImagePipe.URL.config(
    base_url: "https://img.example.com/images",
    keys: [System.fetch_env!("IMAGE_PIPE_SIGNING_KEY")]
  )
```

Every URL generated from `url_config` is signed. With the second
configuration:

```elixir
thumbnail = ImagePipe.URL.new(url_config) |> ImagePipe.URL.group(resize: [width: 400])

ImagePipe.URL.url!(thumbnail, "photos/beach.jpg")
# "https://img.example.com/images/sig=Sr0wHrHp…/w=400/src/photos%2Fbeach.jpg"
```

Generate URLs in server code, such as a controller or template, and send the
browser only the finished URL. ImagePipe accepts any signed URL, so check a
value your app takes from a visitor, such as a width from a query string,
before you put it in a URL. Assign `thumbnail` to the template, then:

```heex
<img src={ImagePipe.URL.url!(@thumbnail, @photo.source)} />
```

To sign a path you built yourself, pass it to `ImagePipe.URL.sign_path/2`
and prepend the base URL yourself:
`"https://img.example.com/images" <> ImagePipe.URL.sign_path("/w=400/src/photos/beach.jpg", url_config)`.

## Add an expiry

To make a URL stop working at a given time, pass `expires` as a Unix time in
seconds:

```elixir
ImagePipe.URL.new(url_config, expires: System.os_time(:second) + 3600)
```

After that second, the URL answers `410` with the body `expired`. A new
expiry gives a new URL, which browsers and CDNs can't serve from their
cache. To keep one URL per image for a while, round the expiry up, for
example to the end of the day.

## Check that signing works

Request a generated URL, then the same URL with one option changed:

```sh
curl -s -o /dev/null -w "%{http_code}\n" "https://img.example.com/images/sig=Sr0wHrHp…/w=400/src/photos%2Fbeach.jpg"
# 200
curl -s -w "\n%{http_code}\n" "https://img.example.com/images/sig=Sr0wHrHp…/w=800/src/photos%2Fbeach.jpg"
# invalid signature
# 403
```

## Shorten signatures

A signature is 43 characters by default: the full 32-byte HMAC, written in
base64url. Set `signature_bytes` to a number from 16 to 32 to keep only that
many bytes of it. With `16`, a signature is 22 characters, and guessing one
takes about 2<sup>128</sup> requests to the server.

The server accepts a signature of any length from `signature_bytes` up to 32
bytes. Lower the server's value first, then the builder's, so URLs signed at
the old length keep working:

<!-- tabs-open -->

### image_pipe_server

```sh
IPS_URL__SIGNATURE_BYTES=16
```

### Plug

```elixir
# lib/my_app/application.ex
{ImagePipe,
 name: MyApp.Images,
 keys: [System.fetch_env!("IMAGE_PIPE_SIGNING_KEY")],
 signature_bytes: 16,
 sources: [...]}
```

<!-- tabs-close -->

In an app that serves its own URLs, `ImagePipe.url_config(MyApp.Images)`
picks up the same value, so this is one change. An application that builds
URLs for a separate server passes `signature_bytes: 16` to
`ImagePipe.URL.config/1` as well.

To raise the value, raise the builder's first. Raise the server's once URLs
with shorter signatures are out of use, since the server answers those with
`403`. In an app that serves its own URLs, raising the one setting breaks the
shorter URLs already issued.

## Rotate the key

During the switch, both lists hold the old and the new key:

1. Generate a new key.
2. Add the new key to the server's list, after the current one, and restart
   the server: `IPS_URL__KEYS=<old>,<new>` for `image_pipe_server`, or
   `keys: [old, new]` for the Plug. The server now accepts both keys.
3. Put the new key first in the builder's list and keep the old key second:
   `keys: [new, old]`. New URLs are signed with the new key.
4. Wait until nothing requests URLs signed with the old key: after the
   longest `expires` you gave out, and after pages and caches holding those
   URLs have been refreshed. A URL without `expires` stays valid as long as
   the server has its key.
5. Remove the old key from both lists.

In an app that serves its own URLs, the server and the builder share one
list, so steps 2 and 3 are one change to `keys: [new, old]`. When several
nodes run the app, deploy `keys: [old, new]` to every node first, then
`keys: [new, old]`, so no node signs with a key another node doesn't accept
yet.

To see which key verified each request, read `sig_key` in the request's log
line: the position of the key in the server's list, counting from `0`. The
server logs a line per request by default. For the Plug, call
`ImagePipe.Telemetry.attach_default_logger()` at startup (see
[Monitoring with telemetry](telemetry.md)).

```text
[info] GET /sig=Sr0wHrHp…/w=400/src/photos%2Fbeach.jpg 200 41ms 4.6kB sig_key=1 cache=hit source=images
```

During step 4, the server's list is `[old, new]`, so `sig_key=0` means a URL
signed with the old key was requested. With one shared `[new, old]` list,
the old key is `sig_key=1`. In your app, a custom handler reads the same
number as `:sig_key` from the
[`[:request, :summary]`](telemetry-events.md#request-summary) event.

## Let clients choose a preset

A client, such as a mobile app that picks an image size for its screen, can
add a preset to a signed URL without a new signature. List the presets
clients may add. Each must be a preset defined in the server's configuration
([defining presets](defining-presets.md)), and not a
[pipeline preset](presets.md#single-group-and-pipeline-presets):

<!-- tabs-open -->

### image_pipe_server

```toml
[url]
client_presets = ["poster-320", "poster-640"]

[processing.presets]
poster-320 = "w=320/h=180/fit=cover"
poster-640 = "w=640/h=360/fit=cover"
```

### Plug

```elixir
# lib/my_app/application.ex
{ImagePipe,
 name: MyApp.Images,
 keys: [System.fetch_env!("IMAGE_PIPE_SIGNING_KEY")],
 presets: %{"poster-320" => "w=320/h=180/fit=cover", "poster-640" => "w=640/h=360/fit=cover"},
 client_presets: ["poster-320", "poster-640"],
 sources: [...]}
```

In the Plug, presets loaded while serving a request
([storing presets in a database](storing-presets-in-a-database.md)) can't be
listed.

<!-- tabs-close -->

Send the client a signed URL for the image. The client writes
`preset=<name>/` in front of its `sig=` segment:

```text
https://img.example.com/images/sig=Kq3vY1Tn…/src/photos%2Fbeach.jpg
https://img.example.com/images/preset=poster-320/sig=Kq3vY1Tn…/src/photos%2Fbeach.jpg
https://img.example.com/images/preset=poster-640/sig=Kq3vY1Tn…/src/photos%2Fbeach.jpg
```

All three URLs carry the same signature. Name several presets separated by
commas, such as `preset=poster-320,dark/`. To check the list, request a URL
with a preset that isn't in it. The server answers `403` with the body
`invalid signature`, and logs the reason `client preset not allowed`.
Presets the client adds count toward the
[limit of 16](requesting-images.md#url-structure) together with those in
the signed part. Over the limit, the server answers `400`.

Options in the signed part of the URL override the preset's options. With a
signed `/h=200/src/photos%2Fbeach.jpg`, `preset=poster-320` gives an image
320 pixels wide and 200 high. Presets in the signed part's first group
apply after the client's, so their options win too: a client's `preset=poster-320/` on a
signed `/preset=dark/src/…` works as `preset=poster-320,dark`. An `expires`
in the signed part applies with every preset.

The signature doesn't cover the preset, so:

- The URL without a preset stays valid, and serves the image with the
  options in its signed part.
- Every signed URL accepts every listed preset. Leave out presets that serve
  the full-size image or remove a watermark.

## Allow unsigned URLs

> #### Unsigned URLs belong on a private network {: .warning}
>
> Anyone who can reach a server that accepts unsigned URLs chooses every
> option of every request, and each request costs the server CPU and memory.
> Serve public traffic, including traffic through a CDN, with signed URLs.

Without signing keys, `image_pipe_server` doesn't start, and `ImagePipe.Plug`
raises `ArgumentError` on every request. For a server that only your own
services can reach, allow unsigned URLs:

<!-- tabs-open -->

### image_pipe_server

```toml
[url]
allow_unsigned = true
```

### Plug

```elixir
# lib/my_app/application.ex
{ImagePipe, name: MyApp.Images, allow_unsigned: true, sources: [...]}
```

<!-- tabs-close -->

`image_pipe_server` and an `ImagePipe` instance then log a warning when they
start.

## Next steps

- [Shared URL settings](shared-url-settings.md): everything else the server
  and an external builder must agree on.
- [Source concealment](urls.md#source-concealment): hide the image's path
  in the URL as well.
- [Serving images through a CDN](serving-through-a-cdn.md): cache lifetimes
  for URLs with an expiry.
