(ns logseq.graph-parser.exporter
  "Exports a file graph to DB graph. Used by the File to DB graph importer and
  by nbb-logseq CLIs"
  (:require ["path" :as node-path]
            ["sanitize-filename" :as sanitizeFilename]
            [borkdude.rewrite-edn :as rewrite]
            [cljs-time.coerce :as tc]
            [cljs.pprint]
            [clojure.edn :as edn]
            [clojure.set :as set]
            [clojure.string :as string]
            [clojure.walk :as walk]
            [datascript.core :as d]
            [datascript.storage :as storage]
            [goog.object :as gobj]
            [logseq.common.config :as common-config]
            [logseq.common.path :as path]
            [logseq.common.util :as common-util]
            [logseq.common.util.block-ref :as block-ref]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.common.util.macro :as macro-util]
            [logseq.common.util.namespace :as ns-util]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.common.uuid :as common-uuid]
            [logseq.db :as ldb]
            [logseq.db.common.order :as db-order]
            [logseq.db.frontend.asset :as db-asset]
            [logseq.db.frontend.class :as db-class]
            [logseq.db.frontend.content :as db-content]
            [logseq.db.frontend.db-ident :as db-ident]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.frontend.malli-schema :as db-malli-schema]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.frontend.property.build :as db-property-build]
            [logseq.db.frontend.property.type :as db-property-type]
            [logseq.db.frontend.rules :as rules]
            [logseq.db.sqlite.create-graph :as sqlite-create-graph]
            [logseq.db.sqlite.util :as sqlite-util]
            [logseq.graph-parser.block :as gp-block]
            [logseq.graph-parser.emoji-data :as emoji-data]
            [logseq.graph-parser.exporter.finalize :as exporter-finalize]
            [logseq.graph-parser.extract :as extract]
            [logseq.graph-parser.import-profile :as import-profile]
            [logseq.graph-parser.mldoc :as gp-mldoc]
            [logseq.graph-parser.text :as text]
            [logseq.graph-parser.utf8 :as utf8]
            [promesa.core :as p]))

(defn- add-missing-timestamps
  "Add updated-at or created-at timestamps if they doesn't exist.
   File-backed pages always use the file's birthtime/mtime when those exist,
   including when the page was first mentioned from a journal.
   Journal pages and their blocks keep the journal day, not filesystem times.
   Reference-only pages created from a journal keep the journal date, even when
   extract already stamped them with import time."
  ([block]
   (add-missing-timestamps block nil))
  ([block {:keys [file-created-at file-updated-at current-journal-created-at]}]
   (let [file-page? (::file-page? block)
         file-times? (and file-page?
                          (not (:block/journal-day block))
                          (or file-created-at file-updated-at))
         journal-ref-page? (and current-journal-created-at
                                (:block/name block)
                                (not (:block/journal-day block))
                                (not file-page?))
         updated-at (cond
                      file-times? (or file-updated-at file-created-at)
                      journal-ref-page? current-journal-created-at
                      file-updated-at file-updated-at
                      :else (common-util/time-ms))
         created-at (cond
                      file-times? (or file-created-at file-updated-at)
                      journal-ref-page? current-journal-created-at
                      file-created-at file-created-at
                      :else updated-at)]
     (cond-> block
       (or file-times? journal-ref-page? (nil? (:block/updated-at block)))
       (assoc :block/updated-at updated-at)
       (or file-times? journal-ref-page? (nil? (:block/created-at block)))
       (assoc :block/created-at created-at)))))

(defn- build-new-namespace-page [block]
  (let [new-title (ns-util/get-last-part (:block/title block))]
    (merge block
           {;; DB graphs only have child name of namespace
            :block/title new-title
            :block/name (common-util/page-name-sanity-lc new-title)})))

(def template-file-property-names #{:template :template-including-parent})

(defn- get-template-name
  [block]
  (let [template-name (get-in block [:block/properties :template])]
    (when (string? template-name)
      (not-empty (string/trim template-name)))))

(defn- template-including-parent?
  [block]
  (not= false (get-in block [:block/properties :template-including-parent])))

(defn- remove-template-property-lines
  [title]
  (if (string? title)
    (->> (string/split-lines title)
         (remove (fn [line]
                   (let [trimmed-line (string/triml line)]
                     (or (string/starts-with? trimmed-line "template::")
                         (string/starts-with? trimmed-line "template-including-parent::")))))
         (string/join "\n"))
    title))

(defn- group-block-children-by-parent
  [blocks]
  (reduce (fn [result {parent :block/parent
                       child-uuid :block/uuid}]
            (if (and (vector? parent)
                     (= :block/uuid (first parent)))
              (update result (second parent) (fnil conj []) child-uuid)
              result))
          {}
          blocks))

(defn- get-block-subtree-uuids
  [block-children root-uuid]
  (loop [queue [root-uuid]
         result []]
    (if-let [current-uuid (first queue)]
      (recur (into (vec (rest queue)) (get block-children current-uuid))
             (conj result current-uuid))
      result)))

(defn- get-parent-uuid [parent]
  (cond
    (and (vector? parent) (= :block/uuid (first parent)))
    (second parent)
    (and (map? parent) (:block/uuid parent))
    (:block/uuid parent)
    :else
    nil))

(defn- handle-template-blocks
  "Handles creating #Template blocks and their children and calculates
  :preserve-empty-properties-uuids for use later"
  [blocks*]
  (let [include-parent-template-uuids (->> blocks*
                                           (filter (fn [block]
                                                     (and (get-template-name block)
                                                          (template-including-parent? block))))
                                           (map :block/uuid)
                                           set)
        content-uuids-by-template (into {}
                                        (map (fn [template-uuid]
                                               [template-uuid (common-uuid/gen-uuid)]))
                                        include-parent-template-uuids)]
    (reduce
     (fn [{:keys [blocks preserve-empty-properties-uuids]} block]
       (if-let [template-name (get-template-name block)]
         (let [block-children (group-block-children-by-parent blocks*)
               parent-uuid (get-parent-uuid (:block/parent block))
               content-uuid (when parent-uuid
                              (get content-uuids-by-template parent-uuid))
               cleaned-block' (if content-uuid
                                (assoc block :block/parent [:block/uuid content-uuid])
                                block)
               source-preserve-empty-properties-uuids (set (get-block-subtree-uuids block-children (:block/uuid block)))
               template-root-block (-> cleaned-block'
                                       (assoc :block/title template-name)
                                       (update :block/tags (fnil conj []) :logseq.class/Template)
                                       (dissoc :block/properties))
               template-content-block (when (template-including-parent? block)
                                        (-> (cond-> block
                                              (seq (:block/properties block))
                                              (update :block/properties #(apply dissoc % template-file-property-names)))
                                            (update :block/title remove-template-property-lines)
                                            (assoc :block/uuid (get content-uuids-by-template (:block/uuid block))
                                                   :block/parent [:block/uuid (:block/uuid block)]
                                                   :block/order (db-order/gen-key))
                                            (dissoc :db/id)))]
           {:blocks (cond-> blocks
                      true
                      (conj template-root-block)
                      template-content-block
                      (conj template-content-block))
            :preserve-empty-properties-uuids (set/union preserve-empty-properties-uuids
                                                        source-preserve-empty-properties-uuids
                                                        (cond-> #{}
                                                          template-content-block
                                                          (conj (:block/uuid template-content-block))))})
         {:blocks (if-let [content-uuid (some->> (get-parent-uuid (:block/parent block))
                                                 (get content-uuids-by-template))]
                    (conj blocks
                          (assoc block :block/parent [:block/uuid content-uuid]))
                    (conj blocks block))
          :preserve-empty-properties-uuids preserve-empty-properties-uuids}))
     {:blocks []
      :preserve-empty-properties-uuids #{}}
     blocks*)))

(defn- get-page-uuid [page-names-to-uuids page-name ex-data']
  (or (get @page-names-to-uuids (some-> (if (string/includes? (str page-name) "#")
                                          (string/lower-case (gp-block/sanitize-hashtag-name page-name))
                                          page-name)
                                        string/trimr))
      (throw (ex-info (str "No uuid found for page name " (pr-str page-name))
                      (merge ex-data' {:reason-code :page-name-not-found
                                       :page-name page-name
                                       :page-names (sort (keys @page-names-to-uuids))})))))

(defn- replace-namespace-with-parent [block page-names-to-uuids parent-k]
  (if (and (:block/namespace block)
           (not (:block/journal-day block)))
    (-> (dissoc block :block/namespace)
        (assoc parent-k
               {:block/uuid (get-page-uuid page-names-to-uuids
                                           (get-in block [:block/namespace :block/name])
                                           {:block block :block/namespace (:block/namespace block)})}))
    block))

(defn- build-class-ident-name
  [class-name]
  (string/replace class-name "/" "___"))

(defn- user-property-ident?
  [db-ident]
  (and (qualified-keyword? db-ident)
       (db-malli-schema/user-property? db-ident)))

(defn- property-entity-uuid?
  "True when uuid already belongs to a property. Property and class may share a title."
  [db block-uuid]
  (boolean
   (when block-uuid
     (when-let [e (d/entity db [:block/uuid block-uuid])]
       (or (ldb/property? e)
           (some-> (:db/ident e) user-property-ident?))))))

(defn- find-class-ident
  "Existing class ident for class-name. Ignores a property ident that may share
   the same unqualified name when the property page was imported first."
  [all-idents class-name]
  (let [ident (keyword class-name)
        existing (get all-idents ident)
        lc (string/lower-case class-name)]
    (or (when (and existing (not (user-property-ident? existing)))
          existing)
        (some (fn [[_k v]]
                (when (and (qualified-keyword? v)
                           (db-malli-schema/class? v)
                           (= lc (string/lower-case (name v))))
                  v))
              all-idents))))

(defn- find-or-create-class
  ([db class-name all-idents]
   (find-or-create-class db class-name all-idents {}))
  ([db class-name all-idents class-block]
   (let [ident (keyword class-name)]
     (if-let [db-ident (find-class-ident @all-idents class-name)]
       {:db/ident db-ident}
       (let [m
             (if (:block/namespace class-block)
               ;; Give namespaced tags a unique ident so they don't conflict with other tags
               (-> (db-class/build-new-class db (merge {:block/title (build-class-ident-name class-name)}
                                                       (select-keys class-block [:block/tags])))
                   (merge {:block/title class-name
                           :block/name (common-util/page-name-sanity-lc class-name)})
                   (build-new-namespace-page))
               (db-class/build-new-class db
                                         (assoc {:block/title class-name
                                                 :block/name (common-util/page-name-sanity-lc class-name)}
                                                :block/tags (:block/tags class-block))))
             ident-key (if (user-property-ident? (get @all-idents ident))
                         ;; Keep the property mapping; class-name lookup still finds this via find-class-ident
                         (keyword (str (build-class-ident-name class-name) "#class"))
                         ident)]
         (swap! all-idents assoc ident-key (:db/ident m))
         (with-meta m {:new-class? true}))))))

(defn- find-or-gen-class-uuid [db page-names-to-uuids page-name db-ident & {:keys [temp-new-class?]}]
  (let [existing (if temp-new-class?
                   ;; First lookup by possible parent b/c page-names-to-uuids erroneously has the child name
                   ;; and full name. To not guess at the parent name we would need to save all properties-from-classes
                   (or (some #(when (string/ends-with? (key %) (str ns-util/parent-char page-name))
                                (val %))
                             @page-names-to-uuids)
                       (get @page-names-to-uuids page-name))
                   (get @page-names-to-uuids page-name))]
    (if (and existing (not (property-entity-uuid? db existing)))
      existing
      (let [new-uuid (common-uuid/gen-uuid :db-ident-block-uuid db-ident)]
        (swap! page-names-to-uuids assoc page-name new-uuid)
        new-uuid))))

(defn- convert-tag? [{tag-name :block/name :as tag-block} {:keys [convert-all-tags? tag-classes]}]
  (and (or convert-all-tags?
           (contains? tag-classes tag-name)
           ;; built-in tags that always convert
           (contains? #{"card"} tag-name))
       ;; Disallow tags as it breaks :block/tags
       (not (contains? #{"tags"} tag-name))
       ;; A journal page can't be a class
       (not (:block/journal-day tag-block))))

(defn- find-existing-class
  "Finds a class by :block/name (indexed, not unique) and, for namespaced tags, parent path.
  Returns its :block/uuid if found."
  [db {full-name :block/name block-ns :block/namespace}]
  (let [name-entities (fn [page-name]
                        (keep (fn [datom]
                                (let [e (d/entity db (:e datom))]
                                  (when (ldb/class? e) e)))
                              (d/datoms db :avet :block/name page-name)))]
    (if block-ns
      (some (fn [e]
              (let [parent (->> (ldb/get-class-extends e)
                                (remove (fn [p] (= :logseq.class/Root (:db/ident p))))
                                first)
                    parent-ancestors (when parent (ldb/get-page-parents parent))
                    parents (cond-> (or parent-ancestors [])
                              parent (conj parent))]
                (when (= full-name (string/join ns-util/namespace-char (map :block/name (conj parents e))))
                  (:block/uuid e))))
            (name-entities (ns-util/get-last-part full-name)))
      ;; A namespaced class work/x has the name x too; #x is a different class
      (some :block/uuid (remove gp-block/namespace-child-page? (name-entities full-name))))))

(defn- find-existing-namespace-page-uuid
  "Finds a page that is not a class by the namespaced name of a tag and returns its :block/uuid.
   A namespace page that was imported before the tag is converted to the class"
  [db {full-name :block/name block-ns :block/namespace}]
  (when block-ns
    (some (fn [datom]
            (let [e (d/entity db (:e datom))]
              (when (and (not (ldb/class? e)) (not (ldb/property? e)))
                (let [parent (:block/parent e)
                      parents (cond-> (if parent (vec (ldb/get-page-parents parent)) [])
                                parent (conj parent))]
                  (when (= full-name (string/join ns-util/namespace-char (map :block/name (conj parents e))))
                    (:block/uuid e))))))
          (d/datoms db :avet :block/name (ns-util/get-last-part full-name)))))

(defn- convert-tag-to-class
  "Converts a tag block with class or returns nil if this tag should be removed
   because it has been moved"
  [db tag-block {:keys [page-names-to-uuids classes-tx]} user-options all-idents]
  (if-let [new-class (:block.temp/new-class tag-block)]
    (let [class-m (find-or-create-class db new-class all-idents)
          class-m' (merge class-m
                          {:block/uuid
                           (find-or-gen-class-uuid db page-names-to-uuids (common-util/page-name-sanity-lc new-class) (:db/ident class-m) {:temp-new-class? true})})]
      (when (:new-class? (meta class-m)) (swap! classes-tx conj class-m'))
      (assert (:block/uuid class-m') "Class must have a :block/uuid")
      [:block/uuid (:block/uuid class-m')])
    (when (convert-tag? tag-block user-options)
      (let [existing-tag-uuid (find-existing-class db tag-block)
            internal-tag-conflict? (contains? #{"tag" "property" "page" "journal" "asset"} (:block/name tag-block))]
        (cond
          ;; Don't overwrite internal tags
          (and existing-tag-uuid (not internal-tag-conflict?))
          [:block/uuid existing-tag-uuid]

          :else
          ;; Creates or updates page within same tx
          (let [class-m (find-or-create-class db (:block/title tag-block) all-idents tag-block)
                property-uuid? (property-entity-uuid? db (:block/uuid tag-block))
                ;; A page of this full name, e.g. work/b from an earlier [[work/b]], becomes the class.
                ;; The import's name index also has pages of this file that are not in the db yet.
                existing-page-uuid (or (find-existing-namespace-page-uuid db tag-block)
                                       (when (:block/namespace tag-block)
                                         (let [page-uuid (get @page-names-to-uuids (:block/name tag-block))]
                                           (when (and page-uuid (not (property-entity-uuid? db page-uuid)))
                                             page-uuid))))
                class-m' (-> (merge tag-block class-m
                                    (cond
                                      internal-tag-conflict?
                                      {:block/uuid (common-uuid/gen-uuid :db-ident-block-uuid (:db/ident class-m))}
                                      existing-page-uuid
                                      {:block/uuid existing-page-uuid}
                                      (or property-uuid? (not (:block/uuid tag-block)))
                                      {:block/uuid (find-or-gen-class-uuid db page-names-to-uuids (:block/name tag-block) (:db/ident class-m))}))
                             ;; override with imported timestamps
                             (dissoc :block/created-at :block/updated-at)
                             (merge (add-missing-timestamps
                                     (select-keys tag-block [:block/created-at :block/updated-at])))
                             (replace-namespace-with-parent page-names-to-uuids :logseq.property.class/extends))]
            (when (:new-class? (meta class-m)) (swap! classes-tx conj class-m'))
            (assert (:block/uuid class-m') "Class must have a :block/uuid")
            [:block/uuid (:block/uuid class-m')]))))))

(defn- logseq-class-ident?
  [k]
  (and (qualified-keyword? k) (db-class/logseq-class? k)))

(defn- convert-tags-to-classes
  "Converts tags to classes in input order, keeping only non-nil results."
  [tags db per-file-state user-options all-idents]
  (vec (keep #(if (logseq-class-ident? %)
                %
                (convert-tag-to-class db % per-file-state user-options all-idents))
             tags)))

(defn- update-page-tags
  [block db user-options per-file-state all-idents]
  (if (seq (:block/tags block))
    (let [page-tags (->> (:block/tags block)
                         (remove #(or (:block.temp/new-class %)
                                      (convert-tag? % user-options)
                                      ;; Ignore new class tags from extract e.g. :logseq.class/Journal
                                      (logseq-class-ident? %)))
                         (map #(vector :block/uuid (get-page-uuid (:page-names-to-uuids per-file-state) (:block/name %) {:block %})))
                         set)]
      (cond-> block
        true
        (update :block/tags convert-tags-to-classes db per-file-state user-options all-idents)
        true
        (update :block/tags (fn [tags]
                              (cond-> (set tags)
                                ;; ensure pages at least have a Page
                                true
                                (conj :logseq.class/Page)
                                ;; Remove Page if another Page-like class is already present
                                (seq (set/intersection (disj (set tags) :logseq.class/Page)
                                                       db-class/page-classes))
                                (disj :logseq.class/Page))))
        (seq page-tags)
        (merge {:logseq.property/page-tags page-tags})))
    ;; ensure page at least have a Page tag
    (assoc block :block/tags [:logseq.class/Page])))

(defn- add-uuid-to-page-map [m page-names-to-uuids]
  (assoc m :block/uuid (get-page-uuid page-names-to-uuids (:block/name m) {:block m})))

(defn- content-without-tags-ignore-case
  "Ignore case because tags in content can have any case and still have a valid ref"
  [content tags]
  (->
   (reduce
    (fn [content tag]
      (-> content
          (common-util/replace-ignore-case (str "#" tag) "")
          (common-util/replace-ignore-case (str "#" page-ref/left-brackets tag page-ref/right-brackets) "")))
    content
    (sort > tags))
   (string/trim)))

(defn- replace-namespaced-tags-with-id-refs
  [content tags]
  (->>
   (reduce
    (fn [content tag]
      (if (ns-util/namespace-page? (:block/name tag))
        (let [id-ref (page-ref/->page-ref (:block/uuid tag))]
          (-> content
              (common-util/replace-ignore-case
               (str "#" (:block/name tag))
               (str "#" id-ref))
              (common-util/replace-ignore-case
               (str "#" (page-ref/->page-ref (:block/name tag)))
               (str "#" id-ref))))
        content))
    content
    (sort-by (comp count :block/name) > tags))
   (string/trim)))

(defn- update-block-tags
  [block db {:keys [remove-inline-tags?] :as user-options} per-file-state all-idents]
  (let [block'
        (if (seq (:block/tags block))
          (let [original-tags (remove #(or (:block.temp/new-class %)
                                           ;; Filter out new classes already set on a block e.g. :logseq.class/Query
                                           (logseq-class-ident? %))
                                      (:block/tags block))
                convert-tag?' #(convert-tag? % user-options)]
            (cond-> block
              remove-inline-tags?
              (update :block/title
                      content-without-tags-ignore-case
                      (->> original-tags
                           (filter convert-tag?')
                           (map :block/title)))
              (not remove-inline-tags?)
              (update :block/title
                      replace-namespaced-tags-with-id-refs
                      (filter convert-tag?' original-tags))
              true
              (update :block/title
                      db-content/replace-tags-with-id-refs
                      (->> original-tags
                           (remove convert-tag?')
                           (map #(add-uuid-to-page-map % (:page-names-to-uuids per-file-state)))))
              true
              (update :block/tags convert-tags-to-classes db per-file-state user-options all-idents)))
          block)]
    block'))

(def ^:private built-in-status-markers
  {"TODO" :logseq.property/status.todo
   "LATER" :logseq.property/status.todo
   "NOW" :logseq.property/status.doing
   "DOING" :logseq.property/status.doing
   "DONE" :logseq.property/status.done
   "CANCELED" :logseq.property/status.canceled
   "CANCELLED" :logseq.property/status.canceled})

(def ^:private custom-status-marker?
  #{"WAIT" "WAITING" "IN-PROGRESS"})

(def ^:private status-markers
  (set/union (set (keys built-in-status-markers)) custom-status-marker?))

(defn- marker-only-block-title
  [block]
  (when-let [title (:block/title block)]
    (let [title' (string/trim title)]
      (when (contains? status-markers title')
        title'))))

(defn- find-status-choice-by-content
  [db marker]
  (some #(when (= marker (db-property/closed-value-content %)) %)
        (db-property/get-closed-property-values db :logseq.property/status)))

(defn- build-status-choice-tx
  [marker block-uuid]
  (assoc (db-property-build/build-closed-value-block
          block-uuid
          :default
          marker
          {:db/ident :logseq.property/status}
          {})
         :block/order (db-order/gen-key)))

(defn- custom-marker-status-ref
  [db marker {:keys [import-state custom-status-tx]}]
  (or (get @(:custom-status-markers import-state) marker)
      (let [status-ref (if-let [status (find-status-choice-by-content db marker)]
                         (:db/id status)
                         (let [block-uuid (common-uuid/gen-uuid)]
                           (swap! custom-status-tx conj (build-status-choice-tx marker block-uuid))
                           [:block/uuid block-uuid]))]
        (swap! (:custom-status-markers import-state) assoc marker status-ref)
        status-ref)))

(defn- update-block-marker
  "If a block has a marker, convert it to a task object"
  [block db {:keys [log-fn] :as options}]
  (if-let [marker (or (:block/marker block)
                      (marker-only-block-title block))]
    (let [status-ident (cond
                         (contains? built-in-status-markers marker)
                         (built-in-status-markers marker)

                         (custom-status-marker? marker)
                         (custom-marker-status-ref db marker options)

                         :else
                         (do
                           (log-fn :invalid-todo (str (pr-str marker) " is not a valid marker so setting it to TODO"))
                           :logseq.property/status.todo))]
      (-> block
          (assoc :logseq.property/status status-ident)
          (update :block/title string/replace-first (re-pattern (str marker "\\s*")) "")
          (update :block/tags (fnil conj []) :logseq.class/Task)
          (dissoc :block/marker)))
    block))

(defn- update-block-priority
  [block {:keys [log-fn]}]
  (if-let [priority (:block/priority block)]
    (let [old-to-new {"A" :logseq.property/priority.high
                      "B" :logseq.property/priority.medium
                      "C" :logseq.property/priority.low}
          priority-value (or (old-to-new priority)
                             (do
                               (log-fn :invalid-priority (str (pr-str priority) " is not a valid priority so setting it to low"))
                               :logseq.property/priority.low))]
      (-> block
          (assoc :logseq.property/priority priority-value)
          (update :block/title string/replace-first (re-pattern (str "\\[#" priority "\\]" "\\s*")) "")
          (dissoc :block/priority)))
    block))

(defn- markdown-heading-level
  [title]
  (when (string? title)
    (when-let [heading (re-find #"^(#{1,6})\s+" (string/triml title))]
      (count (second heading)))))

(defn- update-block-heading
  "Strip markdown heading markers from imported titles and store the level as
   :logseq.property/heading, matching native DB headings."
  [block]
  (if (or (contains? #{:code :math :quote} (:logseq.property.node/display-type block))
          (not (string? (:block/title block))))
    block
    (let [title (:block/title block)
          heading-level (markdown-heading-level title)]
      (cond-> block
        (or heading-level (some? (:logseq.property/heading block)))
        (assoc :block/title (common-util/clear-markdown-heading (string/triml title)))
        heading-level
        (assoc :logseq.property/heading heading-level)))))

(defn- get-date-formatter
  [config]
  (or
   (:journal/page-title-format config)
   ;; for compatibility
   (:date-formatter config)
   "MMM do, yyyy"))

(defn- journal-entity?
  [entity]
  (or (entity-util/journal? entity)
      (identical? "journal" (:block/type entity))))

(defn- page-entity?
  [entity]
  (or (entity-util/page? entity)
      (contains? #{"page" "journal"} (:block/type entity))))

(declare ->property-value-tx-m)

(defn- deadline-scheduled-date-int
  [value]
  (if (map? value) (:date-int value) value))

(defn- deadline-scheduled-time-ms
  [value]
  (let [date-int (deadline-scheduled-date-int value)
        date (date-time-util/int->local-date date-int)
        {:keys [hour] timestamp-min :min} (when (map? value) (:time value))]
    (when hour
      (.setHours date hour (or timestamp-min 0) 0 0))
    (tc/to-long date)))

(def ^:private repeat-recur-units
  {"Minute" :logseq.property.repeat/recur-unit.minute
   "Hour" :logseq.property.repeat/recur-unit.hour
   "Day" :logseq.property.repeat/recur-unit.day
   "Week" :logseq.property.repeat/recur-unit.week
   "Month" :logseq.property.repeat/recur-unit.month
   "Year" :logseq.property.repeat/recur-unit.year})

(def ^:private repeat-types
  "Maps the mldoc repetition kind to the corresponding `:repeat-type`
  closed-value db-ident. `:double-plus` matches the scheduler's fallback for
  unknown values."
  {"Dotted"     :logseq.property.repeat/repeat-type.dotted-plus
   "Plus"       :logseq.property.repeat/repeat-type.plus
   "DoublePlus" :logseq.property.repeat/repeat-type.double-plus})

(defn- repeat-properties
  [temporal-property value]
  (when-let [[kind unit frequency] (and (map? value) (:repetition value))]
    (let [unit-ident (get repeat-recur-units (first unit))
          repeat-type-ident (get repeat-types (first kind)
                                 :logseq.property.repeat/repeat-type.double-plus)]
      (assert unit-ident (str "Unknown repeat unit: " (pr-str unit)))
      {:logseq.property.repeat/repeated? true
       :logseq.property.repeat/temporal-property temporal-property
       :logseq.property.repeat/repeat-type repeat-type-ident
       :logseq.property.repeat/recur-frequency frequency
       :logseq.property.repeat/recur-unit unit-ident})))

(defn- build-repeat-properties
  [block properties]
  (let [pvalue-tx-m (->property-value-tx-m (dissoc block :block/page) properties (constantly nil) {})
        pvalues-tx (into (mapcat #(if (set? %) % [%]) (vals pvalue-tx-m)))]
    {:block-properties (merge properties
                              (db-property-build/build-properties-with-ref-values pvalue-tx-m))
     :properties-tx pvalues-tx}))

(def ^:private fallback-repeat-type-property
  {:title "Repeating type"
   :schema {:type :default
            :public? false}
   :closed-values [{:db-ident :logseq.property.repeat/repeat-type.dotted-plus
                    :value "Advance from completion"
                    :uuid (common-uuid/gen-uuid :db-ident-block-uuid :logseq.property.repeat/repeat-type.dotted-plus)}
                   {:db-ident :logseq.property.repeat/repeat-type.plus
                    :value "Advance from scheduled"
                    :uuid (common-uuid/gen-uuid :db-ident-block-uuid :logseq.property.repeat/repeat-type.plus)}
                   {:db-ident :logseq.property.repeat/repeat-type.double-plus
                    :value "Advance from scheduled, skip to future"
                    :uuid (common-uuid/gen-uuid :db-ident-block-uuid :logseq.property.repeat/repeat-type.double-plus)}]
   :properties {:logseq.property/hide-empty-value true
                :logseq.property/default-value :logseq.property.repeat/repeat-type.double-plus}})

(defn- missing-repeat-type-property-tx
  [db repeat-property-values]
  (when (and (:logseq.property.repeat/repeat-type repeat-property-values)
             (nil? (d/entity db :logseq.property.repeat/repeat-type)))
    (->> (or (not-empty (select-keys db-property/built-in-properties [:logseq.property.repeat/repeat-type]))
             {:logseq.property.repeat/repeat-type fallback-repeat-type-property})
         sqlite-create-graph/build-properties
         (map #(assoc % :logseq.property/built-in? true)))))

(defn- find-or-create-deadline-scheduled-value
  "Given a :block/scheduled or :block/deadline value, creates the datetime property value
   and any optional journal tx associated with that value"
  [value page-names-to-uuids user-config]
  (let [date-int (deadline-scheduled-date-int value)
        title (date-time-util/int->journal-title date-int (get-date-formatter user-config))
        existing-journal-page (some->> title
                                       common-util/page-name-sanity-lc
                                       (get @page-names-to-uuids)
                                       (hash-map :block/uuid))
        journal-page (-> (or existing-journal-page
                             (let [page-m (sqlite-util/build-new-page title)]
                               (assoc page-m
                                      :block/uuid (common-uuid/gen-uuid :journal-page-uuid date-int)
                                      :block/journal-day date-int)))
                         (assoc :block/tags #{:logseq.class/Journal}))
        time-long (deadline-scheduled-time-ms value)]
    {:property-value time-long
     :journal-tx (when-not existing-journal-page [journal-page])}))

(defn- update-block-deadline-and-scheduled
  "Converts :block/deadline and :block/scheduled to their new logseq properties."
  [db block page-names-to-uuids {:keys [user-config]}]
  (let [deadline (:block/deadline block)
        scheduled (:block/scheduled block)
        {deadline-value :property-value deadline-tx :journal-tx}
        (when deadline
          (find-or-create-deadline-scheduled-value deadline page-names-to-uuids user-config))
        {scheduled-value :property-value scheduled-tx :journal-tx}
        (when scheduled
          (find-or-create-deadline-scheduled-value scheduled page-names-to-uuids user-config))
        repeat-properties' (merge (repeat-properties :logseq.property/deadline deadline)
                                  (repeat-properties :logseq.property/scheduled scheduled))
        {repeat-block-properties :block-properties repeat-properties-tx :properties-tx}
        (build-repeat-properties block repeat-properties')]
    {:block
     (cond-> (dissoc block :block/deadline :block/scheduled :block/repeated?)
       (some? deadline-value)
       (assoc :logseq.property/deadline deadline-value)
       (some? scheduled-value)
       (assoc :logseq.property/scheduled scheduled-value)
       (seq repeat-block-properties)
       (merge repeat-block-properties))
     :properties-tx (distinct (concat (missing-repeat-type-property-tx db repeat-properties')
                                      deadline-tx scheduled-tx repeat-properties-tx))}))

(defn- text-with-refs?
  "Detects if a property value has text with refs e.g. `#Logseq is #awesome`
  instead of `#Logseq #awesome`. If so the property type is :default instead of :page"
  [prop-vals val-text]
  (let [replace-regex (re-pattern
                       ;; Regex removes all characters of a tag or page-ref
                       ;; so that only ref chars are left
                       (str "([#[])"
                            "("
                            ;; Sorts ref names in descending order so that longer names
                            ;; come first. Order matters since (foo-bar|foo) correctly replaces
                            ;; "foo-bar" whereas (foo|foo-bar) does not
                            (->> prop-vals (sort >) (map common-util/escape-regex-chars) (string/join "|"))
                            ")"))
        remaining-text (string/replace val-text replace-regex "$1")
        non-ref-char (some #(if (or (string/blank? %) (#{"[" "]" "," "#"} %))
                              false
                              %)
                           remaining-text)]
    (some? non-ref-char)))

(defn- create-property-ident [db all-idents property-name]
  (let [db-ident (->> (db-property/create-user-property-ident-from-name (name property-name))
                      ;; TODO: Detect new ident conflicts within same page
                      (db-ident/ensure-unique-db-ident db))]
    (swap! all-idents assoc property-name db-ident)))

(defn- get-ident [all-idents kw]
  (if (and (qualified-keyword? kw) (db-property/logseq-property? kw))
    kw
    (or (get all-idents kw)
        (throw (ex-info (str "No ident found for " (pr-str kw))
                        {:reason-code :unknown-property
                         :property (if (keyword? kw) (subs (str kw) 1) (str kw))})))))

(defn- get-property-schema [property-schemas kw]
  (or (get property-schemas kw)
      (throw (ex-info (str "No property schema found for " (pr-str kw))
                      (cond-> {} (nil? kw) (assoc :reason-code :unsupported-property))))))

(defn- infer-property-schema-and-get-property-change
  "Infers a property's schema from the given _user_ property value and adds new ones to
  the property-schemas atom. If a property's :logseq.property/type changes, returns a map of
  the schema attribute changed and how it changed e.g. `{:type {:from :default :to :url}}`"
  [db prop-val prop prop-val-text refs {:keys [property-schemas all-idents]} macros]
  ;; Explicitly fail an unexpected case rather than cause silent downstream failures
  (when (and (coll? prop-val) (not (every? string? prop-val)))
    (throw (ex-info (str "Import cannot infer schema of unknown property value " (pr-str prop-val))
                    {:value prop-val :property prop})))
  (let [prop-type (cond (and (coll? prop-val)
                             (seq prop-val)
                             (set/subset? prop-val
                                          (set (keep #(when (journal-entity? %)
                                                        (:block/title %)) refs))))
                        :date
                        (and (coll? prop-val) (seq prop-val) (text-with-refs? prop-val prop-val-text))
                        :default
                        (coll? prop-val)
                        :node
                        :else
                        (db-property-type/infer-property-type-from-value
                         (macro-util/expand-value-if-macro prop-val macros)))
        prev-type (get-in @property-schemas [prop :logseq.property/type])]
    ;; Create new property
    (when-not (get @property-schemas prop)
      (create-property-ident db all-idents prop)
      (let [schema (cond-> {:logseq.property/type prop-type}
                     (#{:node :date} prop-type)
                     ;; Assume :many for now as detecting that detecting property values across files are consistent
                     ;; isn't possible yet
                     (assoc :db/cardinality :many))]
        (swap! property-schemas assoc prop schema)))
    (when (and prev-type (not= prev-type prop-type))
      {:type {:from prev-type :to prop-type}})))

(defn- get-file-pid
  "Gets file graph property id given the db graph ident"
  [db-ident]
  ;; Map of unique cases where the db graph keyword name is different than the file graph id
  (let [unique-file-ids {:logseq.property/order-list-type :logseq.order-list-type
                         :logseq.property/publishing-public? :public}]
    (or (get unique-file-ids db-ident)
        (keyword (name db-ident)))))

(def built-in-property-file-to-db-idents
  "Map of built-in property file ids to their db graph idents"
  (->> (keys db-property/built-in-properties)
       (map (fn [k]
              [(get-file-pid k) k]))
       (into {})))

(def all-built-in-property-file-ids
  "All built-in property file ids as a set of keywords"
  (-> built-in-property-file-to-db-idents keys set
      ;; built-in-properties that map to new properties
      (set/union #{:filters :query-table :query-properties :query-sort-by :query-sort-desc :hl-stamp :file :file-path})
      (set/union template-file-property-names)))

;; TODO: Review whether this should be using :block/title instead of file graph ids
(def all-built-in-names
  "All built-in properties and classes as a set of keywords"
  (set/union all-built-in-property-file-ids
             ;; This should list all new pages introduced with db graph
             (set (->> db-class/built-in-classes
                       vals
                       (map :title)
                       (concat [common-config/library-page-name])
                       (map #(-> % string/lower-case keyword))))))

(def file-built-in-property-names
  "File-graph built-in property names that are supported. Expressed as set of keywords"
  #{:alias :tags :background-color :heading
    :query-table :query-properties :query-sort-by :query-sort-desc
    :ls-type :hl-type :hl-color :hl-page :hl-stamp :hl-value :file :file-path
    :logseq.order-list-type :icon :public :exclude-from-graph-view :filters
    :template :template-including-parent})

(assert (set/subset? file-built-in-property-names all-built-in-property-file-ids)
        "All file-built-in properties are used in db graph")

(def query-table-special-keys
  "Special keywords in previous query table"
  {:page :block/title
   :block :block/title
   :tags :block/tags
   :alias :block/alias
   :created-at :block/created-at
   :updated-at :block/updated-at})

(defn- translate-query-properties [prop-value all-idents options]
  (let [property-classes (set (map keyword (:property-classes options)))]
    (try
      (->> (edn/read-string prop-value)
           (keep #(cond (get query-table-special-keys %)
                        (get query-table-special-keys %)
                        (property-classes %)
                        :block/tags
                        (= :tags %)
                         ;; This could also be :logseq.property/page-tags
                        :block/tags
                        :else
                        (get-ident @all-idents %)))
           distinct
           vec)
      (catch :default e
        (js/console.error "Translating query properties failed with:" e)
        []))))

(defn- translate-linked-ref-filters
  [prop-value page-names-to-uuids]
  (try
    (let [filters (edn/read-string prop-value)
          filter-by (group-by val filters)
          includes (->> (filter-by true)
                        (map first)
                        (keep #(or (get @page-names-to-uuids %)
                                   (js/console.error (str "No uuid found for linked reference filter page " (pr-str %)))))
                        (mapv #(vector :block/uuid %)))
          excludes (->> (filter-by false)
                        (map first)
                        (keep #(or (get @page-names-to-uuids %)
                                   (js/console.error (str "No uuid found for linked reference filter page " (pr-str %)))))
                        (mapv #(vector :block/uuid %)))]
      (cond-> []
        (seq includes)
        (conj [:logseq.property.linked-references/includes includes])
        (seq excludes)
        (conj [:logseq.property.linked-references/excludes excludes])))
    (catch :default e
      (js/console.error "Translating linked reference filters failed with: " e))))

(def ^:private emoji-icons
  (delay
    (into {}
          (mapcat (fn [emoji]
                    (map-indexed
                     (fn [skin-index skin]
                       (let [native (gobj/get skin "native")]
                         [native (cond-> {:type :emoji :id native}
                                   (pos? skin-index) (assoc :skin (inc skin-index)))]))
                     (array-seq (gobj/get emoji "skins")))))
          (gobj/getValues (gobj/get emoji-data/data
                                "emojis")))))

(defn- file-icon-value->db-icon
  "Converts a file-graph `:icon` string to a DB icon when the emoji data supports it."
  [prop-value]
  (when (string? prop-value)
    (get @emoji-icons (string/trim prop-value))))

(defn- ignored-built-in-property-value
  [prop prop-value {:block/keys [title name]}]
  {:property prop :value prop-value :location (if name {:page name} {:block title})})

(defn- update-built-in-property-values
  [props page-names-to-uuids {:keys [ignored-properties all-idents]} block options]
  (let [m
        (->> props
             (mapcat (fn [[prop prop-value]]
                       ;; Templates are blocks, so a template property that is left on a page has no DB equivalent
                       (if (or (#{:file :file-path :hl-stamp} prop)
                               (contains? template-file-property-names prop))
                         (do (swap! ignored-properties
                                    conj
                                    (ignored-built-in-property-value prop prop-value block))
                             nil)
                         (case prop
                           :icon
                           (if-let [icon (file-icon-value->db-icon prop-value)]
                             [[:logseq.property/icon icon]]
                             (do (swap! ignored-properties
                                        conj
                                        (ignored-built-in-property-value prop prop-value block))
                                 nil))
                           :query-properties
                           (when-let [cols (not-empty (translate-query-properties prop-value all-idents options))]
                             [[:logseq.property.table/ordered-columns cols]])
                           :query-table
                           [[:logseq.property.view/type
                             (if prop-value :logseq.property.view/type.table :logseq.property.view/type.list)]]
                           :query-sort-by
                           [[:logseq.property.table/sorting
                             [{:id (or (query-table-special-keys (keyword prop-value))
                                       (get-ident @all-idents (keyword prop-value)))
                               :asc? true}]]]
                           ;; ignore to handle below
                           :query-sort-desc
                           nil
                           :filters
                           (translate-linked-ref-filters prop-value page-names-to-uuids)
                           :ls-type
                           [[:logseq.property/ls-type (keyword prop-value)]]
                           :hl-color
                           (let [color-text-idents
                                 (->> (get-in db-property/built-in-properties [:logseq.property.pdf/hl-color :closed-values])
                                      (map (juxt :value :db-ident))
                                      (into {}))]
                             [[:logseq.property.pdf/hl-color (get color-text-idents prop-value)]])
                           ;; else
                           [[(built-in-property-file-to-db-idents prop) prop-value]]))))
             (into {}))]
    (cond-> m
      (and (contains? props :query-sort-desc) (:query-sort-by props))
      (update :logseq.property.table/sorting
              (fn [v]
                (assoc-in v [0 :asc?] (not (:query-sort-desc props))))))))

(defn- property-ref-name->page-name
  [page-name user-config]
  (let [[_ page-name' _journal-day]
        (gp-block/convert-page-if-journal page-name (get-date-formatter user-config) {:export-to-db-graph? true})]
    page-name'))

(defn- update-page-or-date-values
  "Converts :node or :date names to entity values"
  [page-names-to-uuids property-values user-config]
  (set (map #(vector :block/uuid
                     (get-page-uuid page-names-to-uuids (property-ref-name->page-name % user-config) {:original-name %}))
            property-values)))

(defn- handle-changed-property
  "Handles a property's schema changing across blocks. Handling usually means
  converting a property value to a new changed value or nil if the property is
  to be ignored. Sometimes handling a property change results in changing a
  property's previous usages instead of its current value e.g. when changing to
  a :default type. This is done by adding an entry to upstream-properties and
  building the additional tx to ensure this happens"
  [val prop page-names-to-uuids properties-text-values
   {:keys [ignored-properties property-schemas]}
   {:keys [property-changes log-fn upstream-properties user-config]}]
  (let [type-change (get-in property-changes [prop :type])]
    (cond
      ;; ignore :to as any property value gets stringified
      (= :default (:from type-change))
      (or (get properties-text-values prop) (str val))

      ;; treat it the same as a :node
      (= {:from :node :to :date} type-change)
      (update-page-or-date-values page-names-to-uuids val user-config)

      ;; Change to :node as dates can be pages but pages can't be dates
      (= {:from :date :to :node} type-change)
      (do
        (swap! upstream-properties assoc prop {:schema {:logseq.property/type :node}
                                               :from-type :date})
        (swap! property-schemas assoc-in [prop :logseq.property/type] :node)
        (update-page-or-date-values page-names-to-uuids val user-config))

      ;; Unlike the other property changes, this one changes all the previous values of a property
      ;; in order to accommodate the change
      (= :default (:to type-change))
      (if (get @upstream-properties prop)
        ;; Ignore more than one property schema change per file to keep it simple
        (do
          (log-fn :prop-to-change-ignored {:property prop :val val :change type-change})
          (swap! ignored-properties conj {:property prop :value val :schema (get property-changes prop)})
          nil)
        (do
          (swap! upstream-properties assoc prop {:schema {:logseq.property/type :default}
                                                 :from-type (:from type-change)})
          (swap! property-schemas assoc prop {:logseq.property/type :default})
          (get properties-text-values prop)))

      :else
      (do
        (log-fn :prop-change-ignored {:property prop :val val :change type-change})
        (swap! ignored-properties conj {:property prop :value val :schema (get property-changes prop)})
        nil))))

(defn- update-user-property-values
  [props page-names-to-uuids properties-text-values
   {:keys [property-schemas] :as import-state}
   {:keys [property-changes user-config] :as options}]
  (->> props
       (keep (fn [[prop val]]
               (if (get-in property-changes [prop :type])
                 (when-let [val' (handle-changed-property val prop page-names-to-uuids properties-text-values import-state options)]
                   [prop val'])
                 [prop
                  (if (set? val)
                    (if (= :default (:logseq.property/type (get @property-schemas prop)))
                      (get properties-text-values prop)
                      (update-page-or-date-values page-names-to-uuids val user-config))
                    val)])))
       (into {})))

(defn- ->property-value-tx-m
  "Given a new block and its properties, creates a map of properties which have values of property value tx.
   Similar to sqlite.build/->property-value-tx-m"
  [new-block properties get-schema-fn all-idents]
  (->> properties
       (keep (fn [[k v]]
               (if-let [built-in-type (get-in db-property/built-in-properties [k :schema :type])]
                 (when (and (db-property-type/value-ref-property-types built-in-type)
                            ;; closed values are referenced by their :db/ident so no need to create values
                            (not (get-in db-property/built-in-properties [k :closed-values])))
                   (let [property-map {:db/ident k
                                       :logseq.property/type built-in-type}]
                     [property-map v]))
                 (when (db-property-type/value-ref-property-types (:logseq.property/type (get-schema-fn k)))
                   (let [property-map (merge
                                       {:db/ident (get-ident all-idents k)
                                        :original-property-id k}
                                       (get-schema-fn k))]
                     [property-map v])))))
       (db-property-build/build-property-values-tx-m new-block)))

(declare convert-block-refs-to-page-refs)

(defn- convert-block-refs-in-property-value
  "Converts ((uuid)) in the text of a property value block to [[uuid]] like the title of
   a block. The refs of the block are built from its title when the import is finalized, which
   also works for a block that is imported later"
  [pvalue]
  (cond-> pvalue
    (and (map? pvalue) (string? (:block/title pvalue)))
    (update :block/title convert-block-refs-to-page-refs)))

(defn- build-properties-and-values
  "For given block properties, builds property values tx and returns a map with
  updated properties in :block-properties and any property values tx in :pvalues-tx"
  [props _db page-names-to-uuids
   {:block/keys [properties-text-values] :as block}
   {:keys [import-state user-options] :as options}]
  (let [{:keys [all-idents property-schemas]} import-state
        get-ident' #(get-ident @all-idents %)
        user-properties (apply dissoc props file-built-in-property-names)]
    (when (seq user-properties)
      (swap! (:block-properties-text-values import-state)
             assoc
             ;; For pages, valid uuid is in page-names-to-uuids, not in block
             (if (:block/name block)
               (get-page-uuid page-names-to-uuids ((some-fn ::original-name :block/name) block) {:block block})
               (:block/uuid block))
             properties-text-values))
    (let [props' (-> (update-built-in-property-values
                      (select-keys props file-built-in-property-names)
                      page-names-to-uuids
                      (select-keys import-state [:ignored-properties :all-idents])
                      (select-keys block [:block/name :block/title])
                      (select-keys user-options [:property-classes]))
                     (merge (update-user-property-values user-properties page-names-to-uuids properties-text-values import-state options)))
          pvalue-tx-m (->property-value-tx-m block props' #(get-property-schema @property-schemas %) @all-idents)
          block-properties (-> (merge props' (db-property-build/build-properties-with-ref-values pvalue-tx-m))
                               (update-keys get-ident'))]
      {:block-properties block-properties
       :pvalues-tx (->> (vals pvalue-tx-m)
                        (mapcat #(if (set? %) % [%]))
                        (mapv convert-block-refs-in-property-value))})))

(def ignored-built-in-properties
  "Ignore built-in properties that are already imported or not supported in db graphs"
  ;; Already imported via a datascript attribute i.e. have :attribute on property config
  [:tags :alias :collapsed
   ;; Supported
   :id
   ;; Not supported as they have been ignored for a long time and cause invalid built-in pages
   :now :later :doing :done :canceled :cancelled :in-progress :todo :wait :waiting
   ;; deprecated in db graphs
   :background-image :macros :logseq.query/nlp-date
   :card-last-interval :card-repeats :card-last-reviewed :card-next-schedule
   :card-ease-factor :card-last-score
   :logseq.color :logseq.table.borders :logseq.table.stripes :logseq.table.max-width
   :logseq.table.version :logseq.table.compact :logseq.table.headers :logseq.table.hover])

(defn- pre-update-properties
  "Updates page and block properties before their property types are inferred"
  [properties class-related-properties {:keys [preserve-empty-properties?]}]
  (let [dissoced-props (concat ignored-built-in-properties
                               ;; TODO: Deal with these dissoced built-in properties
                               [:title :created-at :updated-at]
                               class-related-properties)]
    (->> (apply dissoc properties dissoced-props)
         (keep (fn [[prop val]]
                 (if (not (contains? file-built-in-property-names prop))
                  ;; only update user properties
                   (if (string? val)
                    ;; Ignore blank values outside template-related blocks to preserve existing import behavior
                     (when (or preserve-empty-properties?
                               (not (string/blank? val)))
                       [prop
                       ;; handle float strings b/c graph-parser doesn't; only when the
                       ;; number keeps the text (`0000.00000` or `2401.10000` stay text)
                        (let [n (parse-double val)]
                          (if (and n (= (str n) (string/trim val))) n val))])
                     [prop val])
                   [prop val])))
         (into {}))))

(defn- handle-page-and-block-properties
  "Returns a map of :block with updated block and :properties-tx with any properties tx.
   Handles modifying block properties, updating classes from property-classes
  and removing any deprecated property related attributes. Before updating most
  block properties, their property schemas are inferred as that can affect how
  a property is updated. Only infers property schemas on user properties as
  built-in ones must not change"
  [{:block/keys [properties] :as block} db page-names-to-uuids refs
   {{:keys [property-classes property-parent-classes]} :user-options
    :keys [import-state macros]
    :as options}]
  (-> (if (seq properties)
        (let [preserve-empty-properties? (contains? (or (:preserve-empty-property-block-uuids options) #{})
                                                    (:block/uuid block))
              classes-from-properties (->> (select-keys properties property-classes)
                                           (mapcat (fn [[_k v]] (if (coll? v) v [v])))
                                           distinct)
              properties' (pre-update-properties properties
                                                 (into property-classes property-parent-classes)
                                                 {:preserve-empty-properties? preserve-empty-properties?})
              properties-to-infer (apply dissoc properties' file-built-in-property-names)
              property-changes
              (->> properties-to-infer
                   (keep (fn [[prop val]]
                           (when-let [property-change
                                      (infer-property-schema-and-get-property-change db val prop (get (:block/properties-text-values block) prop) refs import-state macros)]
                             [prop property-change])))
                   (into {}))
              ;; _ (when (seq property-changes) (prn :prop-changes property-changes))
              options' (assoc options :property-changes property-changes)
              {:keys [block-properties pvalues-tx]}
              (build-properties-and-values properties' db page-names-to-uuids
                                           (select-keys block [:block/properties-text-values :block/name :block/title :block/uuid ::original-name])
                                           options')]
          {:block
           (cond-> block
             true
             (merge block-properties)
             (seq classes-from-properties)
             ;; Add a map of {:block.temp/new-class TAG} to be processed later
             (update :block/tags
                     (fn [tags]
                       (let [tags' (if (sequential? tags) tags (set tags))]
                         (into tags' (map #(hash-map :block.temp/new-class %) classes-from-properties))))))
           :properties-tx pvalues-tx})
        {:block block :properties-tx []})
      (update :block dissoc :block/properties :block/properties-text-values :block/properties-order :block/invalid-properties)))

(defn- handle-page-properties
  "Adds page properties including special handling for :logseq.property.class/extends or :block/parent"
  [{:block/keys [properties] :as block*} db {:keys [page-names-to-uuids classes-tx]} refs
   {:keys [user-options log-fn import-state] :as options}]
  (let [{:keys [block properties-tx]} (handle-page-and-block-properties block* db page-names-to-uuids refs options)
        block'
        (if-let [parent-classes-from-properties (->> (select-keys properties (:property-parent-classes user-options))
                                                     (mapcat (fn [[_k v]] (if (coll? v) v [v])))
                                                     distinct
                                                     seq)]
          (let [_ (swap! (:classes-from-property-parents import-state) conj (:block/title block*))
                class-m (find-or-create-class db ((some-fn ::original-title :block/title) block) (:all-idents import-state) block)
                class-m' (-> block
                             (merge class-m)
                             (dissoc :block/namespace)
                             (assoc :logseq.property.class/extends
                                    (let [new-class (first parent-classes-from-properties)
                                          class-m (find-or-create-class db new-class (:all-idents import-state))
                                          class-m' (merge class-m
                                                          {:block/uuid (find-or-gen-class-uuid db page-names-to-uuids (common-util/page-name-sanity-lc new-class) (:db/ident class-m))})]
                                      (when (> (count parent-classes-from-properties) 1)
                                        (log-fn :skipped-parent-classes "Only one parent class is allowed so skipped ones after the first one" :classes parent-classes-from-properties))
                                      (when (:new-class? (meta class-m)) (swap! classes-tx conj class-m'))
                                      [:block/uuid (:block/uuid class-m')])))]
            class-m')
          (replace-namespace-with-parent block page-names-to-uuids :block/parent))]
    {:block block' :properties-tx properties-tx}))

(defn- pretty-print-dissoc
  "Remove list of keys from a given map string while preserving whitespace"
  [s dissoc-keys]
  (-> (reduce rewrite/dissoc
              (rewrite/parse-string s)
              dissoc-keys)
      str))

(defn- migrate-advanced-query-string [query-str]
  (try
    (pretty-print-dissoc query-str [:title :group-by-page? :collapsed?])
    (catch :default _
      ;; Preserve the fallback for queries the rewrite parser cannot read.
      (try
        (if-let [query-map (not-empty (common-util/safe-read-map-string query-str))]
          (pr-str (dissoc query-map :title :group-by-page? :collapsed?))
          query-str)
        (catch :default error
          (throw (ex-info (or (ex-message error) "Could not parse advanced query")
                          {:reason-code :malformed-query}
                          error)))))))

(declare extract-block-list ast->text)
(defn- extract-block-list-item
  [{:keys [content items number checkbox]}]
  (let [content* (mapcat #(ast->text % {}) content)
        number* (if number
                  (str number ". ")
                  "* ")
        checkbox* (if (some? checkbox)
                    (if (boolean checkbox)
                      "[X]" "[ ]")
                    "")
        items* (extract-block-list items :in-list? true)]
    (concat [number* checkbox* " "]
            content*
            ["\n"]
            items*
            (when (seq items*) ["\n"]))))

(defn- extract-block-list
  [l & {:keys [in-list?]}]
  (vec (concat (when-not in-list? ["\n"])
               (mapcat extract-block-list-item l)
               (when (and (pos? (count l))
                          (not in-list?))
                 ["\n\n"]))))

(defn- ast->text
  "Given an ast block, convert it to text for use as a block title. This is a
  slimmer version of handler.export.text/export-blocks-as-markdown"
  [ast-block {:keys [log-fn]
              :or {log-fn prn}}]
  (let [extract
        (fn extract [node]
          (let [extract-emphasis
                (fn extract-emphasis [node]
                  (let [[[type'] coll'] node]
                    (case type'
                      "Bold"
                      (vec (concat ["**"] (mapcat extract coll') ["**"]))
                      "Italic"
                      (vec (concat ["*"] (mapcat extract coll') ["*"]))
                      "Strike_through"
                      (vec (concat ["~~"] (mapcat extract coll') ["~~"]))
                      "Highlight"
                      (vec (concat ["^^"] (mapcat extract coll') ["^^"]))
                      (throw (ex-info (str "Failed to wrap Emphasis AST block of type " (pr-str type')) {})))))]
            (cond
              (and (vector? node) (#{"Inline_Html" "Plain" "Inline_Hiccup"} (first node)))
              [(second node)]
              (and (vector? node) (#{"Break_Line" "Hard_Break_Line"} (first node)))
              ["\n"]
              (and (vector? node) (= (first node) "Link"))
              [(:full_text (second node))]
              (and (vector? node) (#{"Paragraph" "Quote"} (first node)))
              (mapcat extract (second node))
              (and (vector? node) (= (first node) "Tag"))
              (into ["#"] (mapcat extract (second node)))
              (and (vector? node) (= (first node) "Emphasis"))
              (extract-emphasis (second node))
              (and (vector? node) (= ["Custom" "query"] (take 2 node)))
              [(get node 4)]
              (and (vector? node) (= (first node) "Code"))
              ["`" (second node) "`"]
              (and (vector? node) (= (first node) "Email"))
              (let [{:keys [local_part domain]} (second node)]
                [(str "<" local_part "@" domain ">")])
              (and (vector? node) (= "Macro" (first node)) (= "query" (:name (second node))))
              (:arguments (second node))
              (and (vector? node) (= (first node) "Example"))
              (second node)
              (and (vector? node) (= (first node) "Latex_Fragment"))
              (let [[type' content] (second node)
                    wrapper (case type' "Inline" "$" "Displayed" "$$")]
                [wrapper content wrapper])
              (and (vector? node) (= (first node) "Src"))
              [(str "\n```" (when-let [lang (:language (second node))] lang))
               (apply str "\n" (:lines (second node)))
               "```"]
              (and (vector? node) (= (first node) "Displayed_Math"))
              ["$$" (second node) "$$"]
              (and (vector? node) (= (first node) "List"))
              (extract-block-list (second node))
              (and (vector? node) (= (first node) "Table"))
              (let [{:keys [header groups]} (second node)
                    rows (mapcat identity groups)
                    ->cells (fn [cells] (mapv #(string/trim (apply str (mapcat extract %))) cells))
                    ->row (fn [cells] (str "| " (string/join " | " cells) " |"))
                    header-cells (if (seq header)
                                   (->cells header)
                                   (vec (repeat (count (first rows)) "")))]
                (concat ["\n" (->row header-cells)
                         "\n" (->row (repeat (count header-cells) "---"))]
                        (mapcat (fn [row] ["\n" (->row (->cells row))]) rows)))
              :else
              (do
                (log-fn :ast->text "Ignored ast node" :node node)
                []))))]
    (->> (extract ast-block)
        ;;  ((fn [x] (prn :X x) x))
         (apply str)
         string/trim)))

;; {:url ["Complex" {:protocol "zotero", :link "select/library/items/6VCW9QFJ"}], :label [["Plain" "Dechow and Struppa - 2015 - Intertwingled.pdf"]], :full_text "[Dechow and Struppa - 2015 - Intertwingled.pdf](zotero://select/library/items/6VCW9QFJ)", :metadata ""}
(defn- get-zotero-local-pdf-path
  [config m]
  (when (= "zotero" (:protocol (second (:url m))))
    (let [link (:link (second (:url m)))
          label (second (first (:label m)))
          id (last (string/split link #"/"))]
      (when (and link id label)
        (when-let [zotero-data-dir (get-in config [:zotero/settings-v2 "default" :zotero-data-directory])]
          {:link (str "zotero://" link)
           :path (path/path-join zotero-data-dir "storage" id label)
           :base label})))))

(defn- remote-http-url?
  [s]
  (boolean (and (string? s) (re-find #"^https?://" s))))

(defn- link-map->url
  "Reconstruct a file, HTTP, or HTTPS URL from an mldoc Complex link map."
  [m]
  (when (and (map? m) (contains? #{"file" "http" "https"} (:protocol m))
             (string? (:link m)))
    (str (:protocol m) "://" (:link m))))

(defn- external-pdf-url?
  [s]
  (and (string? s)
       (or (string/starts-with? s "file://")
           (remote-http-url? s))))

(defn- windows-drive-path?
  [s]
  (boolean (and (string? s) (re-find #"^[a-zA-Z]:[/\\]" s))))

(defn- pdf-target-path
  [target]
  (if (remote-http-url? target)
    (try
      (.-pathname (js/URL. target))
      (catch :default _ nil))
    target))

(defn- pdf-file?
  [target]
  (let [path (pdf-target-path target)]
    (and (string? path)
         (string? (path/filename path))
         (= "pdf" (path/file-ext path)))))

(defn- decode-file-url-pathname
  [pathname]
  ;; Decode one UTF-8 character at a time to preserve literal percent escapes in legacy paths.
  (string/replace pathname
                  #"(?i)%[0-7][\da-f]|%[cd][\da-f]%[89ab][\da-f]|%e[\da-f](?:%[89ab][\da-f]){2}|%f[0-4](?:%[89ab][\da-f]){3}"
                  (fn [encoded]
                    (try
                      (js/decodeURIComponent encoded)
                      (catch :default _ encoded)))))

(defn- resolve-file-url
  [file-url]
  (try
    (let [url (js/URL. file-url)
          host (.-host url)
          pathname (-> (.-pathname url)
                       decode-file-url-pathname
                       (string/replace-first #"^//(?=/)" ""))
          path (cond
                 (seq host) (str "//" host pathname)
                 (re-find #"^/[a-zA-Z]:" pathname) (subs pathname 1)
                 :else pathname)
          ;; Use the checked path to generate a URL the desktop file handler can open.
          encoded-path (-> (js/encodeURI pathname)
                           (string/replace "?" "%3F")
                           (string/replace "#" "%23"))]
      {:path path
       :link (str "file://" host encoded-path (.-search url) (.-hash url))})
    (catch :default _ nil)))

(defn- walk-ast-blocks
  "Walks each ast block in order to its full depth. Saves multiple ast types for
  use in build-block-tx. This walk is only done once for perf reasons"
  [config ast-blocks]
  (let [results (atom {:simple-queries []
                       :cards []
                       :asset-links []
                       :embeds []
                       :zotero-imported-files {}
                       :zotero-linked-files []})]
    (walk/prewalk
     (fn [x]
       (cond
         (and (vector? x)
              (= "Link" (first x))
              (let [path-or-map (second (:url (second x)))]
                (cond
                  (string? path-or-map)
                  (or (common-config/local-relative-asset? path-or-map)
                      (string/ends-with? path-or-map ".pdf"))
                  (and (map? path-or-map) (= "zotero" (:protocol path-or-map)) (string? (:link path-or-map)))
                  (:link (get-zotero-local-pdf-path config (second x)))
                  :else
                  (pdf-file? (link-map->url path-or-map)))))
         (swap! results update :asset-links conj x)
         (and (vector? x)
              (= "Macro" (first x))
              (= "embed" (:name (second x))))
         (swap! results update :embeds conj x)
         (and (vector? x)
              (= "Macro" (first x))
              (= "zotero-imported-file" (:name (second x))))
         (let [[item-key filename] (:arguments (second x))]
           (when (and item-key filename)
             (swap! results update :zotero-imported-files assoc item-key (common-util/safe-read-string filename))))
         (and (vector? x)
              (= "Macro" (first x))
              (= "zotero-linked-file" (:name (second x))))
         (let [[relative-path] (:arguments (second x))
               parsed-path (common-util/safe-read-string relative-path)]
           (when (string? parsed-path)
             (swap! results update :zotero-linked-files conj parsed-path)))
         (and (vector? x)
              (= "Macro" (first x))
              (= "cards" (:name (second x))))
         (swap! results update :cards conj x)
         (and (vector? x)
              (= "Macro" (first x))
              (= "query" (:name (second x))))
         (swap! results update :simple-queries conj x))
       x)
     ast-blocks)
    @results))

(defn- maybe-asset-link-text?
  "Cheap filter before parsing property values for asset links."
  [s]
  (and (string? s)
       (or (string/includes? s "assets/")
           (string/includes? s "assets\\")
           (string/includes? (string/lower-case s) ".pdf")
           (string/includes? s "zotero"))))

(defn- asset-links-from-text
  [user-config text format]
  (when (maybe-asset-link-text? text)
    (:asset-links (walk-ast-blocks user-config
                                   (gp-mldoc/inline->edn text (gp-mldoc/default-config (or format :markdown)))))))

(defn- property-value-asset-title?
  [pvalue]
  (and (map? pvalue)
       (:logseq.property/created-from-property pvalue)
       (maybe-asset-link-text? (:block/title pvalue))))

(defn- handle-queries
  "If a block contains a simple or advanced queries, converts block to a #Query node. If a block
   contains a cards query converts to a #Cards node"
  [{:block/keys [title] :as block} db page-names-to-uuids walked-ast-blocks options]
  (if-let [query (some-> (first (:simple-queries walked-ast-blocks))
                         (ast->text (select-keys options [:log-fn]))
                         string/trim)]
    (let [props {:logseq.property/query query}
          {:keys [block-properties pvalues-tx]}
          (build-properties-and-values props db page-names-to-uuids
                                       (select-keys block [:block/properties-text-values :block/name :block/title :block/uuid])
                                       options)
          block'
          (-> (update block :block/tags (fnil conj []) :logseq.class/Query)
              (merge block-properties
                     {:block/title (string/trim (string/replace-first title #"\{\{query(.*)\}\}" ""))}))]
      {:block block'
       :pvalues-tx pvalues-tx})
    (if-let [advanced-query (some-> (first (filter #(= ["Custom" "query"] (take 2 %)) (:block.temp/ast-blocks block)))
                                    (ast->text (select-keys options [:log-fn]))
                                    string/trim)]
      (let [props {:logseq.property/query (migrate-advanced-query-string advanced-query)}
            {:keys [block-properties pvalues-tx]}
            (build-properties-and-values props db page-names-to-uuids
                                         (select-keys block [:block/properties-text-values :block/name :block/title :block/uuid])
                                         options)
            pvalues-tx'
            (concat pvalues-tx [{:block/uuid (second (:logseq.property/query block-properties))
                                 :logseq.property.code/lang "clojure"
                                 :logseq.property.node/display-type :code}])
            block'
            (let [query-map (common-util/safe-read-map-string advanced-query)]
              (cond-> (update block :block/tags (fnil conj []) :logseq.class/Query)
                true
                (merge block-properties)
                true
                (assoc :block/title
                       (or (when-let [title' (:title query-map)]
                             (if (string? title') title' (pr-str title')))
                           ;; Put all non-query content in title for now
                           (string/trim (string/replace-first title #"(?s)#\+BEGIN_QUERY(.*)#\+END_QUERY" ""))))
                (:collapsed? query-map)
                (assoc :block/collapsed? true)))]
        {:block block'
         :pvalues-tx pvalues-tx'})
      (if-let [cards-macro (first (:cards walked-ast-blocks))]
        (if-let [query (some-> cards-macro second :arguments first string/trim not-empty)]
          (let [props {:logseq.property/query query}
                {:keys [block-properties pvalues-tx]}
                (build-properties-and-values props db page-names-to-uuids
                                             (select-keys block [:block/properties-text-values :block/name :block/title :block/uuid])
                                             options)
                block'
                (-> (update block :block/tags (fnil conj []) :logseq.class/Cards)
                    (merge block-properties
                           {:block/title (string/trim (string/replace-first title #"\{\{cards(.*)\}\}" ""))}))]
            {:block block'
             :pvalues-tx pvalues-tx})
          {:block block})
        {:block block}))))

(defn- handle-block-properties
  "Does everything page properties does and updates a couple of block specific attributes"
  [block* db page-names-to-uuids refs walked-ast-blocks
   {{:keys [property-classes]} :user-options :as options}]
  (let [{:keys [block properties-tx]} (handle-page-and-block-properties block* db page-names-to-uuids refs options)
        {block' :block :keys [pvalues-tx]} (handle-queries block db page-names-to-uuids walked-ast-blocks options)]
    {:block
     (cond-> block'
       (and (seq property-classes) (seq (:block/refs block*)))
       ;; remove unused, nonexistent property page
       (update :block/refs (fn [refs] (remove #(property-classes (keyword (:block/name %))) refs))))
     :properties-tx (concat properties-tx (when pvalues-tx pvalues-tx))}))

(defn- convert-block-refs-to-page-refs
  "Converts ((uuid)) block-ref syntax to [[uuid]] page-ref syntax in a title string.
  DB graphs use [[uuid]] for all node references."
  [title]
  (string/replace title block-ref/block-ref-re
                  (fn [[_ id]] (page-ref/->page-ref id))))

(defn- update-block-refs
  "Updates the attributes of a block ref as this is where a new page is defined. Also
   updates block content effected by refs"
  [block page-names-to-uuids]
  (if (seq (:block/refs block))
    (cond-> block
      true
      (update
       :block/refs
       (fn [refs]
         (mapv (fn [ref]
                 ;; Only keep :block/uuid as we don't want to re-transact page refs
                 (if (map? ref)
                   ;; a new page's uuid can change across blocks so rely on consistent one from pages-tx
                   (if-let [existing-uuid (some->> (:block/name ref) (get @page-names-to-uuids))]
                     [:block/uuid existing-uuid]
                     [:block/uuid (:block/uuid ref)])
                   ref))
               refs)))
      (:block/title block)
      (assoc :block/title
             (let [refs (->> (:block/refs block)
                             (remove #(or (and (vector? %) (= :block/uuid (first %)))
                                          ;; ignore deadline related refs that don't affect content
                                          (and (keyword? %) (db-malli-schema/internal-ident? %))))
                             (map #(add-uuid-to-page-map % page-names-to-uuids)))]
               (-> (db-content/title-ref->id-ref (:block/title block) refs {:replace-tag? false})
                   convert-block-refs-to-page-refs))))
    block))

(defn- fix-pre-block-references
  "Point pre-block children to parents since pre blocks don't exist in db graphs"
  [{:block/keys [parent] :as block} pre-blocks page-names-to-uuids]
  (cond-> block
    (and (vector? parent) (contains? pre-blocks (second parent)))
    (assoc :block/parent [:block/uuid (get-page-uuid page-names-to-uuids (second (:block/page block)) {:block block :block/page (:block/page block)})])))

(defn- fix-block-name-lookup-ref
  "Some graph-parser attributes return :block/name as a lookup ref. This fixes
  those to use uuids since block/name is not unique for db graphs"
  [block page-names-to-uuids]
  (cond-> block
    (= :block/name (first (:block/page block)))
    (assoc :block/page [:block/uuid (get-page-uuid page-names-to-uuids (second (:block/page block)) {:block block :block/page (:block/page block)})])
    (:block/name (:block/parent block))
    (assoc :block/parent {:block/uuid (get-page-uuid page-names-to-uuids (:block/name (:block/parent block)) {:block block :block/parent (:block/parent block)})})))

(defn asset-path->name
  "Given an asset's relative or full path, create a unique name for identifying an asset.
   Must handle to paths as ../assets/*, assets/* and with subdirectories"
  [path]
  (when (string? path)
    (or (re-find #"assets/.*$" path)
        ;; pdf outside logseq graphs
        (when (pdf-file? path)
          path))))

(defn- update-asset-links-in-block-title [block-title link-text->uuid]
  (reduce-kv (fn [title link-text asset-uuid]
               ;; Autolinks expose a bare URL as full_text, which can match part of another link.
               (if (or (string/starts-with? link-text "[")
                       (string/starts-with? link-text "!["))
                 (string/replace title link-text (page-ref/->page-ref asset-uuid))
                 title))
             block-title
             link-text->uuid))

(defn find-annotation-children-blocks
  "Given a list of blocks and a set of parent uuids, return all blocks that are
   descendants via :block/parent of given parent uuids"
  [blocks parent-uuids]
  (let [get-descendant-uuids
        (fn get-descendant-uuids [acc-uuids seen]
          (let [new-blocks (filter #(contains? acc-uuids (second (:block/parent %))) blocks)
                new-uuids  (set (map :block/uuid new-blocks))
                unseen     (set/difference new-uuids seen)]
            (if (empty? unseen)
              seen
              (recur unseen (set/union seen unseen)))))
        parent-and-descendant-uuids (get-descendant-uuids parent-uuids parent-uuids)
        only-descendants (set/difference parent-and-descendant-uuids parent-uuids)]
    (filter #(contains? only-descendants (:block/uuid %)) blocks)))

(defn- build-annotation-block
  [m color-text-idents parent-asset image-asset-name-to-uuids md-blocks {:keys [log-fn] :or {log-fn prn}}]
  (let [user-attributes
        {:logseq.property.pdf/hl-color (get color-text-idents (get-in m [:properties :color]))
         :logseq.property.pdf/hl-page (:page m)
         :block/title (get-in m [:content :text])}
        _ (when (some (comp nil? val) user-attributes)
            (log-fn :missing-annotation-attributes "Annotation is missing some attributes so set reasonable defaults for them"
                    {:annotation user-attributes :asset (:block/title parent-asset)}))
        asset-image-uuid (some (fn [[asset-name image-uuid]]
                                 (when (string/includes? asset-name
                                                         (str (:id m)
                                                              (when (get-in m [:content :image])
                                                                (str "_" (get-in m [:content :image])))))
                                   image-uuid))
                               image-asset-name-to-uuids)
        md-block (get md-blocks (:id m))
        annotation (merge
                     ;; Reasonable defaults for user attributes
                    {:logseq.property.pdf/hl-color :logseq.property/color.yellow
                     :logseq.property.pdf/hl-page 1
                     :block/title ""}
                    (common-util/remove-nils-non-nested user-attributes)
                    {:block/uuid (:id m)
                     :block/order (db-order/gen-key)
                     :logseq.property/ls-type :annotation
                     :logseq.property.pdf/hl-value m
                     :logseq.property/asset [:block/uuid (:block/uuid parent-asset)]
                     :block/tags [:logseq.class/Pdf-annotation]
                     :block/parent [:block/uuid (:block/uuid parent-asset)]
                     :block/page :logseq.class/Asset}
                    (when asset-image-uuid
                      {:logseq.property.pdf/hl-image [:block/uuid asset-image-uuid]
                       :logseq.property.pdf/hl-type :area})
                    (when-some [title (:block/title md-block)]
                      {:block/title title}))]
    (sqlite-util/block-with-timestamps annotation)))

(defn- build-pdf-annotations-tx*
  "Creates annotations for a pdf asset given the asset's edn map and parsed markdown file"
  [asset-edn-map parsed-md parent-asset image-asset-name-to-uuids opts]
  (let [color-text-idents
        (->> (get-in db-property/built-in-properties [:logseq.property.pdf/hl-color :closed-values])
             (map (juxt :value :db-ident))
             (into {}))
        md-blocks
        (->> parsed-md
             :blocks
             ;; Currently we can only import text of any md annotation blocks. No tags or properties
             (map #(vector (:block/uuid %)
                           (select-keys % [:block/title :block/order :block/parent :block/uuid])))
             (into {}))
        annotation-blocks
        (mapv #(build-annotation-block % color-text-idents parent-asset image-asset-name-to-uuids md-blocks opts)
              (get-in asset-edn-map [:edn-content :highlights]))
        md-children-blocks*
        (find-annotation-children-blocks (vals md-blocks) (set (map :id (get-in asset-edn-map [:edn-content :highlights]))))
        md-children-blocks (keep #(sqlite-util/block-with-timestamps (merge % {:block/page :logseq.class/Asset}))
                                 md-children-blocks*)]
    (into annotation-blocks md-children-blocks)))

(defn- build-new-asset [asset-data]
  (merge (sqlite-util/block-with-timestamps
          {:block/order (db-order/gen-key)
           :block/page :logseq.class/Asset
           :block/parent :logseq.class/Asset})
         {:block/tags [:logseq.class/Asset]
          :logseq.property.asset/type (:type asset-data)
          :logseq.property.asset/checksum (:checksum asset-data)
          :logseq.property.asset/size (:size asset-data)}
         (when-let [external-url (:external-url asset-data)]
           (cond-> {:logseq.property.asset/external-url external-url}
             (:external-file-name asset-data)
             (assoc :logseq.property.asset/external-file-name (:external-file-name asset-data))))))

(defn- get-asset-block-id
  [assets path]
  (get-in @assets [path :asset-id]))

(defn- build-annotation-images
  "Builds tx for annotation images and provides a map for mapping image asset names
   to their new uuids"
  [parent-asset-paths assets {:keys [notify-user]}]
  (let [image-dirs (set (map #(string/replace-first % #"(?i)\.pdf$" "") parent-asset-paths))
        image-paths (filter #(contains? image-dirs (node-path/dirname %)) (keys @assets))
        txs (keep #(let [asset-id (get-asset-block-id assets %)]
                     (if-not asset-id
                       (notify-user {:msg (str "Skipped creating asset " (pr-str %) " because it has no asset id")
                                     :level :error})
                       (let [new-asset (merge (build-new-asset (get @assets %))
                                              {:block/title "pdf area highlight"
                                               :block/uuid asset-id})]
                         (swap! assets assoc-in [% :asset-created?] true)
                         new-asset)))
                  image-paths)]
    {:txs txs
     :image-asset-name-to-uuids
     (->> (map (fn [image-path tx]
                 [(node-path/basename image-path) (:block/uuid tx)]) image-paths txs)
          (into {}))}))

;; Reference same default class in cljs + nbb without needing .cljc
(def sanitizeFilename' (if (find-ns 'nbb.core) (aget sanitizeFilename "default") sanitizeFilename))

(defn safe-sanitize-file-name
  "Sanitizes filenames for pdf assets"
  [s]
  (sanitizeFilename' (str s)))

(defn- pdf-annotation-edn-path
  [parent-asset-path]
  (path/path-join
   common-config/local-assets-dir
   (safe-sanitize-file-name
    (node-path/basename (string/replace-first parent-asset-path #"(?i)\.pdf$" ".edn")))))

(defn- pdf-annotation-md-name
  [parent-asset-path]
  (str "hls__" (safe-sanitize-file-name
                (node-path/basename (string/replace-first parent-asset-path #"(?i)\.pdf$" ".md")))))

(defn- build-pdf-annotations-tx
  "Builds tx for pdf annotations when a pdf has an annotations EDN file under assets/"
  [parent-asset-paths assets parent-asset pdf-annotation-pages opts]
  (let [parent-asset-paths (if (sequential? parent-asset-paths)
                             (distinct parent-asset-paths)
                             [parent-asset-paths])
        asset-edn-entry (some (fn [parent-asset-path]
                                (let [asset-edn-path (pdf-annotation-edn-path parent-asset-path)]
                                  (when-let [asset-edn-map (get @assets asset-edn-path)]
                                    {:asset-edn-map asset-edn-map
                                     :asset-md-name (pdf-annotation-md-name parent-asset-path)})))
                              parent-asset-paths)]
    (when-let [asset-edn-map (:asset-edn-map asset-edn-entry)]
      (let [{:keys [txs image-asset-name-to-uuids]} (build-annotation-images parent-asset-paths assets opts)]
        (concat txs
                (build-pdf-annotations-tx* asset-edn-map (get @pdf-annotation-pages (:asset-md-name asset-edn-entry)) parent-asset image-asset-name-to-uuids opts))))))

(defn- resolve-asset-data
  [asset-link user-config linked-files linked-base-dir zotero-imported-files]
  (let [link-map (second asset-link)
        path* (-> link-map :url second)
        link-url (or (link-map->url path*)
                     (when (and (string? path*)
                                (or (external-pdf-url? path*)
                                    (windows-drive-path? path*)))
                       path*))
        remote-url? (remote-http-url? link-url)
        file-url (when (and (string? link-url) (string/starts-with? link-url "file://"))
                   link-url)
        zotero-path-data (when (map? path*)
                           (get-zotero-local-pdf-path user-config link-map))
        zotero-asset? (some? zotero-path-data)
        linked-relative (when (and linked-files zotero-asset? (seq @linked-files))
                          (let [value (first @linked-files)]
                            (swap! linked-files rest)
                            (string/replace-first value "attachments:" "")))
        linked-base (when (string? linked-relative)
                      (node-path/basename linked-relative))
        linked-path (when (and (string? linked-relative)
                               (string? linked-base-dir)
                               (not (string/blank? linked-base-dir)))
                      ;; Zotero stores a linked file outside its base directory as an absolute path
                      (if (or (node-path/isAbsolute linked-relative)
                              (windows-drive-path? linked-relative))
                        linked-relative
                        (node-path/join linked-base-dir linked-relative)))
        {:keys [path link base]} (cond
                                   linked-path {:path linked-path
                                                :link (:link zotero-path-data)
                                                :base linked-base}
                                   zotero-asset? zotero-path-data
                                   remote-url? {:path link-url
                                                :link link-url
                                                :base (path/filename (pdf-target-path link-url))}
                                   file-url (resolve-file-url file-url)
                                   (windows-drive-path? path*) {:path path*
                                                                :link (str "file://" path*)
                                                                :base (path/filename path*)}
                                   :else {:path path*})
        asset-name (cond
                     linked-path base
                     zotero-asset? (or (get zotero-imported-files (last (string/split link #"/"))) base)
                     :else (some-> path pdf-target-path asset-path->name))
        path (cond
               linked-path path
               (and zotero-asset? asset-name) (string/replace path #"[^/]+$" asset-name)
               :else path)
        asset-link-or-name (or link asset-name)
        asset-path (when zotero-asset?
                     (if linked-path
                       (str "zotero-link://" linked-relative)
                       (str "zotero-path://" (string/join ns-util/namespace-char [(last (string/split link #"/")) asset-name]))))]
    {:asset-link-or-name asset-link-or-name
     :asset-name asset-name
     :asset-path asset-path
     :path path
     :zotero-asset? zotero-asset?}))

(defn- put-linked-pdf-asset!
  [assets asset-link-or-name path asset-path stat]
  (swap! assets assoc asset-link-or-name
         {:asset-id (d/squuid)
          :type "pdf"
          ;; avoid using the real checksum since it could be the same with in-graph asset
          :checksum "0000000000000000000000000000000000000000000000000000000000000000"
          ;; Electron IPC returns a CLJS map, while Node import scripts return fs.Stats.
          :size (or (:size stat) (some-> stat .-size) 0)
          :external-url (or asset-link-or-name path)
          :external-file-name asset-path}))

(defn- <ensure-asset-data!
  [assets asset-link-or-name path asset-path <get-linked-file-stat]
  (when (and asset-link-or-name
             (not (get @assets asset-link-or-name))
             (pdf-file? path))
    (if (or (remote-http-url? asset-link-or-name) (remote-http-url? path))
      (put-linked-pdf-asset! assets asset-link-or-name path asset-path nil)
      ;; Relative links must have been found and copied with the source graph's assets.
      (p/let [stat (when (and (fn? <get-linked-file-stat)
                             (or (node-path/isAbsolute path) (windows-drive-path? path)))
                     (-> (p/do! (<get-linked-file-stat path))
                         (p/catch (constantly nil))))]
        ;; Zotero links resolve through Zotero's storage settings on each device.
        (when (or stat asset-path)
          (put-linked-pdf-asset! assets asset-link-or-name path asset-path stat))))))

(defn- build-asset-tx
  [asset-data asset-name asset-link-or-name asset-link pdf-annotation-pages opts assets zotero-asset?]
  (let [new-asset (merge (build-new-asset asset-data)
                         {:block/title (db-asset/asset-name->title (node-path/basename asset-name))
                          :block/uuid (get-asset-block-id assets asset-link-or-name)}
                         (when-let [metadata (not-empty (common-util/safe-read-map-string (:metadata (second asset-link))))]
                           {:logseq.property.asset/resize-metadata metadata}))
        external-file-asset? (and (string? asset-name)
                                  (or (not= asset-name asset-link-or-name)
                                      (external-pdf-url? asset-link-or-name)
                                      (windows-drive-path? asset-name)))
        pdf-annotations-paths (if-let [annotation-file (:pdf-annotation-file opts)]
                                [(path/path-join common-config/local-assets-dir
                                                 (-> (subs (node-path/basename annotation-file) 5)
                                                     (string/replace #"(?i)\.md$" ".pdf")))]
                                (if (and (or zotero-asset? external-file-asset?) (string? asset-name))
                                  [(path/path-join common-config/local-assets-dir (node-path/basename asset-name))
                                   (path/path-join common-config/local-assets-dir asset-name)]
                                  [(or asset-name asset-link-or-name)]))
        pdf-annotations-tx (when (some pdf-file? pdf-annotations-paths)
                             (build-pdf-annotations-tx pdf-annotations-paths assets new-asset pdf-annotation-pages opts))
        asset-tx (concat [new-asset] pdf-annotations-tx)]
    ;; (prn :asset-added! (node-path/basename asset-name))
    ;; (cljs.pprint/pprint asset-link)
    ;; (prn :debug :asset-tx asset-tx)
    (swap! assets assoc-in [asset-link-or-name :asset-created?] true)
    {:asset-uuid (:block/uuid new-asset)
     :link-text (:full_text (second asset-link))
     :asset-tx asset-tx}))

(defn- <handle-assets-in-block
  "If a block contains assets, creates them as #Asset nodes in the Asset page and references them in the block."
  [block {:keys [asset-links zotero-imported-files zotero-linked-files]} {:keys [assets ignored-assets pdf-annotation-pages]} {:keys [notify-user <get-file-stat <get-linked-file-stat user-config] :as opts}]
  (let [linked-files (when (seq zotero-linked-files) (atom zotero-linked-files))
        linked-base-dir (when linked-files
                          (get-in user-config [:zotero/settings-v2 "default" :zotero-linked-attachment-base-directory]))]
    (if (seq asset-links)
      (p/let [asset-maps* (p/all (map
                                  (fn [asset-link]
                                    (p/let [{:keys [asset-link-or-name asset-name asset-path path zotero-asset?]}
                                            (resolve-asset-data asset-link user-config linked-files linked-base-dir zotero-imported-files)
                                            _ (<ensure-asset-data! assets asset-link-or-name path asset-path
                                                                   (or <get-linked-file-stat <get-file-stat))
                                            asset-data (when asset-link-or-name (get @assets asset-link-or-name))]
                                      (if asset-data
                                        (cond
                                          (not (get-asset-block-id assets asset-link-or-name))
                                          (notify-user {:msg (str "Skipped creating asset " (pr-str asset-link-or-name) " because it has no asset id")
                                                        :level :error})

                                          ;; If asset tx is already built, no need to do it again
                                          (:asset-created? asset-data)
                                          {:link-text (:full_text (second asset-link))
                                           :asset-uuid (:asset-id asset-data)}

                                          :else
                                          (build-asset-tx asset-data asset-name asset-link-or-name asset-link pdf-annotation-pages opts assets zotero-asset?))
                                        (when-not zotero-asset? ; no need to report warning for zotero managed pdf files
                                          (swap! ignored-assets conj
                                                 {:reason "No asset data found for this asset path"
                                                  :path (-> asset-link second :url second)
                                                  :location {:block (:block/title block)}})
                                          nil))))
                                  asset-links))
              asset-maps (remove nil? asset-maps*)
              asset-blocks (mapcat :asset-tx asset-maps)
              link-text->uuid (into {} (keep (fn [{:keys [link-text asset-uuid]}]
                                               (when-not (string/blank? link-text)
                                                 [link-text asset-uuid]))) asset-maps)]
        (cond-> {:block
                 (update block :block/title update-asset-links-in-block-title link-text->uuid)}
          (seq asset-blocks)
          (assoc :asset-blocks-tx asset-blocks)))
      (p/resolved {:block block}))))

(defn- import-user-config
  [options]
  (or (:user-config options)
      (get-in options [:extract-options :user-config])
      {}))

(defn- options-file-format
  [options]
  (if (= "org" (some-> (:file options) path/file-ext)) :org :markdown))

(defn- asset-handle-opts
  [options]
  (-> (select-keys options [:log-fn :notify-user :<get-file-stat :<get-linked-file-stat])
      (assoc :user-config (import-user-config options)
             :format (options-file-format options))))

(defn- <handle-assets-in-property-value
  [pvalue import-state opts]
  (if-let [asset-links (seq (asset-links-from-text (:user-config opts)
                                                   (:block/title pvalue)
                                                   (:format opts)))]
    (<handle-assets-in-block pvalue {:asset-links (vec asset-links)} import-state opts)
    (p/resolved {:block pvalue})))

(defn- <handle-assets-in-property-values
  "Convert asset markdown links in property value entities the same way block
   bodies are converted, and create the referenced Asset entities."
  [pvalues-tx import-state opts]
  (if (some property-value-asset-title? pvalues-tx)
    (p/let [results (p/all (mapv (fn [pvalue]
                                   (if (property-value-asset-title? pvalue)
                                     (<handle-assets-in-property-value pvalue import-state opts)
                                     (p/resolved {:block pvalue})))
                                 pvalues-tx))]
      {:pvalues-tx (mapv :block results)
       :asset-blocks-tx (into [] (mapcat :asset-blocks-tx) results)})
    (p/resolved {:pvalues-tx pvalues-tx :asset-blocks-tx []})))

(defn- hls-annotation-md-file?
  [file]
  (string/starts-with? (str (path/basename file)) "hls__"))

(defn- pdf-url-from-text
  [s]
  (when (string? s)
    (let [trimmed (string/trim s)
          url (or (second (re-find #"\[[^\]]*\]\(([^)\s]+)\)" trimmed))
                  trimmed)]
      (when (and (pdf-file? url)
                 (or (external-pdf-url? url)
                     (windows-drive-path? url)))
        url))))

(defn- url->complex-link-map
  [url]
  (cond
    (string/starts-with? url "https://")
    {:protocol "https" :link (subs url 8)}
    (string/starts-with? url "http://")
    {:protocol "http" :link (subs url 7)}
    (string/starts-with? url "file://")
    {:protocol "file" :link (subs url 7)}
    (windows-drive-path? url)
    {:protocol "file" :link url}))

(defn- synthetic-pdf-asset-link
  [url]
  (when-let [link-map (url->complex-link-map url)]
    (let [label (or (path/filename url) "pdf")]
      ["Link" {:url ["Complex" link-map]
               :label [["Plain" label]]
               :full_text (str "![" label "](" url ")")
               :metadata ""}])))

(defn- hls-extracted-pdf-urls
  [extracted]
  (->> (concat (:pages extracted) (:blocks extracted))
       (mapcat #(vals (select-keys (:block/properties-text-values %) [:file :file-path])))
       (keep pdf-url-from-text)
       distinct))

(defn- <import-hls-linked-pdf-assets!
  "Create PDF assets from an annotation page's file properties."
  [file {:keys [import-state] :as options}]
  (let [extracted (get @(:pdf-annotation-pages import-state) (node-path/basename file))
        asset-links (into [] (keep synthetic-pdf-asset-link) (hls-extracted-pdf-urls extracted))]
    (when (seq asset-links)
      (p/let [result (<handle-assets-in-block
                      {:block/title ""}
                      {:asset-links asset-links}
                      import-state
                      (assoc options :pdf-annotation-file file))]
        (:asset-blocks-tx result)))))

(defn- quote-node->markdown
  "Converts a Quote AST node to markdown, preserving nested quote structure.
   Content at depth=0 (used for Quote-block titles) has no outer prefix — the
   Quote-block display-type provides the outermost blockquote styling.
   Content at depth>=1 (used for mixed blocks) gets '> ' prefix at each level."
  [quote-node opts depth]
  (let [inner-elements (second quote-node)
        parts (for [el inner-elements
                    :let [el-type (first el)]]
                (cond
                  (= "Quote" el-type)
                  ;; Nested quote: recurse one level deeper
                  (quote-node->markdown el opts (inc depth))
                  :else
                  ;; Other content (Paragraph, Src, etc.): extract as text
                  (let [text (ast->text el opts)]
                    (if (pos? depth)
                      (->> (string/split-lines text)
                           (map #(str "> " %))
                           (string/join "\n"))
                      text))))]
    (string/join "\n" (remove string/blank? parts))))

(defn- handle-quotes
  "Handles blocks containing markdown blockquotes or #+BEGIN_QUOTE:
   - Pure quote blocks (empty heading + all body elements are Quote nodes):
     convert to #Quote-block with quote content as title. Nested quotes are
     preserved using '> ' markdown prefix at each nesting level.
   - Blocks where the title contains #+BEGIN_QUOTE and has Quote body elements
     but are not pure quote blocks: retain as regular block with '> ' prefix
     added to quote content so it renders as a blockquote in the DB graph."
  [block opts]
  (let [ast-blocks (:block.temp/ast-blocks block)
        heading (first (filter #(= "Heading" (first %)) ast-blocks))
        heading-title (when heading (get-in (second heading) [:title]))
        heading-empty? (or (nil? heading) (empty? heading-title))
        body-elements (remove #(= "Heading" (first %)) ast-blocks)
        all-body-quotes? (and (seq body-elements) (every? #(= "Quote" (first %)) body-elements))
        has-quote-body? (some #(= "Quote" (first %)) body-elements)
        org-quote? (boolean (re-find #"(?i)#\+BEGIN_QUOTE" (str (:block/title block))))]
    (cond
      (and heading-empty? all-body-quotes?)
      ;; Pure quote block: convert to Quote-block with depth=0.
      ;; The Quote-block display-type provides the visual blockquote styling, so
      ;; no '> ' prefix is added to content. Nested '>>' gets '> ' prefix via
      ;; recursion into depth=1 inside quote-node->markdown.
      (let [combined-title (->> body-elements
                                (map #(quote-node->markdown % opts 0))
                                (remove string/blank?)
                                (string/join "\n"))]
        (merge block
               {:block/title combined-title
                :logseq.property.node/display-type :quote
                :block/tags [:logseq.class/Quote-block]}))

      (and has-quote-body? org-quote?)
      ;; Mixed block with #+BEGIN_QUOTE: keep as regular block but add '> ' prefix
      ;; to quote content so it renders as a blockquote in the DB graph.
      ;; ast-blocks body is accumulated in reverse file order by extract-blocks
      ;; (due to (reverse ast) + conj). Restore file order: keep the Heading
      ;; first, then reverse the rest back to original file position order.
      ;; After a Quote element, use a blank line as separator before any following
      ;; content: unlike #+BEGIN_QUOTE/#+END_QUOTE delimiters, the markdown '>'
      ;; blockquote ends at the first blank line, so a blank line is required to
      ;; prevent subsequent non-quote text from being absorbed into the blockquote.
      (let [ordered-blocks (into [(first ast-blocks)] (reverse (rest ast-blocks)))
            tagged-parts (->> ordered-blocks
                              (map (fn [el]
                                     {:quote? (= "Quote" (first el))
                                      :text   (case (first el)
                                                "Heading" (let [title (get-in (second el) [:title])]
                                                            (when (seq title)
                                                              (ast->text ["Paragraph" title] opts)))
                                                "Quote" (quote-node->markdown el opts 1)
                                                (ast->text el opts))}))
                              (remove #(string/blank? (:text %))))
            combined (first (reduce (fn [[result prev-quote?] {:keys [quote? text]}]
                                      [(if (string/blank? result)
                                         text
                                         (str result (if prev-quote? "\n\n" "\n") text))
                                       quote?])
                                    ["" false]
                                    tagged-parts))]
        (assoc block :block/title combined))

      :else
      block)))

(defn- handle-math
  "If a block's entire content is a single displayed math formula, convert to #Math node.
  Detects blocks whose title is entirely delimited by $$ markers."
  [block]
  (let [title (string/trim (:block/title block))]
    (if (and (string/starts-with? title "$$")
             (string/ends-with? title "$$")
             (> (count title) 4)
             ;; ensure there's no nested $$ pair (i.e. not two separate inline formulas)
             (not (string/includes? (subs title 2 (- (count title) 2)) "$$")))
      (let [math-content (string/trim (subs title 2 (- (count title) 2)))]
        ;; the block's other tags (a task's Task, user tags) are kept
        (-> block
            (merge {:block/title math-content
                    :logseq.property.node/display-type :math})
            (update :block/tags (fnil conj []) :logseq.class/Math-block)))
      block)))

(defn- split-title-by-code-fences
  "Parses a block title string line-by-line, splitting into non-code text parts
   and code fence segments. All code fences are extracted regardless of whether
   they have a language tag; :lang is nil when not specified.
   Returns {:text-parts [...] :code-segs [{:text ... :lang ...}]}."
  [title]
  (let [lines (string/split-lines title)]
    (loop [remaining lines
           in-code? false
           lang nil
           current []
           text-parts []
           code-segs []]
      (if (empty? remaining)
        {:text-parts (if (seq current)
                       (conj text-parts (string/join "\n" current))
                       text-parts)
         :code-segs code-segs}
        (let [line (first remaining)
              trimmed-line (string/trim line)
              fence-start? (and (not in-code?) (re-matches #"```.*" trimmed-line))
              fence-end?   (and in-code? (= trimmed-line "```"))]
          (cond
            fence-start?
            (recur (rest remaining) true (not-empty (subs trimmed-line 3)) []
                   (if (seq current)
                     (conj text-parts (string/join "\n" current))
                     text-parts)
                   code-segs)
            fence-end?
            (recur (rest remaining) false nil []
                   text-parts
                   (conj code-segs {:text (string/join "\n" current) :lang lang}))
            :else
            (recur (rest remaining) in-code? lang (conj current line)
                   text-parts code-segs)))))))

(defn- build-code-snippet-child-blocks
  "Builds child block tx maps for extracted code snippets, tagging each as a
   Code-block with its detected language."
  [parent-block code-segs]
  (mapv (fn [{:keys [text lang]}]
          (cond-> (sqlite-util/block-with-timestamps
                   {:block/uuid (d/squuid)
                    :block/title text
                    :block/parent [:block/uuid (:block/uuid parent-block)]
                    :block/page (:block/page parent-block)
                    :block/order (db-order/gen-key)
                    :block/tags [:logseq.class/Code-block]
                    :logseq.property.node/display-type :code})
            lang
            (assoc :logseq.property.code/lang lang)))
        code-segs))

(defn- embed-macro-spans
  "Locate embed macros in UTF-8 source, excluding code blocks and code spans."
  [title format]
  (let [encoded (utf8/encode title)
        config (js/JSON.stringify
                (clj->js (assoc (gp-mldoc/default-config-map format) :inline_type_with_pos true)))
        ast (common-util/json->clj (gp-mldoc/parse-json title config))]
    (into []
          (mapcat
           (fn [[[kind] {:keys [start_pos end_pos]}]]
             (when-not (contains? #{"Src" "Example"} kind)
               (let [source (utf8/substring encoded start_pos end_pos)
                     inlines (common-util/json->clj (gp-mldoc/inline-parse-json source config))]
                 (keep (fn [[node positions]]
                         (when (and (= "Macro" (first node))
                                    (= "embed" (:name (second node))))
                           {:node node
                            :start (+ start_pos (:start_pos positions))
                            :end (+ start_pos (:end_pos positions))}))
                       inlines)))))
          ast)))

(defn- title-without-embed
  "Remove embed source spans while leaving task and heading conversion to their handlers."
  [title marker spans]
  (let [encoded (utf8/encode title)
        {:keys [offset fragments]}
        (reduce (fn [{:keys [offset fragments]} {:keys [start end]}]
                  (let [fragment-end (if (and (> start offset)
                                             (= 32 (aget encoded (dec start)))
                                             (= 32 (aget encoded end)))
                                       (dec start)
                                       start)]
                    {:offset end
                     :fragments (conj fragments (utf8/substring encoded offset fragment-end))}))
                {:offset 0 :fragments []}
                spans)
        text (string/trim (apply str (conj fragments (utf8/substring encoded offset))))
        body (string/replace text #"^#+(?:\s+|$)" "")
        body-without-marker (if (and marker (string/starts-with? body marker))
                              (string/trim (subs body (count marker)))
                              body)]
    (when-not (string/blank? body-without-marker) text)))

(defn- embed-target-uuid
  [block page-names-to-uuids embed-node log-fn]
  (let [arg (str (first (:arguments (second embed-node))))]
    (cond
      (page-ref/page-ref? arg)
      (let [page-name (text/get-page-name arg)]
        (if (common-util/uuid-string? page-name)
          (uuid page-name)
          (or (try
                (get-page-uuid page-names-to-uuids
                               (common-util/page-name-sanity-lc page-name)
                               {:block block})
                (catch :default _ nil))
              (log-fn :missing-embed-page "Ignore embed of a page that is not found" :page-name page-name))))

      (block-ref/block-ref? arg)
      (uuid (block-ref/get-block-ref-id arg))

      :else
      (log-fn :invalid-embed-arguments "Ignore embed because of invalid arguments"
              :args (:arguments (second embed-node))))))

(defn- handle-embeds
  "Convert a single standalone embed to a link; keep other embeds as ordered child blocks."
  [block page-names-to-uuids {:keys [embeds]} {:keys [log-fn] :or {log-fn prn}}]
  (if (seq embeds)
    (let [spans (into []
                      (keep (fn [{:keys [node] :as span}]
                              (let [target (embed-target-uuid block page-names-to-uuids node log-fn)]
                                (when (uuid? target)
                                  (assoc span :link [:block/uuid target])))))
                      (embed-macro-spans (:block/title block) (:block/format block)))
          text (title-without-embed (:block/title block) (:block/marker block) spans)]
      (cond
        (empty? spans)
        block

        (and (nil? text) (= 1 (count spans)))
        (assoc block :block/title "" :block/link (:link (first spans)))

        :else
        (assoc block :block/title (or text "") :block.temp/embed-links (mapv :link spans))))
    block))

(defn- build-embed-child-block
  "The embed of a block that also has text, as its child block"
  [parent-block link]
  (sqlite-util/block-with-timestamps
   {:block/uuid (d/squuid)
    :block/title ""
    :block/link link
    :block/parent [:block/uuid (:block/uuid parent-block)]
    :block/page (:block/page parent-block)
    :block/order (db-order/gen-key)}))

(defn- dissoc-nil-block-refs
  [block]
  (cond-> block
    (nil? (:block/refs block)) (dissoc :block/refs)))

(defn- at-least-two?
  [s substr]
  (if (empty? substr)
    false
    (loop [start 0 cnt 0]
      (let [idx (string/index-of s substr start)]
        (cond
          (>= cnt 2) true
          (nil? idx) false
          :else (recur (+ idx (count substr)) (inc cnt)))))))

(defn- handle-code-blocks
  "Returns a vector of block and optional block children tx. If a block
  contains code fence(s) i.e. ```, converts block to a #Code node.  If user
  enables :extract-code-snippets? option, multiple code fences are extracted out
  of text and put into children blocks in the order they appear"
  [block' options]
  (let [title (:block/title block')
        has-fence? (and (string? title) (at-least-two? title "```"))
        extract? (get-in options [:user-options :extract-code-snippets?])
        [final-block code-children-tx]
        (if has-fence?
          (let [{:keys [text-parts code-segs]} (split-title-by-code-fences title)
                pure-single-code? (and (= 1 (count code-segs))
                                       (every? string/blank? text-parts))
                has-mixed-content? (and extract?
                                        (seq code-segs)
                                        (some #(not (string/blank? %)) text-parts))]
            (cond
              pure-single-code?
              (let [{:keys [text lang]} (first code-segs)]
                [(cond-> (-> block'
                             (assoc :block/title text
                                    :logseq.property.node/display-type :code)
                             ;; the block's other tags (a task's Task, user tags) are kept
                             (update :block/tags (fnil conj []) :logseq.class/Code-block))
                   lang (assoc :logseq.property.code/lang lang))
                 []])
              has-mixed-content?
              (let [remaining-title (-> (string/join "\n" text-parts)
                                        (string/replace #"\n{2,}" "\n")
                                        string/trim)
                    updated-block (assoc block' :block/title remaining-title)
                    code-children (build-code-snippet-child-blocks updated-block code-segs)]
                [updated-block code-children])
              :else
              [block' []]))
          [block' []])]
    [final-block code-children-tx]))

(defn- build-block-tx-core
  [db block* _pre-blocks {:keys [page-names-to-uuids] :as _per-file-state}
   walked-ast-blocks options]
  (let [{:keys [block properties-tx]}
        (handle-block-properties block* db page-names-to-uuids (:block/refs block*) walked-ast-blocks options)
        {block-after-built-in-props :block deadline-properties-tx :properties-tx}
        (update-block-deadline-and-scheduled db block page-names-to-uuids options)]
    {:block-after-built-in-props block-after-built-in-props
     :properties-tx (concat properties-tx deadline-properties-tx)}))

(defn- complete-block-tx-data
  [db block* block-after-assets pre-blocks per-file-state walked-ast-blocks
   {:keys [import-state journal-created-ats] :as options}
   {:keys [properties-tx]} asset-blocks-tx]
  (let [{:keys [page-names-to-uuids]} per-file-state
        journal-page-created-at (get journal-created-ats
                                     (get @page-names-to-uuids (second (:block/page block*))))
        prepared-block (cond-> block-after-assets
                         journal-page-created-at
                         (assoc :block/created-at journal-page-created-at))
        block' (-> prepared-block
                   (fix-pre-block-references pre-blocks page-names-to-uuids)
                   (fix-block-name-lookup-ref page-names-to-uuids)
                   (update-block-refs page-names-to-uuids)
                   dissoc-nil-block-refs
                   (update-block-tags db (:user-options options) per-file-state (:all-idents import-state))
                   (handle-embeds page-names-to-uuids walked-ast-blocks (select-keys options [:log-fn]))
                   (handle-quotes (select-keys options [:log-fn]))
                   (update-block-marker db options)
                   ;; after the task marker is removed: `TODO $$ ... $$` is a math block
                   (handle-math)
                   (update-block-priority options)
                   (update-block-heading)
                   (add-missing-timestamps options)
                   (dissoc :block/format :block.temp/ast-blocks))
        embed-links (:block.temp/embed-links block')
        [final-block code-children-tx] (handle-code-blocks (dissoc block' :block.temp/embed-links) options)
        embed-children (mapv #(build-embed-child-block final-block %) embed-links)]
    (when (seq embed-children)
      (swap! (:embed-child-uuids import-state) into (map :block/uuid embed-children)))
    (concat properties-tx asset-blocks-tx [final-block]
            embed-children
            code-children-tx)))

(defn- import-progress!
  [options m]
  (import-profile/set-import-progress! options m)
  nil)

(defn- log-phase-ms!
  [log-fn phase start extra]
  (when (and log-fn start)
    (import-profile/log-phase! log-fn phase start extra)))

(defn- build-block-tx-sync
  [db block* pre-blocks per-file-state walked-ast-blocks options]
  (let [core (build-block-tx-core db block* pre-blocks per-file-state walked-ast-blocks options)]
    (complete-block-tx-data db block* (:block-after-built-in-props core) pre-blocks per-file-state
                            walked-ast-blocks options core nil)))

(defn- <complete-block-tx-with-assets
  [db block* pre-blocks per-file-state walked-ast-blocks options core]
  (let [asset-opts (asset-handle-opts options)
        import-state (:import-state options)]
    (p/let [{block-after-assets :block :keys [asset-blocks-tx]}
            (if (seq (:asset-links walked-ast-blocks))
              (<handle-assets-in-block (:block-after-built-in-props core)
                                       walked-ast-blocks
                                       import-state
                                       asset-opts)
              (p/resolved {:block (:block-after-built-in-props core)}))
            {:keys [pvalues-tx] pvalue-asset-tx :asset-blocks-tx}
            (<handle-assets-in-property-values (:properties-tx core) import-state asset-opts)]
      (complete-block-tx-data db block* block-after-assets pre-blocks per-file-state
                              walked-ast-blocks options
                              (assoc core :properties-tx pvalues-tx)
                              (concat asset-blocks-tx pvalue-asset-tx)))))

(defn- <build-block-tx
  [db block* pre-blocks per-file-state walked-ast-blocks options]
  (<complete-block-tx-with-assets db block* pre-blocks per-file-state walked-ast-blocks options
                                  (build-block-tx-core db block* pre-blocks per-file-state walked-ast-blocks options)))

(defn- update-page-alias
  [m page-names-to-uuids]
  ;; A map, not a [:block/uuid ..] lookup ref: an alias can name a journal of this
  ;; import whose file is imported later, so its page does not exist yet
  (update m :block/alias (fn [aliases]
                           (map #(hash-map :block/uuid (get-page-uuid page-names-to-uuids (:block/name %) {:block %}))
                                aliases))))

(defn- build-new-page-or-class
  [m db per-file-state all-idents {:keys [user-options journal-created-ats] :as options}]
  (-> (cond-> m
        ;; Fix pages missing :block/title. Shouldn't happen
        (not (:block/title m))
        (assoc :block/title (:block/name m))
        (seq (:block/alias m))
        (update-page-alias (:page-names-to-uuids per-file-state))
        (journal-created-ats (:block/uuid m))
        (assoc :block/created-at (journal-created-ats (:block/uuid m))))
      (add-missing-timestamps options)
      (update-page-tags db user-options per-file-state all-idents)
      (dissoc ::file-page?)))

(defn- get-page-parents
  "Like ldb/get-page-parents but using all-existing-page-uuids"
  [node all-existing-page-uuids]
  (let [;; A parent is a map, a [:block/uuid id] ref, or, for a class's extends, a collection of them
        parent-uuid (fn parent-uuid [p]
                      (cond (map? p) (:block/uuid p)
                            (and (vector? p) (= :block/uuid (first p))) (second p)
                            (coll? p) (some parent-uuid p)))
        get-parent (fn get-parent [n]
                     (let [parent (or (:logseq.property.class/extends n) (:block/parent n))]
                       (when-let [parent-id (parent-uuid parent)]
                         (or (get all-existing-page-uuids parent-id)
                             (throw (ex-info (str "No parent page found for " (pr-str (:block/uuid parent)))
                                             {:node n}))))))]
    (when-let [parent (get-parent node)]
      (loop [current-parent parent
             parents' []]
        (if (and current-parent (not (contains? parents' current-parent)))
          (recur (get-parent current-parent)
                 (conj parents' current-parent))
          (vec (reverse parents')))))))

(defn- page-name-lookup-key
  [p classes-from-property-parents all-existing-page-uuids]
  ;; :block/tags is a vector in some txs, e.g. a new class's
  (if-let [parents (and (some #{:logseq.class/Tag :logseq.class/Page} (:block/tags p))
                       (not (contains? classes-from-property-parents (:block/title p)))
                       (get-page-parents p all-existing-page-uuids))]
    (string/join ns-util/namespace-char (map :block/name (conj (vec parents) p)))
    (:block/name p)))

(defn- index-saved-page-names!
  "Index only the pages saved from the current file. Rebuilding name->uuid from
   every existing page on every file is O(files * pages).
   Properties are omitted so a later #tag cannot reuse a property uuid when
   convert-all-tags? is on (property and class may share a title)."
  [import-state pages]
  (let [uuid->page @(:all-existing-page-uuids import-state)
        classes @(:classes-from-property-parents import-state)]
    (swap! (:page-names-to-uuids import-state)
           (fn [m]
             (let [keyed (keep (fn [p]
                                 (when (and (:block/uuid p)
                                            (not (some #{:logseq.class/Property} (:block/tags p)))
                                            (not (some-> (:db/ident p) db-malli-schema/user-property?)))
                                   [(page-name-lookup-key p classes uuid->page) p]))
                               pages)
                   ;; A namespace page can also be saved without its parent in the same txs,
                   ;; e.g. as the page map of a tag converted to a class. Its bare name
                   ;; would name it as the root page of that name.
                   namespaced-uuids (set (keep (fn [[k p]] (when (not= k (:block/name p)) (:block/uuid p))) keyed))]
               (reduce (fn [acc [k p]]
                         (let [page-uuid (:block/uuid p)
                               bare-key? (= k (:block/name p))]
                           (cond
                             (and bare-key? (contains? namespaced-uuids page-uuid))
                             (cond-> acc
                               (= page-uuid (get acc k)) (dissoc k))

                             :else
                             (assoc acc k page-uuid))))
                       m
                       keyed))))))

(defn- get-page-names-to-uuids
  "Saved pages only. Journal name->uuid stays in :journal-page-name-uuids and is
   merged last onto the per-file lookup atom so unpublished journal files are
   still created via build-new-page-or-class."
  [{:keys [page-names-to-uuids]}]
  @page-names-to-uuids)

(defn- index-walked-ast-blocks
  [user-config blocks]
  (into {}
        (map (fn [block]
               [(:block/uuid block)
                (walk-ast-blocks user-config (:block.temp/ast-blocks block))]))
        blocks))

(defn- block-has-asset-links?
  [walked-by-uuid block]
  (seq (:asset-links (get walked-by-uuid (:block/uuid block)))))

(defn- block-has-property-asset-links?
  [block]
  (boolean (some maybe-asset-link-text? (vals (:block/properties-text-values block)))))

(defn- block-needs-async-asset-handling?
  [walked-by-uuid block]
  (or (block-has-asset-links? walked-by-uuid block)
      (block-has-property-asset-links? block)))

(defn- block-uuid-ref?
  [ref]
  (and (vector? ref)
       (= :block/uuid (first ref))))

(defn- block-uuid-index
  [ref]
  {:block/uuid (second ref)})

(defn- lookup-imported-page-uuid
  "Uuid for a page already in this import or already imported into the db.
   Ignore built-in pages so names like alias do not collide with the schema.
   Ignore properties so a later #tag cannot reuse a property uuid when
   convert-all-tags? is on (property and class may share a title)."
  [db all-existing-page-uuids page-name]
  (or (get all-existing-page-uuids page-name)
      (when page-name
        (when-let [page (gp-block/get-page db page-name)]
          (when (and (not (ldb/built-in? page))
                     (not (ldb/property? page)))
            (:block/uuid page))))))

(defn- journal-file-title
  [path]
  (let [normalized-path (some-> path str (string/replace "\\" "/") string/lower-case)]
    (second (re-find #"(?:^|/)journals/(\d{4}_\d{2}_\d{2})\.(?:md|markdown|org)$"
                     normalized-path))))

(defn- journal-file-created-at
  "Created-at for pages first mentioned in this journal file, from the filename day."
  [file]
  (when-let [journal-title (journal-file-title file)]
    (when-let [journal-day (date-time-util/journal-title->int journal-title ["yyyy_MM_dd"])]
      (date-time-util/journal-day->ms journal-day))))

(defn- journal-page-name-uuid-entries
  [{:keys [path]}]
  (when-let [journal-title (journal-file-title path)]
    (when-let [journal-day (date-time-util/journal-title->int journal-title ["yyyy_MM_dd"])]
      (let [journal-uuid (common-uuid/gen-uuid :journal-page-uuid journal-day)
            canonical-page-name (-> journal-day
                                    (date-time-util/int->journal-title date-time-util/default-journal-title-formatter)
                                    common-util/page-name-sanity-lc)]
        [[journal-title journal-uuid]
         [canonical-page-name journal-uuid]]))))

(defn- index-journal-page-name-uuids!
  [doc-files import-state]
  (swap! (:journal-page-name-uuids import-state)
         merge
         (into {} (mapcat journal-page-name-uuid-entries) doc-files)))

(defn- existing-page-has-other-page-class?
  [db page-uuid]
  (some #(contains? (disj db-class/page-classes :logseq.class/Page) (:db/ident %))
        (:block/tags (d/entity db [:block/uuid page-uuid]))))

(defn- build-existing-page
  [m db page-uuid {:keys [page-names-to-uuids] :as per-file-state} {:keys [notify-user import-state file-created-at file-updated-at] :as options}]
  (let [file-page? (::file-page? m)
        file-times? (and file-page?
                         (not (:block/journal-day m))
                         (or file-created-at file-updated-at))
        m (cond-> (dissoc m ::file-page?)
            file-times?
            (assoc :block/created-at (or file-created-at file-updated-at)
                   :block/updated-at (or file-updated-at file-created-at)))
        ;; These attributes are ignored by default because they must not change across files
        disallowed-attributes [:block/name :block/uuid :block/format :block/title :block/journal-day
                               :block/created-at :block/updated-at]
        allowed-attributes (cond-> (into [:block/tags :block/alias :block/parent :logseq.property.class/extends :db/ident]
                                        (keep #(when (db-malli-schema/user-property? (key %)) (key %))
                                              m))
                             ;; File stats replace first-mention / journal dates.
                             file-times?
                             (into [:block/created-at :block/updated-at]))
        block-changes (select-keys m allowed-attributes)]
    (when-let [ignored-attrs (not-empty (apply dissoc m (into disallowed-attributes allowed-attributes)))]
      (notify-user {:msg (str "Import ignored the following attributes on page " (pr-str (:block/title m)) ": "
                              ignored-attrs)}))
    (when (seq block-changes)
      (cond-> (merge block-changes {:block/uuid page-uuid})
        (seq (:block/alias m))
        (update-page-alias page-names-to-uuids)
        (:block/tags m)
        (update-page-tags db (:user-options options) per-file-state (:all-idents import-state))
        ;; A page file for a page that is already e.g. a #Journal must not also add #Page
        (existing-page-has-other-page-class? db page-uuid)
        (update :block/tags (fn [tags] (vec (remove #{:logseq.class/Page} tags))))))))

(defn- modify-page-tx
  "Modifies page tx from graph-parser for use with DB graphs. Currently modifies
  namespaces and blocks with built-in page names"
  [page all-existing-page-uuids]
  (let [page'
        (if (contains? all-existing-page-uuids (:block/name page))
          (cond-> page
            (:block/namespace page)
            ;; Fix uuid for existing pages as graph-parser's :block/name is different than
            ;; the DB graph's version e.g. 'b/c/d' vs 'd'
            (assoc :block/uuid
                   (or (all-existing-page-uuids (:block/name page))
                       (throw (ex-info (str "No uuid found for existing namespace page " (pr-str (:block/name page)))
                                       (select-keys page [:block/name :block/namespace]))))))
          (let [built-in-name? (and (contains? all-built-in-names (keyword (:block/name page)))
                                    ;; Don't create new card page
                                    (not (contains? #{:card} (keyword (:block/name page)))))]
            (cond-> page
              ;; fix extract incorrectly assigning new user pages built-in uuids
              built-in-name?
              (assoc :block/uuid (d/squuid))
              ;; only happens for few file built-ins like tags and alias
              (and built-in-name? (not (:block/tags page)))
              (assoc :block/tags [:logseq.class/Page]))))]
    (cond-> page'
      true
      (dissoc :block/format)
      (and (:block/namespace page) (not (:block/journal-day page)))
      ((fn [block']
         (merge (build-new-namespace-page block')
                {;; save original name b/c it's still used for a few name lookups
                 ::original-name (:block/name block')
                 ::original-title (:block/title block')}))))))

(defn sanitize-page-aliases-for-import!
  "Removes alias declarations that violate ownership invariants across imported files.
  Mutates alias-owners-atom (alias-name -> canonical-name map) and ignored-properties-atom.
  Violations detected: duplicate owner (two pages claiming same alias),
  alias-of-alias (a page used as alias that itself owns aliases),
  cross-file source-is-alias (a page that is already an alias across files trying to own aliases), and
  cross-file alias-owns-aliases (an alias target that already owns aliases in a previous file).
  Returns a vec of pages with conflicting aliases stripped."
  [pages alias-owners-atom ignored-properties-atom]
  (let [;; Within this batch: first-declared owner wins for duplicate detection
        batch-alias->owner
        (reduce (fn [acc page]
                  (reduce (fn [acc2 alias-m]
                            (let [n (:block/name alias-m)]
                              (if (contains? acc2 n) acc2 (assoc acc2 n (:block/name page)))))
                          acc (:block/alias page)))
                {} pages)
        ;; Names of pages in this batch that themselves declare aliases
        batch-pages-with-aliases
        (->> pages (filter #(seq (:block/alias %))) (map :block/name) set)
        ;; Pages that already own aliases across previously imported files (values of alias-owners-atom)
        ;; Computed once per call for O(1) per-alias lookup
        cross-file-alias-owners
        (set (vals @alias-owners-atom))]
    (mapv
     (fn [page]
       (if-let [aliases (seq (:block/alias page))]
         (let [canonical (:block/name page)]
           ;; Cross-file source-is-alias: this canonical page is already registered as someone else's alias
           (if (contains? @alias-owners-atom canonical)
             (do (doseq [alias-m aliases]
                   (swap! ignored-properties-atom conj
                          {:property :block/alias :value (:block/name alias-m)
                           :location canonical :reason :alias/source-is-alias}))
                 (dissoc page :block/alias))
             (let [valid (filterv
                          (fn [alias-m]
                            (let [aname (:block/name alias-m)
                                  cross-owner (get @alias-owners-atom aname)
                                  batch-owner (get batch-alias->owner aname)]
                              (cond
                                (= aname canonical)
                                (do (swap! ignored-properties-atom conj
                                           {:property :block/alias :value aname
                                            :location canonical :reason :alias/self})
                                    false)
                                (and cross-owner (not= cross-owner canonical))
                                (do (swap! ignored-properties-atom conj
                                           {:property :block/alias :value aname
                                            :location canonical :reason :alias/duplicate-owner})
                                    false)
                                (and batch-owner (not= batch-owner canonical))
                                (do (swap! ignored-properties-atom conj
                                           {:property :block/alias :value aname
                                            :location canonical :reason :alias/duplicate-owner})
                                    false)
                                ;; Cross-file alias-owns-aliases: aname already owns aliases from a previous file
                                (contains? cross-file-alias-owners aname)
                                (do (swap! ignored-properties-atom conj
                                           {:property :block/alias :value aname
                                            :location canonical :reason :alias/alias-owns-aliases})
                                    false)
                                (contains? batch-pages-with-aliases aname)
                                (do (swap! ignored-properties-atom conj
                                           {:property :block/alias :value aname
                                            :location canonical :reason :alias/alias-owns-aliases})
                                    false)
                                :else true)))
                          aliases)]
               (doseq [alias-m valid]
                 (swap! alias-owners-atom assoc (:block/name alias-m) canonical))
               (if (seq valid) (assoc page :block/alias valid) (dissoc page :block/alias)))))
         page))
     pages)))

(defn- as-journal-page
  "A pages/ file named like a journal day, e.g. pages/Dec 31st, 2025.md, is that
  journal, as [[Dec 31st, 2025]] and an alias of that name are, whichever file is
  imported first. Its title is that of a journal file of the import (indexed by the
  canonical title) or a journal title in the graph's format."
  [page journal-page-name-uuids date-formatter]
  (if (:block/journal-day page)
    page
    (let [[title page-name day] (when date-formatter
                                  (gp-block/convert-page-if-journal (:block/title page) date-formatter
                                                                    {:export-to-db-graph? true}))
          day (or day
                  (when (contains? journal-page-name-uuids (:block/name page))
                    (date-time-util/journal-title->int
                     (:block/title page) [date-time-util/default-journal-title-formatter])))]
      (if day
        (cond-> (assoc page
                       :block/uuid (common-uuid/gen-uuid :journal-page-uuid day)
                       :block/journal-day day
                       :block/tags (conj (vec (remove #{:logseq.class/Page} (:block/tags page))) :logseq.class/Journal))
          page-name (assoc :block/title title :block/name page-name))
        page))))

(defn- build-pages-tx
  "Given all the pages and blocks parsed from a file, return a map containing
  all pages to be transacted, pages' properties and additional
  data for subsequent steps"
  [conn pages blocks {:keys [import-state user-options file-created-at file-updated-at]
                      :as options}]
  (let [journal-page-name-uuids @(:journal-page-name-uuids import-state)
        file-page-created-at (or file-created-at file-updated-at)
        file-page-updated-at (or file-updated-at file-created-at)
        all-pages* (-> (->> (extract/with-ref-pages pages blocks)
                            (remove #(and (not (:block/file %))
                                          (contains? journal-page-name-uuids (:block/name %))))
                            ;; remove unused property pages unless the page has content
                            (remove #(and (contains? (into (:property-classes user-options) (:property-parent-classes user-options))
                                                     (keyword (:block/name %)))
                                          (not (:block/file %))))
                            ;; remove file path relative. Re-apply file stats after
                            ;; with-ref-pages, which merges refs over the file page.
                            (map #(let [file-page? (boolean (:block/file %))
                                        apply-file-times? (and file-page? (not (:block/journal-day %)))]
                                    (cond-> (dissoc % :block/file)
                                      file-page?
                                      (assoc ::file-page? true)
                                      (and apply-file-times? file-page-created-at)
                                      (assoc :block/created-at file-page-created-at)
                                      (and apply-file-times? file-page-updated-at)
                                      (assoc :block/updated-at file-page-updated-at)))))
                       ;; sanitize alias declarations before transacting
                       (sanitize-page-aliases-for-import! (:alias-owners import-state)
                                                          (:ignored-properties import-state))
                       (->> (map #(as-journal-page % journal-page-name-uuids
                                                   (get-date-formatter (import-user-config options))))))
        ;; Build all named ents once per import file to speed up named lookups
        all-existing-page-uuids (get-page-names-to-uuids import-state)
        all-pages (map #(modify-page-tx % all-existing-page-uuids) all-pages*)
        existing-page-uuid (fn [m]
                             (lookup-imported-page-uuid @conn all-existing-page-uuids
                                                        (or (::original-name m) (:block/name m))))
        db-existing-page-uuids (->> all-pages
                                    (keep (fn [page]
                                            (when-let [page-uuid (existing-page-uuid page)]
                                              [(or (::original-name page) (:block/name page)) page-uuid])))
                                    (into {}))
        all-new-page-uuids (->> all-pages
                                (remove existing-page-uuid)
                                (map (juxt (some-fn ::original-name :block/name) :block/uuid))
                                (into {}))
        ;; Stateful because new page uuids can occur via tags
        page-names-to-uuids (atom (merge all-existing-page-uuids db-existing-page-uuids all-new-page-uuids journal-page-name-uuids))
        per-file-state {:page-names-to-uuids page-names-to-uuids
                        :classes-tx (:classes-tx options)}
        all-pages-m (mapv #(handle-page-properties % @conn per-file-state all-pages options)
                          all-pages)
        pages-tx (into [] (keep (fn [{m :block _properties-tx :properties-tx}]
                         (let [page (if-let [page-uuid (existing-page-uuid m)]
                                      (build-existing-page (dissoc m ::original-name ::original-title) @conn page-uuid per-file-state options)
                                      (when (or (ldb/class? m)
                                                ;; Don't build a new page if it overwrites an existing class
                                                (not (some-> (get @(:all-idents import-state)
                                                                  (some-> (or (::original-title m) (:block/title m))
                                                                          build-class-ident-name
                                                                          keyword))
                                                             db-malli-schema/class?))
                                                ;; TODO: Enable this when it's valid for all test graphs because
                                                ;; pages with properties must be built or else properties-tx is invalid
                                                #_(seq properties-tx))
                                        (build-new-page-or-class (dissoc m ::original-name ::original-title)
                                                                 @conn per-file-state (:all-idents import-state) options)))]
                           ;;  (when-not ret (println "Skipped page tx for" (pr-str (:block/title m))))
                           page))
                       all-pages-m))]
    {:pages-tx pages-tx
     :page-properties-tx (mapcat :properties-tx all-pages-m)
     :existing-pages (select-keys all-existing-page-uuids (map :block/name all-pages*))
     :per-file-state per-file-state}))

(defn- build-upstream-properties-tx-for-default
  "Builds upstream-properties-tx for properties that change to :default type"
  [db prop property-ident from-prop-type block-properties-text-values]
  (let [get-pvalue-content (fn get-pvalue-content [block-uuid prop']
                             (or (get-in block-properties-text-values [block-uuid prop'])
                                 (throw (ex-info (str "No :block/text-properties-values found when changing property values: " (pr-str block-uuid))
                                                 {:property prop'
                                                  :block/uuid block-uuid}))))
        existing-blocks
        (map first
             (d/q '[:find (pull ?b [*])
                    :in $ ?p %
                    :where (has-property ?b ?p)]
                  db
                  property-ident
                  (rules/extract-rules rules/db-query-dsl-rules)))
        existing-blocks-tx
        (mapcat (fn [m]
                  (let [prop-value (get m property-ident)
                        ;; Don't delete property values from these types b/c those pages are needed
                        ;; for refs and may have content
                        retract-tx (if (#{:node :date} from-prop-type)
                                     [[:db/retract (:db/id m) property-ident]]
                                     (mapv #(if (:db/id %)
                                              (vector :db/retractEntity (:db/id %))
                                              ;; A checkbox or number value is not an entity
                                              (vector :db/retract (:db/id m) property-ident %))
                                           (if (sequential? prop-value) prop-value [prop-value])))
                        prop-value-content (get-pvalue-content (:block/uuid m) prop)
                        new-value (db-property-build/build-property-value-block
                                   m {:db/ident property-ident} prop-value-content)]
                    (into retract-tx
                          [new-value
                           {:block/uuid (:block/uuid m)
                            property-ident [:block/uuid (:block/uuid new-value)]}])))
                existing-blocks)]
    existing-blocks-tx))

(defn- build-upstream-properties-tx
  "Builds tx for upstream properties that have changed and any instances of its
  use in db or in given blocks-tx. Upstream properties can be properties that
  already exist in the DB from another file or from earlier uses of a property
  in the same file"
  [db upstream-properties import-state log-fn]
  (if (seq upstream-properties)
    (let [block-properties-text-values @(:block-properties-text-values import-state)
          all-idents @(:all-idents import-state)
          _ (when log-fn (log-fn :props-upstream-to-change upstream-properties))
          txs
          (mapcat
           (fn [[prop {:keys [schema from-type]}]]
             (let [prop-ident (get-ident all-idents prop)
                   upstream-tx
                   (when (= :default (:logseq.property/type schema))
                     (build-upstream-properties-tx-for-default db prop prop-ident from-type block-properties-text-values))
                   property-pages-tx [(merge {:db/ident prop-ident} schema)]]
               ;; If we handle cardinality changes we would need to return these separately
               ;; as property-pages would need to be transacted separately
               (concat property-pages-tx upstream-tx)))
           upstream-properties)]
      txs)
    []))

(defn new-import-state
  "New import state that is used for import of one graph. State is atom per
   key to make code more readable and encourage local mutations"
  []
  {;; Vec of maps with keys :property, :value, :schema and :location.
   ;; Properties are ignored to keep graph valid and notify users of ignored properties.
   ;; Properties with :schema are ignored due to property schema changes
   :ignored-properties (atom [])
   ;; Vec of maps with keys :path and :reason
   :ignored-files (atom [])
   ;; Vec of maps with keys :path, :reason and :location (optional).
   :ignored-assets (atom [])
   ;; Map of annotation page paths and their parsed contents
   :pdf-annotation-pages (atom {})
   ;; Map of property names (keyword) and their current schemas (map of qualified properties).
   ;; Used for adding schemas to properties and detecting changes across a property's usage
   :property-schemas (atom {})
   ;; Indexes all created pages by uuid. Index is used to fetch all parents of a page
   :all-existing-page-uuids (atom {})
   ;; Incremental extract-compatible page name -> uuid index. Updated in save-from-tx.
   :page-names-to-uuids (atom {})
   :source-path-by-page-id (atom {})
   ;; Map of stable journal file names and canonical page names to their standard journal page uuids.
   :journal-page-name-uuids (atom {})
   ;; Map of property or class names (keyword) to db-ident keywords
   :all-idents (atom {})
   ;; Set of children pages turned into classes by :property-parent-classes option
   :classes-from-property-parents (atom #{})
   ;; Map of imported legacy task markers to their Status closed value lookup refs.
   :custom-status-markers (atom {})
   ;; Map of block uuids to their :block/properties-text-values value.
   ;; Used if a property value changes to :default
   :block-properties-text-values (atom {})
   ;; Track asset data for use across asset and doc import steps
   :assets (atom {})
   ;; Map from alias-page-name (string) to canonical-page-name (string) for duplicate-owner detection.
   ;; Populated as files are imported and used to drop conflicting alias declarations.
   :alias-owners (atom {})
   ;; Block uuids referenced during import; used for targeted missing-ref cleanup.
   :placeholder-ref-uuids (atom #{})
   ;; Generated embed children can be removed when their targets remain unresolved.
   :embed-child-uuids (atom #{})})

(defn- build-tx-options [{:keys [user-options] :as options}]
  (merge
   (dissoc options :extract-options :user-options)
   {:import-state (or (:import-state options) (new-import-state))
    ;; Track per file changes to make to existing properties
    ;; Map of property names (keyword) and their changes (map)
    :upstream-properties (atom {})
    ;; Track per file class tx so that their tx isn't embedded in individual :block/tags and can be post processed
    :classes-tx (atom [])
    ;; Track per file Status closed values required by imported legacy task markers.
    :custom-status-tx (atom [])
    :user-options
    (merge user-options
           {:tag-classes (set (map string/lower-case (:tag-classes user-options)))
            :property-classes (set/difference
                               (set (map (comp keyword string/lower-case) (:property-classes user-options)))
                               file-built-in-property-names)
            :property-parent-classes (set/difference
                                      (set (map (comp keyword string/lower-case) (:property-parent-classes user-options)))
                                      file-built-in-property-names)})}))

(defn- retract-parent-and-page-tag
  [col]
  (vec
   (mapcat (fn [b]
             (let [eid [:block/uuid (:block/uuid b)]]
               [[:db/retract eid :block/parent]
                [:db/retract eid :block/tags :logseq.class/Page]]))
           col)))

(defn- existing-named-page-is-class?
  [import-state page-uuid]
  (let [p (get @(:all-existing-page-uuids import-state) page-uuid)]
    (boolean (or (some #{:logseq.class/Tag} (:block/tags p))
                 (some-> (:db/ident p) namespace db-class/user-class-namespace?)))))

(defn- get-class-occupied-property-names
  "New property names whose page is, or becomes in this file, a class: the property gets its own
  entity instead of taking over the page."
  [new-properties pages-tx existing-pages import-state new-class-uuids]
  (let [new-class-page-names (set (keep #(when (contains? new-class-uuids (:block/uuid %)) (:block/name %))
                                        pages-tx))]
    (into #{}
          (keep (fn [kw-name]
                  (when (or (contains? new-class-page-names (name kw-name))
                            (when-let [existing-uuid (get existing-pages (name kw-name))]
                              (or (existing-named-page-is-class? import-state existing-uuid)
                                  ;; an existing page that becomes a class in this file
                                  (contains? new-class-uuids existing-uuid))))
                    kw-name)))
          new-properties)))

(defn- split-pages-and-properties-tx
  "Separates new pages from new properties tx in preparation for properties to
  be transacted separately. Also builds property pages tx and converts existing
  pages that are now properties. Existing classes with the same title stay
  classes, as do pages that become classes in this file (new-class-uuids); a
  distinct property entity is created instead."
  [pages-tx old-properties existing-pages import-state upstream-properties new-class-uuids]
  (let [new-properties (set/difference (set (keys @(:property-schemas import-state))) (set old-properties))
        class-occupied-property-names (get-class-occupied-property-names new-properties pages-tx existing-pages
                                                                         import-state new-class-uuids)
        page-tx-for-new-property?
        (fn [page]
          (let [property-name (keyword (:block/name page))]
            (and (contains? new-properties property-name)
                 (not (contains? class-occupied-property-names property-name))
                 (not (existing-named-page-is-class? import-state (:block/uuid page))))))
        [properties-tx pages-tx'] ((juxt filter remove) page-tx-for-new-property? pages-tx)
        build-property-page
        (fn [title block-uuid]
          (let [property-name (keyword (string/lower-case title))
                db-ident (get-ident @(:all-idents import-state) property-name)
                upstream-property (get upstream-properties property-name)]
            (sqlite-util/build-new-property
             db-ident
             ;; Tweak new properties that have upstream changes in flight to behave like
             ;; existing properties i.e. they should be defined by the upstream property
             (if (and upstream-property
                      (#{:date :node} (:from-type upstream-property))
                      (= :default (get-in upstream-property [:schema :logseq.property/type])))
               ;; Assumes :many for :date and :node like infer-property-schema-and-get-property-change
               {:logseq.property/type (:from-type upstream-property) :db/cardinality :many}
               (get-property-schema @(:property-schemas import-state) property-name))
             (cond-> {:title title}
               block-uuid (assoc :block-uuid block-uuid)))))
        property-pages-tx (map (fn [{block-uuid :block/uuid :block/keys [title]}]
                                 (build-property-page title block-uuid))
                               properties-tx)
        converted-property-pages-tx
        (keep (fn [kw-name]
                (when-not (contains? class-occupied-property-names kw-name)
                  (when-let [existing-page-uuid (get existing-pages (name kw-name))]
                    (let [new-prop (build-property-page (name kw-name) existing-page-uuid)]
                      (merge (select-keys new-prop [:block/tags :db/ident :logseq.property/type :db/index :db/cardinality :db/valueType])
                             {:block/uuid existing-page-uuid})))))
              new-properties)
        class-occupied-property-pages-tx
        (map (fn [kw-name]
               (build-property-page (name kw-name) nil))
             class-occupied-property-names)
        ;; Could do this only for existing pages but the added complexity isn't worth reducing the tx noise
        retract-page-tag-from-properties-tx (retract-parent-and-page-tag (concat property-pages-tx converted-property-pages-tx class-occupied-property-pages-tx))
        ;; Save properties on new property pages separately as they can contain new properties and thus need to be
        ;; transacted separately the property pages
        property-page-properties-tx (keep (fn [b]
                                            (when-let [page-properties (not-empty (db-property/properties b))]
                                              ;; A property placeholder page can have the class attributes of a tag of the same name
                                              (merge (dissoc page-properties :logseq.property.class/extends)
                                                     {:block/uuid (:block/uuid b)
                                                                      :block/tags (-> (remove #(= :logseq.class/Page %) (:block/tags page-properties))
                                                                                      (conj :logseq.class/Property))})))
                                          properties-tx)]
    {:pages-tx pages-tx'
     :property-pages-tx (concat property-pages-tx
                                converted-property-pages-tx
                                class-occupied-property-pages-tx
                                retract-page-tag-from-properties-tx)
     :property-page-properties-tx property-page-properties-tx}))

(defn- fix-extracted-block-tags-and-refs
  "A tag or ref can have different :block/uuid's across extracted blocks. This makes
   sense for most in-app uses but not for importing where we want consistent identity.
   This fn fixes that issue. This fn also ensures that tags and pages have the same uuid"
  [blocks]
  (let [name-uuids (atom {})
        fix-block-uuids
        (fn fix-block-uuids [tags-or-refs {:keys [ref? properties]}]
          ;; mapv to determinastically process in order
          (mapv (fn [b]
                  (if (and ref? (get properties (keyword (:block/name b))))
                    ;; don't change uuid if property since properties and tags have different uuids
                    b
                    (if-let [existing-uuid (some->> (:block/name b) (get @name-uuids))]
                      (if (not= existing-uuid (:block/uuid b))
                        ;; fix unequal uuids for same name
                        (assoc b :block/uuid existing-uuid)
                        b)
                      (if (vector? b)
                        ;; ignore [:block/uuid] refs
                        b
                        (do
                          (assert (and (:block/name b) (:block/uuid b))
                                  (str "Extracted block tag/ref must have a name and uuid: " (pr-str b)))
                          (swap! name-uuids assoc (:block/name b) (:block/uuid b))
                          b)))))
                tags-or-refs))]
    (map (fn [b]
           (cond-> b
             (seq (:block/tags b))
             (update :block/tags fix-block-uuids {})
             (seq (:block/refs b))
             (update :block/refs fix-block-uuids {:ref? true :properties (:block/properties b)})))
         blocks)))

(defn- get-block-pattern
  [format]
  (let [format' (keyword format)]
    (if (= format' :org) "*" "-")))

(defn- import-parse-outline-only?
  "File-to-db import uses outline parse for headings, properties, refs and tags.
   Full parse is required when later import steps walk Src, Macro, Quote, Drawer,
   org blocks, or markdown links, and when a heading line is itself a property.
   Quote detection includes list-item quotes (`- > ...`), not only line-start `>`.
   Render/editor never call this path."
  [format content]
  (and (contains? #{:markdown :md} format)
       ;; an outline parse drops a block's body: a display math block (`$$`) loses its
       ;; formula, a thematic break (`---`) its text
       (not (re-find #"(?im)```|\$\$|\{\{|#\+BEGIN_|:LOGBOOK:|^\s*(?:(?:[-*+]|\d+\.)\s+)?>|\]\(|^\s*-\s+\S+::|^\s*(?:[-*+]\s+)?(?:-{3,}|\*{3,}|_{3,})\s*$" content))))

(defn- extract-pages-and-blocks
  "Main fn which calls graph-parser to convert markdown into data"
  [db file content {:keys [extract-options import-state file-created-at file-updated-at]}]
  (let [format (common-util/get-format file)
        journal-file? (some? (journal-file-title file))
        with-file-timestamps (fn [node]
                               (cond-> node
                                 (or file-created-at file-updated-at)
                                 (assoc :block/created-at (or file-created-at file-updated-at))
                                 file-updated-at (assoc :block/updated-at file-updated-at)))
        extract-options' (merge {:block-pattern (get-block-pattern format)
                                 :date-formatter "MMM do, yyyy"
                                 :uri-encoded? false
                                 ;; Alters behavior in gp-block
                                 :export-to-db-graph? true
                                 :filename-format :legacy
                                 :parse-outline-only? (import-parse-outline-only? format content)}
                                extract-options
                                {:db db
                                 ;; File graph journals have a fixed path and filename independent of their display format.
                                 :skip-journal? (not journal-file?)})
        extracted
        (cond (contains? #{:org :markdown :md} format)
              (-> (extract/extract file content extract-options')
                  (update :pages (fn [pages]
                                   (map (fn [page]
                                          (let [page (dissoc page :block.temp/original-page-name)]
                                            (if (and (:block/file page)
                                                     (not (:block/journal-day page)))
                                              (with-file-timestamps page)
                                              page)))
                                        pages)))
                  (update :blocks (fn [blocks]
                                    (fix-extracted-block-tags-and-refs
                                     (map with-file-timestamps blocks)))))

              :else
              (swap! (:ignored-files import-state) conj
                     {:path file
                      :reason (if (re-find #"whiteboards/.*\.edn$" (str file))
                                :whiteboard-not-supported
                                :unsupported-file-format)}))]
    ;; Annotation markdown pages are saved for later as they are dependant on the asset being annotated
    (if (hls-annotation-md-file? file)
      (do
        (swap! (:pdf-annotation-pages import-state) assoc (node-path/basename file) extracted)
        nil)
      extracted)))

(defn- build-journal-created-ats
  "Calculate created-at timestamps for journals"
  [pages]
  (->> pages
       (map #(when-let [journal-day (:block/journal-day %)]
               [(:block/uuid %) (date-time-util/journal-day->ms journal-day)]))
       (into {})))

(defn- clean-extra-invalid-tags
  "If a page/class tx is an existing property or a new or existing class, ensure that
  it only has one tag by removing :logseq.class/Page from its tx"
  [db pages-tx' classes-tx existing-pages]
  (let [existing-classes (->> (d/datoms db :avet :block/tags :logseq.class/Tag)
                              (map #(d/entity db (:e %)))
                              (map :block/uuid)
                              set)
        classes (set/union existing-classes
                           (set (map :block/uuid classes-tx)))
        existing-properties (->> (d/datoms db :avet :block/tags :logseq.class/Property)
                                 (map #(d/entity db (:e %)))
                                 (map :block/uuid)
                                 set)
        existing-pages' (set/map-invert existing-pages)
        retract-page-tag-from-existing-pages
        (->> pages-tx'
             ;; Existing pages that have converted to property or class
             (filter #(and (:db/ident %) (get existing-pages' (:block/uuid %))))
             retract-parent-and-page-tag)]
    {:pages-tx
     (mapv (fn [page]
             (if (or (contains? classes (:block/uuid page))
                     (contains? existing-properties (:block/uuid page)))
               (-> page
                   (update :block/tags (fn [tags] (vec (remove #(= % :logseq.class/Page) tags))))
                   (dissoc :block/parent))
               page))
           pages-tx')
     :retract-page-tags-tx
     (into (retract-parent-and-page-tag classes-tx)
           retract-page-tag-from-existing-pages)}))

(defn- save-from-tx
  "Save importer state from given txs"
  [txs {:keys [import-state] :as _opts}]
  ;; (when (string/includes? (:file _opts) "some-file.md") (cljs.pprint/pprint txs))
  (when-let [nodes (seq (filter :block/name txs))]
    (swap! (:all-existing-page-uuids import-state) merge (into {} (map (juxt :block/uuid identity) nodes)))
    (index-saved-page-names! import-state nodes)))

(defn- transact-imported-data!
  [conn tx tx-meta options]
  (when (seq tx)
    (let [tx-report (ldb/transact! conn tx tx-meta)]
      (save-from-tx tx options)
      tx-report)))

(defn- track-placeholder-ref-uuids!
  [{:keys [placeholder-ref-uuids] :as _import-state} blocks-tx]
  (when-let [ref-uuids (seq (into #{}
                                  (comp (mapcat #(cond-> (vec (:block/refs %))
                                                  (:block/link %) (conj (:block/link %))))
                                        (filter block-uuid-ref?)
                                        (map second))
                                  blocks-tx))]
    (swap! placeholder-ref-uuids into ref-uuids)))

(defn- imported-pre-block-content?
  "True when a file-graph pre-block still has non-property body after page
   properties have been stripped for a DB import."
  [block]
  (and (:block/pre-block? block)
       (not (string/blank? (:block/title block)))))

(defn- dropped-pre-block-uuids
  "Pre-blocks that only held page properties are omitted from the DB graph.
   Their children are re-parented to the page via fix-pre-block-references."
  [blocks]
  (into #{}
        (keep (fn [block]
                (when (and (:block/pre-block? block)
                           (not (imported-pre-block-content? block)))
                  (:block/uuid block))))
        blocks))

(defn- prepare-blocks-for-db-tx
  "Keep non-property pre-block body as a regular block. Page properties stay on
   the page and :block/pre-block? is never transacted."
  [blocks]
  (keep (fn [block]
          (cond
            (not (:block/pre-block? block))
            (dissoc block :block/pre-block?)

            (imported-pre-block-content? block)
            (dissoc block
                    :block/pre-block?
                    :block/properties
                    :block/properties-order
                    :block/properties-text-values
                    :block/invalid-properties
                    :block/macros)

            :else
            nil))
        blocks))

(defn- <build-blocks-tx
  [conn blocks pre-blocks per-file-state tx-options walked-by-uuid]
  (let [blocks' (prepare-blocks-for-db-tx blocks)]
    (p/loop [tx-data []
             blocks blocks']
      (if-let [block (first blocks)]
        (if (block-needs-async-asset-handling? walked-by-uuid block)
          (p/let [block-tx-data (<build-block-tx @conn block pre-blocks per-file-state
                                                 (get walked-by-uuid (:block/uuid block))
                                                 tx-options)]
            (p/recur (into tx-data block-tx-data) (rest blocks)))
          (p/recur (into tx-data (build-block-tx-sync @conn block pre-blocks per-file-state
                                                    (get walked-by-uuid (:block/uuid block))
                                                    tx-options))
                   (rest blocks)))
        tx-data))))

(defn- collect-block-uuid-lookups
  "Lookup refs [:block/uuid uuid] anywhere in an import tx."
  [form]
  (let [ids (volatile! (transient []))]
    (letfn [(visit [x]
              (cond
                (and (vector? x)
                     (= 2 (count x))
                     (= :block/uuid (first x))
                     (uuid? (second x)))
                (vswap! ids conj! (second x))

                (map? x)
                (doseq [v (vals x)] (visit v))

                (coll? x)
                (doseq [v x] (visit v))))]
      (visit form)
      (persistent! @ids))))

(defn- prepend-unresolved-block-lookups
  "Datascript rejects a ref lookup unless that entity is already in the db.
   Import txs point at journals and blocks that a later file creates, and at
   entities that appear only later in this tx. A uuid-only map at the front of
   the tx lets the lookup resolve; the real entity map upserts the same uuid."
  [db tx]
  (let [tx (vec tx)
        missing (->> (collect-block-uuid-lookups tx)
                     distinct
                     (remove #(d/entity db [:block/uuid %]))
                     (mapv (fn [id] {:block/uuid id})))]
    (into missing tx)))

(defn- build-file-import-blocks-index
  [blocks-tx]
  (let [block-ids (into [] (map (fn [block] {:block/uuid (:block/uuid block)})) blocks-tx)
        block-refs-ids (into [] (comp (mapcat :block/refs)
                                      (filter block-uuid-ref?)
                                      (map block-uuid-index))
                             blocks-tx)
        block-link-ids (into [] (comp (map :block/link)
                                      (filter block-uuid-ref?)
                                      (map block-uuid-index))
                             blocks-tx)]
    (set/union (set block-ids) (set block-refs-ids) (set block-link-ids))))

(defn- build-file-import-main-tx
  [pages-tx'' page-properties-tx property-page-properties-tx
   classes-tx classes-tx' custom-status-tx blocks-tx]
  (let [pages-index (into [] (comp (map #(select-keys % [:block/uuid]))
                                   (distinct))
                          (concat pages-tx'' classes-tx))
        blocks-index (build-file-import-blocks-index blocks-tx)]
    (into [] (comp cat (remove nil?))
          [pages-index page-properties-tx property-page-properties-tx pages-tx''
           classes-tx' custom-status-tx blocks-index blocks-tx])))

(defn- file-graph-tx-options
  [options pages file preserve-empty-properties-uuids]
  (merge (build-tx-options options)
         {:journal-created-ats (build-journal-created-ats pages)
          :current-journal-created-at (journal-file-created-at file)
          :preserve-empty-property-block-uuids preserve-empty-properties-uuids}))

(defn- <build-pages-and-property-assets
  [conn pages blocks tx-options]
  (p/let [{:keys [pages-tx page-properties-tx per-file-state existing-pages]}
          (build-pages-tx conn pages blocks tx-options)
          {:keys [pvalues-tx asset-blocks-tx]}
          (<handle-assets-in-property-values page-properties-tx
                                             (:import-state tx-options)
                                             (asset-handle-opts tx-options))]
    {:pages-tx pages-tx
     :page-properties-tx (concat pvalues-tx asset-blocks-tx)
     :per-file-state per-file-state
     :existing-pages existing-pages}))

(defn- index-file-page-sources!
  [db pages {:keys [page-names-to-uuids]} {:keys [source-path import-state]}]
  (when source-path
    (let [page-uuids @page-names-to-uuids]
      (doseq [{page-name :block/name file-page :block/file} pages
              :when file-page
              :let [page-uuid (get page-uuids page-name)
                    eid (when page-uuid (:db/id (d/entity db [:block/uuid page-uuid])))]
              :when eid]
        (swap! (:source-path-by-page-id import-state) assoc eid source-path)))))

(defn- <prepare-file-import
  [conn file content options log-fn]
  (p/let [_ (import-progress! options {:phase :parse :file file})
          parse-start (when log-fn (import-profile/now-ms))
          {:keys [pages blocks]} (extract-pages-and-blocks @conn file content options)
          _ (log-phase-ms! log-fn :parse parse-start {:file file})
          prep-start (when log-fn (import-profile/now-ms))
          {:keys [blocks preserve-empty-properties-uuids]} (handle-template-blocks blocks)
          walked-by-uuid (index-walked-ast-blocks (import-user-config options) blocks)
          tx-options (file-graph-tx-options options pages file preserve-empty-properties-uuids)
          old-properties (keys @(get-in options [:import-state :property-schemas]))
          _ (log-phase-ms! log-fn :prep prep-start {:file file})]
    {:pages pages :blocks blocks :walked-by-uuid walked-by-uuid
     :tx-options tx-options :old-properties old-properties}))

(defn <add-file-to-db-graph
  "Parse file and save parsed data to the given db graph.

  Options: :extract-options, :user-options (:tag-classes :property-classes
  :property-parent-classes :convert-all-tags? :remove-inline-tags?
  :extract-code-snippets?), :import-state, :macros, :notify-user, and optional :log-fn."
  [conn file content {:keys [notify-user log-fn]
                      :or {notify-user #(println "[WARNING]" (:msg %))}
                      :as *options}]
  (p/let [file-start (when log-fn (import-profile/now-ms))
          options (assoc *options :notify-user notify-user :log-fn (or log-fn (constantly nil)) :file file)
          {:keys [pages blocks walked-by-uuid tx-options old-properties]}
          (<prepare-file-import conn file content options log-fn)
          _ (import-progress! options {:phase :pages-tx :file file})
          pages-start (when log-fn (import-profile/now-ms))
          {:keys [pages-tx page-properties-tx per-file-state existing-pages]}
          (<build-pages-and-property-assets conn pages blocks tx-options)
          _ (log-phase-ms! log-fn :pages-tx pages-start {:file file})
          pre-blocks (dropped-pre-block-uuids blocks)
          _ (import-progress! options {:phase :blocks-tx :file file})
          blocks-start (when log-fn (import-profile/now-ms))
          blocks-tx (<build-blocks-tx conn blocks pre-blocks per-file-state tx-options walked-by-uuid)
          _ (log-phase-ms! log-fn :blocks-tx blocks-start {:file file
                                                           :blocks (count blocks)})
          _ (track-placeholder-ref-uuids! (:import-state options) blocks-tx)
          split-start (when log-fn (import-profile/now-ms))
          {:keys [property-pages-tx property-page-properties-tx] pages-tx' :pages-tx}
          (split-pages-and-properties-tx pages-tx old-properties existing-pages (:import-state options) @(:upstream-properties tx-options)
                                         (set (keep :block/uuid @(:classes-tx tx-options))))
          _ (log-phase-ms! log-fn :split split-start {:file file})
          tx-meta {::imported-data? true ::path file ::new-graph? true}
          _ (import-progress! options {:phase :property-transact :file file})
          prop-tx-start (when log-fn (import-profile/now-ms))
          _ (transact-imported-data! conn property-pages-tx tx-meta options)
          _ (log-phase-ms! log-fn :prop-tx prop-tx-start {:file file :tx-count (count property-pages-tx)})
          classes-tx @(:classes-tx tx-options)
          clean-start (when log-fn (import-profile/now-ms))
          {:keys [retract-page-tags-tx] pages-tx'' :pages-tx}
          (clean-extra-invalid-tags @conn pages-tx' classes-tx existing-pages)
          _ (log-phase-ms! log-fn :clean-tags clean-start {:file file})
          classes-tx' (concat classes-tx retract-page-tags-tx)
          custom-status-tx @(:custom-status-tx tx-options)
          main-tx-start (when log-fn (import-profile/now-ms))
          tx' (prepend-unresolved-block-lookups @conn
               (build-file-import-main-tx pages-tx'' page-properties-tx property-page-properties-tx
                                          classes-tx classes-tx' custom-status-tx blocks-tx))
          _ (log-phase-ms! log-fn :main-tx main-tx-start {:file file :tx-count (count tx')})
          _ (import-progress! options {:phase :transact :file file})
          transact-start (when log-fn (import-profile/now-ms))
          main-tx-report (ldb/transact! conn tx' tx-meta)
          _ (index-file-page-sources! @conn pages per-file-state options)
          _ (log-phase-ms! log-fn :transact transact-start {:file file
                                                            :tx-count (count tx')})
          save-start (when log-fn (import-profile/now-ms))
          _ (save-from-tx tx' options)
          _ (log-phase-ms! log-fn :save-tx save-start {:file file})
          _ (import-progress! options {:phase :upstream-properties :file file})
          upstream-start (when log-fn (import-profile/now-ms))
          upstream-properties @(:upstream-properties tx-options)
          upstream-properties-tx
          (build-upstream-properties-tx @conn upstream-properties (:import-state options) log-fn)
          upstream-tx-report
          (try
            (transact-imported-data! conn upstream-properties-tx tx-meta options)
            (catch :default error
              (let [{:keys [entity-id] kind :error} (ex-data error)]
                (throw (if (and (= :entity-id/syntax kind) (nil? entity-id)
                                (some (comp #{:checkbox} :from-type val) upstream-properties))
                         (ex-info (ex-message error)
                                  (assoc (ex-data error) :reason-code :invalid-property-value)
                                  error)
                         error)))))
          _ (log-phase-ms! log-fn :upstream upstream-start {:file file})
          _ (log-phase-ms! log-fn :file file-start {:file file})]
    [main-tx-report upstream-tx-report]))

;; Higher level export fns
;; =======================

(defn- unwrap-error
  "nbb/sci rethrows as :sci/error and keeps the original as the cause."
  [error]
  (if (and error (= :sci/error (:type (ex-data error))) (ex-cause error))
    (unwrap-error (ex-cause error))
    error))

(defn error-str
  "Readable message from an Error, ExceptionInfo, or other thrown value."
  [error]
  (let [error (unwrap-error error)]
    (or (ex-message error)
        (when (instance? js/Error error)
          (.-message error))
        (when (string? error) error)
        (try (pr-str error)
             (catch :default _ "[unprintable error]")))))

(defn file-import-error?
  [error]
  (let [error (unwrap-error error)]
    (or (= :file-graph-import/file-failed (:code (ex-data error)))
        (true? (gobj/get error "logseqFileImportError")))))

(defn file-import-error
  "Transit-safe ExceptionInfo attributing an import failure to a graph-relative file."
  ([path error]
   (file-import-error path error nil))
  ([path error {:keys [block line]}]
   (let [error (unwrap-error error)
         data (ex-data error)
         reason (if (file-import-error? error)
                  (or (:reason data) (error-str error))
                  (error-str error))
         reason-code (or (:reason-code data)
                         (when (= :entity-id/missing (:error data)) :missing-reference))
         path (or path (:path data) (gobj/get error "logseqImportPath"))
         block (or block (:block data) (:block/title data))
         block-title (if (map? block) (:block/title block) block)
         display-block? (and (string? block-title) (not (string/blank? block-title)))
         location (cond-> (or path "")
                    display-block?
                    (str " (block " (pr-str block-title) ")")
                    line
                    (str ":" line))
         message (if (string/blank? location)
                   reason
                   (if (and (string? reason) (string/includes? reason (str path)))
                     reason
                     (str location ": " reason)))
         import-error (ex-info message
                               (cond-> {:code :file-graph-import/file-failed
                                        :reason reason}
                                 (and (string? path) (not (string/blank? path))) (assoc :path path)
                                 display-block? (assoc :block block-title)
                                 (some? line) (assoc :line line)
                                 reason-code (assoc :reason-code reason-code)
                                 (string? (:property data)) (assoc :property (:property data)))
                               error)]
     ;; nbb can drop ex-data across promise boundaries; keep a JS flag too.
     (gobj/set import-error "logseqFileImportError" true)
     (when (and (string? path) (not (string/blank? path)))
       (gobj/set import-error "logseqImportPath" path))
     import-error)))

(defn- import-file-display-path
  [file options]
  (or (when-let [rk (:rpath-key options)]
        (some-> (get file rk) path/path-normalize))
      (:path file)))

(defn- finalization-file-error
  [error import-state]
  (when-let [source-paths (some-> import-state :source-path-by-page-id deref)]
    (some (fn [{:keys [entity-map errors]}]
            (when-let [path (get source-paths (or (:block/page entity-map) (:db/id entity-map)))]
              (file-import-error path
                                 (ex-info (error-str error)
                                          {:block (:block/title entity-map)
                                           :reason-code (when (some :block/properties errors)
                                                          :invalid-properties)}
                                          error))))
          (:errors (ex-data (unwrap-error error))))))

(defn- export-doc-file
  [{:keys [path idx] :as file} conn <read-file
   {:keys [notify-user set-ui-state <export-file <get-file-stat]
    :or {set-ui-state (constantly nil)
         <export-file (fn <export-file [conn m opts]
                        (<add-file-to-db-graph conn (:file/path m) (:file/content m) opts))}
    :as options}]
  ;; (prn :export-doc-file path idx)
  (import-progress! options {:step :doc-files
                             :phase :read-file
                             :file path
                             :file-idx (inc idx)})
  (-> (p/let [_ (set-ui-state [:graph/importing-state :step] :pages)
              _ (set-ui-state [:graph/importing-state :label] :import/loading)
              _ (set-ui-state [:graph/importing-state :current-idx] (inc idx))
              _ (set-ui-state [:graph/importing-state :current-page] path)
              content (-> (p/do! (<read-file file))
                          (p/catch (fn [error]
                                     (throw (ex-info (error-str error)
                                                     {:reason-code :file-unreadable}
                                                     error)))))
              stat (when (fn? <get-file-stat)
                     (<get-file-stat (or (:fs-path file) path)))
              ;; Prefer birthtime when it is a real time. Fall back to mtime when
              ;; birthtime is missing or invalid (e.g. epoch-0 on ext4).
              modified-at (or (common-util/timestamp-ms (:file-updated-at file))
                              (common-util/timestamp-ms (or (:mtime stat) (some-> ^js stat .-mtime) (:last-modified-at file))))
              created-at (or (common-util/timestamp-ms (:file-created-at file))
                             (common-util/timestamp-ms (or (:birthtime stat) (some-> ^js stat .-birthtime)))
                             modified-at)
              m {:file/path path :file/content content}
              export-options (cond-> (assoc (dissoc options :set-ui-state :<export-file)
                                             :source-path (import-file-display-path file options))
                               created-at (assoc :file-created-at created-at)
                               modified-at (assoc :file-updated-at modified-at))
              _ (<export-file conn m export-options)]
        ;; returning val results in smoother ui updates
        m)
      (p/catch (fn [error]
                 (let [display-path (import-file-display-path file options)
                       import-error (if (file-import-error? error)
                                      error
                                      (file-import-error display-path error))]
                   (notify-user {:msg (ex-message import-error)
                                 :level :error
                                 :ex-data (assoc (ex-data import-error) :error error)
                                 :source-path path})
                   (when-let [ignored-files (get-in options [:import-state :ignored-files])]
                     (swap! ignored-files conj {:path display-path :reason :export-failed}))
                   (if (false? (:fail-fast? options))
                     nil
                     (throw import-error)))))))


(defn export-doc-files
  "Exports all user created files i.e. under journals/ and pages/.
   Recommended to use build-doc-options and pass that as options"
  [conn *doc-files <read-file {:keys [notify-user set-ui-state on-tx-report]
                               :or {set-ui-state (constantly nil) notify-user prn
                                    on-tx-report (constantly nil)}
                               :as options}]
  (set-ui-state [:graph/importing-state :step] :pages)
  (set-ui-state [:graph/importing-state :label] :import/loading)
  (set-ui-state [:graph/importing-state :total] (count *doc-files))
  (import-progress! options {:step :doc-files :total-files (count *doc-files)})
  (let [doc-files (mapv #(assoc %1 :idx %2)
                        ;; Sort files to ensure reproducible import behavior
                        ;; pdf annotation pages sort first because other pages depend on them
                        (sort-by (fn [{:keys [path]}]
                                   [(not (string/starts-with? (node-path/basename path) "hls__")) path])
                                 *doc-files)
                        (range 0 (count *doc-files)))]
    (index-journal-page-name-uuids! doc-files (:import-state options))
    (let [[annotation-files other-files] (split-with #(hls-annotation-md-file? (:path %)) doc-files)]
      (-> (p/do!
           (p/doseq [file annotation-files]
             (export-doc-file file conn <read-file options))
           (p/doseq [{file :path} annotation-files]
             (p/let [tx (<import-hls-linked-pdf-assets! file options)]
               (when (seq tx)
                 (let [report (ldb/transact! conn tx {::imported-data? true ::path file ::new-graph? true})]
                   (save-from-tx tx options)
                   (on-tx-report report)))))
           (p/doseq [file other-files]
             (export-doc-file file conn <read-file options)))
        (p/then (fn [_]
                  (p/let [_ (exporter-finalize/set-finishing-import-ui! set-ui-state)
                          _ (import-progress! options {:phase :normalize-journal-uuids})
                          normalize-tx-report (exporter-finalize/normalize-journal-uuids! conn)
                          _ (when normalize-tx-report (on-tx-report normalize-tx-report))
                          _ (import-progress! options {:phase :cleanup-missing-block-refs})
                          cleanup-tx-report (exporter-finalize/cleanup-missing-block-refs! conn (:import-state options))
                          _ (when cleanup-tx-report (on-tx-report cleanup-tx-report))
                          page-order-tx-report (exporter-finalize/ensure-imported-page-parent-orders! conn)
                          _ (when page-order-tx-report (on-tx-report page-order-tx-report))
                          _ (when (not (false? (:finalize-imported-graph? options)))
                              (import-progress! options {:phase :finalize-imported-graph})
                              (let [finalize-start (when (:log-fn options) (import-profile/now-ms))]
                                (exporter-finalize/finalize-imported-graph! conn)
                                (log-phase-ms! (:log-fn options) :finalize-imported-graph finalize-start
                                               {:entities :post-doc-files})))]
                    cleanup-tx-report)))
        (p/catch (fn [e]
                   (when-not (file-import-error? e)
                     (notify-user {:msg (str "Import has unexpected error:\n" (error-str e))
                                   :level :error
                                   :ex-data {:error e}}))
                   (throw (if (file-import-error? e)
                            e
                            (or (finalization-file-error e (:import-state options))
                                (file-import-error nil e))))))))))

(defn- default-save-file [conn path content]
  (ldb/transact! conn [{:file/path path
                        :file/content content
                        :file/last-modified-at (js/Date.)}]
                 {::imported-data? true}))

(defn- export-logseq-files
  "Exports files under logseq/"
  [repo-or-conn logseq-files <read-file {:keys [<save-file notify-user]
                                         :or {<save-file default-save-file}}]
  (let [custom-css (first (filter #(string/ends-with? (:path %) "logseq/custom.css") logseq-files))
        custom-js (first (filter #(string/ends-with? (:path %) "logseq/custom.js") logseq-files))]
    (-> (p/do!
         (when custom-css
           (-> (<read-file custom-css)
               (p/then #(<save-file repo-or-conn "logseq/custom.css" %))))
         (when custom-js
           (-> (<read-file custom-js)
               (p/then #(<save-file repo-or-conn "logseq/custom.js" %)))))
        (p/catch (fn [error]
                   (notify-user {:msg (str "Import unexpectedly failed while reading logseq files:\n" (.-message error))
                                 :level :error
                                 :ex-data {:error error}}))))))

(defn- resolve-zotero-config-path
  [config config-file]
  (let [config-path (:path config-file)
        base-dir (when (and (string? config-path)
                            (node-path/isAbsolute config-path))
                   ;; config.edn lives in <graph-root>/logseq/config.edn
                   (node-path/dirname (node-path/dirname config-path)))
        to-abs (fn [p]
                 (if (and base-dir (string? p) (not (string/blank? p)) (not (node-path/isAbsolute p)))
                   (path/path-join base-dir p)
                   p))]
    (-> config
        (update-in [:zotero/settings-v2 "default" :zotero-data-directory] to-abs)
        (update-in [:zotero/settings-v2 "default" :zotero-linked-attachment-base-directory] to-abs))))

(defn- default-config->map
  [default-config]
  (cond
    (map? default-config) default-config
    (and (string? default-config) (not (string/blank? default-config))) (edn/read-string default-config)
    :else {}))

(defn- transact-journal-title-format
  [repo-or-conn config]
  (when-let [title-format (or (:journal/page-title-format config) (:date-formatter config))]
    (ldb/transact! repo-or-conn [{:db/ident :logseq.class/Journal
                                  :logseq.property.journal/title-format title-format}]
                   {::imported-data? true})))

(defn export-config-file
  "Exports logseq/config.edn by saving to database and setting any properties related to config.
   When config-file is nil (e.g. a plain Markdown folder), the default config is used instead."
  [repo-or-conn config-file <read-file {:keys [<save-file notify-user default-config]
                                        :or {default-config {}
                                             <save-file default-save-file}}]
  (if (nil? config-file)
    (let [config (default-config->map default-config)]
      (-> (<save-file repo-or-conn "logseq/config.edn"
                      (if (string? default-config) default-config (pr-str config)))
          (p/then (fn [_]
                    (transact-journal-title-format repo-or-conn config)
                    config))))
    (-> (<read-file config-file)
      (p/then #(p/do!
                (<save-file repo-or-conn
                            "logseq/config.edn"
                            ;; Converts a file graph config.edn for use with DB graphs. Unlike common-config/create-config-for-db-graph,
                            ;; manually dissoc deprecated keys for config to be valid
                            (pretty-print-dissoc % (keys common-config/file-only-config)))
                (let [config (resolve-zotero-config-path (edn/read-string %) config-file)]
                  (transact-journal-title-format repo-or-conn config)
                  ;; Return original config as import process depends on original config e.g. :hidden
                  config)))
      (p/catch (fn [err]
                 (notify-user {:msg "Import may have mistakes due to an invalid config.edn. Recommend re-importing with a valid config.edn"
                               :level :error
                               :ex-data {:error err}})
                 (default-config->map default-config))))))

(defn- export-class-properties
  [conn repo-or-conn]
  (let [user-classes (->> (d/q '[:find (pull ?b [:db/id :db/ident])
                                 :where [?b :block/tags :logseq.class/Tag]] @conn)
                          (map first)
                          (remove #(db-class/built-in-classes (:db/ident %))))
        class-to-prop-uuids
        (->> (d/q '[:find ?t ?prop #_?class
                    :in $ ?user-classes
                    :where
                    [?b :block/tags ?t]
                    [?t :db/ident ?class]
                    [(contains? ?user-classes ?class)]
                    [?b ?prop _]
                    [?prop-e :db/ident ?prop]
                    [?prop-e :block/tags :logseq.class/Property]]
                  @conn
                  (set (map :db/ident user-classes)))
             (remove #(ldb/built-in? (d/entity @conn (second %))))
             (reduce (fn [acc [class-id prop-ident]]
                       (update acc class-id (fnil conj #{}) prop-ident))
                     {}))
        tx (mapv (fn [[class-id prop-ids]]
                   {:db/id class-id
                    :logseq.property.class/properties (vec prop-ids)})
                 class-to-prop-uuids)]
    (ldb/transact! repo-or-conn tx {::imported-data? true ::new-graph? true})))

(defn- <safe-async-loop
  "Calls async-fn with each element in args-to-loop. Catches an unexpected error in loop and notifies user"
  [async-fn args-to-loop notify-user]
  (-> (p/loop [_ (async-fn (get args-to-loop 0))
               i 0]
        (when-not (>= i (dec (count args-to-loop)))
          (p/recur (async-fn (get args-to-loop (inc i)))
                   (inc i))))
      (p/catch (fn [e]
                 (notify-user {:msg (str "Import has an unexpected error:\n" (.-message e))
                               :level :error
                               :ex-data {:error e}})))))

(defn- read-and-copy-asset-files
  "Reads and copies files under assets/"
  [*asset-files <read-and-copy-asset-file {:keys [notify-user set-ui-state assets rpath-key import-watchdog]
                                           :or {set-ui-state (constantly nil)}}]
  (assert <read-and-copy-asset-file "read-and-copy-asset-file fn required")
  (let [asset-files (let [assets (if (keyword? rpath-key)
                                   (common-util/distinct-by rpath-key *asset-files)
                                   *asset-files)]
                      (mapv #(assoc %1 :idx %2)
                            ;; Sort files to ensure reproducible import behavior
                            (sort-by :path assets)
                            (range 0 (count assets))))
        read-and-copy-asset (fn read-and-copy-asset [{:keys [path idx] :as file}]
                              (import-profile/set-import-progress! {:import-watchdog import-watchdog}
                                                                   {:step :assets
                                                                    :phase :read-and-copy
                                                                    :file path
                                                                    :file-idx (inc idx)
                                                                    :total-files (count asset-files)})
                              (-> (p/do!
                                   (set-ui-state [:graph/importing-state :step] :assets)
                                   (set-ui-state [:graph/importing-state :label] :import/copying-assets)
                                   (set-ui-state [:graph/importing-state :total] (count asset-files))
                                   (set-ui-state [:graph/importing-state :current-idx] (inc idx))
                                   (set-ui-state [:graph/importing-state :current-page] path)
                                   (<read-and-copy-asset-file
                                    file assets
                                    (fn [buffer]
                                      (let [edn? (= "edn" (path/file-ext path))
                                            edn-content (when edn? (common-util/safe-read-map-string (utf8/decode buffer)))
                                            ;; Have to assume edn file with :highlights is annotation or
                                            ;; this import step becomes coupled to build-pdf-annotations-tx
                                            pdf-annotation? (some #{:highlights} (keys edn-content))
                                            with-edn-content (fn [m]
                                                               (cond-> m
                                                                 edn-content
                                                                 (assoc :edn-content edn-content)))]
                                        {:with-edn-content with-edn-content
                                         :pdf-annotation? pdf-annotation?}))))
                                  (p/catch
                                   (fn [error]
                                     (notify-user {:msg (str "Import failed to read and copy " (pr-str path) " with error:\n" (.-message error))
                                                   :level :error
                                                   :ex-data {:path path :error error}})))))]
    (when (seq asset-files)
      (<safe-async-loop read-and-copy-asset asset-files notify-user))))

(defn- insert-favorites
  "Inserts favorited pages as uuids into a new favorite page"
  [repo-or-conn favorited-ids page-id]
  (let [tx (reduce (fn [acc favorite-id]
                     (conj acc
                           (sqlite-util/block-with-timestamps
                            (merge (ldb/build-favorite-tx favorite-id)
                                   {:block/uuid (d/squuid)
                                    :db/id (or (some-> (:db/id (last acc)) dec) -1)
                                    :block/order (db-order/gen-key nil)
                                    :block/parent page-id
                                    :block/page page-id}))))
                   []
                   favorited-ids)]
    (ldb/transact! repo-or-conn tx {::imported-data? true ::new-graph? true})))

(defn- favorite-config-page-name
  "OG :favorites may be a bare name or a [[page]] ref."
  [page-name]
  (if (string? page-name)
    (page-ref/get-page-name! (string/trim page-name))
    page-name))

(defn- find-namespace-page
  "Resolve a flattened namespace page by walking parent/child after import.
   OG `foo/bar` is stored as page `bar` whose parent is `foo`."
  [db page-name]
  (let [parts (string/split page-name ns-util/namespace-char)]
    (when (next parts)
      (reduce (fn [parent part]
                (when parent
                  (some (fn [child]
                          (when (and (page-entity? child)
                                     (= (common-util/page-name-sanity-lc part)
                                        (:block/name child)))
                            child))
                        (:block/_parent parent))))
              (ldb/get-page db (first parts))
              (rest parts)))))

(defn- get-imported-favorite-page
  [db page-name]
  (let [page-name' (favorite-config-page-name page-name)]
    (or (ldb/get-page db page-name')
        (when (and (string? page-name')
                   (ns-util/namespace-page? page-name'))
          (find-namespace-page db page-name')))))

(defn- export-favorites-from-config-edn
  [conn repo config {:keys [log-fn] :or {log-fn prn}}]
  (when-let [favorites (seq (:favorites config))]
    (p/do!
     (if-let [favorited-ids
              ;; OG renames could leave the same page in :favorites under
              ;; several names (e.g. `foo` and `Foo`), so favorite each page once
              (seq (distinct
                    (keep (fn [page-name]
                            (some-> (get-imported-favorite-page @conn page-name)
                                    :block/uuid))
                          favorites)))]
       (let [page-entity (ldb/get-page @conn common-config/favorites-page-name)]
         (insert-favorites repo favorited-ids (:db/id page-entity)))
       (log-fn :no-favorites-found {:favorites favorites})))))

(defn build-doc-options
  "Builds options for use with export-doc-files and assets"
  [config options]
  (-> {:extract-options {:date-formatter (get-date-formatter config)
                         ;; Remove config keys that break importing
                         :user-config (dissoc config :property-pages/excludelist :property-pages/enabled?)
                         :filename-format (or (:file/name-format config) :legacy)
                         :verbose (:verbose options)}
       :user-config config
       :user-options (merge {:remove-inline-tags? true :convert-all-tags? true} (:user-options options))
       :import-state (new-import-state)
       :macros (or (:macros options) (:macros config))}
      (merge (select-keys options [:set-ui-state :<export-file :notify-user :<get-file-stat :<get-linked-file-stat :on-tx-report
                                   :import-watchdog :log-fn :import-timeout-ms :import-heartbeat-ms
                                   :fail-fast? :rpath-key]))))

(defn- move-top-parent-pages-to-library
  [conn repo-or-conn]
  (let [db @conn
        library-page (ldb/get-built-in-page db common-config/library-page-name)
        library-id (:block/uuid library-page)
        top-parent-pages (->> (d/datoms db :avet :block/parent)
                              (keep (fn [d]
                                      (let [child (d/entity db (:e d))
                                            parent (d/entity db (:v d))]
                                        (when (and (nil? (:block/parent parent)) (page-entity? child) (page-entity? parent))
                                          parent))))
                              (common-util/distinct-by :block/uuid)
                              ;; Class and property schemas forbid :block/parent (and
                              ;; class-page also forbids :block/order). Namespace
                              ;; children stay parented to the class/property.
                              (remove #(or (ldb/class? %) (ldb/property? %))))
        tx-data (map
                 (fn [parent]
                   {:db/id (:db/id parent)
                    :block/parent [:block/uuid library-id]
                    :block/order (db-order/gen-key)})
                 top-parent-pages)]
    (ldb/transact! repo-or-conn tx-data {::imported-data? true})))

(defn- partition-graph-files
  [*files config rpath-key]
  (let [files (common-config/remove-hidden-files *files config rpath-key)
        normalized-rpath (fn [f]
                           (some-> (get f rpath-key) path/path-normalize))
        logseq-file? #(string/starts-with? (normalized-rpath %) "logseq/")
        asset-file? #(string/starts-with? (normalized-rpath %) "assets/")
        doc-file? #(contains? #{"md" "org" "markdown" "edn"} (path/file-ext (:path %)))
        doc-files (->> files
                       (remove #(or (logseq-file? %) (asset-file? %)))
                       (filter doc-file?))]
    {:files files
     ;; Removed by the :hidden config so they can be reported instead of
     ;; silently dropped
     :hidden-files (when (seq (:hidden config))
                     (remove (set files) *files))
     :logseq-files (filter logseq-file? files)
     :asset-files (filter asset-file? files)
     :doc-files doc-files
     ;; Files outside logseq//assets/ that no importer handles, so they can be
     ;; reported instead of silently dropped
     :skipped-files (->> files
                        (remove #(or (logseq-file? %) (asset-file? %) (doc-file? %))))}))

(defn- <export-file-graph-steps
  [repo-or-conn conn config {:keys [files logseq-files asset-files doc-files]}
   <read-file <read-and-copy-asset doc-options options log-fn]
  (let [set-ui-state (or (:set-ui-state options) (constantly nil))]
    (when log-fn (log-fn "Importing" (count doc-files) "files ..."))
    (p/do!
     (import-progress! doc-options {:step :logseq-files})
     (export-logseq-files repo-or-conn logseq-files <read-file
                          (-> (select-keys options [:notify-user :<save-logseq-file])
                              (set/rename-keys {:<save-logseq-file :<save-file})))
     (import-progress! doc-options {:step :assets})
     (read-and-copy-asset-files asset-files
                                <read-and-copy-asset
                                (merge (select-keys options [:notify-user :set-ui-state :rpath-key :import-watchdog])
                                       {:assets (get-in doc-options [:import-state :assets])}))
     (import-progress! doc-options {:step :doc-files :total-files (count doc-files)})
     (export-doc-files conn doc-files <read-file (assoc doc-options :finalize-imported-graph? false))
     (exporter-finalize/set-finishing-import-ui! set-ui-state)
     (import-progress! doc-options {:step :favorites})
     (export-favorites-from-config-edn conn repo-or-conn config
                                      (cond-> {}
                                        log-fn (assoc :log-fn log-fn)))
     (import-progress! doc-options {:step :class-properties})
     (export-class-properties conn repo-or-conn)
     (import-progress! doc-options {:step :move-to-library})
     (move-top-parent-pages-to-library conn repo-or-conn)
     (import-progress! doc-options {:phase :finalize-imported-graph})
     (let [finalize-start (when log-fn (import-profile/now-ms))]
       (exporter-finalize/finalize-imported-graph! conn)
       (log-phase-ms! log-fn :finalize-imported-graph finalize-start {}))
     {:import-state (-> (:import-state doc-options)
                        (dissoc :assets))
      :files files})))

(defn export-file-graph
  "Exports a file graph into a DB graph. Files is a seq of maps with :path.
  Options include :set-ui-state, :notify-user, :log-fn, :rpath-key, :<read-file,
  :<get-file-stat, :<get-linked-file-stat, :default-config, :user-options, :<save-config-file,
  :<save-logseq-file, :<read-and-copy-asset, :import-timeout-ms,
  :import-heartbeat-ms, and :fail-fast? (default true). See export-doc-files
  for additional options."
  [repo-or-conn conn config-file *files {:keys [<read-file <read-and-copy-asset rpath-key log-fn import-timeout-ms import-heartbeat-ms verbose]
                                         :or {rpath-key :path
                                              verbose false}
                                         :as options}]
  (let [log-fn (or log-fn (when verbose println))
        watchdog (when import-timeout-ms
                   (import-profile/new-watchdog
                    {:timeout-ms import-timeout-ms
                     :heartbeat-ms import-heartbeat-ms
                     :log-fn log-fn}))
        options (cond-> options
                  log-fn (assoc :log-fn log-fn)
                  watchdog (assoc :import-watchdog watchdog))]
    (reset! gp-block/*export-to-db-graph? true)
    (swap! conn assoc :skip-store? true)
    (-> (p/let [_ (import-progress! options {:step :config :phase :read-config})
                set-ui-state (or (:set-ui-state options) (constantly nil))
                _ (set-ui-state [:graph/importing-state :step] :config)
                _ (set-ui-state [:graph/importing-state :label] :import/loading)
                _ (set-ui-state [:graph/importing-state :current-page] (get config-file rpath-key))
                config (export-config-file
                        repo-or-conn config-file <read-file
                        (-> (select-keys options [:notify-user :default-config :<save-config-file])
                            (set/rename-keys {:<save-config-file :<save-file})))
                partitioned (partition-graph-files *files config rpath-key)
                doc-options (build-doc-options config options)]
          (doseq [skipped-file (:skipped-files partitioned)]
            (swap! (get-in doc-options [:import-state :ignored-files]) conj
                   {:path (get skipped-file rpath-key) :reason :unsupported-file-format}))
          (doseq [hidden-file (:hidden-files partitioned)]
            (swap! (get-in doc-options [:import-state :ignored-files]) conj
                   {:path (get hidden-file rpath-key) :reason :hidden}))
          (<export-file-graph-steps repo-or-conn conn config partitioned
                                    <read-file <read-and-copy-asset doc-options options log-fn))
        (import-profile/with-import-watchdog watchdog)
        (p/finally (fn [_]
                     (swap! conn dissoc :skip-store?)
                     (when (storage/storage @conn)
                       (d/store @conn)
                       (swap! (:atom conn) assoc
                              :tx-tail []
                              :db-last-stored @conn))
                     (reset! gp-block/*export-to-db-graph? false)))
        (p/catch (fn [e]
                   (reset! gp-block/*export-to-db-graph? false)
                   (when-not (file-import-error? e)
                     (when-let [notify (:notify-user options)]
                       (notify {:msg (str "Import has unexpected error:\n" (error-str e))
                                :level :error
                                :ex-data {:error e}})))
                   (throw (if (file-import-error? e)
                            e
                            (file-import-error nil e))))))))
