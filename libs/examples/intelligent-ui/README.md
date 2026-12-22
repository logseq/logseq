# Intelligent UI

From libs, install dependencies and build the portable module.

```sh
pnpm install --ignore-workspace --frozen-lockfile
pnpm run build:quickjs --env plugin=examples/intelligent-ui/main.ts --env output=examples/intelligent-ui/main.mjs
```

Load the directory containing manifest.json and main.mjs as an unpacked
desktop plugin. In a block, enter `{{renderer :intelligent-ui, (task TODO)}}`
or substitute the body of a simple query. Refresh reruns the query.

The first 20 matches appear by page with up to 240 code points per title.
Group with ChatGPT opens an editable prompt containing indexed titles.
Review before sending. The optional [desktop helper](../../README.quickjs.md#chatgpt-plan-usage-on-desktop)
requires sign-in and plan usage. Group by page restores the local view.
