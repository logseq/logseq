(ns logseq.e2e.asset-upload-basic-test
  "Uploading an asset into the empty block being edited turns that block into
  the asset. The upload's transaction is in the UI's db before the db
  worker's reply to it comes back, and only then does the app edit the block
  again, from the asset's title: meanwhile the block's editor still shows the
  blank text from before the upload. These tests hold the worker's replies to
  outliner ops, as a busy worker would be late with them, so that window is
  open for as long as the test needs, and check that neither the asset's
  title nor text typed into the block while the upload is on its way is
  lost, and that an edit of the block begun once the upload is in the UI's
  db, which shows the asset's title, is taken as it is."
  (:require [clojure.test :refer [deftest is testing use-fixtures]]
            [logseq.e2e.assert :as assert]
            [logseq.e2e.block :as b]
            [logseq.e2e.fixtures :as fixtures]
            [logseq.e2e.keyboard :as k]
            [logseq.e2e.playwright-page :as pw-page]
            [logseq.e2e.util :as util]
            [wally.main :as w])
  (:import [java.nio.file Files OpenOption Path Paths]
           [java.nio.file.attribute FileAttribute]))

(def ^:private hold-replies-js
  "Init script: counts the app's requests to the db worker to apply outliner
  ops, and their replies, and holds those replies, in order, while
  `window.__e2eReplies.hold` is true, until `release()`. Every other message
  goes through: the worker's broadcast of a transaction, which puts it in the
  UI's db, comes before its reply, and isn't held."
  "(() => {
     const s = window.__e2eReplies = { hold: false, sent: 0, delivered: 0, held: [] };
     const ids = new Set();
     const post = Worker.prototype.postMessage;
     Worker.prototype.postMessage = function (m, ...rest) {
       try {
         if (m && m.type === 'APPLY'
             && JSON.stringify(m.argumentList || []).includes('thread-api/apply-outliner-ops')) {
           ids.add(m.id);
           s.sent++;
         }
       } catch (e) {}
       return post.call(this, m, ...rest);
     };
     const add = Worker.prototype.addEventListener;
     Worker.prototype.addEventListener = function (type, fn, opts) {
       if (type !== 'message' || typeof fn !== 'function') return add.call(this, type, fn, opts);
       const self = this;
       return add.call(this, type, function (ev) {
         const id = ev.data && ev.data.id;
         if (!id || !ids.has(id)) return fn.call(self, ev);
         const deliver = () => { if (ids.delete(id)) s.delivered++; fn.call(self, ev); };
         if (s.hold) s.held.push(deliver); else deliver();
       }, opts);
     };
     s.release = () => { s.hold = false; for (const deliver of s.held.splice(0)) deliver(); };
   })();")

(defn- with-held-replies
  [f]
  (.addInitScript (w/get-page) hold-replies-js)
  (pw-page/reload-and-wait-app-ready! "asset-upload: worker replies that can be held")
  (assert/assert-graph-loaded?)
  (f))

(defn- release-held-replies
  "However the test ends, the replies held go through: the next test's page,
  and the graph's validation, need the db worker."
  [f]
  (try
    (f)
    (finally
      (util/page-value "release the held replies" "() => window.__e2eReplies.release()" nil))))

(use-fixtures :once fixtures/open-page with-held-replies)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph
  release-held-replies)

(def ^:private pdf-file
  (-> (Paths/get "../deps/graph-parser/test/resources/zotero/storage/RX5JS7SY/zlib.pdf"
                 (into-array String []))
      (.toAbsolutePath)
      (.normalize)))

(def ^:private asset-title "zlib")

(defn- pdf-copy
  "A copy of zlib.pdf, still named so, with a comment after its end: the app
  refuses a file whose bytes the graph has already."
  ^Path []
  (let [f (.resolve (Files/createTempDirectory "e2e-asset-upload" (into-array FileAttribute []))
                    "zlib.pdf")]
    (Files/write f
                 (byte-array (concat (Files/readAllBytes pdf-file)
                                     (.getBytes (str "\n% e2e " (System/nanoTime) "\n"))))
                 (into-array OpenOption []))
    f))

(def ^:private editor-js
  "The editor's block id and text, or null while there's no editor."
  "() => {
     const e = document.querySelector('.editor-wrapper textarea');
     return e && e.id.startsWith('edit-block-') ? { id: e.id.slice('edit-block-'.length), value: e.value } : null;
   }")

(def ^:private title-poll-js
  "Starts reading the block's title from the UI's db, when no read is on its
  way (a read is async), and returns the last one read."
  "window.__e2eTitles = window.__e2eTitles || {};
   const titleOf = (id) => {
     const t = window.__e2eTitles[id] = window.__e2eTitles[id] || {};
     if (!t.reading) {
       t.reading = true;
       window.logseq.api.get_block(id).then(
         (b) => { t.title = b ? (b.title ?? null) : null; },
         (e) => { t.title = 'read failed: ' + e; }
       ).finally(() => { t.reading = false; });
     }
     return t.title;
   };")

(def ^:private upload-in-ui-db-js
  (str "({id, title}) => { " title-poll-js "
          return window.__e2eReplies.held.length > 0 && titleOf(id) === title; }"))

(def ^:private settled-js
  (str "(id) => { " title-poll-js "
          const s = window.__e2eReplies;
          const title = titleOf(id);
          const e = document.querySelector('.editor-wrapper textarea');
          const shown = e && e.id === 'edit-block-' + id ? e.value.trim() : null;
          return !s.hold && s.held.length === 0 && s.delivered === s.sent
            && title !== undefined && (shown === null || shown === title); }"))

(defn- replies-sent
  []
  (util/page-value "outliner ops sent to the db worker" "() => window.__e2eReplies.sent" nil))

(defn- upload-in-flight!
  "Uploads a copy of zlib.pdf into a new empty block, with `/Upload an
  asset`, while the db worker's replies to outliner ops are held. Returns
  the block's id once the upload is in the UI's db, the block being its
  asset there, with the worker's reply to it held: the app hasn't edited the
  block again from the asset's title yet."
  []
  (b/new-block "")
  (let [id (b/editing-block-id)
        file (pdf-copy)]
    (util/page-value "hold the db worker's replies" "() => { window.__e2eReplies.hold = true; }" nil)
    (let [chooser (.waitForFileChooser (w/get-page)
                                       (reify Runnable
                                         (run [_] (util/input-command "Upload an asset"))))]
      (.setFiles chooser (into-array Path [file])))
    (util/wait-for-page-fn! "the upload in the UI's db, the worker's reply to it held"
                            upload-in-ui-db-js {"id" id "title" asset-title})
    (is (= {"id" id "value" ""} (util/page-value "the editor" editor-js nil))
        "the block's editor still shows its blank text from before the upload")
    id))

(defn- esc!
  "Esc, then waits until the app took it: it left editing, or sent a save,
  whose reply is held, and Esc with it, as nothing since `sent` was read."
  [sent]
  (k/esc)
  (util/wait-for-page-fn! "Esc taken: no editor, or a save sent"
                          "(sent) => !document.querySelector('.editor-wrapper textarea') || window.__e2eReplies.sent > sent"
                          sent))

(defn- type-into-editor!
  "Types `text`, then waits for the editor to show `shown`, `text` by default."
  ([text]
   (type-into-editor! text text))
  ([text shown]
   (util/press-seq text {:delay 20})
   (util/wait-for-page-fn! (format "the editor showing %s" (pr-str shown))
                           "(text) => { const e = document.querySelector('.editor-wrapper textarea'); return !!e && e.value === text; }"
                           shown)))

(defn- db-title
  "The block's title in the UI's db. The read goes through the db worker,
  after every call the app made to it before."
  [id]
  (util/page-value "start reading the block's title"
                   "(id) => { window.__e2eTitle = undefined;
                              window.logseq.api.get_block(id).then(
                                (b) => { window.__e2eTitle = { title: b ? (b.title ?? null) : null }; },
                                (e) => { window.__e2eTitle = { error: String(e) }; }); }"
                   id)
  (util/wait-for-page-fn! "the block's title read" "() => window.__e2eTitle !== undefined" nil)
  (let [{:strs [title error]} (util/page-value "the block's title" "() => window.__e2eTitle" nil)]
    (when error
      (throw (ex-info (str "reading the block's title failed: " error) {:id id})))
    title))

(defn- release-and-settle!
  "Lets the held replies through, waits until every outliner op the app sent
  has its reply and the block's editor, if it's on the block, shows what the
  UI's db has, then returns the block's title there."
  [id]
  (util/page-value "release the held replies"
                   "() => { setTimeout(() => window.__e2eReplies.release(), 0); }" nil)
  (util/wait-for-page-fn! "every outliner op answered, the editor showing the block's title"
                          settled-js id)
  (db-title id))

(defn- assert-asset-shows!
  "Out of the editor, the block shows the asset's link with `title`."
  [id title]
  (util/exit-edit)
  (is (util/wait-for-page-fn
       (format "the asset's link showing %s" (pr-str title))
       "({id, title}) => {
          const a = document.querySelector('.ls-block[blockid=\"' + id + '\"] a.asset-ref.is-pdf');
          return !!a && a.textContent.trim() === title; }"
       {"id" id "title" title})
      "the block shows the asset with that title"))

(deftest esc-before-the-upload-is-done-keeps-the-asset-title
  (testing "Esc once the upload is in the UI's db, before the worker's reply to it"
    (let [id (upload-in-flight!)]
      (esc! (replies-sent))
      (is (= asset-title (release-and-settle! id))
          "the editor's blank text from before the upload isn't saved over the asset's title")
      (is (util/wait-for-page-fn "the app editing the block again, from the asset's title"
                                 "({id, title}) => { const e = document.querySelector('.editor-wrapper textarea');
                                                     return !!e && e.id === 'edit-block-' + id && e.value === title; }"
                                 {"id" id "title" asset-title})
          "the app edits the block again, from the asset's title, as when the reply is on time")
      (assert-asset-shows! id asset-title))))

(deftest text-typed-then-esc-before-the-upload-is-done-is-saved
  (testing "text typed into the block, then Esc, once the upload is in the UI's db, before the worker's reply to it"
    (let [id (upload-in-flight!)
          sent (replies-sent)]
      (type-into-editor! "hello")
      (esc! sent)
      (is (= (str asset-title " hello") (release-and-settle! id))
          "the typed text is saved, after the asset's title")
      (is (util/wait-for-page-fn "the block showing the asset's title, then the typed text"
                                 "({id, text}) => {
                                    const e = document.querySelector('.editor-wrapper textarea');
                                    if (e && e.id === 'edit-block-' + id) return e.value === text;
                                    const a = document.querySelector('.ls-block[blockid=\"' + id + '\"] a.asset-ref.is-pdf');
                                    return !!a && a.textContent.trim() === text; }"
                                 {"id" id "text" (str asset-title " hello")})
          "the block shows that text"))))

(deftest text-typed-while-the-upload-is-on-its-way-stays-in-the-editor
  (testing "text typed into the block, still edited when the worker's reply to the upload comes"
    (let [id (upload-in-flight!)]
      (type-into-editor! "hello")
      (is (= (str asset-title " hello") (release-and-settle! id))
          "the typed text is saved, after the asset's title")
      (is (= {"id" id "value" (str asset-title " hello")} (util/page-value "the editor" editor-js nil))
          "the editor keeps the typed text, after the asset's title")
      (assert-asset-shows! id (str asset-title " hello")))))

(deftest esc-then-editing-the-block-again-before-the-upload-is-done-is-a-new-edit
  (testing "Esc once the upload is in the UI's db, then the block edited again, before the worker's reply to it"
    (let [id (upload-in-flight!)]
      (esc! (replies-sent))
      (util/wait-for-page-fn! "the block selected, out of the editor"
                              "(id) => !document.querySelector('.editor-wrapper textarea')
                                      && !!document.querySelector('.ls-block.selected[blockid=\"' + id + '\"]')"
                              id)
      (k/enter)
      (util/wait-for-page-fn! "the block edited again, from the asset's title"
                              "({id, title}) => { const e = document.querySelector('.editor-wrapper textarea');
                                                  return !!e && e.id === 'edit-block-' + id && e.value === title; }"
                              {"id" id "title" asset-title})
      (is (= asset-title (release-and-settle! id))
          "the new edit's text, the asset's title, isn't taken for text typed before the upload came in")
      (is (= {"id" id "value" asset-title} (util/page-value "the editor" editor-js nil))
          "the new edit is left as it is")
      (let [sent (replies-sent)]
        (type-into-editor! " more" (str asset-title " more"))
        (esc! sent))
      (is (= (str asset-title " more") (release-and-settle! id))
          "what's typed into the new edit is saved as it is")
      (assert-asset-shows! id (str asset-title " more")))))
