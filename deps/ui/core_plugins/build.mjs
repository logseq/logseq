import { build } from 'vite'
import { resolve } from 'node:path'
import { writeFileSync } from 'node:fs'

const sdk = resolve(process.env.DUNE_SOURCEROOT, '../../libs/src/LSPlugin.workspace.ts')
const [bundle] = await build({
  configFile: false,
  logLevel: 'error',
  resolve: { alias: { '@logseq/libs': sdk } },
  build: {
    target: 'es2020', write: false, minify: 'oxc',
    lib: { entry: resolve('entry.mjs'), formats: ['iife'], name: 'LogseqCore' },
  },
})
const [output] = bundle.output
if (bundle.output.length !== 1 || output.type !== 'chunk') throw new Error('Expected one plugin bundle')
const source = output.code
if (source.includes('|bundle}')) throw new Error('Unexpected OCaml string delimiter')
writeFileSync('core_bundle.ml', 'let source = {bundle|' + source + '|bundle}\n')
writeFileSync('web_bundle.ml', 'let dispatch : string -> string = [%mel.raw {bundle|(function(){' +
  source + '\nreturn LogseqCore.dispatch;})()|bundle}]\n')
