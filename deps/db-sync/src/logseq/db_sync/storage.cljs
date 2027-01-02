(ns logseq.db-sync.storage
  (:require
   ["node:zlib" :as zlib]
   [cljs-bean.core :as bean]
   [clojure.string :as string]
   [clojure.walk :as walk]
   [datascript.core :as d]
   [datascript.storage :refer [IStorage]]
   [logseq.db-sync.checksum :as sync-checksum]
   [logseq.db-sync.common :as common]
   [logseq.db.common.normalize :as db-normalize]
   [logseq.db.common.sqlite :as common-sqlite]
   [logseq.db.frontend.schema :as db-schema]))

(def ^:private text-encoder (js/TextEncoder.))
(def ^:private text-decoder (js/TextDecoder. "utf-8" #js {:ignoreBOM true}))
(def ^:private compress-min-chars 256)

(defn- compress-text [value]
  (if (and (string? value) (>= (.-length value) compress-min-chars))
    (let [raw (.encode text-encoder value)
          deflated (zlib/deflateRawSync raw)]
      (if (< (.-byteLength deflated) (.-byteLength raw))
        (js/Uint8Array. (.-buffer deflated) (.-byteOffset deflated) (.-byteLength deflated))
        value))
    value))

(defn- decompress-text [value]
  (cond
    (or (nil? value) (string? value)) value
    (instance? js/ArrayBuffer value)
    (.decode text-decoder (zlib/inflateRawSync (js/Uint8Array. value)))
    (js/ArrayBuffer.isView value)
    (.decode text-decoder
             (zlib/inflateRawSync (js/Uint8Array. (.-buffer value) (.-byteOffset value) (.-byteLength value))))
    :else value))

(defn- duplicate-column-error?
  [error column-name]
  (let [message (-> (or (ex-message error) (some-> error .-message) (str error))
                    string/lower-case)]
    (and (string/includes? message "duplicate column")
         (string/includes? message (string/lower-case column-name)))))

(defn- ensure-tx-log-column!
  [sql column-name]
  (try
    (common/sql-exec sql (str "alter table tx_log add column " column-name " TEXT"))
    (catch :default error
      (when-not (duplicate-column-error? error column-name)
        (throw error)))))

(defn- table-column? [sql table-name column-name]
  (boolean
   (seq (common/get-sql-rows
         (common/sql-exec sql
                          (str "select name from pragma_table_info('" table-name "') where name = ?")
                          column-name)))))

(defn clear-history-tables! [sql]
  (common/sql-exec sql "delete from tx_page")
  (common/sql-exec sql "delete from history_entity_version")
  (common/sql-exec sql "delete from history_page_entity")
  (common/sql-exec sql "delete from history_parent_child")
  (common/sql-exec sql "delete from sync_meta where key in ('history-window-version', 'history-window-start-at')"))

(defn drop-history-tables! [sql]
  (common/sql-exec sql "drop table if exists tx_page")
  (common/sql-exec sql "drop table if exists history_entity_version")
  (common/sql-exec sql "drop table if exists history_page_entity")
  (common/sql-exec sql "drop table if exists history_parent_child"))

(defn- init-history-schema! [sql]
  (common/sql-exec sql
                   (str "create table if not exists tx_page ("
                        "t INTEGER not null,"
                        "page_uuid TEXT not null,"
                        "contributor INTEGER not null,"
                        "username TEXT,"
                        "primary key (t, page_uuid)"
                        ");"))
  (when-not (table-column? sql "tx_page" "contributor")
    (common/sql-exec sql "alter table tx_page add column contributor INTEGER")
    (common/sql-exec sql "update tx_page set contributor = t"))
  (when-not (table-column? sql "tx_page" "username")
    (common/sql-exec sql "alter table tx_page add column username TEXT")
    (when (table-column? sql "tx_log" "username")
      (common/sql-exec sql "update tx_page set username = (select username from tx_log where tx_log.t = tx_page.t)")))
  (common/sql-exec sql "create index if not exists tx_page_page_t on tx_page(page_uuid, t desc)")
  (common/sql-exec sql "create index if not exists tx_log_created_at on tx_log(created_at)")
  (common/sql-exec sql
                   (str "create table if not exists history_entity_version ("
                        "version INTEGER not null,"
                        "eid INTEGER not null,"
                        "uuid TEXT not null,"
                        "deleted INTEGER not null default 0,"
                        "page_uuid TEXT,"
                        "parent_uuid TEXT,"
                        "title BLOB,"
                        "block_order TEXT,"
                        "outline_excluded INTEGER not null default 0,"
                        "payload BLOB,"
                        "primary key (version, uuid)"
                        ");"))
  (common/sql-exec sql "create index if not exists history_entity_asof on history_entity_version(uuid, version desc)")
  (common/sql-exec sql
                   (str "create table if not exists history_page_entity ("
                        "page_uuid TEXT not null,"
                        "uuid TEXT not null,"
                        "first_version INTEGER not null,"
                        "primary key (page_uuid, uuid)"
                        ") without rowid;"))
  (common/sql-exec sql
                   (str "create table if not exists history_parent_child ("
                        "parent_uuid TEXT not null,"
                        "child_uuid TEXT not null,"
                        "first_version INTEGER not null,"
                        "primary key (parent_uuid, child_uuid)"
                        ") without rowid;"))
  ;; A server without history can advance the journal or replace a snapshot
  ;; without clearing the projection tables.
  (common/sql-exec sql
                   (str "insert or ignore into sync_meta (key, value)"
                        " select 'history-gap', '0' where exists (select 1 from history_entity_version)"
                        " and not exists (select 1 from sync_meta h join sync_meta t on t.value = h.value"
                        " where h.key = 'history-head' and t.key = 't')")))

(defonce ^:private unavailable-history (js/WeakSet.))

(defn- try-init-history! [sql]
  (try
    (.transaction sql #(init-history-schema! sql))
    (.delete unavailable-history sql)
    true
    (catch :default error
      (.add unavailable-history sql)
      (js/console.warn "History schema unavailable" (ex-message error))
      false)))

(defn init-schema! [sql]
  (common/sql-exec sql "create table if not exists kvs (addr INTEGER primary key, content TEXT, addresses JSON)")
  ;; Keep index walks off the much larger serialized node payloads.
  (common/sql-exec sql "create index if not exists kvs_edges on kvs(addr, addresses)")
  (common/sql-exec sql
                   (str "create table if not exists tx_log ("
                        "t INTEGER primary key,"
                        "tx TEXT not null,"
                        "created_at INTEGER"
                        ");"))
  (ensure-tx-log-column! sql "outliner_op")
  (ensure-tx-log-column! sql "tx_id")
  (common/sql-exec sql
                   (str "create table if not exists sync_meta ("
                        "key TEXT primary key,"
                        "value TEXT"
                        ");"))
  (try-init-history! sql))

(defn- select-one [sql sql-str & args]
  (first (common/get-sql-rows (apply common/sql-exec sql sql-str args))))

(defn- kvs-rows [sql query & args]
  (mapv (fn [row] [(aget row "addr") (aget row "content") (aget row "addresses")])
        (common/get-sql-rows (apply common/sql-exec sql query args))))

(defn- reachable-index-addresses-sql [use-edge-index?]
  (str "with recursive reachable(addr) as ("
       " select cast(value as integer) from json_each(?)"
       " union"
       " select cast(child.value as integer) from reachable"
       " join kvs" (when use-edge-index? " indexed by kvs_edges") " on kvs.addr = reachable.addr"
       " join json_each(kvs.addresses) as child"
       ") select addr from reachable"))

(defn- index-address [value]
  ;; OCaml DataScript writes decimal strings. CLJS DataScript writes integers.
  (let [addr (if (and (string? value) (re-matches #"[1-9][0-9]*" value))
               (js/Number value)
               value)]
    (when (and (js/Number.isSafeInteger addr) (pos? addr))
      addr)))

(defn- index-roots [metadata-content]
  (when metadata-content
    (let [{:keys [eavt aevt avet]} (common/read-transit metadata-content)
          roots (mapv index-address [eavt aevt avet])]
      (when (every? some? roots)
        (js/JSON.stringify (to-array roots))))))

(defn snapshot-index-complete?
  "Check the stored root and every reachable index address without decoding the nodes."
  [sql]
  (let [content (some-> (select-one sql "select content from kvs where addr = 0")
                        (aget "content"))
        roots (try (index-roots content)
                   (catch :default _ nil))]
    (and (some? roots)
         (nil? (select-one sql
                           (str "select reachable.addr from (" (reachable-index-addresses-sql false) ") as reachable"
                                " left join kvs as node on node.addr = reachable.addr"
                                " where node.content is null limit 1")
                           roots)))))

(defn snapshot-index
  "Capture DataScript's mutable metadata rows and the immutable node addresses they reference."
  [sql]
  (let [metadata-rows (kvs-rows sql "select addr, content, addresses from kvs where addr in (0, 1) order by addr")
        roots (index-roots (some (fn [[addr content]] (when (= addr 0) content)) metadata-rows))]
    {:metadata-rows metadata-rows
     :node-addresses (if roots
                       (mapv #(aget % "addr")
                             (common/get-sql-rows
                              (common/sql-exec sql
                                               (str "select addr from (" (reachable-index-addresses-sql false) ") order by addr")
                                               roots)))
                       [])}))

(def ^:private snapshot-node-page-sql
  ;; Walk the pinned addresses in order. The first row can exceed the budget
  ;; so snapshots with a large existing node still make progress.
  (str "select addr, content, addresses from kvs where addr in ("
       " with recursive config(addresses, max_bytes) as (values (?, ?)),"
       " page(idx, addr, byte_count) as ("
       "   values (-1, null, 0)"
       "   union all"
       "   select page.idx + 1, node.addr, page.byte_count"
       "          + length(cast(node.content as blob))"
       "          + coalesce(length(cast(node.addresses as blob)), 0) as next_byte_count"
       "   from page cross join config"
       "   join kvs as node on node.addr = json_extract(config.addresses, '$[' || (page.idx + 1) || ']')"
       "   where page.idx = -1 or next_byte_count <= config.max_bytes"
       " ) select addr from page where idx >= 0"
       ") order by addr"))

(defn snapshot-node-page [sql addresses max-bytes]
  (let [rows (kvs-rows sql snapshot-node-page-sql (js/JSON.stringify (to-array addresses)) max-bytes)]
    (when (and (seq addresses) (empty? rows))
      (throw (ex-info "Missing DataScript snapshot node" {:addr (first addresses)})))
    rows))

(defn unused-index-batches
  "Bound both the work list and the amount of data deleted in one transaction."
  [sql batch-size max-batches]
  (when-let [roots (some-> (select-one sql "select content from kvs where addr = 0")
                          (aget "content")
                          index-roots)]
    (mapv #(aget % "batch")
          (common/get-sql-rows
           (common/sql-exec sql
                            (str "select json_group_array(addr) as batch from ("
                                 " select addr, row_number() over (order by addr) as n from kvs"
                                 " where addr > 1 and addr not in (" (reachable-index-addresses-sql true) ")"
                                 " order by addr limit ?) group by (n - 1) / cast(? as integer)")
                            roots (* batch-size max-batches) batch-size)))))

(defn delete-index-batch! [sql batch]
  (common/sql-exec sql "delete from kvs where addr in (select value from json_each(?))" batch))

(defn get-meta [sql k]
  (when-let [row (select-one sql "select value from sync_meta where key = ?" (name k))]
    (aget row "value")))

(defn set-meta! [sql k v]
  (common/sql-exec sql
                   (str "insert into sync_meta (key, value) values (?, ?)"
                        " on conflict(key) do update set value = excluded.value")
                   (name k)
                   (str v)))

(defn history-ready? [sql]
  (and (or (not (.has unavailable-history sql)) (try-init-history! sql))
       (nil? (get-meta sql :history-gap))))

(defn reset-history! [sql]
  (try
    (clear-history-tables! sql)
    (catch :default error
      (set-meta! sql :history-gap 0)
      (js/console.warn "History reset failed" (ex-message error)))))

(defn get-checksum [sql]
  (get-meta sql :checksum))

(defn set-checksum! [sql checksum]
  (set-meta! sql :checksum checksum))

(defn get-t [sql]
  (let [value (get-meta sql :t)]
    (if (string? value)
      (js/parseInt value 10)
      0)))

(defn set-t! [sql t]
  (common/sql-exec sql
                   (str "insert into sync_meta (key, value) values (?, ?), ('history-head', ?)"
                        " on conflict(key) do update set value = excluded.value")
                   "t" (str t) (str t)))

(def ^:dynamic *history-writes* nil)

(defn- publish-history! [sql writes]
  (try
    (when (or (not (.has unavailable-history sql)) (try-init-history! sql))
      (.transaction sql
                    (fn []
                      (doseq [write writes] (write))
                      (common/sql-exec sql "delete from sync_meta where key = 'history-gap'"))))
    (catch :default error
      (js/console.warn "Page history unavailable" (ex-message error)))))

(defn with-sql-transaction! [sql f]
  (if *history-writes*
    (f)
    (binding [*history-writes* (volatile! [])]
      (let [result (.transaction sql f)]
        (when (seq @*history-writes*)
          (publish-history! sql @*history-writes*))
        result))))

;; Commit the gap marker with the journal. Only the separate projection
;; transaction can clear it, even if SQLite aborts that entire transaction.
(defn- defer-history! [sql t write]
  (when (or (seq @*history-writes*) (nil? (get-meta sql :history-gap)))
    (when (empty? @*history-writes*) (set-meta! sql :history-gap t))
    (vswap! *history-writes* conj write)))

;; Format 2 includes the content digest of offloaded plaintext titles.
(def ^:private checksum-format "2")

(defn verified-checksum? [sql]
  (and (= checksum-format (get-meta sql :checksum-format))
       (string? (get-checksum sql))))

(defn set-verified-checksum! [sql checksum]
  (with-sql-transaction!
    sql
    (fn []
      (set-checksum! sql checksum)
      (set-meta! sql :checksum-format checksum-format))))

(defn set-initial-checksum! [sql checksum]
  (with-sql-transaction!
    sql
    (fn []
      (let [existing-checksum (get-checksum sql)
            current-t (get-t sql)]
        (cond
          (and (some? existing-checksum)
               (not= existing-checksum checksum))
          (throw (ex-info "Cannot overwrite existing checksum with snapshot checksum"
                          {:type :db-sync/stale-snapshot-checksum
                           :existing-checksum existing-checksum
                           :snapshot-checksum checksum}))

          (and (nil? existing-checksum)
               (pos? current-t))
          (throw (ex-info "Cannot initialize checksum after tx history advanced"
                          {:type :db-sync/snapshot-checksum-after-tx-log
                           :t current-t
                           :snapshot-checksum checksum}))

          :else
          (set-verified-checksum! sql checksum))))))

(defn- outliner-op->sql [outliner-op]
  (cond
    (keyword? outliner-op) (name outliner-op)
    (string? outliner-op) outliner-op
    :else nil))

(defn- sql->outliner-op [value]
  (when (string? value)
    (keyword value)))

(defn append-tx! [sql t tx-str created-at outliner-op tx-id]
  (common/sql-exec sql
                   (str "insert into tx_log (t, tx, created_at, outliner_op, tx_id) values (?, ?, ?, ?, ?)"
                        " on conflict(t) do update set tx = excluded.tx, created_at = excluded.created_at,"
                        " outliner_op = excluded.outliner_op, tx_id = excluded.tx_id")
                   t tx-str created-at (outliner-op->sql outliner-op) (when tx-id (str tx-id))))

(defn- ref-entity-id [value]
  (cond
    (integer? value) value
    (and (map? value) (integer? (:db/id value))) (:db/id value)
    :else nil))

(defn- ref-entity-uuid [value]
  (some-> value :block/uuid str))

(defn- has-tag? [entity tag-ident]
  (some (fn [tag]
          (or (= (:db/ident tag) tag-ident)
              (= tag tag-ident)))
        (:block/tags entity)))

(defn- page-entity? [entity]
  (or (some? (:block/name entity))
      (some? (:db/ident entity))
      (has-tag? entity :logseq.class/Page)
      (has-tag? entity :logseq.class/Journal)
      (has-tag? entity :logseq.class/Tag)
      (has-tag? entity :logseq.class/Property)))

(defn- containing-page-ids [db entity-id]
  (let [entity (d/entity db entity-id)
        direct-page-id (some-> entity :block/page ref-entity-id)]
    (loop [current-id entity-id
           seen #{}
           depth 0
           pages (if (integer? direct-page-id) #{direct-page-id} #{})]
      (if (and (integer? current-id)
               (not (contains? seen current-id))
               (< depth 64))
        (if-let [entity (d/entity db current-id)]
          (let [parent-id (ref-entity-id (:block/parent entity))
                pages (if (page-entity? entity) (conj pages current-id) pages)]
            (recur parent-id (conj seen current-id) (inc depth) pages))
          pages)
        pages))))

(def ^:private ownership-ref-attrs #{:block/page :block/parent})

(defn- tx-page-uuids
  "User-page ownership touched by a raw tx report, in either direction.

  Follows entity ownership (:e and :block/page/:block/parent targets) rather than
  arbitrary references (:block/refs, :block/tags) so mentioning another page or
  tag does not pollute that referenced page's timeline with phantom versions."
  [db-before db-after tx-data]
  (let [touched (reduce
                 (fn [ids datom]
                   (let [ids (conj ids (:e datom))]
                     (if (and (integer? (:v datom))
                              (contains? ownership-ref-attrs (:a datom)))
                       (conj ids (:v datom))
                       ids)))
                 #{}
                 tx-data)
        page-ids (reduce
                  (fn [pages entity-id]
                    (reduce
                     (fn [pages db]
                       (into pages (containing-page-ids db entity-id)))
                     pages
                     [db-before db-after]))
                  #{}
                  touched)]
    (into []
          (keep (fn [page-id]
                  (let [before-page (d/entity db-before page-id)
                        after-page (d/entity db-after page-id)
                        page-uuid (or (:block/uuid after-page) (:block/uuid before-page))]
                    (when page-uuid (str page-uuid)))))
          page-ids)))

(defn- outline-excluded-entity? [entity]
  (boolean
   (and entity
        (or (some? (:logseq.property/created-from-property entity))
            (some? (:block/closed-value-property entity))))))

(defn- enrich-ref-identities
  [db pulled]
  (walk/postwalk
   (fn [x]
     (if (and (map? x) (= 1 (count x)) (some? (:db/id x)))
       (let [entity (d/entity db (:db/id x))]
         (cond-> x
           (:block/uuid entity) (assoc :block/uuid (:block/uuid entity))
           (:db/ident entity) (assoc :db/ident (:db/ident entity))))
       x))
   pulled))

(defn- temporal-property-key? [k]
  (and (keyword? k)
       (let [s (str k)]
         (or (string/starts-with? s ":logseq.property/")
             (string/starts-with? s ":user.property/")
             (string/starts-with? s ":user.property.")
             (string/starts-with? s ":plugin.property/")
             (string/starts-with? s ":plugin.property.")))))

(defn- add-property-ref-metadata
  [db pulled]
  (if (map? pulled)
    (let [refs (into []
                     (keep (fn [[k _]]
                             (when (temporal-property-key? k)
                               (when-let [uuid (:block/uuid (d/entity db [:db/ident k]))]
                                 {:db/ident k :block/uuid uuid}))))
                     pulled)]
      (cond-> pulled
        (seq refs) (assoc :logseq.temporal/property-refs refs)))
    pulled))

(defn- compact-temporal-payload
  "Strip attributes already stored in dedicated columns or transient timestamps.
   Returns nil when no extra attributes remain (plain text blocks)."
  [db eid page-uuid parent-uuid title block-order]
  (let [pulled (d/pull db '[*] eid)
        stripped (cond-> (dissoc pulled :db/id :block/uuid :block/created-at :block/updated-at)
                   (and (string? title) (= title (:block/title pulled)))
                   (dissoc :block/title)
                   (and (string? block-order) (= block-order (:block/order pulled)))
                   (dissoc :block/order)
                   (and (string? page-uuid)
                        (= page-uuid (some-> (:block/page pulled) :db/id (->> (d/entity db)) :block/uuid str)))
                   (dissoc :block/page)
                   (and (string? parent-uuid)
                        (= parent-uuid (some-> (:block/parent pulled) :db/id (->> (d/entity db)) :block/uuid str)))
                   (dissoc :block/parent))]
    (when (seq stripped)
      (common/write-transit
       (add-property-ref-metadata db (enrich-ref-identities db stripped))))))

(defn- entity-snapshot [db eid]
  (when-let [entity (when eid (d/entity db eid))]
    (when (:block/uuid entity)
      (let [page-uuid (some-> entity :block/page ref-entity-uuid)
            parent-uuid (some-> entity :block/parent ref-entity-uuid)
            title (let [t (:block/title entity)] (when (string? t) t))
            block-order (let [o (:block/order entity)] (when (string? o) o))]
        {:deleted false
         :page-uuid page-uuid
         :parent-uuid parent-uuid
         :title title
         :block-order block-order
         :outline-excluded (outline-excluded-entity? entity)
         :payload (compact-temporal-payload db eid page-uuid parent-uuid title block-order)}))))

(def ^:private deleted-snapshot
  {:deleted true
   :page-uuid nil
   :parent-uuid nil
   :title nil
   :block-order nil
   :outline-excluded false
   :payload nil})

(defn- has-entity-history? [sql entity-uuid]
  (boolean
   (select-one sql "select 1 from history_entity_version where uuid = ? limit 1" entity-uuid)))

(defn- snapshot->row [version eid entity-uuid snap]
  {:version version
   :eid eid
   :uuid entity-uuid
   :deleted (:deleted snap)
   :page-uuid (:page-uuid snap)
   :parent-uuid (:parent-uuid snap)
   :title (:title snap)
   :block-order (:block-order snap)
   :outline-excluded (:outline-excluded snap)
   :payload (:payload snap)})

(defn- entity-version-rows
  "Changed entity states at one transaction boundary, coalesced per UUID.

  Pre-existing entities emit a single lazy baseline row at version = 0 on their
  first observed change; subsequent changes only store the new state."
  [sql version db-before db-after tx-data]
  (let [by-uuid
        (reduce
         (fn [acc eid]
           (let [after-ent (d/entity db-after eid)
                 before-ent (d/entity db-before eid)
                 after-uuid (some-> after-ent :block/uuid str)
                 before-uuid (some-> before-ent :block/uuid str)
                 entity-uuid (or after-uuid before-uuid)]
             (if-not entity-uuid
               acc
               (update acc entity-uuid
                       (fn [{:keys [before-eid after-eid]}]
                         {:before-eid (if before-uuid (max (or before-eid -1) eid) before-eid)
                          :after-eid (if after-uuid (max (or after-eid -1) eid) after-eid)})))))
         {}
         (distinct (map :e tx-data)))]
    (reduce
     (fn [acc [entity-uuid {:keys [before-eid after-eid]}]]
       (let [after-snap (or (entity-snapshot db-after after-eid) deleted-snapshot)
             before-snap (entity-snapshot db-before before-eid)
             effective-before (or before-snap deleted-snapshot)]
         (if (= after-snap effective-before)
           acc
           (let [need-baseline? (and (some? before-snap)
                                     (not (has-entity-history? sql entity-uuid)))
                 after-row (assoc (snapshot->row version (or after-eid before-eid) entity-uuid after-snap)
                                  :edge-page-uuids (into [] (keep identity) [(:page-uuid after-snap) (:page-uuid before-snap)])
                                  :edge-parent-uuids (into [] (keep identity) [(:parent-uuid after-snap) (:parent-uuid before-snap)])
                                  :edge-version version)]
             (cond-> acc
               need-baseline? (conj (snapshot->row 0 before-eid entity-uuid before-snap))
               true (conj after-row))))))
     []
     by-uuid)))

(defn- insert-history-entity-versions! [sql rows]
  (doseq [{:keys [version eid uuid deleted page-uuid parent-uuid title block-order
                  outline-excluded payload edge-page-uuids edge-parent-uuids edge-version]} rows]
    (common/sql-exec sql
                     (str "insert into history_entity_version "
                          "(version, eid, uuid, deleted, page_uuid, parent_uuid, title, block_order, "
                          "outline_excluded, payload) "
                          "values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
                          "on conflict(version, uuid) do update set "
                          "eid = excluded.eid, deleted = excluded.deleted, "
                          "page_uuid = excluded.page_uuid, parent_uuid = excluded.parent_uuid, "
                          "title = excluded.title, block_order = excluded.block_order, "
                          "outline_excluded = excluded.outline_excluded, payload = excluded.payload")
                     version eid uuid (if deleted 1 0) page-uuid parent-uuid
                     (compress-text title) block-order
                     (if outline-excluded 1 0) (compress-text payload))
    (let [ev (or edge-version version)]
      (doseq [p-uuid (distinct edge-page-uuids)]
        (common/sql-exec sql
                         "insert or ignore into history_page_entity (page_uuid, uuid, first_version) values (?, ?, ?)"
                         p-uuid uuid ev))
      (doseq [par-uuid (distinct edge-parent-uuids)]
        (common/sql-exec sql
                         "insert or ignore into history_parent_child (parent_uuid, child_uuid, first_version) values (?, ?, ?)"
                         par-uuid uuid ev)))))

(defn- tx-log-entry [row]
  (cond-> {:t (aget row "t")
           :tx (aget row "tx")
           :outliner-op (sql->outliner-op (aget row "outliner_op"))}
    (some? (aget row "tx_id")) (assoc :tx-id (uuid (aget row "tx_id")))))

(defn fetch-tx-since [sql since-t]
  (mapv tx-log-entry
        (common/get-sql-rows
         (common/sql-exec sql
                          "select t, tx, outliner_op, tx_id from tx_log where t > ? order by t asc"
                          since-t))))

(defn history-retention-before [sql created-before]
  (or (some-> (select-one sql
                          (str "select case when exists (select 1 from tx_log where created_at < ?)"
                               " then (select max(t) from tx_log where created_at < ?) end as version")
                          created-before created-before)
              (aget "version"))
      0))

(defn prune-history-versions-through!
  "Expire rows <= cutoff while keeping the single latest <= cutoff row for
   entities that still have a surviving row > cutoff (their new baseline)."
  [sql cutoff-version]
  (when (and (number? cutoff-version) (pos? cutoff-version))
    (common/sql-exec
     sql
     (str "delete from history_entity_version"
          " where version <= ?"
          " and not exists ("
          "   select 1 from ("
          "     select uuid, max(version) as keep_version"
          "     from history_entity_version"
          "     where version <= ?"
          "       and uuid in (select distinct uuid from history_entity_version where version > ?)"
          "     group by uuid"
          "   ) keep"
          "   where keep.uuid = history_entity_version.uuid"
          "     and keep.keep_version = history_entity_version.version"
          " )")
     cutoff-version cutoff-version cutoff-version)
    (common/sql-exec sql "delete from tx_page where t <= ?" cutoff-version)
    (common/sql-exec sql
                     "delete from history_page_entity where not exists (select 1 from history_entity_version h where h.uuid = history_page_entity.uuid)")
    (common/sql-exec sql
                     "delete from history_parent_child where not exists (select 1 from history_entity_version h where h.uuid = history_parent_child.child_uuid)")))

(defn prune-history-before!
  "Expire Time Machine data without deleting the forward sync journal."
  [sql created-before]
  (with-sql-transaction!
   sql
   (fn []
     (let [cutoff-version (history-retention-before sql created-before)]
       (prune-history-versions-through! sql cutoff-version)))))

(def history-retention-ms (* 365 24 60 60 1000))
(def ^:private history-prune-interval-ms (* 24 60 60 1000))

(defn prune-history-if-due!
  [sql retention-ms now-ms]
  (let [last-prune (some-> (get-meta sql :history-last-prune-at) (js/parseInt 10))]
    (when (or (not (js/Number.isFinite last-prune))
              (>= (- now-ms last-prune) history-prune-interval-ms))
      (prune-history-before! sql (- now-ms retention-ms))
      (set-meta! sql :history-last-prune-at now-ms))))

(defn fetch-page-history-versions [sql page-uuid before-t min-created-at limit]
  (mapv (fn [row]
          (cond-> {:t (aget row "t")
                   :created-at (aget row "created_at")
                   :outliner-op (sql->outliner-op (aget row "outliner_op"))}
            (some? (aget row "tx_id")) (assoc :tx-id (uuid (aget row "tx_id")))
            (some? (aget row "username")) (assoc :username (aget row "username"))))
        (common/get-sql-rows
         (common/sql-exec sql
                          (str "select tx_page.t, tx_log.created_at, tx_log.outliner_op, tx_log.tx_id, tx_page.username"
                               " from tx_page join tx_log on tx_log.t = tx_page.contributor"
                               " where tx_page.page_uuid = ? and tx_page.t <= ? and tx_log.created_at >= ?"
                               " and tx_page.t >= coalesce((select min(version) from history_entity_version where version > 0), 9223372036854775807)"
                               " order by tx_page.t desc limit ?")
                          page-uuid before-t min-created-at limit))))

(defn fetch-page-baseline-version
  "Return the previous checkpoint version (or retention-before) when the page
   already existed prior to its oldest visible version."
  [sql page-uuid oldest-t retention-before]
  (when (and (number? oldest-t) (pos? oldest-t) (> oldest-t retention-before))
    (let [row (select-one sql
                          "select version, deleted from history_entity_version where uuid = ? order by version asc limit 1"
                          page-uuid)]
      (when (or (nil? row)
                (and (< (aget row "version") oldest-t)
                     (= 0 (aget row "deleted"))))
        (or (some-> (select-one sql "select max(t) as prev_t from tx_page where t < ?" oldest-t)
                    (aget "prev_t"))
            retention-before)))))

(def ^:private projection-columns
  "version, eid, uuid, deleted, page_uuid, parent_uuid, title, block_order, outline_excluded, payload")

(def ^:private projection-columns-h
  "h.version, h.eid, h.uuid, h.deleted, h.page_uuid, h.parent_uuid, h.title, h.block_order, h.outline_excluded, h.payload")

(defn- projection-row-wire [row]
  {:version (aget row "version")
   :eid (aget row "eid")
   :uuid (aget row "uuid")
   :deleted (not= 0 (aget row "deleted"))
   :page-uuid (aget row "page_uuid")
   :parent-uuid (aget row "parent_uuid")
   :title (decompress-text (aget row "title"))
   :block-order (aget row "block_order")
   :outline-excluded (aget row "outline_excluded")
   :payload (decompress-text (aget row "payload"))})

(def ^:private frontier-cte-sql
  (str "select ? "
       "union "
       "select uuid from history_page_entity where page_uuid = ? "
       "union "
       "select child_uuid from history_parent_child where parent_uuid = ? "
       "union "
       "select e.child_uuid from frontier f cross join history_parent_child e "
       "where e.parent_uuid = f.uuid"))

(defn- row-wire-bytes [row]
  ;; Count escaped UTF-8 JSON plus the row separator, not UTF-16 code units.
  (inc (.-byteLength (.encode text-encoder (js/JSON.stringify (bean/->js row))))))

(defn- fetch-carry-in-rows [sql page-uuid after-version upper-version]
  (if (not (pos? after-version))
    []
    (mapv projection-row-wire
          (common/get-sql-rows
           (common/sql-exec
            sql
            (str "with recursive "
                 "old_frontier(uuid) as ("
                 "  select ? "
                 "  union "
                 "  select uuid from history_page_entity where page_uuid = ? and first_version <= ? "
                 "  union "
                 "  select child_uuid from history_parent_child where parent_uuid = ? and first_version <= ? "
                 "  union "
                 "  select e.child_uuid from old_frontier f cross join history_parent_child e "
                 "  where e.parent_uuid = f.uuid and e.first_version <= ?"
                 "), "
                 "new_frontier(uuid) as ("
                 "  select ? "
                 "  union "
                 "  select uuid from history_page_entity where page_uuid = ? and first_version <= ? "
                 "  union "
                 "  select child_uuid from history_parent_child where parent_uuid = ? and first_version <= ? "
                 "  union "
                 "  select e.child_uuid from new_frontier f cross join history_parent_child e "
                 "  where e.parent_uuid = f.uuid and e.first_version <= ?"
                 "), "
                 "joined(uuid) as (select uuid from new_frontier except select uuid from old_frontier union select ?), "
                 "latest as ("
                 "  select h.uuid, max(h.version) as version "
                 "  from joined j cross join history_entity_version h "
                 "  where h.uuid = j.uuid and h.version <= ? "
                 "  group by h.uuid"
                 ") "
                 "select " projection-columns-h " from latest m "
                 "cross join history_entity_version h "
                 "where h.uuid = m.uuid and h.version = m.version "
                 "order by h.version asc, h.uuid asc")
            page-uuid page-uuid after-version page-uuid after-version after-version
            page-uuid page-uuid upper-version page-uuid upper-version upper-version
            page-uuid after-version)))))

(def ^:private default-projection-page-limit 512)
(def ^:private default-projection-page-max-bytes (* 1536 1024))
;; Response keys, page UUID, boolean and four numeric cursors.
(def ^:private projection-envelope-bytes 256)

(defn fetch-page-projection-page
  "Fetch bounded page-projection rows after `after-version`, stopping only at version
   boundaries (>= 1) so a single transaction is never split and cursors always advance."
  ([sql page-uuid after-version head-version]
   (fetch-page-projection-page sql page-uuid after-version head-version {}))
  ([sql page-uuid after-version head-version {:keys [limit max-bytes]}]
   (let [limit (max 1 (or limit default-projection-page-limit))
         max-bytes (max 4096 (or max-bytes default-projection-page-max-bytes))
         min-version (if (pos? after-version) (inc after-version) 0)
         raw-rows (mapv projection-row-wire
                        (common/get-sql-rows
                         (common/sql-exec
                          sql
                          (str "with recursive frontier(uuid) as (" frontier-cte-sql ") "
                               "select " projection-columns " from history_entity_version "
                               "where version >= ? and uuid in (select uuid from frontier) "
                               "order by version asc, uuid asc limit ?")
                          page-uuid page-uuid page-uuid min-version (inc limit))))
         overflowed-count? (> (count raw-rows) limit)
         candidates (if overflowed-count? (subvec raw-rows 0 limit) raw-rows)
         upper (if overflowed-count? (:version (peek candidates)) head-version)
         carry-in (fetch-carry-in-rows sql page-uuid after-version upper)
         {:keys [kept truncated?]}
         (loop [idx 0
                byte-count (transduce (map row-wire-bytes) + projection-envelope-bytes carry-in)
                acc []]
           (if (>= idx (count candidates))
             {:kept acc :truncated? overflowed-count?}
             (let [row (nth candidates idx)
                   next-bytes (+ byte-count (row-wire-bytes row))]
               (if (and (pos? idx) (> next-bytes max-bytes))
                 {:kept acc :truncated? true}
                 (recur (inc idx) next-bytes (conj acc row))))))
         last-ver (when (seq kept) (:version (peek kept)))
         next-overflow-row (when (and truncated? (< (count kept) (count raw-rows)))
                             (nth raw-rows (count kept)))
         split-last-version? (and truncated?
                                  (some? last-ver)
                                  (some? next-overflow-row)
                                  (= last-ver (:version next-overflow-row)))
         ;; Never return next-after = 0; page boundaries are always at version >= 1.
         trimmed (when (and split-last-version? (pos? last-ver))
                   (into [] (take-while #(< (:version %) last-ver)) kept))
         trimmed-last-ver (when (seq trimmed) (:version (peek trimmed)))
         {:keys [page-rows has-more next-after]}
         (cond
           (not truncated?)
           {:page-rows kept :has-more false :next-after head-version}

           (and (not split-last-version?) (pos? last-ver))
           {:page-rows kept :has-more true :next-after last-ver}

           (and (seq trimmed) (pos? trimmed-last-ver))
           {:page-rows trimmed :has-more true :next-after trimmed-last-ver}

           :else
           (let [target-ver (if (pos? last-ver)
                              last-ver
                              (or (some-> (select-one
                                           sql
                                           (str "with recursive frontier(uuid) as (" frontier-cte-sql ") "
                                                "select min(version) as v from history_entity_version "
                                                "where version > 0 and uuid in (select uuid from frontier)")
                                           page-uuid page-uuid page-uuid)
                                          (aget "v"))
                                  head-version))
                 full-rows (mapv projection-row-wire
                                 (common/get-sql-rows
                                  (common/sql-exec
                                   sql
                                   (str "with recursive frontier(uuid) as (" frontier-cte-sql ") "
                                        "select " projection-columns " from history_entity_version "
                                        "where version >= ? and version <= ? and uuid in (select uuid from frontier) "
                                        "order by version asc, uuid asc")
                                   page-uuid page-uuid page-uuid min-version target-ver)))
                 more? (boolean
                        (select-one
                         sql
                         (str "with recursive frontier(uuid) as (" frontier-cte-sql ") "
                              "select 1 from history_entity_version "
                              "where version > ? and uuid in (select uuid from frontier) limit 1")
                         page-uuid page-uuid page-uuid target-ver))]
             {:page-rows full-rows
              :has-more more?
              :next-after (if more? target-ver head-version)}))
         ;; A shorter page must not import entities that move in on a later page.
         carried (if (= next-after upper)
                   carry-in
                   (fetch-carry-in-rows sql page-uuid after-version next-after))]
     {:rows (into carried page-rows)
      :has-more has-more
      :next-after next-after})))

(defn fetch-page-projection-rows [sql page-uuid after-version]
  (let [head (get-t sql)]
    (loop [cursor after-version
           acc []]
      (let [{:keys [rows has-more next-after]}
            (fetch-page-projection-page sql page-uuid cursor head)
            collected (into acc rows)]
        (if (and has-more (> next-after cursor))
          (recur next-after collected)
          collected)))))

(defn fetch-entity-projection-rows [sql uuids after-version]
  (let [uuids-json (js/JSON.stringify (clj->js uuids))]
    (if (pos? after-version)
      (mapv projection-row-wire
            (common/get-sql-rows
             (common/sql-exec
              sql
              (str "with req(uuid) as (select value from json_each(?)), "
                   "carry as ("
                   "  select h.uuid, max(h.version) as version "
                   "  from req r cross join history_entity_version h "
                   "  where h.uuid = r.uuid and h.version <= ? "
                   "  group by h.uuid"
                   ") "
                   "select " projection-columns-h " from carry c "
                   "cross join history_entity_version h "
                   "where h.uuid = c.uuid and h.version = c.version "
                   "union all "
                   "select " projection-columns " from history_entity_version "
                   "where version > ? and uuid in (select uuid from req) "
                   "order by 1 asc, 3 asc")
              uuids-json after-version after-version)))
      (mapv projection-row-wire
            (common/get-sql-rows
             (common/sql-exec
              sql
              (str "select " projection-columns " from history_entity_version "
                   "where uuid in (select value from json_each(?)) "
                   "order by version asc, uuid asc")
              uuids-json))))))

(defn fetch-tx-receipts [sql through tx-ids]
  (if (zero? through)
    []
    ;; Build the covering index on demand. Snapshot repair needs receipt
    ;; positions without reading or decoding any journal payloads.
    (do
      (common/sql-exec sql "create index if not exists tx_log_receipts on tx_log(tx_id, t) where tx_id is not null")
      (into []
            (keep (fn [row]
                    (when-some [t (aget row "t")]
                      {:tx-id (aget row "tx_id") :t t})))
            (common/get-sql-rows
             (common/sql-exec sql
                              (str "select ids.value as tx_id, ("
                                   "select max(t) from tx_log where tx_id = ids.value and t <= ?"
                                   ") as t from json_each(?) as ids")
                              through (js/JSON.stringify (clj->js tx-ids))))))))

(def ^:private tx-page-sql
  ;; Bound the prefix in SQLite before copying its payloads into JavaScript.
  ;; Always return the first row so a single large entry can make progress.
  (str "select t, tx, outliner_op, tx_id from tx_log where t in ("
       " with recursive page(t, byte_count, row_count) as ("
       "   values (?, 0, 0)"
       "   union all"
       "   select next.t, page.byte_count + length(cast(next.tx as blob)), page.row_count + 1"
       "   from page join tx_log as next on next.t = ("
       "     select t from tx_log where t > page.t order by t limit 1)"
       "   where next.t <= ? and page.row_count < ?"
       "     and (page.row_count = 0 or page.byte_count + length(cast(next.tx as blob)) <= ?)"
       " ) select t from page where row_count > 0"
       ") order by t"))

(defn fetch-tx-page [sql since-t head-t]
  (let [rows (common/get-sql-rows (common/sql-exec sql tx-page-sql since-t head-t 128 (* 1024 1024)))
        entries (mapv tx-log-entry rows)
        {last-t :t last-id :tx-id} (peek entries)
        split-id? (and last-id (< last-t head-t)
                       (= (str last-id)
                          (some-> (select-one sql
                                              "select tx_id from tx_log where t > ? and t <= ? order by t limit 1"
                                              last-t head-t)
                                  (aget "tx_id"))))]
    (if split-id?
      ;; One accepted upload can span several journal rows. Its trailing
      ;; run acts as a receipt only on the page that finishes that run.
      (let [split-start (- (count entries) (count (take-while #(= last-id (:tx-id %)) (rseq entries))))]
        (into (subvec entries 0 split-start) (map #(dissoc % :tx-id)) (subvec entries split-start)))
      entries)))

(defn- upsert-addr-content! [sql data]
  (doseq [item data]
    (common/sql-exec sql
                     (str "insert into kvs (addr, content, addresses) values (?, ?, ?)"
                          " on conflict(addr) do update set content = excluded.content, addresses = excluded.addresses")
                     (aget item "addr")
                     (aget item "content")
                     (aget item "addresses"))))

(defn- restore-data-from-addr [sql addr]
  (when-let [row (select-one sql "select content, addresses from kvs where addr = ?" addr)]
    (let [{:keys [content addresses]} (bean/->clj row)
          addresses (when addresses (js/JSON.parse addresses))
          data (common/read-transit content)]
      (if (and addresses (map? data))
        (assoc data :addresses addresses)
        data))))

(defn- raise-address-high-water!
  "DataScript hands out node addresses from a counter that a restore sets from the
  root's :max-addr. A store interrupted after some node rows were written but
  before the root was, leaves rows above that :max-addr; a fresh process would
  then give new nodes those addresses and overwrite rows the restored indexes
  may read (logseq/db-test#1525). Start the counter above every stored row."
  [sql]
  (when-let [max-stored (some-> (select-one sql "select max(addr) as m from kvs") (aget "m"))]
    (when (number? max-stored)
      (vswap! @#'datascript.storage/*max-addr max max-stored))))

(defn new-sqlite-storage [sql]
  (reify IStorage
    (-store [_ addr+data-seq _delete-addrs]
      (let [data (map
                  (fn [[addr data]]
                    (let [data' (if (map? data) (dissoc data :addresses) data)
                          addresses (when (map? data)
                                      (when-let [addresses (:addresses data)]
                                        (js/JSON.stringify (bean/->js addresses))))]
                      #js {"addr" addr
                           "content" (common/write-transit data')
                           "addresses" addresses}))
                  addr+data-seq)]
        ;; one transaction: an interrupted store leaves no part of itself on disk
        (with-sql-transaction! sql #(upsert-addr-content! sql data))))
    (-restore [_ addr]
      (restore-data-from-addr sql addr))))

(def ^:private asset-deletion-prefix "delete-asset:")
(def ^:private asset-deletion-at-prefix "delete-asset-at:")

;; Match the client's 30-day recycle retention. Permanently deleting the object
;; immediately can race undo/restoration of the asset block and leave replicated
;; remote metadata pointing at a missing object.
(def ^:private asset-delete-grace-ms 2592000000)

(defn- queue-asset-deletions! [sql db-before tx-data]
  ;; Journal cleanup in the same SQLite transaction as the deletion. Moving
  ;; a block to the recycle bin keeps its UUID and therefore its file.
  (let [queued-at (str (common/now-ms))]
    (doseq [datom tx-data
            :when (and (= :block/uuid (:a datom)) (not (:added datom)))
            :let [asset-type (:logseq.property.asset/type (d/entity db-before (:e datom)))]
            :when (and (uuid? (:v datom)) (string? asset-type)
                       (re-matches #"[^/\\]+" asset-type))]
      (set-meta! sql (str asset-deletion-prefix (:v datom)) asset-type)
      (set-meta! sql (str asset-deletion-at-prefix (:v datom)) queued-at))))

(defn pending-asset-deletions [sql now-ms]
  (let [rows (common/sql-exec sql
                              (str "select d.key as key, d.value as value, a.value as queued_at from sync_meta d "
                                   "left join sync_meta a on a.key = ? || substr(d.key, ?) "
                                   "where d.key glob ? and cast(coalesce(a.value, '0') as integer) <= ? "
                                   "order by cast(coalesce(a.value, '0') as integer), d.key limit 16")
                              asset-deletion-at-prefix
                              (inc (count asset-deletion-prefix))
                              (str asset-deletion-prefix "*")
                              (- now-ms asset-delete-grace-ms))]
    (mapv (fn [row]
            [(uuid (subs (aget row "key") (count asset-deletion-prefix)))
             (aget row "value")
             (aget row "queued_at")])
          (common/get-sql-rows rows))))

(defn complete-asset-deletions! [sql deletions]
  (with-sql-transaction!
    sql
    (fn []
      ;; Bucket I/O can overlap a restore and another deletion of the same UUID.
      ;; Only acknowledge the journal entry selected by this drain.
      (doseq [[id ext queued-at] deletions
              :let [key (str asset-deletion-prefix id)
                    at-key (str asset-deletion-at-prefix id)]
              :when (and (= queued-at (get-meta sql at-key))
                         (= ext (get-meta sql key)))]
        (common/sql-exec sql "delete from sync_meta where key in (?, ?)" key at-key)))))

(def history-checkpoint-interval-ms (* 5 60 1000))

(defn open-version [sql]
  (if-let [value (get-meta sql :history-window-version)] (js/parseInt value 10) 0))

(defn- record-history! [sql t created-at {:keys [db-before db-after tx-data tx-meta]}]
  (prune-history-if-due! sql history-retention-ms created-at)
  (let [prev (open-version sql)
        start (some-> (get-meta sql :history-window-start-at) (js/parseInt 10))
        version (if (and (pos? prev) (< prev t) (number? start)
                         (<= 0 (- created-at start)) (< (- created-at start) history-checkpoint-interval-ms))
                  prev t)
        rows (entity-version-rows sql version db-before db-after tx-data)]
    (when (seq rows)
      (when (= version t)
        (set-meta! sql :history-window-version version)
        (set-meta! sql :history-window-start-at created-at))
      (doseq [page (distinct (tx-page-uuids db-before db-after tx-data))]
        (common/sql-exec sql
                         (str "insert into tx_page (t, page_uuid, contributor, username) values (?, ?, ?, ?)"
                              " on conflict(t, page_uuid) do update set contributor = excluded.contributor,"
                              " username = excluded.username")
                         version page t (:username tx-meta)))
      (insert-history-entity-versions! sql rows))))

(defn- append-tx-for-tx-report
  [sql {:keys [db-after db-before tx-data tx-meta] :as tx-report}]
  (when-not (or (:db-sync/skip-tx-log? tx-meta)
                (empty? tx-data))
    (let [created-at (common/now-ms)
          normalized-data (->> tx-data
                               (db-normalize/normalize-tx-data db-after db-before)
                               vec)
          tx-str (common/write-transit normalized-data)]
      (with-sql-transaction!
        sql
        (fn []
          (let [new-t (inc (get-t sql))]
            (append-tx! sql new-t tx-str created-at (:outliner-op tx-meta) (:tx-id tx-meta))
            (defer-history! sql new-t #(record-history! sql new-t created-at tx-report))
            (queue-asset-deletions! sql db-before tx-data)
            (set-t! sql new-t)
            ;; The report describes the graph mutation, including datoms
            ;; omitted or rewritten for transport.
            (let [previous (get-checksum sql)
                  checksum (sync-checksum/update-checksum previous tx-report)]
              (if (nil? previous)
                (set-verified-checksum! sql checksum)
                (set-checksum! sql checksum)))))))))

(defn- listen-db-updates!
  [sql conn]
  (d/listen! conn ::listen-db-updates
             (fn [tx-report]
               (append-tx-for-tx-report sql tx-report))))

(defn open-conn [sql]
  (init-schema! sql)
  (raise-address-high-water! sql)
  (let [conn (common-sqlite/get-storage-conn (new-sqlite-storage sql) db-schema/schema)]
    (listen-db-updates! sql conn)
    conn))
