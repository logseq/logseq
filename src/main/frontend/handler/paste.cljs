(ns ^:no-doc frontend.handler.paste
  (:require ["/frontend/utils" :as utils]
            [clojure.string :as string]
            [frontend.commands :as commands]
            [frontend.context.i18n :refer [t]]
            [frontend.db.async :as db-async]
            [frontend.extensions.html-parser :as html-parser]
            [frontend.extensions.video :as video]
            [frontend.format.block :as block]
            [frontend.format.mldoc :as mldoc]
            [frontend.handler.editor :as editor-handler]
            [frontend.handler.editor.assets :as editor-assets]
            [frontend.handler.editor.autopair :as editor-autopair]
            [frontend.handler.editor.format :as editor-format]
            [frontend.handler.notification :as notification]
            [frontend.mobile.util :as mobile-util]
            [frontend.state :as state]
            [frontend.util :as util]
            [frontend.util.thingatpt :as thingatpt]
            [goog.object :as gobj]
            [lambdaisland.glogi :as log]
            [logseq.common.util :as common-util]
            [logseq.common.util.block-ref :as block-ref]
            [logseq.db.frontend.content :as db-content]
            [logseq.graph-parser.block :as gp-block]
            [logseq.graph-parser.utf8 :as utf8]
            [promesa.core :as p]))

(defn- <ref-with-id
  [repo date-formatter ref]
  (if (and (map? ref)
           (:block/title ref)
           (nil? (:block/uuid ref)))
    (p/let [page (state/<invoke-db-worker :thread-api/pull
                                           repo
                                           [:block/uuid :block/title :block/name]
                                           [:block/name (common-util/page-name-sanity-lc (:block/title ref))])]
      (or page
          (gp-block/page-name->map (:block/title ref) nil true date-formatter)))
    ref))

(defn- <with-ref-ids
  [repo date-formatter refs]
  (p/all (mapv #(<ref-with-id repo date-formatter %) refs)))

(def ^:private paragraph-break-pattern #"\r?\n(?:[\t ]*\r?\n)+")

(defn- document-text->outline
  [text]
  (let [encoded (utf8/encode text)
        ast (filterv (comp some? second) (mldoc/->edn text :markdown))]
    (str (apply str
                (map-indexed
                 (fn [index [[kind _] {:keys [start_pos end_pos]}]]
                   (let [part (utf8/substring encoded start_pos end_pos)
                         previous-end (if (pos? index) (:end_pos (second (nth ast (dec index)))) 0)
                         [previous-kind previous-data] (when (pos? index) (first (nth ast (dec index))))
                         start-paragraph? (or (not= previous-kind "Heading")
                                              (:size previous-data)
                                              (string/starts-with? part "\n"))]
                     (str (utf8/substring encoded previous-end start_pos)
                          (if (= kind "Paragraph")
                            (->> (string/split part paragraph-break-pattern)
                                 (map-indexed (fn [paragraph-index paragraph]
                                                (if (or start-paragraph? (pos? paragraph-index))
                                                  (string/replace-first paragraph #"^([\r\n\t ]*)(\S)" "$1- $2")
                                                  paragraph)))
                                 (string/join "\n\n"))
                            part))))
                 ast))
         (utf8/substring encoded (if (seq ast) (:end_pos (second (peek ast))) 0)))))

(defn- paste-text-parseable
  [format text]
  (when-let [editing-block (state/get-edit-block)]
    (let [repo (state/get-current-repo)
          date-formatter (state/get-date-formatter)
          input-id (state/get-edit-input-id)]
      (p/let [page-info (db-async/<get-block-page-info repo (or (:db/id editing-block)
                                                                (:block/uuid editing-block)))
              blocks (block/extract-blocks
                      (mldoc/->edn text format)
                      text format
                      {:page-name (:block/name page-info)})
              blocks (gp-block/with-parent-and-order (:db/id page-info) blocks)
              blocks' (p/all
                       (mapv (fn [block]
                               (p/let [refs (some->> (:block/refs block)
                                                     (<with-ref-ids repo date-formatter))]
                                 (-> block
                                     (dissoc :block/tags)
                                     (cond-> refs
                                       (assoc :block/refs refs))
                                     (cond-> (:logseq.property/heading block)
                                       (update :block/title commands/clear-markdown-heading))
                                     (update :block/title (fn [title]
                                                            (let [title' (db-content/replace-tags-with-id-refs title refs)]
                                                              (db-content/title-ref->id-ref title' refs)))))))
                             blocks))]
        (when-not (and (= repo (state/get-current-repo))
                       (= input-id (state/get-edit-input-id))
                       (= (:block/uuid editing-block)
                          (:block/uuid (state/get-edit-block))))
          (throw (ex-info "Paste target changed while parsing clipboard text" {})))
        (when (state/get-input)
          (commands/delete-selection! input-id))
        (editor-handler/paste-blocks blocks' {:keep-uuid? true
                                              :outliner-real-op :paste-text})))))

(defn- paste-segmented-text
  [format text]
  (let [paragraphs (string/split text paragraph-break-pattern)
        updated-paragraphs
        (string/join "\n"
                     (mapv (fn [p] (->> (string/trim p)
                                        ((fn [p]
                                           (if (util/safe-re-find #"\s*-\s+" p)
                                             p
                                             (str "- " p))))))
                           paragraphs))]
    (paste-text-parseable format updated-paragraphs)))

(defn- plain-text->outline
  [text]
  (->> (string/split-lines text)
       (remove string/blank?)
       (map #(string/replace % #"^([\t ]*)(\S)" "$1- $2"))
       (string/join "\n")))

(defn- numbered-text->outline
  [text]
  (let [[_ lines]
        (reduce (fn [[fence lines] line]
                  (let [marker (second (re-find #"^[\t ]*(`{3,}|~{3,})" line))
                        next-fence (cond
                                     (and marker (nil? fence)) marker
                                     (and marker fence
                                          (= (first marker) (first fence))
                                          (>= (count marker) (count fence))
                                          (string/blank? (subs (string/triml line) (count marker)))) nil
                                     :else fence)
                        outline-line (if (or fence marker)
                                       line
                                       (string/replace line #"^([\t ]*)\d+[.)][\t ]+" "$1- "))]
                    [next-fence (conj lines outline-line)]))
                [nil []] (string/split-lines text))]
    (string/join "\n" lines)))

(defn- wrap-macro-url
  [url]
  (cond
    (boolean (video/get-matched-video url))
    (util/format "{{video %s}}" url)

    (or (re-matches #"^https://twitter\.com.*?$" url)
        (re-matches #"^https://x\.com.*?$" url))
    (util/format "{{twitter %s}}" url)))

(defn- selection-within-link?
  [selection-and-format]
  (let [{:keys [selection-start selection-end selection value]} selection-and-format]
    (and (not= selection-start selection-end)
         (->> (util/re-pos #"\[.*?\]\(.*?\)" value)
              (some (fn [[start-index matched-text]]
                      (and (<= start-index selection-start)
                           (>= (+ start-index (count matched-text)) selection-end)
                           (string/includes? matched-text selection))))
              some?))))

;; See https://developer.chrome.com/blog/web-custom-formats-for-the-async-clipboard-api/
;; for a similar example
(defn get-copied-blocks []
  ;; NOTE: Avoid using navigator clipboard API on Android, it will report a permission error
  (p/let [clipboard-items (when (and (not (mobile-util/native-android?))
                                     js/window (gobj/get js/window "navigator") js/navigator.clipboard)
                            (js/navigator.clipboard.read))
          blocks-blob ^js (when clipboard-items
                            (let [types (.-types ^js (first clipboard-items))]
                              (when (contains? (set types) "web application/logseq")
                                (.getType ^js (first clipboard-items)
                                          "web application/logseq"))))
          blocks-str (when (and blocks-blob (pos? (.-size blocks-blob)))
                       (.text blocks-blob))]
    (when blocks-str
      (common-util/safe-read-map-string blocks-str))))

(defn- get-copied-blocks-from-memory
  [text]
  (when-let [blocks-str (utils/getCopiedBlocksFromMemory text)]
    (let [copied-blocks (and (string? blocks-str)
                             (not (string/blank? blocks-str))
                             (string/starts-with? (string/triml blocks-str) "{")
                             (common-util/safe-read-map-string blocks-str))]
      (when (seq (:blocks copied-blocks))
        copied-blocks))))

(defn- markdown-blocks?
  [text]
  (boolean (or (util/safe-re-find #"(?m)^\s*(?:[-+*]|#+|\d+[.)])\s+" text)
               (util/safe-re-find #"(?m)^\s*(?:`{3,}|~{3,})[^\r\n]*\r?$" text)
               (util/safe-re-find #"(?m)^[\t ]*\|?(?:[\t ]*:?-+:?[\t ]*\|)+[\t ]*:?-*:?[\t ]*$" text)
               (util/safe-re-find #"(?m)^\s*\$\$\s*\r?$" text))))

(defn- get-revert-cut-txs
  "Get reverted previous cut tx when paste"
  [blocks]
  (let [{:keys [retracted-block-ids revert-tx]} (get-in (state/get-state) [:editor/last-replace-ref-content-tx (state/get-current-repo)])
        recent-cut-block-ids (->> retracted-block-ids (map second) (set))]
    (state/set-state! [:editor/last-replace-ref-content-tx (state/get-current-repo)] nil)
    (when (= (set (map :block/uuid blocks)) recent-cut-block-ids)
      (seq revert-tx))))

(defn- paste-copied-text
  [input *text html]
  (let [replace-text-f (fn [text]
                         (let [input-id (state/get-edit-input-id)]
                           (commands/delete-selection! input-id)
                           (commands/simple-insert! input-id text nil)))
        text (string/replace *text "\r\n" "\n") ;; Fix for Windows platform
        input-id (state/get-edit-input-id)
        {:keys [selection] :as selection-and-format} (editor-format/get-selection-and-format)
        text-url? (common-util/url? text)
        selection-url? (common-util/url? selection)]
    (cond
      ;; When a url is selected in a formatted link, replaces it with pasted text
      (or (and (or text-url? selection-url?)
               (selection-within-link? selection-and-format))
          (and text-url? selection-url?))
      (replace-text-f text)

      ;; Paste a formatted link over selected text or paste text over a selected formatted link
      (and (or text-url? selection-url?)
           (not (string/blank? (util/get-selected-text))))
      (editor-format/html-link-format! text)

      ;; Pastes only block id when inside of '(())'
      (and (block-ref/block-ref? text)
           (editor-autopair/wrapped-by? input block-ref/left-parens block-ref/right-parens))
      (commands/simple-insert! input-id (block-ref/get-block-ref-id text) nil)

      :else
      ;; from external
      (let [format :markdown
            html-text (let [result (when-not (string/blank? html)
                                     (try
                                       (html-parser/convert html)
                                       (catch :default e
                                         (log/error :exception e)
                                         nil)))]
                        (if (string/blank? result) nil result))
            text' (or (when-not (and (re-find paragraph-break-pattern text)
                                    html-text
                                    (not (string/includes? html-text "\n")))
                        html-text)
                      (when (common-util/url? text)
                        (wrap-macro-url text))
                      text)
            blocks? (markdown-blocks? text')]
        (cond
          blocks?
          (paste-text-parseable format (document-text->outline (numbered-text->outline text')))

          (re-find paragraph-break-pattern text')
          (paste-segmented-text format text')

          (string/includes? text' "\n")
          (paste-text-parseable format (plain-text->outline text'))

          :else
          (replace-text-f text'))))))

(defn- <block-with-db-id
  [repo block]
  (if (:db/id block)
    (p/resolved block)
    (db-async/<get-block repo (:block/uuid block) {:children? false})))

(defn- paste-copied-blocks-or-text
  [input text e html]
  (util/stop e)
  (let [repo (state/get-current-repo)
        copied-blocks-from-memory (get-copied-blocks-from-memory text)]
    (->
     (p/let [{:keys [graph blocks embed-block? op]} (or copied-blocks-from-memory
                                                        (get-copied-blocks))]
      (if (and (seq blocks) (= graph repo))
       ;; Handle internal paste
         (let [revert-cut-txs (get-revert-cut-txs blocks)
               keep-uuid? (= :cut (or op (state/get-block-op-type)))
               blocks (map (fn [b] (dissoc b :block/properties)) blocks)]
           (if embed-block?
             (when-let [block-id (:block/uuid (first blocks))]
               (when-let [current-block (state/get-edit-block)]
                 (p/let [current-block' (<block-with-db-id repo current-block)
                         parents (db-async/<get-block-parents repo (:db/id current-block') 100)]
                   (cond
                     (some #(= block-id (:block/uuid %)) parents)
                     (notification/show! (t :asset/cannot-embed-parent-as-own-property) :error)

                     :else
                     (p/let [linked-block (db-async/<get-block repo block-id {:children? false})
                             _ (editor-handler/api-insert-new-block! ""
                                                                    {:block-uuid (:block/uuid current-block)
                                                                     :sibling? true
                                                                     :outliner-op :paste
                                                                     :replace-empty-target? true
                                                                     :other-attrs {:block/link (:db/id linked-block)}})]
                       (state/clear-edit!))))))
             (editor-handler/paste-blocks blocks {:revert-cut-txs revert-cut-txs
                                                  :cut? keep-uuid?
                                                  :ordered-list? false
                                                  :keep-uuid? keep-uuid?})))
         ;; Reopening the same block can reuse the input ID after the clipboard read starts.
         (when (and input (identical? input (state/get-input)))
           (paste-copied-text input text html))))
     (p/catch (fn [error]
                (log/error :msg "Paste failed" :exception error)
                (state/pub-event! [:capture-error {:error error
                                                   :payload {:type ::paste-copied-blocks-or-text}}]))))))

(defn paste-text-in-one-block-at-point
  []
  (utils/getClipText
   (fn [clipboard-data]
     (when-let [_ (state/get-input)]
       (if (common-util/url? clipboard-data)
         (if (string/blank? (util/get-selected-text))
           (editor-handler/insert (or (wrap-macro-url clipboard-data) clipboard-data) true)
           (editor-format/html-link-format! clipboard-data))
         (editor-handler/insert clipboard-data true))))
   (fn [error]
     (js/console.error error))))

(defn- editing-display-type-block?
  []
  (boolean
   (:logseq.property.node/display-type (state/get-edit-block))))

(defn- paste-text-or-blocks-aux
  [input e text html]
  (if (or (editing-display-type-block?)
          (thingatpt/markdown-src-at-point input))
    (when-not (mobile-util/native-ios?)
      (util/stop e)
      (paste-text-in-one-block-at-point))
    (paste-copied-blocks-or-text input text e html)))

(defn- paste-file-if-exists [id e]
  (when id
    (let [clipboard-data (gobj/get e "clipboardData")
          files (.-files clipboard-data)]
      (p/let [blocks (editor-assets/upload-asset! id files
                                                   (get (state/get-edit-block) :block/format :markdown)
                                                   editor-handler/*asset-uploading? true)]
        (when-let [asset (first blocks)]
          (editor-handler/edit-block! asset :max {})))
      (util/stop e))))

(defn editor-on-paste!
  "Pastes with formatting and includes the following features:
- handles internal pastes to correctly paste at the block level
- formatted paste includes HTML if detected
- special handling for newline and new blocks
- pastes file if it exists
- wraps certain urls with macros
- wraps selected urls with link formatting
- paste replaces selected text"
  [id]
  (fn [e]
    (state/set-state! :editor/on-paste? true)
    (let [clipboard-data (gobj/get e "clipboardData")
          html (.getData clipboard-data "text/html")
          text (.getData clipboard-data "text")
          has-files? (seq (.-files clipboard-data))]
      (if has-files?
        (paste-file-if-exists id e)
        (paste-text-or-blocks-aux (state/get-input) e text html)))))

(defn editor-on-paste-raw!
  "Raw pastes without _any_ formatting. Can also replace selected text with a paste"
  []
  (state/set-state! :editor/on-paste? true)
  (utils/getClipText
   (fn [clipboard-data]
     (when (state/get-input)
       (commands/delete-selection! (state/get-edit-input-id))
       (editor-handler/insert clipboard-data true)))
   (fn [error]
     (js/console.error error))))
