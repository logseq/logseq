# Herdr for Logseq QuickJS

Use the desktop QuickJS host, Node.js and Herdr Core (`hc` 0.1.23 tested).
Build from the repository root with the SDK dependencies installed.

```sh
pnpm --dir libs build:quickjs --env plugin=examples/herdr/main.ts --env output=examples/herdr/main.mjs
```

1. Load the directory containing `manifest.json` and `main.mjs` as an unpacked plugin. Allow access to the local network.
2. Use `hc --json ls` to identify a live root running your trusted Lead. Sending text to a shell terminal can execute commands. Only select terminals running the intended assistant.
3. Generate a private key, copy it to **Bridge key** in the plugin settings and start the loopback bridge. On macOS, replace `t1` below with the chosen address. Additional root addresses are optional. Omit all addresses for a read-only view.

```sh
export HERDR_BRIDGE_KEY="$(openssl rand -hex 32)"
printf '%s' "$HERDR_BRIDGE_KEY" | pbcopy
node libs/examples/herdr/bridge.mjs t1
```

The bridge samples all live terminals once a second on 127.0.0.1:17371.
Use **Reconnect** in the Herdr sidebar after a bridge restart.

- Insert `{{renderer :herdr}}` in a block for the live outline.
- Insert `{{renderer :herdr, t3}}` for a single address. Nest these blocks manually for a custom outline. Status updates only change the rendered view.
- Select **Talk to** in the sidebar to send a single line to a Lead. **Read output** shows up to 12 recent lines. Delivery can precede the start of work. Check the output before retrying an unconfirmed delivery.
