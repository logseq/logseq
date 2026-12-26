(ns logseq.e2e.asset-upload-basic-test
  "Uploading an asset into the empty block being edited turns that block into
  the asset. The upload's transaction is in the UI's db before the db
  worker's reply to it comes back, and only then does the app edit the block
  again, from the asset's title, should it still be edited: meanwhile the
  block's editor still shows the blank text from before the upload. A block
  the user left meanwhile (Esc, another block) isn't edited again: the user
  isn't brought back to it. These tests hold the worker's replies to
  outliner ops, as a busy worker would be late with them, so that window is
  open for as long as the test needs, and check that neither the asset's
  title nor text typed into the block while the upload is on its way is
  lost, and that an edit of the block begun once the upload is in the UI's
  db, which shows the asset's title, is taken as it is. Text saved before
  the db worker has the upload's transaction (its file on its way, or the
  transaction held) goes after the asset's title too. An image moves the
  block's editor once it's in: that's still the same edit."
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
  UI's db, comes before its reply, and isn't held. An upload, before its
  transaction: the reply to its lookup of the asset's checksum is held while
  `holdLookup` is true, until `releaseLookup()`, as a busy worker would be
  late with it. Its transaction (the outliner ops with the asset's checksum)
  isn't sent to the worker while `holdInsert` is true, until
  `releaseInsert()`: what's sent meanwhile, the worker has before it.
  Every message to and from a worker is noted too, by animation frame
  (`frame`, `busy`), and every request still waiting for its reply
  (`pending`, numbered): `wait-for-quiet!` waits on them."
  "(() => {
     const s = window.__e2eReplies = { hold: false, sent: 0, delivered: 0, held: [],
                                       holdLookup: false, lookupHeld: [],
                                       holdInsert: false, insertHeld: [],
                                       frame: 0, busy: 0, seq: 0, mark: 0, pending: new Map() };
     const tick = () => {
       s.frame++;
       for (const n of s.pending.values()) if (n > s.mark) { s.busy = s.frame; break; }
       requestAnimationFrame(tick);
     };
     requestAnimationFrame(tick);
     const ids = new Set();
     const lookupIds = new Set();
     const post = Worker.prototype.postMessage;
     const send = function (m, rest) {
       if (m && m.id) s.pending.set(m.id, ++s.seq);
       s.busy = s.frame;
       return post.call(this, m, ...rest);
     };
     Worker.prototype.postMessage = function (m, ...rest) {
       try {
         if (m && m.type === 'APPLY') {
           const args = JSON.stringify(m.argumentList || []);
           const upload = args.includes('asset/checksum');
           if (args.includes('thread-api/apply-outliner-ops')) {
             ids.add(m.id);
             s.sent++;
             if (upload && s.holdInsert) {
               s.insertHeld.push(() => send.call(this, m, rest));
               return;
             }
           } else if (upload && args.includes('thread-api/q\"')) {
             lookupIds.add(m.id);
           }
         }
       } catch (e) {}
       return send.call(this, m, rest);
     };
     const add = Worker.prototype.addEventListener;
     Worker.prototype.addEventListener = function (type, fn, opts) {
       if (type !== 'message' || typeof fn !== 'function') return add.call(this, type, fn, opts);
       const self = this;
       return add.call(this, type, function (ev) {
         const id = ev.data && ev.data.id;
         const call = () => { s.pending.delete(id); s.busy = s.frame; fn.call(self, ev); };
         if (id && lookupIds.has(id)) {
           const deliver = () => { lookupIds.delete(id); call(); };
           if (s.holdLookup) s.lookupHeld.push(deliver); else deliver();
           return;
         }
         if (!id || !ids.has(id)) return call();
         const deliver = () => { if (ids.delete(id)) s.delivered++; call(); };
         if (s.hold) s.held.push(deliver); else deliver();
       }, opts);
     };
     s.release = () => { s.hold = false; s.mark = s.seq; for (const deliver of s.held.splice(0)) deliver(); };
     s.releaseLookup = () => { s.holdLookup = false; for (const deliver of s.lookupHeld.splice(0)) deliver(); };
     s.releaseInsert = () => { s.holdInsert = false; for (const send of s.insertHeld.splice(0)) send(); };
     s.releaseAll = () => { s.releaseInsert(); s.releaseLookup(); s.release(); };
   })();")

(defn- with-held-replies
  [f]
  (.addInitScript (w/get-page) hold-replies-js)
  (pw-page/reload-and-wait-app-ready! "asset-upload: worker replies that can be held")
  (assert/assert-graph-loaded?)
  (f))

(defn- release-held-replies
  "However the test ends, what's held goes through: the next test's page,
  and the graph's validation, need the db worker."
  [f]
  (try
    (f)
    (finally
      (util/page-value "release what's held" "() => window.__e2eReplies.releaseAll()" nil))))

(use-fixtures :once fixtures/open-page with-held-replies)

(use-fixtures :each
  fixtures/new-logseq-page
  fixtures/validate-graph
  release-held-replies)

(defn- repo-file
  ^Path [path]
  (-> (Paths/get path (into-array String []))
      (.toAbsolutePath)
      (.normalize)))

(def ^:private pdf-file
  (repo-file "../deps/graph-parser/test/resources/zotero/storage/RX5JS7SY/zlib.pdf"))

(def ^:private image-file
  (repo-file "../resources/img/logo.png"))

(def ^:private asset-title "zlib")

(def ^:private image-title "e2e-image")

(defn- file-copy
  "A copy of `file`, named `file-name`, with bytes after its end, which its
  readers skip: the app refuses a file whose bytes the graph has already."
  ^Path [^Path file file-name]
  (let [f (.resolve (Files/createTempDirectory "e2e-asset-upload" (into-array FileAttribute []))
                    ^String file-name)]
    (Files/write f
                 (byte-array (concat (Files/readAllBytes file)
                                     (.getBytes (str "\n% e2e " (System/nanoTime) "\n"))))
                 (into-array OpenOption []))
    f))

(defn- pdf-copy
  "A copy of zlib.pdf, still named so: its asset's title is `asset-title`."
  ^Path []
  (file-copy pdf-file "zlib.pdf"))

(defn- image-copy
  "A copy of the app's logo, a PNG: its asset's title is `image-title`."
  ^Path []
  (file-copy image-file (str image-title ".png")))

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
  (str "({id, edited}) => { " title-poll-js "
          const s = window.__e2eReplies;
          const title = titleOf(id);
          const e = document.querySelector('.editor-wrapper textarea');
          const shown = e && e.id === 'edit-block-' + id ? e.value.trim() : null;
          return !s.hold && s.held.length === 0 && s.delivered === s.sent
            && title !== undefined && (shown === null ? !edited : shown === title); }"))

(defn- replies-sent
  []
  (util/page-value "outliner ops sent to the db worker" "() => window.__e2eReplies.sent" nil))

(defn- upload!
  "Uploads `file` into the block being edited, with `/Upload an asset`."
  [^Path file]
  (let [chooser (.waitForFileChooser (w/get-page)
                                     (reify Runnable
                                       (run [_] (util/input-command "Upload an asset"))))]
    (.setFiles chooser (into-array Path [file]))))

(defn- upload-in-flight!
  "Uploads a copy of zlib.pdf (or `file`, whose asset is titled `title`) into
  a new empty block, with `/Upload an asset`, while the db worker's replies
  to outliner ops are held; `before-upload`, if given, runs on the block's
  id first. Returns the block's id once the upload is in the UI's db, the
  block being its asset there, with the worker's reply to it held: the app
  hasn't edited the block again from the asset's title yet."
  [& {:keys [file title before-upload] :or {title asset-title}}]
  (b/new-block "")
  (let [id (b/editing-block-id)
        file (or file (pdf-copy))]
    (when before-upload (before-upload id))
    (util/page-value "hold the db worker's replies" "() => { window.__e2eReplies.hold = true; }" nil)
    (upload! file)
    (util/wait-for-page-fn! "the upload in the UI's db, the worker's reply to it held"
                            upload-in-ui-db-js {"id" id "title" title})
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
  has its reply and the block's editor, if it's on the block (and, when
  `edited?`, once it's on it), shows what the UI's db has, then returns the
  block's title there."
  [id & {:keys [edited?]}]
  (util/page-value "release the held replies"
                   "() => { setTimeout(() => window.__e2eReplies.release(), 0); }" nil)
  (util/wait-for-page-fn! (str "every outliner op answered, "
                               (when edited? "the app editing the block again, ")
                               "the editor showing the block's title")
                          settled-js {"id" id "edited" (boolean edited?)})
  (db-title id))

(defn- wait-for-quiet!
  "Waits until every request the app sent a worker since the held replies
  were let through has its reply, and three animation frames have passed
  with no message to or from a worker: what the app does once an upload is
  done, editing the block again included (one round trip to the db worker
  at most, then a frame to render), is done by then."
  []
  (util/wait-for-page-fn! "the app quiet: no request to a worker on its way, three frames since the last message"
                          "() => { const s = window.__e2eReplies;
                                   for (const n of s.pending.values()) if (n > s.mark) return false;
                                   return s.frame - s.busy >= 3; }"
                          nil))

(defn- wait-for-title!
  "Waits until the block's title in the UI's db is `title`, and every outliner
  op the app sent has its reply, but for the upload's transaction, held."
  [id title]
  (util/wait-for-page-fn! (format "the block's title %s, saved" (pr-str title))
                          (str "({id, title}) => { " title-poll-js "
                                  const s = window.__e2eReplies;
                                  return titleOf(id) === title
                                    && s.delivered === s.sent - s.insertHeld.length; }")
                          {"id" id "title" title}))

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

(deftest esc-before-the-upload-is-done-keeps-the-asset-title-and-leaves-the-block
  (testing "Esc once the upload is in the UI's db, before the worker's reply to it"
    (let [id (upload-in-flight!)]
      (esc! (replies-sent))
      (is (= asset-title (release-and-settle! id))
          "the editor's blank text from before the upload isn't saved over the asset's title")
      (wait-for-quiet!)
      (is (nil? (util/page-value "the editor" editor-js nil))
          "the app doesn't edit the block again: Esc left it, and the upload doesn't bring the user back")
      (assert-asset-shows! id asset-title))))

(deftest still-editing-when-the-upload-is-done-edits-the-block-again-from-the-asset-title
  (testing "nothing typed, the block still edited when the worker's reply to the upload comes"
    (let [id (upload-in-flight!)]
      (is (= asset-title (release-and-settle! id :edited? true))
          "the asset keeps its title")
      (is (= {"id" id "value" asset-title} (util/page-value "the editor" editor-js nil))
          "the app edits the block again, from the asset's title: its editor no longer shows the blank text from before the upload")
      (assert-asset-shows! id asset-title))))

(deftest another-block-edited-before-the-upload-is-done-stays-edited
  (testing "another block clicked into once the upload is in the UI's db, before the worker's reply to it"
    (b/new-block "other")
    (let [other (b/editing-block-id)
          id (upload-in-flight!)]
      (w/click (format ".ls-block[blockid=\"%s\"] .block-content" other))
      (util/wait-for-page-fn! "the other block edited"
                              "(id) => { const e = document.querySelector('.editor-wrapper textarea');
                                         return !!e && e.id === 'edit-block-' + id; }"
                              other)
      (is (= asset-title (release-and-settle! id))
          "the editor's blank text from before the upload isn't saved over the asset's title")
      (wait-for-quiet!)
      (is (= {"id" other "value" "other"} (util/page-value "the editor" editor-js nil))
          "the editor stays on the other block: the upload doesn't bring the user back")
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

(deftest the-title-replaced-in-an-edit-begun-once-the-upload-is-in-is-saved-as-typed
  (testing "Esc once the upload is in the UI's db, the block edited again, its title replaced, before the worker's reply"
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
      (dotimes [_ (count asset-title)] (k/backspace))
      (type-into-editor! "renamed")
      (is (= "renamed" (release-and-settle! id))
          "the reply leaves the new edit as it is: its text isn't put after the title")
      (is (= {"id" id "value" "renamed"} (util/page-value "the editor" editor-js nil)))
      (assert-asset-shows! id "renamed"))))

(deftest text-saved-while-the-upload-file-is-on-its-way-goes-after-the-asset-title
  (testing "text typed, then Esc, while the upload's file is on its way: before its transaction is sent"
    (b/new-block "")
    (let [id (b/editing-block-id)]
      (util/page-value "hold the reply to the upload's lookup of its asset"
                       "() => { window.__e2eReplies.holdLookup = true; }" nil)
      (upload! (pdf-copy))
      (util/wait-for-page-fn! "the upload's lookup of its asset held"
                              "() => window.__e2eReplies.lookupHeld.length > 0" nil)
      (is (= {"id" id "value" ""} (util/page-value "the editor" editor-js nil)))
      (let [sent (replies-sent)]
        (type-into-editor! "hello")
        (esc! sent))
      (wait-for-title! id "hello")
      (util/page-value "hold the db worker's replies, let the upload go on"
                       "() => { window.__e2eReplies.hold = true;
                                setTimeout(() => window.__e2eReplies.releaseLookup(), 0); }" nil)
      (util/wait-for-page-fn! "the upload in the UI's db, the worker's reply to it held"
                              (str "(id) => { " title-poll-js "
                                      const t = titleOf(id);
                                      return window.__e2eReplies.held.length > 0 && t !== undefined && t !== 'hello'; }")
                              id)
      (is (= (str asset-title " hello") (db-title id))
          "the upload's transaction has the text saved meanwhile, after the asset's title")
      (is (= (str asset-title " hello") (release-and-settle! id))
          "it's the block's title once the upload is done")
      (assert-asset-shows! id (str asset-title " hello")))))

(deftest text-saved-while-the-upload-transaction-is-held-goes-after-the-asset-title
  (testing "text typed, then Esc, while the upload's transaction is held: the db worker has the save first"
    (b/new-block "")
    (let [id (b/editing-block-id)]
      (util/page-value "hold the upload's transaction" "() => { window.__e2eReplies.holdInsert = true; }" nil)
      (upload! (pdf-copy))
      (util/wait-for-page-fn! "the upload's transaction held"
                              "() => window.__e2eReplies.insertHeld.length > 0" nil)
      (is (= {"id" id "value" ""} (util/page-value "the editor" editor-js nil)))
      (let [sent (replies-sent)]
        (type-into-editor! "hello")
        (esc! sent))
      (util/wait-for-page-fn! "the text typed saved"
                              (str "(id) => { " title-poll-js "
                                      const s = window.__e2eReplies;
                                      const t = titleOf(id);
                                      return t !== undefined && t !== '' && s.delivered === s.sent - s.insertHeld.length; }")
                              id)
      (util/page-value "let the upload's transaction go"
                       "() => { setTimeout(() => window.__e2eReplies.releaseInsert(), 0); }" nil)
      (is (= (str asset-title " hello") (release-and-settle! id))
          "the text saved before the upload's transaction stays, after the asset's title")
      (assert-asset-shows! id (str asset-title " hello")))))

(deftest text-typed-into-an-image-block-while-the-upload-is-on-its-way-goes-after-its-title
  (testing "an image: its block's editor mounted again once the upload is in the UI's db, text typed into it"
    (let [id (upload-in-flight! :file (image-copy)
                                :title image-title
                                :before-upload (fn [id]
                                                 (util/page-value "mark the block's editor"
                                                                  "(id) => { document.getElementById('edit-block-' + id).__e2eBefore = true; }"
                                                                  id)))]
      (is (util/wait-for-page-fn "the block's editor mounted again, under the image"
                                 "(id) => { const e = document.getElementById('edit-block-' + id);
                                            return !!e && !e.__e2eBefore && !!e.closest('.asset-block-wrap'); }"
                                 id)
          "the image moves the block's editor: a new one, of the same edit")
      (is (= {"id" id "value" ""} (util/page-value "the editor" editor-js nil))
          "it shows the block's blank text from before the upload")
      (type-into-editor! "hello")
      (is (= (str image-title " hello") (release-and-settle! id))
          "the typed text is saved, after the image's title")
      (is (= {"id" id "value" (str image-title " hello")} (util/page-value "the editor" editor-js nil))
          "the editor keeps the typed text, after the image's title")
      (util/exit-edit)
      (is (util/wait-for-page-fn
           "the image, then its title"
           "({id, title}) => {
              const b = document.querySelector('.ls-block[blockid=\"' + id + '\"]');
              return !!b && !!b.querySelector('.asset-block-wrap img') && b.textContent.includes(title); }"
           {"id" id "title" (str image-title " hello")})
          "the block shows the image and that title"))))
