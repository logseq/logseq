(ns logseq.common.export.file
  "Converts blocks to file content for frontend exports."
  (:require [cljs-time.coerce :as tc]
            [cljs-time.core :as t]
            [clojure.string :as string]
            [datascript.core :as d]
            [datascript.impl.entity :as de]
            [logseq.common.config :as common-config]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.db :as ldb]
            [logseq.db.frontend.content :as db-content]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.sqlite.create-graph :as sqlite-create-graph]
            [logseq.outliner.tree :as otree]))

(defn- indented-block-content
  [content spaces-tabs]
  (let [lines (string/split-lines content)]
    (string/join (str "\n" spaces-tabs) lines)))

(defn- journal-day-title
  [journal-day context]
  (date-time-util/int->journal-title
   journal-day
   (or (:date-formatter context)
       date-time-util/default-journal-title-formatter)))

(defn- datetime-value->string
  [v context]
  (when (integer? v)
    (cond
      (<= 10000101 v 99991231)
      (journal-day-title v context)

      (>= v 100000000000)
      (date-time-util/format
       (t/to-default-time-zone (tc/from-long v))
       (str (or (:date-formatter context)
                date-time-util/default-journal-title-formatter)
            " HH:mm")))))

(declare property-value->string block-properties-content block->content)

(defn- property-value-sort-key
  [db property item context]
  [(if (:block/order item) 0 1)
   (str (or (:block/order item)
            (property-value->string db property item context)))])

(defn- property-values->seq
  [db property v context]
  (cond
    (set? v)
    (sort-by #(property-value-sort-key db property % context) v)

    (sequential? v)
    v

    :else
    [v]))

(defn- property-values->string
  [db property v context]
  (->> (property-values->seq db property v context)
       (map #(property-value->string db property % context))
       (string/join ", ")))

(defn- property-value->string
  [db property v context]
  (letfn [(entity-map [x]
            (cond
              (map? x) x
              (de/entity? x) (into {} x)))
          (entity-content [x]
            (let [m (entity-map x)]
              (or (:block/title m)
                  (:logseq.property/value m))))
          (node-ref-content [content]
            (if (and (:export-node-property-values-as-page-refs? context)
                     (= :node (:logseq.property/type property))
                     (string? content)
                     (not (string/blank? content)))
              (page-ref/->page-ref content)
              content))]
    (cond
      (some? (entity-content v))
      (str (node-ref-content (entity-content v)))

      (some? (:db/id (entity-map v)))
      (let [entity (d/entity db (:db/id (entity-map v)))]
        (str (node-ref-content (or (entity-content entity)
                                   (entity-content v)
                                   ""))))

      (set? v)
      (property-values->string db property v context)

      (sequential? v)
      (property-values->string db property v context)

      (keyword? v)
      (name v)

      (and (= :datetime (:logseq.property/type property))
           (integer? v))
      (or (datetime-value->string v context)
          (str v))

      (some? v)
      (str v))))

(defn- property-value-block-title
  [db property v context]
  (letfn [(entity-map [x]
            (cond
              (map? x) x
              (de/entity? x) (into {} x)))]
    (if-let [id (:db/id (entity-map v))]
      (db-content/recur-replace-uuid-in-block-title
       (d/entity db id)
       10
       {:replace-block-refs? (not (:preserve-block-refs? context))})
      (property-value->string db property v context))))

(defn- property-value-children-content
  [db value-entity level opts context]
  (when-not (and (:open-blocks-only? opts) (:block/collapsed? value-entity))
    (when-let [children (seq (ldb/sort-by-order (:block/_parent value-entity)))]
      (->> children
           (map (fn [child]
                  (block->content db (:block/uuid child)
                                  (assoc (dissoc opts :link :include-page-properties?)
                                         :init-level (inc level))
                                  context)))
           (string/join "\n")
           not-empty))))

(defn- default-property-value-block-content
  [db property v level opts context]
  (let [spaces-tabs (apply str (repeat (dec level) (or (:export-bullet-indentation context) "  ")))
        line (str spaces-tabs "- " (property-value-block-title db property v context))
        value-entity (when-let [id (:db/id v)]
                       (d/entity db id))
        properties-content (when value-entity
                             (block-properties-content db value-entity level opts context))
        children-content (when value-entity
                           (property-value-children-content db value-entity level opts context))]
    (cond-> line
      properties-content
      (str "\n" properties-content)
      children-content
      (str "\n" children-content))))

(defn- property-value-blocks-content
  [db property v level opts context]
  (->> (property-values->seq db property v context)
       (map #(default-property-value-block-content db property % level opts context))
       (string/join "\n")))

(defn- property-line-content
  [property-title value spaces-tabs context]
  (str spaces-tabs
       (when (:export-properties-as-list-items? context) "* ")
       property-title
       "::"
       (when (some? value)
         (str " " value))))

(defn- property-value-has-children-or-properties?
  [db value context]
  (boolean
   (some (fn [v]
           (when-let [id (:db/id v)]
             (let [value-entity (d/entity db id)]
               (or (seq (:block/_parent value-entity))
                   (not (string/blank? (block-properties-content db value-entity "" {} context)))))))
         (if (set? value) value [value]))))

(defn- default-property-values-as-blocks?
  "Text property values are exported as blocks when a value has children or
  properties of its own, so they are not dropped, and when the caller asks for it
  (:export-default-property-values-as-blocks?). A caller that also sets
  :single-text-property-value-inline? (the Markdown mirror) keeps a plain value of
  a single-value property on the property line."
  [db property value context]
  (and (= :default (:logseq.property/type property))
       (not (if (set? value)
              (some :block/closed-value-property value)
              (:block/closed-value-property value)))
       (or (property-value-has-children-or-properties? db value context)
           (and (:export-default-property-values-as-blocks? context)
                (or (not (:single-text-property-value-inline? context))
                    (db-property/many? property))))))

(defn- block-properties-content
  [db block level opts context]
  (let [spaces-tabs (if (zero? level)
                     ""
                     (str (apply str (repeat (dec level) (or (:export-bullet-indentation context) "  ")))
                          "  "))
        value-level (+ level (if (:export-properties-as-list-items? context) 2 1))
        block (or (when-let [id (:db/id block)]
                    (d/entity db id))
                  (when-let [block-uuid (:block/uuid block)]
                    (d/entity db [:block/uuid block-uuid]))
                  block)
        properties (->> (db-property/properties block)
                        (remove (fn [[k _]]
                                  (contains? db-property/db-attribute-properties k)))
                        (remove (fn [[k _]]
                                  (contains? (:excluded-properties context) k)))
                        (remove (fn [[k _]]
                                  (:logseq.property/hide? (d/entity db k))))
                        (into {}))]
    (when (seq properties)
      (let [sorted-properties (->> (keys properties)
                                   (keep (fn [k] (d/entity db k)))
                                   db-property/sort-properties)]
        (->> sorted-properties
             (keep (fn [property]
                     (let [property-ident (:db/ident property)]
                       (when (contains? properties property-ident)
                         (let [property-title (or (:block/title property)
                                                  (:block/raw-title property)
                                                  (name property-ident))
                               value (get properties property-ident)]
                           (if (default-property-values-as-blocks? db property value context)
                             (str (property-line-content property-title nil spaces-tabs context)
                                  "\n"
                                  (property-value-blocks-content db property value value-level opts context))
                             (property-line-content
                              property-title
                              (property-value->string db property value context)
                              spaces-tabs
                              context)))))))
             (string/join "\n"))))))

(defn- property-value-block-content
  [db b context]
  (when-let [raw-block (d/entity db (:db/id b))]
    (when-let [property (:logseq.property/created-from-property raw-block)]
      (let [property-title (or (:block/title property)
                               (:block/raw-title property)
                               (some-> property :db/ident name))
            value (property-value->string db property
                                          (or (:block/title raw-block)
                                              (:logseq.property/value raw-block))
                                          context)]
        (when property-title
          (property-line-content property-title value "" context))))))

(defn- markdown-link-label
  [title]
  (-> (or title "")
      (string/replace "\\" "\\\\")
      (string/replace "]" "\\]")
      (string/replace #"\r?\n" " ")
      string/trim))

(defn- markdown-link-url
  [url]
  (-> url
      (string/replace " " "%20")
      (string/replace "(" "%28")
      (string/replace ")" "%29")))

(defn- image-asset-type?
  [asset-type]
  (let [ext (cond
              (keyword? asset-type) (name asset-type)
              (string? asset-type) asset-type)]
    (boolean (and (not (string/blank? ext))
                  (contains? (common-config/img-formats)
                             (keyword (string/lower-case ext)))))))

(defn- asset-export-href
  [block]
  (let [external-url (:logseq.property.asset/external-url block)]
    (if (and (string? external-url) (not (string/blank? external-url)))
      external-url
      (when-let [ext (cond
                       (keyword? (:logseq.property.asset/type block))
                       (name (:logseq.property.asset/type block))
                       (string? (:logseq.property.asset/type block))
                       (:logseq.property.asset/type block))]
        (when-let [id (:block/uuid block)]
          (when-not (string/blank? ext)
            (str "../" common-config/local-assets-dir "/" id "." ext)))))))

(defn- asset-export-title
  "Image blocks store the file as `{uuid}.{type}` under assets/ and keep only
   a caption in `:block/title`. Copy and export need image markup so the asset
   reference is not dropped with the hidden asset properties."
  [block title]
  (when (and (ldb/asset? block)
             (image-asset-type? (:logseq.property.asset/type block)))
    (when-let [href (asset-export-href block)]
      (str "![" (markdown-link-label title) "](" (markdown-link-url href) ")"))))

(defn- block-title-content
  [db b context]
  (or (property-value-block-content db b context)
      (let [entity (d/entity db (:db/id b))
            title (db-content/recur-replace-uuid-in-block-title
                   entity
                   10
                   {:replace-block-refs? (not (:preserve-block-refs? context))})]
        (or (asset-export-title (or entity b) title)
            title))))

(defn- bounded-heading-level
  [heading level]
  (cond
    (integer? heading)
    (-> heading (max 1) (min 6))

    (true? heading)
    (min (inc level) 6)

    :else
    nil))

(defn- strip-heading-prefix
  [content]
  (-> (string/replace content #"^\s?#+\s+" "")
      (string/replace #"^\s?#+\s?$" "")))

(defn- quote-content
  [content]
  (->> (or (seq (string/split-lines content)) [""])
       (map (fn [line]
              (if (string/blank? line)
                ">"
                (str "> " line))))
       (string/join "\n")))

(defn- code-fence
  [content]
  (apply str (repeat (max 3 (inc (apply max 0 (map count (re-seq #"`+" content))))) "`")))

(defn- fenced-code-content
  [content lang]
  (let [fence (code-fence content)]
    (str fence (when-not (string/blank? lang) lang)
         "\n" content "\n" fence)))

(defn- displayed-math-content
  [content]
  (str "$$\n" content "\n$$"))

(defn- format-markdown-block-content
  [b content level heading-to-list?]
  (let [content (or content "")]
    (case (:logseq.property.node/display-type b)
      :quote
      (quote-content content)

      :code
      (fenced-code-content content (:logseq.property.code/lang b))

      :math
      (displayed-math-content content)

      (if-let [heading-level (and (not heading-to-list?)
                                  (bounded-heading-level (:logseq.property/heading b) level))]
        (str (apply str (repeat heading-level "#")) " " (strip-heading-prefix content))
        content))))

(defn- highlighted-block?
  "Whether a block has a background color set (the block-level highlight
  feature, distinct from inline ^^text^^ highlighting)."
  [db b]
  (some? (:logseq.property/background-color (d/entity db (:db/id b)))))

(defn- transform-content
  [db b level {:keys [heading-to-list? include-properties?]
               :or {include-properties? true} :as opts} context]
  (let [heading (:logseq.property/heading b)
        ;; replace [[uuid]] with block's content
        title (block-title-content db b context)
        content (or title "")
        ;; Encode the block's background-color highlight as inline ^^text^^
        ;; markup so it round-trips through mldoc and renders as <mark> in
        ;; HTML export (and stays as ^^text^^ in Text/OPML export). Only done
        ;; for the explicit "Export page" feature (see :encode-highlight-as-mark?
        ;; in get-content-config), not for markdown-mirror generation.
        content (if (and (:encode-highlight-as-mark? context)
                         (not (contains? #{:code :math} (:logseq.property.node/display-type b)))
                         (not (string/blank? content))
                         (highlighted-block? db b))
                  (str "^^" content "^^")
                  content)
        level (if (and heading-to-list? heading)
                (if (> heading 1)
                  (dec heading)
                  heading)
                level)
        spaces-tabs (->>
                     (repeat (dec level) (:export-bullet-indentation context))
                     (apply str))
        prefix (str spaces-tabs "-")
        property-spaces-tabs (str spaces-tabs "  ")
        content (if heading-to-list?
                  (strip-heading-prefix content)
                  (format-markdown-block-content b content level heading-to-list?))
        new-content (indented-block-content (string/trim content) property-spaces-tabs)
        sep (if (string/blank? new-content)
              ""
              " ")
        content (str prefix sep new-content)]
    (if-let [properties-content (when-not (false? include-properties?)
                                  (block-properties-content db b level opts context))]
      (str content "\n" properties-content)
      content)))

(def ^:private ^:dynamic *embedding-ids*
  "Ids of the blocks whose embeds are being exported, to stop an embed cycle."
  #{})

(defn- embed-content
  "Content of a block that embeds another block (:block/link): the embedded
  block and its children, as the embed shows them, with the export's tree
  options; nil for an embed cycle (the block is then written as itself). Only when the context asks for inlined
  embeds (the text export); the Markdown mirror writes one line per block."
  [db f level tree-opts context]
  (when (:inline-block-embeds? context)
    (when-let [linked (some->> (:block/link f) :db/id (d/entity db))]
      (when-not (contains? *embedding-ids* (:db/id linked))
        (binding [*embedding-ids* (conj *embedding-ids* (:db/id f) (:db/id linked))]
          (block->content db (:block/uuid linked)
                          (assoc (select-keys tree-opts [:open-blocks-only? :include-properties?])
                                 :init-level level)
                          context))))))

(defn- tree->file-content-aux
  [db tree {:keys [init-level link] :as opts} context]
  (let [block-contents (transient [])]
    (loop [[f & r] tree level init-level]
      (if (nil? f)
        (->> block-contents persistent! flatten (remove nil?))
        (let [page? (nil? (:block/page f))
              embed (when-not page? (embed-content db f level opts context))
              content (cond
                        embed
                        embed

                        (and page? (not link) (:include-page-properties? opts))
                        (when-not (false? (:include-properties? opts))
                          (block-properties-content db f 0 opts context))

                        (and page? (not link))
                        nil

                        :else
                        (transform-content db f level opts context))
              new-content
              (if-let [children (and (not embed) (seq (:block/children f)))]
                (cons content (tree->file-content-aux db children
                                                    (assoc (dissoc opts :link :include-page-properties?)
                                                           :init-level (inc level))
                                                    context))
                [content])]
          (conj! block-contents new-content)
          (recur r level))))))

(defn tree->file-content
  [db tree opts context]
  (->> (tree->file-content-aux db tree opts context) (string/join "\n")))

(defn- remove-collapsed-descendants
  [tree]
  (mapv
   (fn [node]
     (let [children (:block/children node)]
       (cond
         (and (:block/collapsed? node) (seq children))
         (dissoc node :block/children)

         (seq children)
         (assoc node :block/children (remove-collapsed-descendants children))

         :else
         node)))
   tree))

(defn own-block-content
  "Converts one block to file content without outline children.

  Page entities render only page properties when `:include-page-properties?`
  is set. Regular blocks render the same list item `tree->file-content` would
  emit for that node at `:init-level`."
  [db block-uuid tree->file-opts context]
  (assert (uuid? block-uuid))
  (when-let [entity (d/entity db [:block/uuid block-uuid])]
    (when-let [eid (:db/id entity)]
      (let [pulled (db-content/update-block-content db (d/pull db '[*] eid) eid)
            init-level (or (:init-level tree->file-opts)
                           (if (ldb/page? entity) 0 1))]
        (tree->file-content db [pulled]
                            (-> tree->file-opts
                                (dissoc :open-blocks-only?)
                                (assoc :init-level init-level))
                            context)))))

(defn block->content
  "Converts a block including its children (recursively) to plain-text."
  [db root-block-uuid tree->file-opts context]
  (assert (uuid? root-block-uuid))
  (let [init-level (or (:init-level tree->file-opts)
                       (if (ldb/page? (d/entity db [:block/uuid root-block-uuid]))
                         0
                         1))
        blocks (->> (d/pull-many db '[*] (keep :db/id (ldb/get-block-and-children db root-block-uuid)))
                    (map #(db-content/update-block-content db % (:db/id %))))
        tree (otree/blocks->vec-tree db blocks (str root-block-uuid))
        tree (if (:open-blocks-only? tree->file-opts)
               (remove-collapsed-descendants tree)
               tree)]
    ;; :open-blocks-only? stays in the options for block embeds inside the tree
    (tree->file-content db tree
                        (assoc tree->file-opts :init-level init-level)
                        context)))

(defn get-all-page->content
  "Exports a graph's pages as tuples of page name and page content"
  [db options]
  (let [filter-fn (fn [ent]
                    (or (not (:logseq.property/built-in? ent))
                        (contains? sqlite-create-graph/built-in-pages-names (:block/title ent))))]
    (->> (d/datoms db :avet :block/name)
         (map #(d/entity db (:e %)))
         (filter filter-fn)
         (map (fn [e]
                [(:block/title e)
                 (block->content db (:block/uuid e) {} options)])))))
