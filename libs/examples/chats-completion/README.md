# Ask Chats

Build from the repository root with the desktop host and QuickJS SDK from this branch.

```sh
mkdir -p dist/chats-completion
cp libs/examples/chats-completion/manifest.json dist/chats-completion/
libs/node_modules/.bin/webpack --config libs/webpack.config.quickjs.js \
  --env plugin="$PWD/libs/examples/chats-completion/index.ts" \
  --env output="$PWD/dist/chats-completion/main.mjs"
shasum -a 256 dist/chats-completion/main.mjs
```

Copy the chats-completion folder to ~/.logseq/plugins/. Merge the entry below into ~/.logseq/local-services.json using the reviewed bundle's SHA-256. Recheck it after each build. This permits the plugin to send prompts to the first connected Chats model. A remote model may charge for requests.

```json
{
  "chats-completion": {
    "sha256": "<main.mjs SHA-256>",
    "imports": ["chats/llm/1/complete"]
  }
}
```

Enable Chats and the example plugin. Connect a model in Chats, then open **Ask Chats** in split search. Enter a prompt and click **Send to Chats**. The response appears below the button. Remove the approval to revoke future calls.

The SDK constructs a local proxy. The host checks the exact method, caller and approval on each call. This desktop example allows one completion at a time, an 8 KiB prompt, a 24 KiB response and an eight-second deadline. It sends just the prompt with no tools, files or graph context. A disconnected provider returns Unsupported. Missing approval returns Permission_denied.
