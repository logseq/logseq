(** Browser OPFS import lifecycle regression coverage.  This drives the real
    db-worker Comlink endpoints in a dedicated module worker, without the app
    shell, so the test can control cancellation and same-name recreation
    deterministically. *)

open Fest.Promise

let test_url path =
  Printf.sprintf "http://localhost:%d/%s" Config.port path

let worker_lifecycle_probe =
  {|(async () => {
    const suffix = 'e2e' + Date.now().toString(36) + Math.random().toString(36).slice(2, 8);
    const repo = 'logseq_db_opfslifecycle' + suffix;
    const poolDir = '.logseq-pool-opfslifecycle' + suffix;
    const marker = '.logseq-imp-opfslifecycle' + suffix;
    const kw = name => '~:' + name;
    const tmap = entries => ['^ ', ...entries.flatMap(([key, value]) => [kw(key), value])];
    const transitArgs = value => JSON.stringify(value);
    const fileMap = (path, content) => tmap([
      ['path', path],
      ['file/content', content]
    ]);
    const configFile = fileMap('logseq/config.edn', '{}');
    const files = [fileMap('pages/Home.md', '- imported block')];
    const createImportArgs = transitArgs([repo, tmap([
      ['config', '{:feature/enable-git-auto-commit? false}'],
      ['graph-git-sha', 'e2e'],
      ['import-type', kw('file-graph')],
      ['background?', true],
      ['create-only?', true],
      ['close-other-db?', false]
    ])]);
    const importArgs = transitArgs([repo, configFile, files, tmap([])]);
    const repoArgs = transitArgs([repo]);
    const regularCreateArgs = transitArgs([repo, tmap([
      ['config', '{:feature/enable-git-auto-commit? false}'],
      ['graph-git-sha', 'e2e'],
      ['close-other-db?', false]
    ])]);

    const worker = new Worker('/js/db-worker.js', {type: 'module'});
    let seq = 0;
    function call(name, args) {
      const id = 'opfs-probe-' + (++seq);
      return new Promise(resolve => {
        const listener = event => {
          const data = event.data;
          if (!data || data.id !== id) return;
          worker.removeEventListener('message', listener);
          if (data.type === 'RAW') {
            resolve({transport: 'resolved', value: data.value});
          } else if (data.type === 'HANDLER') {
            resolve({transport: 'rejected', value: JSON.stringify(data.value).slice(0, 500)});
          } else {
            resolve({transport: 'unknown', value: JSON.stringify(data).slice(0, 500)});
          }
        };
        worker.addEventListener('message', listener);
        worker.postMessage({
          id,
          type: 'APPLY',
          path: ['remoteInvoke'],
          argumentList: [
            {type: 'RAW', value: name},
            {type: 'RAW', value: args}
          ]
        });
      });
    }
    const isErrorTransit = value => typeof value === 'string' &&
      (value.includes('~#js/Error') || value.includes('~#error'));
    const rootNames = async () => {
      const root = await navigator.storage.getDirectory();
      const names = [];
      for await (const entry of root.values()) names.push(entry.kind + ':' + entry.name);
      return names;
    };
    const summarize = outcome => ({
      transport: outcome.transport,
      taggedError: isErrorTransit(outcome.value),
      preview: typeof outcome.value === 'string' ? outcome.value.slice(0, 180) : String(outcome.value)
    });

    const out = {repo, poolDir, marker};
    try {
      out.create = summarize(await call('thread-api/create-or-open-db', createImportArgs));
      out.afterCreateNames = await rootNames();

      // Cancellation may win the invoke race. The endpoint records it even
      // when no import is active yet, then the import observes it at its
      // first cooperative checkpoint; this makes terminal cancellation
      // deterministic without timing a large directory import.
      out.cancel = summarize(await call('thread-api/cancel-import-file-graph', repoArgs));
      out.importResult = summarize(await call('thread-api/import-file-graph', importArgs));
      out.afterCancelNames = await rootNames();

      // Rollback and same-name recreation both prepare the same sqlite-wasm
      // pool name. They only succeed when terminal cleanup used removeVfs():
      // recursive OPFS deletion alone would leave installOpfsSAHPoolVfs's
      // cached pool object pointing at the removed .opaque directory.
      out.unlink = summarize(await call('thread-api/unsafe-unlink-db', repoArgs));
      out.afterUnlinkNames = await rootNames();
      out.recreate = summarize(await call('thread-api/create-or-open-db', regularCreateArgs));
      out.afterRecreateNames = await rootNames();
      if (!out.recreate.taggedError) {
        out.cleanupClose = summarize(await call('thread-api/close-db', repoArgs));
        out.cleanupUnlink = summarize(await call('thread-api/unsafe-unlink-db', repoArgs));
      }
    } catch (error) {
      out.fatal = String(error && error.message ? error.message : error);
    } finally {
      worker.terminate();
    }

    out.checks = {
      createSucceeded: out.create && out.create.transport === 'resolved' && !out.create.taggedError,
      initiallyPresent: !!(out.afterCreateNames || []).includes('directory:' + poolDir) &&
        !!(out.afterCreateNames || []).includes('file:' + marker),
      cancelRejectedImport: !!(out.importResult && out.importResult.taggedError),
      terminalCleanupRemovedPool: !(out.afterCancelNames || []).includes('directory:' + poolDir),
      terminalCleanupPreservedMarker: !!(out.afterCancelNames || []).includes('file:' + marker),
      rollbackSucceeded: !!(out.unlink && !out.unlink.taggedError),
      rollbackClearedMarker: !(out.afterUnlinkNames || []).includes('file:' + marker),
      rollbackClearedPool: !(out.afterUnlinkNames || []).includes('directory:' + poolDir),
      recreateSucceeded: !!(out.recreate && !out.recreate.taggedError),
      recreationHasFreshPool: !!(out.afterRecreateNames || []).includes('directory:' + poolDir)
    };
    return JSON.stringify(out);
  })()|}

let contains_fragment json fragment = Util.contains_sub json fragment

let () =
  Fest.Promise.test "cancelled-import-removes-opfs-pool-and-cached-vfs-before-recreation" (fun () ->
    let* browser = Playwright.launch ~headless:Config.headless ~slow_mo:Config.slow_mo Playwright.chromium in
    let* page = Playwright.browser_new_page browser in
    Playwright.set_default_timeout page 30000.;
    let* _ = Playwright.goto page ~wait_until:"commit" (test_url "js/db-worker.js") in
    let* (result : string) = Playwright.evaluate page worker_lifecycle_probe in
    let* () = Playwright.browser_close browser in
    Fest.equal (contains_fragment result "\"createSucceeded\":true") true Fest.expect;
    Fest.equal (contains_fragment result "\"initiallyPresent\":true") true Fest.expect;
    Fest.equal (contains_fragment result "\"cancelRejectedImport\":true") true Fest.expect;
    Fest.equal (contains_fragment result "\"terminalCleanupRemovedPool\":true") true Fest.expect;
    Fest.equal (contains_fragment result "\"terminalCleanupPreservedMarker\":true") true Fest.expect;
    Fest.equal (contains_fragment result "\"rollbackSucceeded\":true") true Fest.expect;
    Fest.equal (contains_fragment result "\"rollbackClearedMarker\":true") true Fest.expect;
    Fest.equal (contains_fragment result "\"rollbackClearedPool\":true") true Fest.expect;
    Fest.equal (contains_fragment result "\"recreateSucceeded\":true") true Fest.expect;
    Fest.equal (contains_fragment result "\"recreationHasFreshPool\":true") true Fest.expect;
    Js.Promise.resolve ())
