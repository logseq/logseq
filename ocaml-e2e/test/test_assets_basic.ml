(** Port of assets_basic_test.clj. *)

open Fest.Promise

let env = Fixtures.shared_open_page ()

external random_uuid : unit -> string = "randomUUID"
  [@@mel.scope "crypto"]

let asset_path rel =
  Node.Path.normalize (Node.Path.join2 "../" rel)

external path_absolute : string -> string = "resolve" [@@mel.module "node:path"]

let asset_path_abs rel = path_absolute (asset_path rel)

let img_q = "#main-content-container .asset-container img"

let () =
  Fest.Promise.test "worker-events-reach-secondary-tab-test" (fun () ->
    let* context, _browser = Fixtures.shared_new_context () in
    let* primary = Fixtures.context_open_page context in
    let primary_env = Env.make primary in
    let graph_name = Printf.sprintf "asset-events-%.0f" (Js.Date.now ()) in
    let* () = Graph.new_graph primary_env graph_name ~enable_sync:false () in
    (* These notifications arrive as transient worker messages. They are not
       persisted in the plugin settings store. Observe the receiving tab. *)
    let* () = Playwright.add_init_script context
      {|(() => {
        window.assetEvents = [];
        const post = Worker.prototype.postMessage;
        const record = ({data}) => {
          if (typeof data !== "string" || !data.startsWith('["~:')) return;
          const [event, payload] = JSON.parse(data);
          if (event === "~:rtc-asset-upload-download-progress" || event === "~:asset-file-write-finish")
            window.assetEvents.push(payload);
        };
        Worker.prototype.postMessage = function (...args) {
          this.addEventListener("message", record);
          return post.apply(this, args);
        };
      })()|}
    in
    let* secondary = Fixtures.context_open_page context in
    let run () =
      let* _ =
        Playwright.evaluate primary
          {|(async () => {
            const repo = (await logseq.api.get_current_graph()).url;
            const channel = new BroadcastChannel('shared-service-common-channel-' + repo);
            const id = '00000000-0000-4000-8000-000000000123';
            for (const [direction, loaded] of [['upload', 0], ['upload', 68], ['download', 68]]) {
              channel.postMessage({type: 'rtc-asset-upload-download-progress', data:
                JSON.stringify(['~:rtc-asset-upload-download-progress',
                  ['^ ', '~:repo', repo, '~:asset-id', id, '~:progress',
                    ['^ ', '~:direction', '~:' + direction, '~:loaded', loaded, '~:total', 68]]])});
            }
            channel.postMessage({type: 'asset-file-write-finish', data:
              JSON.stringify(['~:asset-file-write-finish',
                ['^ ', '~:repo', repo, '~:asset-id', id, '~:ts', 12345]])});
            channel.close();
          })()|}
      in
      let* _ =
        Playwright.wait_for_function secondary
          {|(async () => {
            const repo = (await logseq.api.get_current_graph()).url;
            const id = '00000000-0000-4000-8000-000000000123';
            const field = (row, key) => {
              const index = row.indexOf('~:' + key);
              return index === -1 ? undefined : row[index + 1];
            };
            const events = window.assetEvents.filter(e =>
              field(e, 'repo') === repo && field(e, 'asset-id') === id);
            return events.some(e => {
              const p = field(e, 'progress');
              return p && field(p, 'direction') === '~:download'
                && field(p, 'loaded') === 68 && field(p, 'total') === 68;
            }) && events.some(e => field(e, 'ts') === 12345);
          })()|}
      in
      let env = Env.make secondary in
      let* _ = Util.cmdk_open env in
      let* () = Util.fill_cmdk_search env "Rebuild search index" in
      let* () = Pw.click_l (Playwright.locator_first (Util.get_by_text env "Rebuild search index" true)) in
      E2e_assert.is_visible_l (Util.get_by_text env "Search indices rebuilt successfully!" true)
    in
    run ()
    |> Js.Promise.then_ (fun () -> Playwright.page_close secondary)
    |> Js.Promise.catch (fun error ->
        let* () = Playwright.page_close secondary in
        Playwright.throw_error error))

let () =
  Fest.Promise.test "image-upload-lightbox-and-resize-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let page = Env.page env in
    let files =
      [| asset_path_abs "assets/icon.png";
         asset_path_abs "assets/splash.png";
         asset_path_abs "resources/img/logo.png" |]
    in
    let pending = ref (Array.to_list files) in
    let chooser_handler (fc : Playwright.file_chooser) =
      match !pending with
      | file :: rest ->
          pending := rest;
          ignore (Playwright.file_chooser_set_files fc [| file |])
      | [] -> ()
    in
    Playwright.on_event page "filechooser" chooser_handler;
    let* () = Block.new_block env (Const.text "image uploads") in
    let rec upload i =
      if i > Array.length files then Js.Promise.resolve ()
      else
        let* () = Util.input_command env "Upload an asset" in
        let* () = E2e_assert.have_count env img_q i in
        upload (i + 1)
    in
    let* () = upload 1 in
    let* () = E2e_assert.have_count env img_q 3 in
    (* the page is shared by every test in this namespace *)
    Playwright.off_event page "filechooser" chooser_handler;
    let imgs = Pw.q env img_q in
    let* n = Playwright.count imgs in
    let rec check_src i =
      if i >= n then Js.Promise.resolve ()
      else
        let img = Playwright.locator_nth imgs i in
        let* src = Playwright.get_attribute img "src" in
        Fest.equal (String.trim (Option.value ~default:"" src) <> "") true
          Fest.expect;
        let* (w_ : float) =
          Pw.eval_js env
            (Printf.sprintf
               "document.querySelectorAll('%s')[%d].naturalWidth" img_q i)
        in
        Fest.equal (w_ > 0.) true Fest.expect;
        check_src (i + 1)
    in
    let* () = check_src 0 in
    let first_image = Playwright.locator_first imgs in
    let* () = Pw.click_l first_image in
    let* _ = E2e_assert.is_visible env ".pswp.pswp--open" in
    let* _ =
      Playwright.wait_for_function page "window.pswp?.opener?.isOpen"
    in
    let* () =
      Pw.click_l
        (Playwright.locator_first (Pw.get_by_label env "Close"))
    in
    let* _ = E2e_assert.is_hidden env ".pswp.pswp--open" in
    let frame = Playwright.locator_first (Pw.q env "#main-content-container .ls-resize-image") in
    let bounds () =
      let* rect = Playwright.bounding_box frame in
      let box = Option.get (Js.Nullable.toOption rect) in
      let width = Playwright.box_width box in
      Js.Promise.resolve (Playwright.box_x box +. width /. 2., width)
    in
    let* () = Pw.click_l (Playwright.locator_first
      (Pw.q env "#main-content-container [id^=asset-menu-btn-]")) in
    let* () = Playwright.hover (Util.get_by_text env "Align" true) in
    let* () = Pw.click_l (Util.get_by_text env "Align center" true) in
    let* _ = Playwright.wait_for_function page
      {|() => {
        const image = document.querySelector('#main-content-container .ls-resize-image').getBoundingClientRect();
        const container = document.querySelector('#main-content-container .asset-container').getBoundingClientRect();
        return Math.abs(image.left + image.right - container.left - container.right) < 2;
      }|} in
    let resize_centered count =
      let* () = Playwright.hover frame in
      let* center, width = bounds () in
      let handle = Playwright.locator_first (Pw.q env "#main-content-container .image-resize.handle-right") in
      let* () = Playwright.hover handle in
      let* x, y = Pw.bounding_xy_l handle in
      let mouse = Playwright.page_mouse page in
      let* () = Playwright.mouse_move mouse (x +. 3.) (y +. 10.) in
      let* () = Playwright.mouse_down mouse in
      let* () = Playwright.mouse_move mouse (x +. 23.) (y +. 10.) in
      let check_resize () =
        let* midpoint, size = bounds () in
        Fest.equal (Float.abs (midpoint -. center) < 1.) true Fest.expect;
        Fest.equal (Float.abs (size -. width -. 40.) < 1.) true Fest.expect;
        Js.Promise.resolve ()
      in
      let* () = check_resize () in
      let* () = Playwright.mouse_up mouse in
      let* () = Util.wait_timeout env 250. in
      let* () = check_resize () in
      let* () = Pw.refresh env in
      let* () = E2e_assert.have_count env img_q count in
      check_resize ()
    in
    let* () = resize_centered 3 in
    (* The source asset is absent from the new page's editor tree. Its
       reference must still resize symmetrically about the same center. *)
    let* (asset_uuid : string) = Pw.eval_js env
      "document.querySelector('#main-content-container [id^=asset-menu-btn-]').id.slice('asset-menu-btn-'.length)" in
    let* reference_page = Fixtures.create_page env in
    let* _ = Api.ls_api_call env "editor.insertBlock"
      [| Api.str reference_page; Api.str ("[[" ^ asset_uuid ^ "]]") |] in
    let* () = E2e_assert.have_count env img_q 1 in
    let* () = resize_centered 1 in
    let* asset_tag =
      Api.ls_api_call env "editor.getTag"
        [| Api.str "logseq.class/Asset" |]
    in
    let* _ =
      Api.ls_api_call env "app.pushState"
        [| Api.str "page";
           Api.obj [ ("name", Api.str (Option.value ~default:"" (Api.get_uuid asset_tag ()))) ];
           Api.null |]
    in
    let* () = Pw.wait_for env ".ls-view-body .ls-table-row" in
    let* () = E2e_assert.have_count env ".ls-view-body .ls-table-row" 3 in
    let* _ =
      E2e_assert.is_visible env ".ls-table-header-cell:has-text('File')"
    in
    let* _ =
      E2e_assert.is_hidden env ".ls-table-header-cell:has-text('checksum')"
    in
    Fixtures.validate_graph env)

external write_file_sync : string -> string -> unit = "writeFileSync"
  [@@mel.module "node:fs"]

let ends_with s suffix =
  let n = String.length s and m = String.length suffix in
  n >= m && String.sub s (n - m) m = suffix

let () =
  Fest.Promise.test "non-media-asset-upload-and-reuse-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let title = Const.name ("logseq e2e notes " ^ Util.random_uuid ()) in
    let txt_file = "/tmp/" ^ title ^ ".txt" in
    write_file_sync txt_file "notes payload";
    let page = Env.page env in
    let chooser_handler (fc : Playwright.file_chooser) =
      ignore (Playwright.file_chooser_set_files fc [| txt_file |])
    in
    Playwright.on_event page "filechooser" chooser_handler;
    let* () = Block.new_block env "" in
    let* () = Util.input_command env "Upload an asset" in
    let* () = Util.exit_edit env in
    let asset_ref_q = ".page-blocks-inner .ls-block a[download]" in
    let* () = E2e_assert.have_count env asset_ref_q 1 in
    let* href = Pw.attr env asset_ref_q "href" in
    Fest.equal (String.trim (Option.value ~default:"" href) <> "") true
      Fest.expect;
    let* (link_label : string) =
      Pw.eval_js env
        "(() => { const link = document.querySelector('.page-blocks-inner .ls-block a[download]'); return link?.getAttribute('download') || link?.textContent || ''; })()"
    in
    Fest.equal (ends_with link_label ".txt") true Fest.expect;
    let* () = Block.new_block env "" in
    let* _ =
      Pw.eval_js_arg env
        "contents => { const transfer = new DataTransfer(); const file = new File([contents], 'notes.txt', {type: 'text/plain'}); transfer.items.add(file); transfer.items.add(file); document.querySelector('.editor-wrapper textarea').dispatchEvent(new DragEvent('drop', {bubbles: true, cancelable: true, dataTransfer: transfer})); }"
        "notes payload"
    in
    let* _ =
      Playwright.wait_for_function page
        "() => document.querySelector('.editor-wrapper textarea')?.value.startsWith('[[')"
    in
    let* () = Util.exit_edit env in
    let* () = E2e_assert.have_count env asset_ref_q 3 in
    let* () = Pw.refresh env in
    let* () = E2e_assert.have_count env asset_ref_q 3 in
    Playwright.off_event page "filechooser" chooser_handler;
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "image-action-menu-delete-test" (fun () ->
    let* env = env in
    let* () = Fixtures.new_logseq_page env in
    let page = Env.page env in
    (* a file the upload test above has not added: a second upload of the same
       bytes is refused as a duplicate *)
    let file = asset_path_abs "resources/icons/logseq.png" in
    let chooser_handler (fc : Playwright.file_chooser) =
      ignore (Playwright.file_chooser_set_files fc [| file |])
    in
    Playwright.on_event page "filechooser" chooser_handler;
    let* () = Block.new_block env (Const.text "image to delete") in
    let* () = Util.input_command env "Upload an asset" in
    let* () = E2e_assert.have_count env img_q 1 in
    Playwright.off_event page "filechooser" chooser_handler;
    let* () = Util.double_esc env in
    let container =
      Playwright.locator_first (Pw.q env "#main-content-container .asset-container")
    in
    let* (asset_uuid : string) =
      Pw.eval_js env
        "document.querySelector('#main-content-container .asset-container button[id^=asset-menu-btn-]')?.id.replace('asset-menu-btn-', '')"
    in
    let check_zip expected =
      let* (included : bool) =
        Pw.eval_js_arg env
          {|async uuid => {
            const original = window.showSaveFilePicker;
            const post = Worker.prototype.postMessage;
            let bytes, binarySize = 0;
            const workers = new Set();
            const record = ({data}) => {
              const value = data?.value;
              if (Array.isArray(value) && value[0] instanceof Uint8Array)
                binarySize = value[0].byteLength;
            };
            try {
              Worker.prototype.postMessage = function (...args) {
                workers.add(this);
                this.addEventListener("message", record);
                return post.apply(this, args);
              };
              window.showSaveFilePicker = async () => ({
                createWritable: async () => ({
                  write: async data => { bytes = data; }, close: async () => {}
                })
              });
              await logseq.api.download_graph_pages();
              if (!bytes) throw new Error("Missing ZIP download");
              const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
              const names = [];
              let offset = 0;
              while (view.getUint32(offset, true) === 0x04034b50) {
                const size = view.getUint32(offset + 18, true);
                const length = view.getUint16(offset + 26, true);
                const extra = view.getUint16(offset + 28, true);
                const start = offset + 30;
                const name = new TextDecoder().decode(bytes.subarray(start, start + length));
                if (name === "db.sqlite" && (!binarySize || binarySize !== size))
                  throw new Error("ZIP database did not arrive as a binary worker payload");
                names.push(name);
                offset = start + length + extra + size;
              }
              if (!names.includes("db.sqlite")) throw new Error("Missing ZIP database");
              return names.includes("assets/" + uuid + ".png");
            } finally {
              Worker.prototype.postMessage = post;
              for (const worker of workers) worker.removeEventListener("message", record);
              window.showSaveFilePicker = original;
            }
          }|}
          asset_uuid
      in
      Fest.equal included expected Fest.expect;
      Js.Promise.resolve ()
    in
    let* () = Playwright.hover container in
    let* () =
      Pw.click_l
        (Playwright.locator_first
           (Pw.q env "#main-content-container .asset-container button[id^=asset-menu-btn-]"))
    in
    let* _ = E2e_assert.is_visible env "[role=menu]:visible" in
    let* () =
      Pw.click_l (Playwright.locator_first (Util.get_by_text env "Delete image" true))
    in
    let* _ =
      E2e_assert.is_visible_l
        (Playwright.locator_first
           (Util.get_by_text env "Are you sure you want to delete this image?"
              true))
    in
    let* () =
      Pw.click_l (Playwright.locator_first (Util.get_by_text env "Delete image" true))
    in
    let* () = E2e_assert.have_count env img_q 0 in
    let* () = check_zip false in
    let* () = Block.undo env in
    let* () = E2e_assert.have_count env img_q 1 in
    let* _ =
      Playwright.wait_for_function page
        "document.querySelector('#main-content-container .asset-container img')?.naturalWidth > 0"
    in
    let* () = check_zip true in
    let* () = Block.redo env in
    let* () = E2e_assert.have_count env img_q 0 in
    let* () = check_zip false in
    let* () = Block.undo env in
    let* () = E2e_assert.have_count env img_q 1 in
    let* _ =
      Playwright.wait_for_function page
        "document.querySelector('#main-content-container .asset-container img')?.naturalWidth > 0"
    in
    let* () = check_zip true in
    let* (asset_file_exists : bool) =
      Pw.eval_js_arg env
        {|async uuid => {
          const repo = (await logseq.api.get_current_graph()).url;
          const graph = repo.replace(/^logseq_db_/, '');
          try {
            const stat = await pfs.stat('/' + graph + '/assets/' + uuid + '.png');
            return stat.type === 'file';
          } catch (_) {
            return false;
          }
        }|}
        asset_uuid
    in
    Fest.equal asset_file_exists true Fest.expect;
    let* () = Pw.refresh env in
    let* () = E2e_assert.have_count env img_q 1 in
    let* _ =
      Playwright.wait_for_function page
        "document.querySelector('#main-content-container .asset-container img')?.naturalWidth > 0"
    in
    Fixtures.validate_graph env)

let () =
  Fest.Promise.test "local-graph-delete-removes-retained-asset-test"
    (fun () -> Fixtures.with_page_open (fun env ->
    let page = Env.page env in
    let graph_name = Const.name ("asset-cleanup-" ^ random_uuid ()) in
    let* () = Graph.new_graph env graph_name ~enable_sync:false () in
    let* () = Fixtures.new_logseq_page env in
    let file = asset_path_abs "resources/icons/logseq.png" in
    let chooser_handler (fc : Playwright.file_chooser) =
      ignore (Playwright.file_chooser_set_files fc [| file |])
    in
    Playwright.on_event page "filechooser" chooser_handler;
    let* () = Block.new_block env (Const.text "image retained for graph deletion") in
    let* () = Util.input_command env "Upload an asset" in
    let* () = E2e_assert.have_count env img_q 1 in
    Playwright.off_event page "filechooser" chooser_handler;
    let* () = Util.double_esc env in
    let container =
      Playwright.locator_first (Pw.q env "#main-content-container .asset-container")
    in
    let* (asset_uuid : string) =
      Pw.eval_js env
        "document.querySelector('#main-content-container .asset-container button[id^=asset-menu-btn-]')?.id.replace('asset-menu-btn-', '')"
    in
    let* () = Playwright.hover container in
    let* () =
      Pw.click_l
        (Playwright.locator_first
           (Pw.q env "#main-content-container .asset-container button[id^=asset-menu-btn-]"))
    in
    let* () =
      Pw.click_l (Playwright.locator_first (Util.get_by_text env "Delete image" true))
    in
    let* () =
      Pw.click_l (Playwright.locator_first (Util.get_by_text env "Delete image" true))
    in
    let* () = E2e_assert.have_count env img_q 0 in
    let* (asset_file_exists_before_graph_delete : bool) =
      Pw.eval_js_arg env
        {|async key => {
          const sep = key.indexOf('|');
          const graph = key.slice(0, sep);
          const uuid = key.slice(sep + 1);
          try {
            const stat = await pfs.stat('/' + graph + '/assets/' + uuid + '.png');
            return stat.type === 'file';
          } catch (_) {
            return false;
          }
        }|}
        (graph_name ^ "|" ^ asset_uuid)
    in
    Fest.equal asset_file_exists_before_graph_delete true Fest.expect;
    let* () = Graph.remove_local_graph env graph_name in
    let card =
      Pw.q env (Printf.sprintf "div[data-testid='logseq_db_%s']" graph_name)
    in
    let* () = E2e_assert.have_count_l card 0 in
    let* (assets_state : string) =
      Pw.eval_js_arg env
        {|async key => {
          const sep = key.indexOf('|');
          const graph = key.slice(0, sep);
          const uuid = key.slice(sep + 1);
          try {
            const file = await pfs.stat('/' + graph + '/assets/' + uuid + '.png');
            return file.type === 'file' ? 'file-present' : 'unexpected';
          } catch (error) {
            if (!String(error).includes("ENOENT")) throw error;
          }
          try {
            await pfs.stat('/' + graph + '/assets');
            return 'assets-dir-present';
          } catch (error) {
            if (!String(error).includes("ENOENT")) throw error;
            return 'missing';
          }
        }|}
        (graph_name ^ "|" ^ asset_uuid)
    in
    Fest.equal assets_state "missing" Fest.expect;
    Js.Promise.resolve ()))
