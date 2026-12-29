(ns frontend.worker.db-sync-sim-test
  (:require [cljs.test :refer [async deftest is testing use-fixtures]]
            [clojure.data :as data]
            [clojure.set :as set]
            [clojure.string :as string]
            [datascript.core :as d]
            [frontend.common.crypt :as crypt]
            [frontend.db.conn :as db-conn]
            [frontend.state :as state]
            [frontend.test.noise :as test-noise]
            [frontend.worker.handler.page :as worker-page]
            [frontend.worker.pipeline :as worker-pipeline]
            [frontend.worker.state :as worker-state]
            [frontend.worker.sync :as db-sync]
            [frontend.worker.sync.apply-txs :as sync-apply]
            [frontend.worker.sync.client-op :as client-op]
            [frontend.worker.sync.crypt :as sync-crypt]
            [frontend.worker.undo-redo :as undo-redo]
            [logseq.db :as ldb]
            [logseq.db-sync.checksum :as sync-checksum]
            [logseq.db-sync.node.storage :as sync-node-storage]
            [logseq.db-sync.storage :as sync-storage]
            [logseq.db-sync.worker.handler.sync :as sync-handler]
            [logseq.db.common.normalize :as db-normalize]
            [logseq.db.sqlite.util :as sqlite-util]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.op :as outliner-op]
            [promesa.core :as p]))

(def ^:private repo-a "db-sync-sim-repo-a")
(def ^:private repo-b "db-sync-sim-repo-b")
(def ^:private repo-c "db-sync-sim-repo-c")
(def ^:private base-page-title "Home")
(def ^:private default-seed 1337)

(use-fixtures :once (test-noise/mute-console-fixture ::db-sync-sim-test))

(defn- new-client-ops-db
  []
  (let [Database (js/require "better-sqlite3")
        db (new Database ":memory:")]
    (client-op/ensure-sqlite-schema! db)
    db))

(defn- create-remote-conn
  "A client graph that syncs, marked as upload and download mark it. The stored
  checksum is kept only on such a graph."
  []
  (doto (db-test/create-conn)
    (d/transact! [(ldb/kv :logseq.kv/graph-remote? true)])))

(defn- env-seed []
  (try
    (when (exists? js/process)
      (when-let [raw (.. js/process -env -DB_SYNC_SIM_SEED)]
        (let [parsed (js/parseInt raw 10)]
          (when-not (js/isNaN parsed) parsed))))
    (catch :default _ nil)))

(defn- make-rng [seed]
  (let [state (atom seed)]
    (fn []
      (let [next (mod (+ (* 1664525 @state) 1013904223) 4294967296)]
        (reset! state next)
        (/ next 4294967296)))))

(defn- rand-int! [rng n]
  (int (js/Math.floor (* (rng) n))))

(defn- rand-nth! [rng coll]
  (when (seq coll)
    (nth coll (rand-int! rng (count coll)))))

(defn- byte->hex [n]
  (let [s (.toString n 16)]
    (if (= 1 (count s))
      (str "0" s)
      s)))

(defn- rng-uuid [rng]
  (let [payload (vec (repeatedly 16 #(rand-int! rng 256)))
        payload (-> payload
                    (assoc 6 (bit-or 0x40 (bit-and (nth payload 6) 0x0f)))
                    (assoc 8 (bit-or 0x80 (bit-and (nth payload 8) 0x3f))))
        hexes (map byte->hex payload)
        uuid-str (str (apply str (take 4 hexes)) "-"
                      (apply str (take 2 (drop 4 hexes))) "-"
                      (apply str (take 2 (drop 6 hexes))) "-"
                      (apply str (take 2 (drop 8 hexes))) "-"
                      (apply str (drop 10 hexes)))]
    (uuid uuid-str)))

(defn- record-meta! [history meta]
  (swap! history conj (assoc meta :type :meta)))

(defn- report-history! [seed history extra]
  (prn :db-sync-sim-repro (cond-> {:seed seed :history @history}
                            extra (assoc :extra extra))))

(defn- install-invalid-tx-repro!
  [seed history]
  (let [prev @ldb/*transact-invalid-callback
        repro (atom nil)
        handler (fn [tx-report errors]
                  (let [payload {:type :invalid-tx
                                 :tx-meta (:tx-meta tx-report)
                                 :tx-data (:tx-data tx-report)
                                 :errors errors}]
                    (reset! repro payload)
                    (report-history! seed history payload)))]
    (reset! ldb/*transact-invalid-callback handler)
    {:repro repro
     :restore (fn [] (reset! ldb/*transact-invalid-callback prev))}))

(declare op-runs assert-synced-attrs! assert-no-invalid-tx! active-block-uuids block-attr-map checksum-entity-map run-ops!)

(deftest ^:long rng-uuid-deterministic-test
  (testing "rng-uuid produces stable sequences for the same seed"
    (let [rng-a (make-rng 42)
          rng-b (make-rng 42)
          rng-c (make-rng 43)
          seq-a (repeatedly 3 #(rng-uuid rng-a))
          seq-b (repeatedly 3 #(rng-uuid rng-b))
          seq-c (repeatedly 3 #(rng-uuid rng-c))]
      (is (= seq-a seq-b))
      (is (not= seq-a seq-c)))))

(deftest ^:long invalid-tx-repro-callback-test
  (testing "invalid tx callback captures sim repro payload"
    (let [seed 7
          history (atom [{:type :op :op :create-page}])
          tx-report {:tx-meta {:db-sync-sim true}
                     :tx-data [[:db/add 1 :block/title "oops"]]}
          errors [{:entity-map {:block/title "oops"}
                   :errors {:block/page ["missing required key"]}}]
          {:keys [repro restore]} (install-invalid-tx-repro! seed history)]
      (try
        ((deref ldb/*transact-invalid-callback) tx-report errors)
        (is (= {:type :invalid-tx
                :tx-meta {:db-sync-sim true}
                :tx-data [[:db/add 1 :block/title "oops"]]
                :errors errors}
               @repro))
        (finally
          (restore))))))

(defn- listen-sim! [repo conn]
  (let [key (keyword "db-sync-sim" repo)]
    (d/listen! conn key
               (fn [tx-report]
                 (let [tx-report' (-> tx-report
                                      (assoc-in [:tx-meta :client-id] (:client-id (state/get-state)))
                                      (update-in [:tx-meta :local-tx?]
                                                 (fn [local-tx?]
                                                   (if (nil? local-tx?)
                                                     true
                                                     local-tx?))))]
                   (db-sync/enqueue-local-tx! repo tx-report'))))))

(defn- with-test-repos
  [repo->conns f]
  (let [worker-db-prev @worker-state/*datascript-conns
        ops-prev @worker-state/*client-ops-conns
        db-prev @db-conn/conns
        apply-history-action-prev @undo-redo/*apply-history-action!
        listeners (atom [])]
    (reset! worker-state/*datascript-conns (into {} (map (fn [[repo {:keys [conn]}]]
                                                           [repo conn])
                                                         repo->conns)))
    (reset! db-conn/conns (into {} (map (fn [[repo {:keys [conn]}]]
                                          [repo conn])
                                        repo->conns)))
    (reset! worker-state/*client-ops-conns (into {} (map (fn [[repo {:keys [ops-conn]}]]
                                                           [repo ops-conn])
                                                         repo->conns)))
    (doseq [[repo _] repo->conns]
      (undo-redo/clear-history! repo))
    (reset! undo-redo/*apply-history-action! sync-apply/apply-history-action!)
    (doseq [[repo {:keys [conn ops-conn]}] repo->conns]
      (when ops-conn
        (let [key (keyword "db-sync-sim" repo)]
          (listen-sim! repo conn)
          (swap! listeners conj [conn key]))))
    (try
      (f)
      (finally
        (doseq [[conn key] @listeners]
          (d/unlisten! conn key))
        (doseq [[_ {:keys [ops-conn]}] repo->conns]
          (when (and (fn? (some-> ops-conn .-close)) (.-open ops-conn))
            (.close ops-conn)))
        (reset! worker-state/*datascript-conns worker-db-prev)
        (reset! worker-state/*client-ops-conns ops-prev)
        (reset! db-conn/conns db-prev)
        (doseq [[repo _] repo->conns]
          (undo-redo/clear-history! repo))
        (reset! undo-redo/*undo-ops {})
        (reset! undo-redo/*redo-ops {})
        (reset! undo-redo/*apply-history-action! apply-history-action-prev)))))

(defn- make-client [repo]
  {:repo repo
   :graph-id nil
   :asset-queue (atom (p/resolved nil))
   :inflight (atom [])})

(defn- page? [ent]
  (ldb/page? ent))

(defn- ensure-base-page! [conn base-uuid]
  (when-not (d/entity @conn [:block/uuid base-uuid])
    (worker-page/create! conn base-page-title :uuid base-uuid)))

(defn- create-page! [conn title uuid]
  ;; (prn :debug :create-page :title title :uuid uuid)
  (worker-page/create! conn title :uuid uuid))

(defn- delete-page! [conn uuid]
  ;; (prn :debug :delete-page :title (:block/title (d/entity @conn [:block/uuid uuid])) :uuid uuid)
  (worker-page/delete! conn uuid))

(defn- create-block! [conn parent title uuid]
  ;; (prn :debug :create-block :parent (:db/id parent) (:block/uuid parent) :parent-title (:block/title parent) :title title :uuid uuid)
  (outliner-core/insert-blocks! conn
                                [{:block/title title
                                  :block/uuid uuid}]
                                parent
                                {:sibling? false
                                 :keep-uuid? true}))

(defn- update-title! [conn uuid new-title]
  ;; (prn :debug :update-title uuid :from (:block/title (d/entity @conn [:block/uuid uuid])) :to new-title)
  (outliner-core/save-block! conn
                             {:block/uuid uuid
                              :block/title new-title}))

(defn- move-block! [conn block parent]
  (let [block (d/entity @conn [:block/uuid (:block/uuid block)])
        parent (d/entity @conn [:block/uuid (:block/uuid parent)])]
    (when (and block parent)
      ;; (prn :debug :move (:db/id block) (:block/uuid block) (:block/title block)
      ;;      :to (:db/id parent) (:block/uuid parent) (:block/title parent))
      (outliner-core/move-blocks! conn [block] parent {:sibling? false}))))

(defn- delete-block! [conn uuid]
  (when-let [block (d/entity @conn [:block/uuid uuid])]
    ;; (prn :debug :delete-block! (:db/id block) (:block/uuid block) (:block/title block))
    (outliner-core/delete-blocks! conn [block] {})))

(defn- block-id->uuid
  [db block-id]
  (cond
    (uuid? block-id)
    block-id

    (and (vector? block-id) (= :block/uuid (first block-id)))
    (second block-id)

    (number? block-id)
    (or (some-> (d/entity db block-id) :block/uuid)
        block-id)

    :else
    block-id))

(defn- property-id->ident
  [db property-id]
  (cond
    (qualified-keyword? property-id)
    property-id

    (number? property-id)
    (or (some-> (d/entity db property-id) :db/ident)
        property-id)

    :else
    property-id))

(defn- normalize-op-block-ids
  [db [op args :as op-entry]]
  (let [id (fn [v] (block-id->uuid db v))
        property-id (fn [v] (property-id->ident db v))
        ids (fn [vs] (mapv id vs))]
    (case op
      :save-block
      (let [[block opts] args
            block' (cond-> block
                     (and (map? block)
                          (uuid? (:db/id block)))
                     ((fn [m]
                        (cond-> (dissoc m :db/id)
                          (nil? (:block/uuid m))
                          (assoc :block/uuid (:db/id m)))))
                     (and (map? block)
                          (nil? (:block/uuid block))
                          (number? (:db/id block)))
                     (assoc :block/uuid (id (:db/id block))))]
        [op [block' opts]])

      :insert-blocks
      [op [(first args) (id (second args)) (nth args 2)]]

      :apply-template
      [op [(id (first args)) (id (second args)) (nth args 2)]]

      :delete-blocks
      [op [(ids (first args)) (second args)]]

      :move-blocks
      [op [(ids (first args)) (id (second args)) (nth args 2)]]

      :move-blocks-up-down
      [op [(ids (first args)) (second args)]]

      :indent-outdent-blocks
      [op [(ids (first args)) (second args) (nth args 2)]]

      :set-block-property
      [op [(id (first args)) (property-id (second args)) (nth args 2)]]

      :remove-block-property
      [op [(id (first args)) (property-id (second args))]]

      :delete-property-value
      [op [(id (first args)) (property-id (second args)) (nth args 2)]]

      :create-property-text-block
      [op [(some-> (first args) id) (property-id (second args)) (nth args 2) (nth args 3)]]

      :batch-set-property
      [op [(ids (first args)) (property-id (second args)) (nth args 2) (nth args 3)]]

      :batch-remove-property
      [op [(ids (first args)) (property-id (second args))]]

      :batch-delete-property-value
      [op [(ids (first args)) (property-id (second args)) (nth args 2)]]

      :class-add-property
      [op [(id (first args)) (property-id (second args))]]

      :class-remove-property
      [op [(id (first args)) (property-id (second args))]]

      :upsert-property
      [op [(some-> (first args) property-id) (second args) (nth args 2)]]

      :upsert-closed-value
      [op [(property-id (first args)) (second args)]]

      :delete-closed-value
      [op [(property-id (first args)) (id (second args))]]

      :add-existing-values-to-closed-values
      [op [(property-id (first args)) (second args)]]

      op-entry)))

(defn- apply-ops!
  [conn ops opts]
  (outliner-op/apply-ops! conn
                          (mapv #(normalize-op-block-ids @conn %) ops)
                          opts))

(defn- existing-entities
  [db uuids]
  (->> uuids
       (keep (fn [uuid] (d/entity db [:block/uuid uuid])))))

(defn- existing-blocks
  [db uuids]
  (->> (existing-entities db uuids)
       (remove page?)))

(defn- make-server []
  (atom {:t 0
         :txs []
         :conn (db-test/create-conn)}))

(defn- server-pull [server since]
  (let [{:keys [txs]} @server]
    (->> (filter (fn [{:keys [t]}] (> t since)) txs)
         (mapv :tx))))

;; Apply the same sanitization as the sync worker and capture the resulting
;; journal, including repairs made on the server.
(defn- worker-upload! [server t-before entries]
  (let [{:keys [t conn]} @server]
    (if (not= t-before t)
      {:accepted? false :t t}
      (do
        (d/listen! conn ::worker-journal
                   (fn [{:keys [db-before db-after tx-data]}]
                     (let [tx (vec (db-normalize/normalize-tx-data db-after db-before tx-data))
                           next-t (inc (:t @server))]
                       (swap! server #(-> % (assoc :t next-t) (update :txs conj {:t next-t :tx tx}))))))
        (try
          (doseq [{:keys [tx-data outliner-op]} entries]
            (#'sync-handler/apply-tx-entry!
             conn {:tx (sqlite-util/write-transit-str tx-data) :outliner-op outliner-op}))
          (finally (d/unlisten! conn ::worker-journal)))
        {:accepted? true :t (:t @server)}))))

(defn- server-upload! [server t-before tx-entries]
  (let [accepted? (atom false)]
    (swap! server
           (fn [{:keys [t] :as state}]
             (if (not= t t-before)
               state
               (do
                 (reset! accepted? true)
                 (reduce
                  (fn [{:keys [t txs conn] :as state} tx-entry]
                    (let [tx-data (:tx-data tx-entry)
                          {:keys [db-before db-after tx-data]}
                          (try
                            (ldb/transact! conn tx-data {:op :apply-client-tx})
                            (catch :default error
                              (let [missing-entity-id (some-> (ex-data error) :entity-id)
                                    same-entity-txs
                                    (when missing-entity-id
                                      (->> tx-entries
                                           (keep-indexed
                                            (fn [idx entry]
                                              (let [entry-tx (:tx-data entry)
                                                    touches? (some #(or (= missing-entity-id (second %))
                                                                        (= missing-entity-id (nth % 3 nil)))
                                                                   entry-tx)]
                                                (when touches?
                                                  {:idx idx
                                                   :tx-id (:tx-id entry)
                                                   :outliner-op (:outliner-op entry)
                                                   :tx-data entry-tx}))))
                                           vec))]
                              (throw (ex-info "server upload transact failed"
                                              {:type :db-sync-sim/server-upload-transact-failed
                                               :t-before t-before
                                               :server-t t
                                               :missing-entity-id missing-entity-id
                                               :matching-entries same-entity-txs
                                               :tx-entry tx-entry
                                               :tx-data tx-data}
                                              error)))))
                          normalized-data (->> tx-data
                                               (db-normalize/normalize-tx-data db-after db-before))
                          next-t (inc t)]
                      (assoc state :t next-t :txs (conj txs {:t next-t :tx normalized-data}))))
                  state
                  tx-entries)))))
    {:accepted? @accepted?
     :t (:t @server)}))

(defn- build-upload-plan [conn pending]
  (#'sync-apply/prepare-upload-tx-entries conn pending))

(defn- sync-client! [server {:keys [repo conn client online?]}]
  (when online?
    (let [progress? (atom false)
          local-tx (or (client-op/get-local-tx repo) 0)
          server-t (:t @server)]
      (when (< local-tx server-t)
        (let [txs (server-pull server local-tx)]
          (#'sync-apply/apply-remote-txs!
           repo
           client
           (mapv (fn [tx-data]
                   {:tx-data tx-data})
                 txs))
          (client-op/update-local-tx repo server-t)
          (reset! progress? true)))
      (let [pending (#'sync-apply/pending-txs repo)
            local-tx' (or (client-op/get-local-tx repo) 0)
            server-t' (:t @server)]
        (when (and (seq pending) (= local-tx' server-t'))
          (let [{:keys [tx-entries drop-tx-ids]} (build-upload-plan conn pending)]
            (when (seq drop-tx-ids)
              (#'sync-apply/mark-pending-txs-false! repo drop-tx-ids)
              (reset! progress? true))
            ;; (prn :debug :upload :repo repo :tx-entries tx-entries)
            (if (seq tx-entries)
              (let [{:keys [accepted? t]} (server-upload! server local-tx' tx-entries)
                    tx-ids (mapv :tx-id tx-entries)]
                (when accepted?
                  (#'sync-apply/mark-pending-txs-false! repo tx-ids)
                  (when (seq tx-ids)
                    (client-op/update-local-tx repo t)
                    (reset! progress? true))))
              nil))))
      @progress?)))

(defn- active-block-uuids
  "Uuids of the non-built-in, non-deleted pages (ldb/page?) and blocks. Read
  from datoms: through entities, the lookups of absent property keys (they
  also look for default values) made this most of a sync-loop! check."
  [db]
  (let [page-tag-eids (set (keep #(d/entid db %) [:logseq.class/Page :logseq.class/Journal
                                                  :logseq.class/Tag :logseq.class/Property]))
        has? (fn [e attr] (some? (first (d/datoms db :eavt e attr))))]
    (->> (d/datoms db :avet :block/uuid)
         (keep (fn [{:keys [e v]}]
                 (when (and (not (:v (first (d/datoms db :eavt e :logseq.property/built-in?))))
                            (not (has? e :logseq.property/deleted-at))
                            (or (some #(contains? page-tag-eids (:v %)) (d/datoms db :eavt e :block/tags))
                                (has? e :block/page)))
                   v)))
         set)))

(defn- sync-loop! [server clients]
  (loop [i 0]
    (when (< i 32)
      (let [progress? (atom false)]
        (doseq [client clients]
          (when (sync-client! server client)
            (reset! progress? true)))
        (when @progress?
          (recur (inc i))))))
  (let [conns (keep (fn [c] (when (:online? c) (:conn c))) clients)]
    (when (seq conns)
      (let [online-clients (filter :online? clients)
            client-block-uuids (mapv (fn [c]
                                       (let [uuids (active-block-uuids @(:conn c))]
                                         {:repo (:repo c)
                                          :uuids uuids
                                          :datoms-count (count uuids)}))
                                     online-clients)
            server-uuids (active-block-uuids @(get @server :conn))
            server-checksum (sync-checksum/recompute-checksum @(get @server :conn))
            client-sync-states (mapv (fn [c]
                                       {:repo (:repo c)
                                        :pending-count (count (#'sync-apply/pending-txs (:repo c)))
                                        :local-tx (client-op/get-local-tx (:repo c))
                                        :server-t (:t @server)})
                                     online-clients)
            checksum-states (mapv (fn [c]
                                    {:repo (:repo c)
                                     :checksum (sync-checksum/recompute-checksum @(:conn c))})
                                  online-clients)
            base-uuids (:uuids (first client-block-uuids))
            block-counts (map :datoms-count client-block-uuids)
            block-uuid-diffs (mapv (fn [{:keys [repo uuids]}]
                                     {:repo repo
                                      :missing-count (count (set/difference base-uuids uuids))
                                      :extra-count (count (set/difference uuids base-uuids))
                                      :missing-sample (->> (set/difference base-uuids uuids)
                                                           (take 5)
                                                           vec)
                                      :extra-sample (->> (set/difference uuids base-uuids)
                                                         (take 5)
                                                         vec)})
                                   client-block-uuids)]
        (when-not (= (count (distinct block-counts)) 1)
          (throw (ex-info "blocks count not equal after sync"
                          {:block-counts block-counts
                           :clients (mapv #(select-keys % [:repo :datoms-count]) client-block-uuids)
                           :checksums checksum-states
                           :sync-states client-sync-states
                           :server {:datoms-count (count server-uuids)
                                    :checksum server-checksum
                                    :missing-from-a (->> (set/difference base-uuids server-uuids)
                                                         (take 5)
                                                         vec)
                                    :extra-vs-a (->> (set/difference server-uuids base-uuids)
                                                     (take 5)
                                                     vec)}
                           :block-uuid-diffs block-uuid-diffs})))
        (when-not (= 1 (count (distinct (conj (map :checksum checksum-states) server-checksum))))
          (let [client-attrs (mapv (fn [c]
                                     {:repo (:repo c)
                                      :attrs (block-attr-map @(:conn c))})
                                   online-clients)
                base-attrs (:attrs (first client-attrs))
                server-attrs (block-attr-map @(get @server :conn))
                attr-diffs (mapv (fn [{:keys [repo attrs]}]
                                   (let [[missing extra] (data/diff base-attrs attrs)]
                                     {:repo repo
                                      :missing-sample (some->> missing (take 5) vec)
                                      :extra-sample (some->> extra (take 5) vec)}))
                                 client-attrs)
                [server-missing server-extra] (data/diff base-attrs server-attrs)
                client-checksum-maps (mapv (fn [c]
                                             {:repo (:repo c)
                                              :attrs (checksum-entity-map @(:conn c))})
                                           online-clients)
                base-checksum-attrs (:attrs (first client-checksum-maps))
                server-checksum-attrs (checksum-entity-map @(get @server :conn))
                checksum-attr-diffs (mapv (fn [{:keys [repo attrs]}]
                                            (let [[missing extra] (data/diff base-checksum-attrs attrs)]
                                              {:repo repo
                                               :missing-sample (some->> missing (take 5) vec)
                                               :extra-sample (some->> extra (take 5) vec)}))
                                          client-checksum-maps)
                [server-checksum-missing server-checksum-extra] (data/diff base-checksum-attrs server-checksum-attrs)]
            (throw (ex-info "checksums not equal after sync"
                            {:checksums checksum-states
                             :sync-states client-sync-states
                             :attr-diffs attr-diffs
                             :checksum-attr-diffs checksum-attr-diffs
                             :server {:checksum server-checksum
                                      :missing-sample (some->> server-missing (take 5) vec)
                                      :extra-sample (some->> server-extra (take 5) vec)
                                      :checksum-missing-sample (some->> server-checksum-missing (take 5) vec)
                                      :checksum-extra-sample (some->> server-checksum-extra (take 5) vec)}}))))))))

(defn- sync-until-idle!
  [server clients max-rounds]
  (loop [i 0]
    (if (< i max-rounds)
      (let [progress? (atom false)]
        (doseq [client clients]
          (when (sync-client! server client)
            (reset! progress? true)))
        (if @progress?
          (recur (inc i))
          i))
      i)))

(deftest ^:long sync-loop-all-offline-no-error-test
  (testing "sync-loop tolerates all clients offline"
    (let [server (make-server)
          conn (db-test/create-conn)
          client (make-client repo-a)
          clients [{:repo repo-a :conn conn :client client :online? false}]]
      (is (nil? (sync-loop! server clients))))))

(deftest ^:long two-clients-initial-sync-keeps-shared-base-page-test
  (testing "initial sync keeps the shared base page on both clients"
    (let [seed (or (env-seed) default-seed)
          rng (make-rng seed)
          gen-uuid #(rng-uuid rng)
          base-uuid (gen-uuid)
          conn-a (db-test/create-conn)
          conn-b (db-test/create-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (reset! db-sync/*repo->latest-remote-tx {})
          (doseq [conn [conn-a conn-b]]
            (ensure-base-page! conn base-uuid))
          (doseq [repo [repo-a repo-b]]
            (client-op/update-local-tx repo 0))
          (let [base-a (d/entity @conn-a [:block/uuid base-uuid])
                parent-uuid (gen-uuid)
                child-uuid (gen-uuid)
                target-uuid (gen-uuid)
                clients [{:repo repo-a :conn conn-a :client client-a :online? true :gen-uuid gen-uuid}
                         {:repo repo-b :conn conn-b :client client-b :online? true :gen-uuid gen-uuid}]]
            (create-block! conn-a base-a "seed-parent" parent-uuid)
            (let [parent (d/entity @conn-a [:block/uuid parent-uuid])]
              (create-block! conn-a parent "seed-child" child-uuid))
            (create-block! conn-a base-a "" target-uuid)
            (sync-until-idle! server clients 64)
            (let [base-b (d/entity @conn-b [:block/uuid base-uuid])]
              (is (some? base-b))
              (is (ldb/page? base-b))
              (is (nil? (:logseq.property/deleted-at base-b))))))))))

(deftest ^:long recycled-entities-are-excluded-from-sim-comparison-test
  (testing "deleted blocks are excluded from active sync comparison"
    (let [base-uuid (random-uuid)
          block-uuid (random-uuid)
          conn (db-test/create-conn)]
      (ensure-base-page! conn base-uuid)
      (let [base-page (d/entity @conn [:block/uuid base-uuid])]
        (create-block! conn base-page "to recycle" block-uuid)
        (delete-block! conn block-uuid)
        (is (not (contains? (active-block-uuids @conn) block-uuid)))
        (is (not (contains? (block-attr-map @conn) block-uuid)))))))

(deftest ^:long uploaded-pending-txs-are-cleared-in-sim-test
  (testing "sim upload removes acked pending txs so later rebases don't reverse stale creates"
    (let [base-uuid (random-uuid)
          block-uuid (random-uuid)
          conn (db-test/create-conn)
          ops-conn (new-client-ops-db)
          client (make-client repo-a)
          server (make-server)]
      (with-test-repos {repo-a {:conn conn :ops-conn ops-conn}}
        (fn []
          (reset! db-sync/*repo->latest-remote-tx {})
          (client-op/update-local-tx repo-a 0)
          (ensure-base-page! conn base-uuid)
          (let [base-page (d/entity @conn [:block/uuid base-uuid])]
            (create-block! conn base-page "synced block" block-uuid)
            (is (seq (#'sync-apply/pending-txs repo-a)))
            (is (true? (sync-client! server {:repo repo-a
                                             :conn conn
                                             :client client
                                             :online? true})))
            (is (empty? (#'sync-apply/pending-txs repo-a)))
            (is (= (:t @server) (client-op/get-local-tx repo-a)))
            (is (some? (d/entity @(get @server :conn) [:block/uuid block-uuid])))))))))

(defn- db-issues [db]
  (let [blocks (->> (d/q '[:find [?e ...]
                           :where
                           [?e :block/uuid]
                           [?e :block/page]]
                         db)
                    (map (fn [e] (d/entity db e))))]
    (concat
     (for [ent blocks
           :let [parent (:block/parent ent)]
           :when (nil? parent)]
       {:type :missing-parent :uuid (:block/uuid ent)})
     (for [ent blocks
           :let [page (:block/page ent)]
           :when (nil? page)]
       {:type :missing-page :uuid (:block/uuid ent)})
     (for [ent blocks
           :let [parent (:block/parent ent)
                 page (:block/page ent)
                 expected-page (when parent
                                 (if (page? parent) parent (:block/page parent)))]
           :when (and parent page expected-page (not= (:block/uuid expected-page)
                                                      (:block/uuid page)))]
       {:type :page-mismatch :uuid (:block/uuid ent)})
     (for [ent blocks
           :when (let [start (:block/uuid ent)]
                   (loop [current ent
                          seen #{start}
                          steps 0]
                     (cond
                       (>= steps 200) true
                       (nil? (:block/parent current)) false
                       :else (let [next-ent (:block/parent current)
                                   next-uuid (:block/uuid next-ent)]
                               (if (contains? seen next-uuid)
                                 true
                                 (recur next-ent (conj seen next-uuid) (inc steps)))))))]
       {:type :cycle :uuid (:block/uuid ent)}))))

(defn- block-attr-map [db]
  (->> (d/q '[:find [?e ...]
              :where
              [?e :block/uuid]]
            db)
       (map (fn [e]
              (let [ent (d/entity db e)
                    parent (:block/parent ent)
                    page (:block/page ent)]
                (when (and ent
                           (not (ldb/built-in? ent))
                           (nil? (:logseq.property/deleted-at ent))
                           (or (ldb/page? ent)
                               page))
                  [(:block/uuid ent)
                   {:block/page? (boolean (ldb/page? ent))
                    :block/title (:block/title ent)
                    :block/order (:block/order ent)
                    :block/parent (when parent (:block/uuid parent))
                    :block/page (when page (:block/uuid page))
                    :logseq.property/deleted-at (:logseq.property/deleted-at ent)}]))))
       (remove nil?)
       (into {})))

(defn- checksum-entity-map
  [db]
  (->> (d/q '[:find [?e ...]
              :where
              [?e :block/uuid]]
            db)
       (map (fn [e]
              (let [ent (d/entity db e)
                    parent (:block/parent ent)
                    page (:block/page ent)]
                [(:block/uuid ent)
                 {:block/title (:block/title ent)
                  :block/name (:block/name ent)
                  :block/parent (when parent (:block/uuid parent))
                  :block/page (when page (:block/uuid page))}])))
       (into {})))

(def ^:private sim-default-property-title "Sim Default Property")
(def ^:private sim-default-property-schema
  {:logseq.property/type :default
   :db/cardinality :db.cardinality/one})

(defn- find-property-by-title
  [db title]
  (some->> (d/q '[:find [?e ...]
                  :in $ ?title
                  :where
                  [?e :block/title ?title]
                  [?e :block/tags :logseq.class/Property]]
                db title)
           first
           (d/entity db)))

(defn- ensure-property!
  [conn title schema]
  (or (find-property-by-title @conn title)
      (do
        (apply-ops!
         conn
         [[:upsert-property [nil schema {:property-name title}]]]
         {})
        (find-property-by-title @conn title))))

(defn- user-classes
  [db]
  (->> (d/q '[:find [?e ...]
              :where
              [?e :block/tags :logseq.class/Tag]
              [?e :block/uuid]]
            db)
       (map (fn [e] (d/entity db e)))
       (remove ldb/built-in?)))

(defn- ensure-class!
  [rng conn]
  (or (rand-nth! rng (vec (user-classes @conn)))
      (let [title (str "Class-" (rand-int! rng 1000000))
            class-uuid (rng-uuid rng)]
        (worker-page/create! conn title :uuid class-uuid :class? true)
        (d/entity @conn [:block/uuid class-uuid]))))

(defn- op-create-page! [rng conn state {:keys [gen-uuid]}]
  (let [uuid ((or gen-uuid random-uuid))
        title (str "Page-" (rand-int! rng 1000000))]
    (create-page! conn title uuid)
    (swap! state update :pages conj uuid)
    {:op :create-page :uuid uuid :title title}))

(defn- op-delete-page! [rng conn base-uuid state]
  (let [db @conn
        pages (->> (existing-entities db (:pages @state))
                   (remove #(= (:block/uuid %) base-uuid)))
        page (rand-nth! rng (vec pages))]
    (when page
      (delete-page! conn (:block/uuid page))
      (swap! state update :pages disj (:block/uuid page))
      {:op :delete-page :uuid (:block/uuid page)})))

(defn- op-create-block! [rng conn state base-uuid {:keys [gen-uuid]}]
  (let [db @conn
        pages (concat (existing-entities db (:pages @state))
                      (keep (fn [uuid]
                              (when (= uuid base-uuid)
                                (d/entity db [:block/uuid uuid])))
                            [base-uuid]))
        blocks (existing-blocks db (:blocks @state))
        parents (concat pages blocks)
        parent (rand-nth! rng (vec parents))]
    (when (and parent (:block/uuid parent)
               (or (ldb/page? parent)
                   (:block/page parent)))
      (let [parent-uuid (:block/uuid parent)
            parent (d/entity db [:block/uuid parent-uuid])]
        (when parent
          (let [uuid ((or gen-uuid random-uuid))]
            (create-block! conn parent "" uuid)
            (swap! state update :blocks conj uuid)
            {:op :create-block :uuid uuid :parent parent-uuid}))))))

(defn- ensure-random-block!
  [rng conn state base-uuid gen-uuid]
  (or (rand-nth! rng (vec (existing-blocks @conn (:blocks @state))))
      (when-let [result (op-create-block! rng conn state base-uuid {:gen-uuid gen-uuid})]
        (d/entity @conn [:block/uuid (:uuid result)]))))

(defn- op-update-title! [rng conn state _base-uuid]
  (let [db @conn
        ents (existing-entities db (:blocks @state))
        ent (rand-nth! rng (vec ents))
        block (d/entity db [:block/uuid (:block/uuid ent)])]
    (when (and block (not (ldb/page? block)))
      (let [uuid (:block/uuid block)
            new-title (str "title-" (:db/id block))]
        (update-title! conn uuid new-title)
        {:op :update-title :uuid uuid :title new-title}))))

(defn- op-save-block! [rng conn state base-uuid]
  (when-let [result (op-update-title! rng conn state base-uuid)]
    (assoc result :op :save-block)))

(defn- op-insert-blocks! [rng conn state base-uuid {:keys [gen-uuid]}]
  (when-let [result (op-create-block! rng conn state base-uuid {:gen-uuid gen-uuid})]
    (assoc result :op :insert-blocks)))

(defn- op-move-block! [rng conn state base-uuid]
  (let [db @conn
        block (rand-nth! rng (vec (existing-blocks db (:blocks @state))))
        parents (concat (existing-entities db (:pages @state))
                        (existing-blocks db (:blocks @state))
                        (keep (fn [uuid]
                                (when (= uuid base-uuid)
                                  (d/entity db [:block/uuid uuid])))
                              [base-uuid]))
        parent (rand-nth! rng (vec parents))]
    (when (and block parent
               (not= (:block/uuid block) (:block/uuid parent)))
      (move-block! conn block parent)
      {:op :move-block
       :uuid (:block/uuid block)
       :parent (:block/uuid parent)})))

(defn- op-move-blocks! [rng conn state base-uuid]
  (when-let [result (op-move-block! rng conn state base-uuid)]
    (assoc result :op :move-blocks)))

(defn- op-move-blocks-up-down! [rng conn state]
  (let [db @conn
        block (rand-nth! rng (vec (existing-blocks db (:blocks @state))))
        up? (zero? (rand-int! rng 2))]
    (when block
      (try
        (outliner-core/move-blocks-up-down! conn [block] up?)
        {:op :move-blocks-up-down
         :uuid (:block/uuid block)
         :up? up?}
        (catch :default _
          nil)))))

(defn- op-indent-outdent-blocks! [rng conn state]
  (let [db @conn
        blocks (vec (existing-blocks db (:blocks @state)))
        indent? (zero? (rand-int! rng 2))
        candidates (if indent?
                     ;; Indent requires a left sibling.
                     (filter (fn [b]
                               (some? (ldb/get-left-sibling b)))
                             blocks)
                     ;; Outdent through outliner-core uses sibling move to parent.
                     ;; Parent without parent triggers "not-allowed-move-block-page".
                     ;; Avoid picking top-level page children for this op.
                     (filter (fn [b]
                               (let [parent (:block/parent b)]
                                 (and parent (:block/parent parent))))
                             blocks))
        block (rand-nth! rng (vec candidates))]
    (when block
      (try
        (outliner-core/indent-outdent-blocks! conn [block] indent? {})
        {:op :indent-outdent-blocks
         :uuid (:block/uuid block)
         :indent? indent?}
        (catch :default _
          nil)))))

(defn- op-delete-block! [rng conn state]
  (let [db @conn
        block (rand-nth! rng (vec (existing-blocks db (:blocks @state))))]
    (when (and block (d/entity @conn [:block/uuid (:block/uuid block)]))
      (delete-block! conn (:block/uuid block))
      (swap! state update :blocks disj (:block/uuid block))
      {:op :delete-block :uuid (:block/uuid block)})))

(defn- op-delete-blocks! [rng conn state]
  (when-let [result (op-delete-block! rng conn state)]
    (assoc result :op :delete-blocks)))

(defn- op-rename-page! [rng conn state base-uuid]
  (let [db @conn
        pages (->> (existing-entities db (:pages @state))
                   (remove #(= (:block/uuid %) base-uuid)))
        page (rand-nth! rng (vec pages))]
    (when page
      (let [page-uuid (:block/uuid page)
            new-title (str "Renamed-" (rand-int! rng 1000000))]
        (try
          (outliner-core/save-block! conn {:block/uuid page-uuid
                                           :block/title new-title})
          {:op :rename-page
           :uuid page-uuid
           :title new-title}
          (catch :default _
            nil))))))

(defn- op-toggle-reaction! [rng conn state]
  (let [db @conn
        block (rand-nth! rng (vec (existing-blocks db (:blocks @state))))]
    (when block
      (let [block-uuid (:block/uuid block)]
        (try
          (apply-ops! conn [[:toggle-reaction [block-uuid "+1" nil]]] {})
          {:op :toggle-reaction
           :uuid block-uuid
           :emoji "+1"}
          (catch :default _
            nil))))))

(defn- op-transact! [rng conn state]
  (let [db @conn
        block (rand-nth! rng (vec (existing-blocks db (:blocks @state))))]
    (when block
      (let [uuid (:block/uuid block)
            new-title (str "tx-title-" (rand-int! rng 1000000))]
        (ldb/transact! conn [[:db/add [:block/uuid uuid] :block/title new-title]])
        {:op :transact
         :uuid uuid
         :title new-title}))))

(defn- op-upsert-property! [_rng conn]
  (let [title sim-default-property-title
        schema sim-default-property-schema
        existing (find-property-by-title @conn title)]
    (apply-ops!
     conn
     [[:upsert-property [(or (:db/ident existing) nil)
                         schema
                         {:property-name title}]]]
     {})
    (when-let [property (find-property-by-title @conn title)]
      {:op :upsert-property
       :property (:db/ident property)})))

(defn- pick-settable-property-input
  [rng conn property value-prefix]
  (let [property (d/entity @conn (:db/id property))
        closed-values (vec (:block/_closed-value-property property))]
    (if (seq closed-values)
      {:value (:db/id (rand-nth! rng closed-values))
       :options {:entity-id? true}}
      {:value (str value-prefix "-" (rand-int! rng 1000000))
       :options {}})))

(defn- op-set-block-property! [rng conn state base-uuid gen-uuid]
  (when-let [block (ensure-random-block! rng conn state base-uuid gen-uuid)]
    (when-let [property (ensure-property! conn sim-default-property-title sim-default-property-schema)]
      (let [{:keys [value]} (pick-settable-property-input rng conn property "prop-value")]
        (try
          (apply-ops!
           conn
           [[:set-block-property [(:db/id block) (:db/ident property) value]]]
           {})
          {:op :set-block-property
           :uuid (:block/uuid block)
           :property (:db/ident property)
           :value value}
          (catch :default _
            nil))))))

(defn- op-remove-block-property! [rng conn state base-uuid gen-uuid]
  (when-let [block (ensure-random-block! rng conn state base-uuid gen-uuid)]
    (when-let [property (ensure-property! conn sim-default-property-title sim-default-property-schema)]
      (let [{:keys [value]} (pick-settable-property-input rng conn property "remove-prop")]
        (try
          (apply-ops!
           conn
           [[:set-block-property [(:db/id block) (:db/ident property) value]]]
           {})
          (apply-ops!
           conn
           [[:remove-block-property [(:db/id block) (:db/ident property)]]]
           {})
          {:op :remove-block-property
           :uuid (:block/uuid block)
           :property (:db/ident property)}
          (catch :default _
            nil))))))

(defn- create-property-text-block-with-uuid!
  [conn property-id value value-uuid]
  (apply-ops!
   conn
   [[:create-property-text-block [nil property-id value {:new-block-id value-uuid}]]]
   {})
  (when (d/entity @conn [:block/uuid value-uuid])
    value-uuid))

(defn- op-create-property-text-block! [rng conn]
  (when-let [property (ensure-property! conn sim-default-property-title sim-default-property-schema)]
    (let [value (str "value-block-" (rand-int! rng 1000000))]
      (try
        (let [value-uuid (create-property-text-block-with-uuid!
                          conn
                          (:db/id property)
                          value
                          (rng-uuid rng))]
          {:op :create-property-text-block
           :property (:db/ident property)
           :value-uuid value-uuid})
        (catch :default _
          nil)))))

(defn- op-batch-set-property! [rng conn state base-uuid gen-uuid]
  (when-let [property (ensure-property! conn sim-default-property-title sim-default-property-schema)]
    (let [blocks (->> (repeatedly 2 #(ensure-random-block! rng conn state base-uuid gen-uuid))
                      (remove nil?)
                      distinct
                      vec)]
      (when (seq blocks)
        (let [block-ids (mapv :db/id blocks)
              {:keys [value options]} (pick-settable-property-input rng conn property "batch-prop")]
          (try
            (apply-ops!
             conn
             [[:batch-set-property [block-ids (:db/ident property) value options]]]
             {})
            {:op :batch-set-property
             :blocks (mapv :block/uuid blocks)
             :property (:db/ident property)}
            (catch :default _
              nil)))))))

(defn- op-batch-remove-property! [rng conn state base-uuid gen-uuid]
  (when-let [property (ensure-property! conn sim-default-property-title sim-default-property-schema)]
    (let [base-page (d/entity @conn [:block/uuid base-uuid])]
      (when base-page
        (let [new-block (fn []
                          (let [uuid ((or gen-uuid random-uuid))
                                title (str "batch-remove-" (rand-int! rng 1000000))]
                            (create-block! conn base-page title uuid)
                            (swap! state update :blocks conj uuid)
                            (d/entity @conn [:block/uuid uuid])))
              blocks (->> (repeatedly 2 new-block)
                          (remove nil?)
                          vec)]
          (when (seq blocks)
            (let [block-ids (mapv :db/id blocks)
                  {:keys [value options]} (pick-settable-property-input rng conn property "to-remove")]
              (try
                (apply-ops!
                 conn
                 [[:batch-set-property [block-ids (:db/ident property) value options]]]
                 {})
                (apply-ops!
                 conn
                 [[:batch-remove-property [block-ids (:db/ident property)]]]
                 {})
                {:op :batch-remove-property
                 :blocks (mapv :block/uuid blocks)
                 :property (:db/ident property)}
                (catch :default _
                  nil)))))))))

(defn- op-class-add-property! [rng conn]
  (when-let [class (ensure-class! rng conn)]
    (when-let [property (ensure-property! conn sim-default-property-title sim-default-property-schema)]
      (try
        (apply-ops!
         conn
         [[:class-add-property [(:db/id class) (:db/ident property)]]]
         {})
        {:op :class-add-property
         :class (:block/uuid class)
         :property (:db/ident property)}
        (catch :default _
          nil)))))

(defn- op-class-remove-property! [rng conn]
  (when-let [class (ensure-class! rng conn)]
    (when-let [property (ensure-property! conn sim-default-property-title sim-default-property-schema)]
      (try
        (apply-ops!
         conn
         [[:class-add-property [(:db/id class) (:db/ident property)]]]
         {})
        (apply-ops!
         conn
         [[:class-remove-property [(:db/id class) (:db/ident property)]]]
         {})
        {:op :class-remove-property
         :class (:block/uuid class)
         :property (:db/ident property)}
        (catch :default _
          nil)))))

(defn- op-upsert-closed-value! [rng conn]
  (when-let [property (ensure-property! conn sim-default-property-title sim-default-property-schema)]
    (let [value (str "choice-" (rand-int! rng 1000000))]
      (try
        (apply-ops!
         conn
         [[:upsert-closed-value [(:db/id property) {:value value}]]]
         {})
        {:op :upsert-closed-value
         :property (:db/ident property)
         :value value}
        (catch :default _
          nil)))))

(defn- op-delete-closed-value! [rng conn]
  (when-let [property (ensure-property! conn sim-default-property-title sim-default-property-schema)]
    (let [value (str "delete-choice-" (rand-int! rng 1000000))]
      (try
        (apply-ops!
         conn
         [[:upsert-closed-value [(:db/id property) {:value value}]]]
         {})
        (when-let [value-block (first (:block/_closed-value-property (d/entity @conn (:db/id property))))]
          (apply-ops!
           conn
           [[:delete-closed-value [(:db/id property) (:db/id value-block)]]]
           {})
          {:op :delete-closed-value
           :property (:db/ident property)
           :value-id (:db/id value-block)})
        (catch :default _
          nil)))))

(defn- op-add-existing-values-to-closed-values! [rng conn]
  (when-let [property (ensure-property! conn sim-default-property-title sim-default-property-schema)]
    (try
      (let [value-a (str "existing-a-" (rand-int! rng 1000000))
            value-b (str "existing-b-" (rand-int! rng 1000000))
            uuid-a (create-property-text-block-with-uuid!
                    conn
                    (:db/id property)
                    value-a
                    (rng-uuid rng))
            uuid-b (create-property-text-block-with-uuid!
                    conn
                    (:db/id property)
                    value-b
                    (rng-uuid rng))
            uuids (vec (remove nil? [uuid-a uuid-b]))]
        (when (seq uuids)
          (apply-ops!
           conn
           [[:add-existing-values-to-closed-values [(:db/id property) uuids]]]
           {})
          {:op :add-existing-values-to-closed-values
           :property (:db/ident property)
           :uuids uuids}))
      (catch :default _
        nil))))

(defn- op-delete-property-value! [rng conn state base-uuid gen-uuid]
  (when-let [class (ensure-class! rng conn)]
    (when-let [block (ensure-random-block! rng conn state base-uuid gen-uuid)]
      (try
        (apply-ops!
         conn
         [[:set-block-property [(:db/id block) :block/tags (:db/id class)]]]
         {})
        (apply-ops!
         conn
         [[:delete-property-value [(:db/id block) :block/tags (:db/id class)]]]
         {})
        {:op :delete-property-value
         :uuid (:block/uuid block)
         :class (:block/uuid class)}
        (catch :default _
          nil)))))

(defn- op-batch-delete-property-value! [rng conn state base-uuid gen-uuid]
  (when-let [class (ensure-class! rng conn)]
    (let [blocks (->> (repeatedly 2 #(ensure-random-block! rng conn state base-uuid gen-uuid))
                      (remove nil?)
                      distinct
                      vec)]
      (when (seq blocks)
        (let [block-ids (mapv :db/id blocks)]
          (try
            (apply-ops!
             conn
             [[:batch-set-property [block-ids :block/tags (:db/id class) {}]]]
             {})
            (apply-ops!
             conn
             [[:batch-delete-property-value [block-ids :block/tags (:db/id class)]]]
             {})
            {:op :batch-delete-property-value
             :blocks (mapv :block/uuid blocks)
             :class (:block/uuid class)}
            (catch :default _
              nil)))))))

(defn- block-and-descendant-uuids
  [db block]
  (->> (cons (:db/id block) (ldb/get-block-full-children-ids db (:db/id block)))
       (keep (fn [id]
               (:block/uuid (d/entity db id))))
       set))

(defn- block-tree-preorder
  [root]
  (letfn [(walk [node]
            (cons node
                  (mapcat walk (ldb/sort-by-order (:block/_parent node)))))]
    (walk root)))

(defn- random-copied-block-tree
  [rng source]
  (let [nodes (vec (block-tree-preorder source))
        max-size (max 1 (min 12 (count nodes)))
        size (+ 1 (rand-int! rng max-size))
        nodes' (subvec nodes 0 size)
        uuid-map (into {}
                       (map (fn [node]
                              [(:block/uuid node) (rng-uuid rng)])
                            nodes'))
        copied (mapv (fn [node]
                       (let [old-uuid (:block/uuid node)
                             new-uuid (get uuid-map old-uuid)
                             parent-uuid (some-> node :block/parent :block/uuid)]
                         (cond-> {:block/uuid new-uuid
                                  :block/title (or (:block/title node) "")}
                           (contains? uuid-map parent-uuid)
                           (assoc :block/parent [:block/uuid (get uuid-map parent-uuid)]))))
                     nodes')]
    copied))

(defn- op-copy-paste-block-tree-into-empty-target!
  [rng conn state _base-uuid]
  (let [db @conn
        sources (->> (existing-blocks db (:blocks @state))
                     (filter (fn [block]
                               (seq (ldb/sort-by-order (:block/_parent block))))))
        source (rand-nth! rng (vec sources))]
    (when source
      (let [source-uuid (:block/uuid source)
            source-page-uuid (:block/uuid (:block/page source))
            source-descendants (block-and-descendant-uuids db source)
            targets (->> (existing-blocks db (:blocks @state))
                         (remove (fn [target]
                                   (contains? source-descendants (:block/uuid target))))
                         (filter (fn [target]
                                   (and (= source-page-uuid
                                           (:block/uuid (:block/page target)))
                                        (string/blank? (or (:block/title target) ""))
                                        (empty? (:block/_parent target))))))
            target (rand-nth! rng (vec targets))]
        (when target
          (let [target-uuid (:block/uuid target)
                copied-tree (random-copied-block-tree rng source)]
            (when (seq copied-tree)
              ;; Simulate "copy + paste tree into empty target block" using
              ;; replace-empty-target paste semantics.
              (apply-ops!
               conn
               [[:insert-blocks [copied-tree
                                 (:db/id target)
                                 {:sibling? true
                                  :outliner-op :paste
                                  :replace-empty-target? true}]]]
               {})
              {:op :copy-paste-block-tree-into-empty-target
               :uuid source-uuid
               :target target-uuid
               :copied-size (count copied-tree)})))))))

(defn- op-cut-paste-block-with-child! [rng conn state _base-uuid]
  (let [db @conn
        sources (->> (existing-blocks db (:blocks @state))
                     (filter (fn [block]
                               (seq (ldb/sort-by-order (:block/_parent block))))))
        source (rand-nth! rng (vec sources))]
    (when source
      (let [source-uuid (:block/uuid source)
            source-page-uuid (:block/uuid (:block/page source))
            source-descendants (block-and-descendant-uuids db source)
            targets (->> (existing-blocks db (:blocks @state))
                         (remove (fn [target]
                                   (contains? source-descendants (:block/uuid target))))
                         (filter (fn [target]
                                   (and (= source-page-uuid
                                           (:block/uuid (:block/page target)))
                                        (string/blank? (or (:block/title target) ""))
                                        (empty? (:block/_parent target))))))
            target (rand-nth! rng (vec targets))]
        (when target
          (let [target-uuid (:block/uuid target)
                direct-children (ldb/sort-by-order (:block/_parent source))]
            (when (seq direct-children)
              ;; Simulate "cut + paste into empty target block" in a single outliner
              ;; transaction to avoid intermediate sync states.
              (apply-ops!
               conn
               [[:move-blocks [[(:db/id source)] (:db/id target) {:sibling? true}]]
                [:delete-blocks [[(:db/id target)] {}]]]
               {})
              ;; The emptied target is now recycled, so keep it in state; active op
              ;; pickers filter recycled entities from the DB directly.
              {:op :cut-paste-block-with-child
               :uuid source-uuid
               :target target-uuid
               :children (mapv :block/uuid direct-children)})))))))

;; Keep the editor's transaction boundaries. Separate move and delete uploads
;; cannot expose deletion of a child reparented by the same transaction.
(defn- op-editor! [action rng conn state gen-uuid]
  (let [candidates (existing-blocks @conn (:blocks @state))
        eligible? (fn [b]
                    (let [children (ldb/get-children b)]
                      (case action
                        :editor-paste (not (string/blank? (:block/title b)))
                        :editor-split (and (empty? children) (some-> (:block/title b) (string/includes? "-")))
                        :editor-promote (and (string/blank? (:block/title b)) (seq children)
                                             (empty? (ldb/get-children (first children))))
                        (when-let [prev (ldb/get-left-sibling b)]
                          (and (seq children) (empty? (ldb/get-children prev))
                               (not (string/blank? (:block/title prev)))
                               (not (string/blank? (:block/title b))))))))
        block (rand-nth! rng (vec (filter eligible? candidates)))]
    (when block
      (let [id (:block/uuid block)
            children (mapv :block/uuid (ldb/get-children block))
            save (fn [u title] [:save-block [{:block/uuid u :block/title title} {}]])
            move (fn [ids target sibling?] [:move-blocks [ids target {:sibling? sibling?}]])
            delete [:delete-blocks [[id] {}]]]
        (case action
          :editor-paste
          (let [fresh (or gen-uuid random-uuid)
                parent (fresh)
                child (fresh)]
            (apply-ops! conn [[:insert-blocks [[{:block/uuid parent :block/title "pasted"}
                                                {:block/uuid child :block/title "nested"
                                                 :block/parent [:block/uuid parent]}]
                                               id {:sibling? true :keep-uuid? true :outliner-op :paste}]]]
                        {:outliner-op :paste})
            (swap! state update :blocks conj parent child))

          :editor-split
          (let [new-id ((or gen-uuid random-uuid))
                title (:block/title block)
                offset (inc (string/index-of title "-"))]
            (apply-ops! conn [(save id (subs title 0 offset))
                              [:insert-blocks [[{:block/uuid new-id :block/title (subs title offset)}]
                                               id {:sibling? true :keep-uuid? true}]]]
                        {:outliner-op :insert-blocks})
            (swap! state update :blocks conj new-id))

          :editor-promote
          (let [[next-id & rest-ids] children]
            (apply-ops! conn (cond-> []
                               (seq rest-ids) (conj (move (vec rest-ids) next-id false))
                               true (conj (move [next-id] id true) delete))
                        {:outliner-op :delete-blocks}))

          (:editor-backspace :editor-forward-delete)
          (let [prev (ldb/get-left-sibling block)
                target (:block/uuid prev)]
            (apply-ops! conn [(move children target false) delete
                              (save target (str (:block/title prev) (:block/title block)))]
                        {:outliner-op :delete-blocks})))
        (when-not (#{:editor-split :editor-paste} action)
          (swap! state update :blocks disj id))
        {:op action :uuid id :children children}))))

(defn- op-undo! [_rng repo]
  (when repo
    (let [result (undo-redo/undo repo)]
      (when (not= :frontend.worker.undo-redo/empty-undo-stack result)
        {:op :undo}))))

(defn- op-redo! [_rng repo]
  (when repo
    (let [result (undo-redo/redo repo)]
      (when (not= :frontend.worker.undo-redo/empty-redo-stack result)
        {:op :redo}))))

(defn- op-toggle-fold! [rng conn state]
  (when-let [block (rand-nth! rng (filterv #(seq (ldb/get-children %))
                                          (existing-blocks @conn (:blocks @state))))]
    (let [id (:block/uuid block)
          folded? (not (:block/collapsed? block))]
      (apply-ops! conn [[:collapse-expand-blocks [[{:block/uuid id :block/collapsed? folded?}] {}]]] {})
      {:op :collapse-expand-blocks :uuid id :collapsed? folded?})))

(defn- op-toggle-tag! [rng conn state]
  (when-let [block (rand-nth! rng (vec (existing-blocks @conn (:blocks @state))))]
    (let [tag (ensure-class! rng conn)
          id (:block/uuid block)
          tagged? (some #(= (:db/id tag) (:db/id %)) (:block/tags block))
          op (if tagged? :delete-property-value :set-block-property)]
      (apply-ops! conn [[op [id :block/tags (:db/id tag)]]] {})
      {:op :toggle-tag :uuid id :tag (:block/uuid tag)})))

(def ^:private op-table
  [{:name :create-page :weight 6 :f op-create-page!}
   {:name :rename-page :weight 2 :f op-rename-page!}
   {:name :delete-page :weight 10 :f op-delete-page!}
   {:name :save-block :weight 4 :f op-save-block!}
   {:name :upsert-property :weight 2 :f op-upsert-property!}
   {:name :set-block-property :weight 3 :f op-set-block-property!}
   {:name :remove-block-property :weight 2 :f op-remove-block-property!}
   {:name :delete-property-value :weight 1 :f op-delete-property-value!}
   {:name :create-property-text-block :weight 2 :f op-create-property-text-block!}
   {:name :batch-set-property :weight 2 :f op-batch-set-property!}
   {:name :batch-remove-property :weight 2 :f op-batch-remove-property!}
   {:name :batch-delete-property-value :weight 1 :f op-batch-delete-property-value!}
   {:name :class-add-property :weight 1 :f op-class-add-property!}
   {:name :class-remove-property :weight 1 :f op-class-remove-property!}
   {:name :upsert-closed-value :weight 1 :f op-upsert-closed-value!}
   {:name :delete-closed-value :weight 1 :f op-delete-closed-value!}
   {:name :add-existing-values-to-closed-values :weight 1 :f op-add-existing-values-to-closed-values!}
   {:name :insert-blocks :weight 10 :f op-insert-blocks!}
   {:name :delete-blocks :weight 4 :f op-delete-blocks!}
   {:name :move-blocks :weight 6 :f op-move-blocks!}
   {:name :move-blocks-up-down :weight 3 :f op-move-blocks-up-down!}
   {:name :indent-outdent-blocks :weight 3 :f op-indent-outdent-blocks!}
   {:name :toggle-reaction :weight 2 :f op-toggle-reaction!}
   {:name :transact :weight 3 :f op-transact!}
   {:name :undo :weight 10 :f op-undo!}
   {:name :redo :weight 10 :f op-redo!}
   {:name :create-block :weight 10 :f op-create-block!}
   {:name :move-block :weight 6 :f op-move-block!}
   {:name :copy-paste-block-tree-into-empty-target :weight 4 :f op-copy-paste-block-tree-into-empty-target!}
   {:name :cut-paste-block-with-child :weight 4 :f op-cut-paste-block-with-child!}
   {:name :delete-block :weight 4 :f op-delete-block!}
   {:name :editor-backspace :weight 1 :f op-editor!}
   {:name :editor-forward-delete :weight 1 :f op-editor!}
   {:name :editor-promote :weight 1 :f op-editor!}
   {:name :editor-split :weight 1 :f op-editor!}
   {:name :editor-paste :weight 1 :f op-editor!}
   {:name :collapse-expand-blocks :weight 2 :f op-toggle-fold!}
   {:name :toggle-tag :weight 2 :f op-toggle-tag!}
   {:name :update-title :weight 8 :f op-update-title!}])

(def ^:private required-core-outliner-op-names
  #{:save-block
    :insert-blocks
    :delete-blocks
    :move-blocks
    :move-blocks-up-down
    :indent-outdent-blocks
    :upsert-property
    :set-block-property
    :remove-block-property
    :delete-property-value
    :create-property-text-block
    :batch-set-property
    :batch-remove-property
    :batch-delete-property-value
    :class-add-property
    :class-remove-property
    :upsert-closed-value
    :delete-closed-value
    :add-existing-values-to-closed-values
    :create-page
    :rename-page
    :delete-page
    :toggle-reaction
    :transact})

(def ^:private local-undo-redo-run-count 1000)
(def ^:private local-undo-redo-full-cycle-runs 5)
(def ^:private local-undo-redo-coverage-ops
  (set/union required-core-outliner-op-names #{:undo :redo}))
(def ^:private local-undo-redo-op-weights
  {:create-page 6
   :rename-page 2
   :delete-page 10
   :save-block 4
   :upsert-property 2
   :set-block-property 3
   :remove-block-property 2
   :delete-property-value 1
   :create-property-text-block 2
   :batch-set-property 2
   :batch-remove-property 2
   :batch-delete-property-value 1
   :class-add-property 1
   :class-remove-property 1
   :upsert-closed-value 1
   :delete-closed-value 1
   :add-existing-values-to-closed-values 1
   :insert-blocks 10
   :delete-blocks 4
   :move-blocks 6
   :move-blocks-up-down 3
   :indent-outdent-blocks 10
   :toggle-reaction 2
   :transact 3
   :undo 10
   :redo 10})

(def ^:private local-undo-redo-cycle-op-weights
  {:create-block 14
   :delete-block 10
   :move-block 8
   :indent-outdent-blocks 3
   :move-blocks-up-down 3
   :update-title 8
   :undo 12
   :redo 12})

(defn- build-weighted-op-table
  [required-ops op-weights label]
  (let [label (name label)
        registered-ops (set (map :name op-table))
        configured-ops (set (keys op-weights))
        missing-op-defs (set/difference required-ops registered-ops)
        missing-weights (set/difference required-ops configured-ops)
        extra-weights (set/difference configured-ops required-ops)
        invalid-weights (->> op-weights
                             (keep (fn [[op-name weight]]
                                     (when (or (not (number? weight))
                                               (<= weight 0))
                                       op-name)))
                             set)]
    (when (seq missing-op-defs)
      (throw (ex-info (str "missing sim op definitions for weighted " label " op table")
                      {:label label
                       :missing-op-defs missing-op-defs})))
    (when (seq missing-weights)
      (throw (ex-info (str "missing weighted " label " op weights")
                      {:label label
                       :missing-weights missing-weights})))
    (when (seq extra-weights)
      (throw (ex-info (str "unexpected weighted " label " op weights")
                      {:label label
                       :extra-weights extra-weights})))
    (when (seq invalid-weights)
      (throw (ex-info (str "invalid weighted " label " op weights")
                      {:label label
                       :invalid-weights invalid-weights})))
    (->> op-table
         (filter (fn [item] (contains? required-ops (:name item))))
         (mapv (fn [item]
                 (assoc item :weight (get op-weights (:name item))))))))

(defn- op-count
  [history op]
  (count (filter #(= op (:op %)) @history)))

(defn- prime-op-context!
  [rng client history op & {:keys [op-table-override]}]
  (let [setup-run! (fn [setup-op & {:keys [times] :or {times 1}}]
                     (dotimes [_ times]
                       (run-ops! rng
                                 client
                                 1
                                 history
                                 {:pick-op-opts {:enable-ops #{setup-op}}
                                  :op-table-override op-table-override
                                  :context {:phase :prime
                                            :target op
                                            :setup-op setup-op}})))]
    (case op
      (:delete-page :rename-page)
      (setup-run! :create-page)

      (:save-block
       :delete-blocks
       :move-blocks
       :toggle-reaction
       :transact)
      (setup-run! :insert-blocks :times 2)

      (:move-blocks-up-down :indent-outdent-blocks)
      (setup-run! :insert-blocks :times 4)

      (:set-block-property
       :remove-block-property
       :delete-property-value
       :create-property-text-block
       :batch-set-property
       :batch-remove-property
       :batch-delete-property-value)
      (do
        (setup-run! :insert-blocks :times 2)
        (setup-run! :upsert-property))

      (:class-add-property :class-remove-property)
      (do
        (setup-run! :insert-blocks)
        (setup-run! :upsert-property))

      (:upsert-closed-value :delete-closed-value)
      (setup-run! :upsert-property)

      :add-existing-values-to-closed-values
      (do
        (setup-run! :upsert-property)
        (setup-run! :create-property-text-block :times 2))

      :undo
      (setup-run! :insert-blocks :times 2)

      :redo
      (do
        (setup-run! :insert-blocks :times 2)
        (setup-run! :undo))

      nil)))

(defn- ensure-op-recorded!
  [rng client history op max-attempts & {:keys [op-table-override]}]
  (loop [attempt 0]
    (let [before (op-count history op)]
      (prime-op-context! rng client history op :op-table-override op-table-override)
      (run-ops! rng
                client
                1
                history
                {:pick-op-opts {:enable-ops #{op}}
                 :op-table-override op-table-override
                 :context {:phase :ensure-op
                           :target op
                           :attempt attempt}})
      (let [after (op-count history op)]
        (if (> after before)
          true
          (if (< attempt max-attempts)
            (recur (inc attempt))
            false))))))

(defn- pick-op [rng {:keys [disable-ops enable-ops op-table-override]}]
  (let [selected-op-table (or op-table-override op-table)
        op-table' (cond->> selected-op-table
                    (seq enable-ops)
                    (filter (fn [item] (contains? enable-ops (:name item))))

                    (seq disable-ops)
                    (remove (fn [item] (contains? disable-ops (:name item)))))
        op-table' (vec op-table')]
    (when (empty? op-table')
      (throw (ex-info "No available sim ops after filtering"
                      {:enable-ops enable-ops
                       :disable-ops disable-ops})))
    (let [total (reduce + (map :weight op-table'))
          target (rand-int! rng total)]
      (loop [remaining target
             [op & rest-ops] op-table']
        (if (nil? op)
          (first op-table')
          (let [weight (:weight op)]
            (if (< remaining weight)
              op
              (recur (- remaining weight) rest-ops))))))))

(defn- run-ops!
  [rng {:keys [repo conn base-uuid state gen-uuid]} steps history & {:keys [pick-op-opts context op-table-override]}]
  (dotimes [step steps]
    (let [{:keys [f name]} (pick-op rng (assoc (or pick-op-opts {}) :op-table-override op-table-override))
          ;; _ (prn :debug :client (:repo client) :name name)
          result (case name
                   :create-page (f rng conn state {:gen-uuid gen-uuid})
                   :rename-page (f rng conn state base-uuid)
                   :delete-page (f rng conn base-uuid state)
                   :save-block (f rng conn state base-uuid)
                   :upsert-property (f rng conn)
                   :set-block-property (f rng conn state base-uuid gen-uuid)
                   :remove-block-property (f rng conn state base-uuid gen-uuid)
                   :delete-property-value (f rng conn state base-uuid gen-uuid)
                   :create-property-text-block (f rng conn)
                   :batch-set-property (f rng conn state base-uuid gen-uuid)
                   :batch-remove-property (f rng conn state base-uuid gen-uuid)
                   :batch-delete-property-value (f rng conn state base-uuid gen-uuid)
                   :class-add-property (f rng conn)
                   :class-remove-property (f rng conn)
                   :upsert-closed-value (f rng conn)
                   :delete-closed-value (f rng conn)
                   :add-existing-values-to-closed-values (f rng conn)
                   :insert-blocks (f rng conn state base-uuid {:gen-uuid gen-uuid})
                   :delete-blocks (f rng conn state)
                   :move-blocks (f rng conn state base-uuid)
                   :move-blocks-up-down (f rng conn state)
                   :indent-outdent-blocks (f rng conn state)
                   :toggle-reaction (f rng conn state)
                   :transact (f rng conn state)
                   :undo (f rng repo)
                   :redo (f rng repo)
                   :create-block (f rng conn state base-uuid {:gen-uuid gen-uuid})
                   :update-title (f rng conn state base-uuid)
                   :move-block (f rng conn state base-uuid)
                   :copy-paste-block-tree-into-empty-target (f rng conn state base-uuid)
                   :cut-paste-block-with-child (f rng conn state base-uuid)
                   (:collapse-expand-blocks :toggle-tag) (f rng conn state)
                   (:editor-backspace :editor-forward-delete :editor-promote :editor-split :editor-paste)
                   (f name rng conn state gen-uuid)
                   :delete-block (f rng conn state)
                   (f rng conn))]
      (when result
        (swap! history conj (cond-> (assoc result :type :op :step step)
                              repo (assoc :repo repo)
                              context (assoc :context context)))))))

;; Build the oracle from the input tree and the user's edit, independently
;; of both the server sanitizer and the uploading client's resulting DB.
(defn- editor-tree [db]
  (into {} (keep (fn [[id block]]
                   (when-not (:block/page? block)
                     [id [(:block/title block) (:block/parent block) (:block/page block)]])))
        (block-attr-map db)))

(defn- upload-editor-batch! [server from to]
  (let [journal (atom [])
        pending (sync-apply/pending-txs (:repo from))
        {:keys [tx-entries drop-tx-ids]} (build-upload-plan (:conn from) pending)]
    (is (seq tx-entries))
    (is (empty? drop-tx-ids))
    (d/listen! server ::editor-journal
               (fn [{:keys [db-before db-after tx-data tx-meta]}]
                 (swap! journal conj
                        {:tx-data (vec (db-normalize/normalize-tx-data db-after db-before tx-data))
                         :outliner-op (:outliner-op tx-meta)})))
    (try
      (doseq [{:keys [tx-data outliner-op]} tx-entries]
        (#'sync-handler/apply-tx-entry!
         server {:tx (sqlite-util/write-transit-str tx-data) :outliner-op outliner-op}))
      (finally (d/unlisten! server ::editor-journal)))
    (sync-apply/mark-pending-txs-false! (:repo from) (mapv :tx-id tx-entries))
    (sync-apply/apply-remote-txs! (:repo to) (:client to) @journal)))

(defn- sync-editor-edit! [server from to]
  ;; A pull can enqueue a repair for duplicate order keys or rebase a
  ;; concurrent edit. Publish it before checking the final user data.
  (loop [writer from reader to remaining 8]
    (when (zero? remaining)
      (throw (ex-info "Editor sync did not settle" {:repo (:repo writer)})))
    (upload-editor-batch! server writer reader)
    (when (seq (sync-apply/pending-txs (:repo reader)))
      (recur reader writer (dec remaining))))
  (doseq [repo [repo-a repo-b]]
    (is (empty? (sync-apply/pending-txs repo)))
    (is (zero? (client-op/get-failed-local-tx-count repo)))))

(defn- annotate-subtree! [conn child linked]
  (let [property (ensure-property! conn "Related node" {:logseq.property/type :node
                                                       :db/cardinality :db.cardinality/one})
        eid #(d/entid @conn [:block/uuid %])]
    (apply-ops! conn [[:save-block [{:block/uuid child :block/title (str "child [[" linked "]]")
                                    :block/refs [{:block/uuid linked}]} {}]]
                      [:set-block-property [(eid child) (:db/ident property) (eid linked)]]
                      [:collapse-expand-blocks [[{:block/uuid child :block/collapsed? true}] {}]]]
                {})
    (:db/ident property)))

(defn- editor-fixture! [rng action]
  (let [conn (db-test/create-conn)
        gen #(rng-uuid rng)
        page (gen)
        _ (ensure-base-page! conn page)
        add (fn [parent title]
              (let [id (gen)]
                (create-block! conn (d/entity @conn [:block/uuid parent]) title id)
                id))
        destination (if (= action :editor-paste)
                      (second (worker-page/create! conn "Jan 15th, 2026" :journal? true))
                      (let [id (gen)] (create-page! conn "Destination" id) id))
        root (add page "untouched")
        promote? (= action :editor-promote)
        cut? (= action :cut-paste-block-with-child)
        b (add root (if promote? "" "B"))
        a (add root "A-tail")
        target (when cut? (add a ""))
        child (add b "child")
        leaf (reduce (fn [parent i] (add parent (str "depth-" i)))
                     child (range (inc (rand-int! rng 4))))
        _ (dotimes [i (rand-int! rng 4)] (add b (str "sibling-" i)))
        promoted (when promote? (add b "next"))
        linked (gen)
        _ (create-page! conn "Linked page" linked)
        property (annotate-subtree! conn child linked)
        split (gen)
        nested (gen)
        before (editor-tree @conn)
        original-order (mapv :block/uuid (ldb/get-children (d/entity @conn [:block/uuid b])))
        [parent order] (case action
                         (:editor-split :editor-paste) [root [a split b]]
                         :editor-promote [promoted (subvec original-order 1)]
                         :cut-paste-block-with-child [b original-order]
                         [a original-order])
        reparent (fn [tree parent]
                   (reduce-kv (fn [acc id [_ p]]
                                (if (= p b) (assoc-in acc [id 1] parent) acc))
                              (dissoc tree b) tree))
        expected (case action
                   :editor-paste (assoc before split ["pasted" root page] nested ["nested" split page])
                   :editor-split (assoc before a ["A-" root page] split ["tail" root page])
                   :editor-promote (assoc (reparent before promoted) promoted ["next" root page])
                   :cut-paste-block-with-child (assoc-in (dissoc before target) [b 1] a)
                   (assoc-in (reparent before a) [a 0] "A-tailB"))
        candidates (case action
                     (:editor-paste :editor-split) #{a}
                     :cut-paste-block-with-child #{b target}
                     #{b})]
    {:conn conn :page page :before before :expected expected :candidates candidates :ids [split nested]
     :parent parent :order order :leaf leaf :child child :destination destination :property property :linked linked}))

(defn- editor-case! [rng action]
  (let [{:keys [conn page before expected candidates ids parent order leaf child destination property linked]}
        (editor-fixture! rng action)
        fresh (atom ids)
        verify (fn [replica model label]
                 (let [ent (d/entity @replica [:block/uuid child])]
                   (is (= model (editor-tree @replica)) label)
                   (is (= linked (:block/uuid (get ent property))) "preserve page property")
                   (is (some #{linked} (map :block/uuid (:block/refs ent))) "preserve backlink")
                   (is (true? (:block/collapsed? ent)) "preserve folded state")))
        peer (d/conn-from-db @conn)
        server (d/conn-from-db @conn)
        from {:repo repo-a :conn conn :client (make-client repo-a)
              :state (atom {:pages #{page} :blocks candidates}) :gen-uuid #(ffirst (swap-vals! fresh next))}
        to {:repo repo-b :conn peer :client (make-client repo-b)}
        history (atom [])]
    (with-test-repos {repo-a {:conn conn :ops-conn (new-client-ops-db)}
                      repo-b {:conn peer :ops-conn (new-client-ops-db)}}
      (fn []
        (verify conn before "fixture")
        (run-ops! rng from 1 history :pick-op-opts {:enable-ops #{action}})
        (is (= [action] (mapv :op @history)))
        (verify conn expected "local edit")
        (sync-editor-edit! server from to)
        (doseq [replica [conn server peer]]
          (verify replica expected "preserve UUIDs, titles, parents and pages")
          (is (= order (mapv :block/uuid (ldb/get-children (d/entity @replica [:block/uuid parent]))))
              "preserve sibling order"))
        (when-not (= action :cut-paste-block-with-child)
          (doseq [[operation model] [[undo-redo/undo before] [undo-redo/redo expected]]]
            (operation repo-a)
            (verify conn model "local undo or redo")
            (sync-editor-edit! server from to)
            (doseq [replica [conn server peer]]
              (verify replica model "synced undo or redo"))))
        (update-title! peer leaf "edited on peer")
        (sync-editor-edit! server to from)
        (doseq [replica [conn server peer]]
          (verify replica (assoc-in expected [leaf 0] "edited on peer") "deep descendant remains editable"))
        ;; Move the subtree while the peer edits its deepest descendant offline.
        (let [source (d/entity @conn [:block/uuid child])
              moving (block-and-descendant-uuids @conn source)
              moved (reduce (fn [tree id] (assoc-in tree [id 2] destination))
                            (-> expected
                                (assoc-in [leaf 0] "offline final")
                                (assoc-in [child 1] destination))
                            moving)]
          (move-block! conn source (d/entity @conn [:block/uuid destination]))
          (update-title! peer leaf "offline draft")
          (update-title! peer leaf "offline final")
          (if (zero? (rand-int! rng 2))
            (sync-editor-edit! server to from)
            (sync-editor-edit! server from to))
          (doseq [replica [conn server peer]]
            (verify replica moved "independent move and edit survive reconnect"))
          (when (= action :editor-forward-delete)
            (delete-page! conn destination)
            (sync-editor-edit! server from to)
            (doseq [replica [conn server peer]]
              (is (ldb/recycled? (d/entity @replica [:block/uuid destination]))))
            (apply-ops! peer [[:restore-recycled [destination]]] {})
            (sync-editor-edit! server to from)
            (doseq [replica [conn server peer]]
              (is (not (ldb/recycled? (d/entity @replica [:block/uuid destination]))))
              (verify replica moved "restore the page from the peer's recycle bin"))))))))

(deftest editor-subtree-preservation-property-test
  (let [seed (or (env-seed) default-seed)
        rng (make-rng seed)]
    (doseq [action [:editor-backspace :editor-forward-delete :editor-promote
                    :editor-split :editor-paste :cut-paste-block-with-child]]
      (testing (str "seed=" seed " action=" action)
        (editor-case! rng action)))))

(defn- with-merge-pipeline [f]
  (let [previous @ldb/*transact-pipeline-fn]
    (reset! ldb/*transact-pipeline-fn worker-pipeline/transact-pipeline)
    (try (f) (finally (reset! ldb/*transact-pipeline-fn previous)))))

(deftest merge-node-reference-test
  (doseq [action [:editor-backspace :editor-forward-delete]
          linked? [false true]]
    (testing (str action " linked? " linked?)
      (let [rng (make-rng 453124065)
            gen #(rng-uuid rng)
            conn (db-test/create-conn)
            page (gen)
            left (gen)
            right (gen)
            child (gen)
            entity (fn [c id] (d/entity @c [:block/uuid id]))]
        (with-merge-pipeline
          (fn []
            (ensure-base-page! conn page)
            (create-block! conn (entity conn page) "Beta" right)
            (create-block! conn (entity conn page) "Alpha-" left)
            (create-block! conn (entity conn right) "note" child)
            (let [tag (ensure-class! rng conn)
                  property (ensure-property! conn "Related" {:logseq.property/type :node
                                                             :db/cardinality :db.cardinality/one})]
              (apply-ops! conn [[:batch-set-property [[right] :block/tags (:db/id tag) {}]]] {})
              (when linked?
                (apply-ops! conn [[:set-block-property [left (:db/ident property)
                                                        (:db/id (entity conn right))]]] {})))))
        (is (= linked? (contains? (set (map :block/uuid (:block/refs (entity conn left)))) right)))
        (let [server (d/conn-from-db @conn)
              peer (d/conn-from-db @conn)
              from {:repo repo-a :conn conn :client (make-client repo-a)}
              to {:repo repo-b :conn peer :client (make-client repo-b)}]
          (with-test-repos {repo-a {:conn conn :ops-conn (new-client-ops-db)}
                            repo-b {:conn peer :ops-conn (new-client-ops-db)}}
            (fn []
              (with-merge-pipeline
                #(op-editor! action rng conn (atom {:pages #{page} :blocks #{right}}) gen))
              (is (= "Alpha-Beta" (:block/title (entity conn left))) "local merge")
              (sync-editor-edit! server from to)
              (doseq [[label c] [["server" server] ["peer" peer] ["writer" conn]]]
                (is (= "Alpha-Beta" (:block/title (entity c left))) label)
                (is (= left (-> (entity c child) :block/parent :block/uuid)) label)
                (is (nil? (entity c right)) label)))))))))

;; Snapshot the user's data before the server has a chance to rewrite it.
;; An offline burst has one writer, so no competing change can explain loss.
(defn- user-facts [db]
  (into {}
        (map (fn [id]
               (let [entity (d/entity db [:block/uuid id])]
                 ;; Order repairs can change keys without changing visible order.
                 [id (into #{[:children (->> (ldb/get-children entity)
                                             (remove :logseq.property/created-from-property)
                                             (mapv :block/uuid))]}
                           (keep (fn [{:keys [a v]}]
                                   (when-not (contains? #{:block/tx-id :block/updated-at :block/order} a)
                                     [a (if (#'sync-apply/ref-attr? db a)
                                          (let [target (d/entity db v)]
                                            (or (:block/uuid target) (:db/ident target)
                                                (throw (ex-info "Unresolved reference" {:attr a :id v}))))
                                          v)])))
                           (d/datoms db :eavt (:db/id entity)))])))
        (active-block-uuids db)))

(defn- serial-edit-batches! [seed]
  (let [rng (make-rng seed)
        gen #(rng-uuid rng)
        page (gen)
        server (db-test/create-conn)
        _ (ensure-base-page! server page)
        state (atom {:pages #{page} :blocks #{}})
        history (atom [])
        clients (mapv (fn [repo]
                        {:repo repo :conn (d/conn-from-db @server) :client (make-client repo)
                         :gen-uuid gen :state state :base-uuid page})
                      [repo-a repo-b])]
    (with-test-repos (into {} (map (fn [{:keys [repo conn]}]
                                     [repo {:conn conn :ops-conn (new-client-ops-db)}]) clients))
      (fn []
        (dotimes [batch 12]
          (let [i (rand-int! rng 2)
                writer (clients i)
                peer (clients (- 1 i))
                target (+ (count @history) 1 (rand-int! rng 8))]
            ;; Operations without an eligible target do not count as edits.
            (loop [attempts 32]
              (when (< (count @history) target)
                (when (zero? attempts)
                  (throw (ex-info "No eligible operations" {:seed seed :batch batch})))
                (run-ops! rng writer (- target (count @history)) history)
                (recur (dec attempts))))
            (testing (str "seed=" seed " batch=" batch " ops=" (mapv :op @history))
              (let [expected (user-facts @(:conn writer))]
                (when (seq (sync-apply/pending-txs (:repo writer)))
                  (sync-editor-edit! server writer peer))
                (doseq [conn [server (:conn peer) (:conn writer)]]
                  (is (= expected (user-facts @conn))))))))))))

(deftest serial-edit-batches-property-test
  (serial-edit-batches! (or (env-seed) default-seed)))

(deftest undo-restores-sibling-order-across-sync-test
  (serial-edit-batches! 1527630022))

(defn- fault-log! [& fields]
  (when (env-seed)
    (.write (.-stdout js/process) (str (string/join " " fields) "\n"))))

;; Three writers own disjoint rows on the same page. Record each accepted
;; branch before networking so unanimous loss cannot pass as convergence.
(defn- fault-edit! [{:keys [repo conn root]} seed destination]
  (let [rng (make-rng seed)
        gen #(rng-uuid rng)
        entity #(d/entity @conn [:block/uuid %])
        text #(str "**离线** 📝 é " repo "-" % " [file](../assets/note.pdf)")
        size (if (zero? (rand-int! rng 12)) 64 (+ 4 (rand-int! rng 9)))
        ids (vec (repeatedly size gen))
        rows (mapv (fn [i id] {:block/uuid id :block/title (text i)}) (range) ids)
        extra (gen)
        anchor (gen)]
    (apply-ops! conn [[:insert-blocks [rows root {:keep-uuid? true :sibling? false :outliner-op :paste}]]]
                {:outliner-op :paste})
    (doseq [id ids] (is (some? (entity id)) (str "pasted " id)))
    (create-block! conn (entity destination) (str repo "-target") anchor)
    (create-block! conn (entity (first ids)) (text "child") extra)
    (move-block! conn (entity (first ids)) (entity anchor))
    (apply-ops! conn [[:save-block [{:block/uuid anchor
                                    :block/title (str (text "links") " [[" root "]] [[" extra "]]")
                                    :block/refs [{:block/uuid root} {:block/uuid extra}]} {}]]] {})
    (let [live (atom (subvec ids 1))
          count-ops (if (= size 64) 64 (+ 8 (rand-int! rng 13)))]
      (dotimes [i count-ops]
        (let [id (rand-nth! rng @live)
              parent (rand-nth! rng [root anchor])
              kind (rand-int! rng 5)]
          (case kind
            0 (let [fresh (gen)]
                (create-block! conn (entity parent) (text fresh) fresh)
                (swap! live conj fresh))
            1 (move-block! conn (entity id) (entity parent))
            2 (when (> (count @live) 2)
                (delete-block! conn id)
                (swap! live #(filterv (partial not= id) %)))
            3 (apply-ops! conn [[:collapse-expand-blocks
                                 [[{:block/uuid id :block/collapsed? (even? i)}] {}]]] {})
            4 (update-title! conn id (text i)))))
      ;; Exercise consecutive history operations without crossing into another writer.
      (let [before (editor-tree @conn)]
        (doseq [s ["draft" "final"]] (update-title! conn extra (text s)))
        (dotimes [_ 2] (undo-redo/undo repo))
        (is (= before (editor-tree @conn)) (str repo " undo"))
        (dotimes [_ 2] (undo-redo/redo repo))
        (is (= (text "final") (:block/title (entity extra))) (str repo " redo")))
      (fault-log! "stream" repo seed size count-ops)
      (into [root anchor (first ids) extra] @live))))

(defn- fault-client [dir repo root db]
  (let [Database (js/require "better-sqlite3")
        path (str dir "/" repo)
        sql (#'sync-node-storage/wrap-db (new Database (str path ".db")))
        ops (new Database (str path ".ops"))]
    (client-op/ensure-sqlite-schema! ops)
    (sync-storage/init-schema! sql)
    {:repo repo :root root :sql sql :ops-conn ops :online? true :client (make-client repo)
     :conn (if db
             (d/conn-from-datoms (d/datoms db :eavt) (d/schema db)
                                 {:storage (sync-storage/new-sqlite-storage sql)})
             (ldb/restore-storage-conn (sync-storage/new-sqlite-storage sql)))}))

(defn- reopen-fault-client! [dir {:keys [repo conn root sql ops-conn]}]
  (let [before (editor-tree @conn)
        pending (sync-apply/pending-txs repo)
        cursor (client-op/get-local-tx repo)]
    (d/unlisten! conn (keyword "db-sync-sim" repo))
    (.close sql)
    (.close ops-conn)
    (swap! client-op/*repo->pending-local-tx-count dissoc repo)
    (undo-redo/clear-history! repo)
    (let [{:keys [conn ops-conn] :as reopened} (fault-client dir repo root nil)]
      (swap! db-conn/conns assoc repo conn)
      (swap! worker-state/*datascript-conns assoc repo conn)
      (swap! worker-state/*client-ops-conns assoc repo ops-conn)
      (listen-sim! repo conn)
      (is (= cursor (client-op/get-local-tx repo)) (str repo " restart cursor"))
      (is (= pending (sync-apply/pending-txs repo)) (str repo " restart queue"))
      (is (= before (editor-tree @conn)) (str repo " restart graph"))
      reopened)))

(defn- fault-sync! [server clients rng restart!]
  (let [first-index (rand-int! rng 3)
        second-index (mod (+ first-index 1 (rand-int! rng 2)) 3)
        order [first-index second-index (- 3 first-index second-index)]
        at #(get @clients %)
        plan (fn [{:keys [repo conn]}]
               (:tx-entries (build-upload-plan conn (sync-apply/pending-txs repo))))
        before (:t @server)
        delayed (plan (at second-index))
        entries (plan (at first-index))
        prefix (inc (rand-int! rng (count entries)))
        pre (rand-int! rng 3)]
    (fault-log! "network" order "restart" pre "lost-ack" prefix)
    (restart! pre)
    ;; Commit a random prefix of the upload, then
    ;; lose its ACK. A delayed upload and a duplicate arrive with stale cursors.
    (is (seq delayed))
    (is (:accepted? (server-upload! server before (subvec entries 0 prefix))))
    (restart! first-index)
    (let [confirmed (:t @server)]
      (doseq [batch [delayed entries]]
        (is (false? (:accepted? (server-upload! server before batch))))
        (is (= confirmed (:t @server)))))
    (dotimes [_ (+ 2 (rand-int! rng 6))]
      (let [i (rand-int! rng 3)]
        (case (rand-int! rng 4)
          0 (restart! i)
          1 (let [{:keys [repo]} (at i)
                  cursor (client-op/get-local-tx repo)]
              ;; Drop the pull response. The next reconnect must request it again.
              (server-pull server cursor)
              (is (= cursor (client-op/get-local-tx repo))))
          (sync-client! server (at i)))))
    (sync-loop! server (mapv at order))))

(defn- check-fault-replicas! [server clients expected]
  (doseq [{:keys [repo conn]} (conj clients {:conn (:conn @server)})]
    (when repo
      (is (empty? (sync-apply/pending-txs repo)) (str repo " pending"))
      (is (= (:t @server) (client-op/get-local-tx repo)) (str repo " cursor"))
      (is (zero? (client-op/get-failed-local-tx-count repo)) (str repo " failed writes")))
    (let [facts (user-facts @conn)]
      (is (= (user-facts @(:conn @server)) facts) (str repo " replica agreement"))
      (is (= (set (keys expected)) (set (keys facts))) (str repo " live rows"))
      (doseq [[id attrs] expected]
        (is (= attrs (get facts id)) (str repo " preserved " id))))))

(defn- run-faults! [seed]
  (let [rng (make-rng seed)
        gen #(rng-uuid rng)
        page (gen)
        dest (gen)
        roots (vec (repeatedly 3 gen))
        server (make-server)
        db (:conn @server)
        _ (ensure-base-page! db page)
        _ (create-page! db "Destination" dest)
        _ (doseq [id roots] (create-block! db (d/entity @db [:block/uuid page]) (str id) id))
        base @db
        fs (js/require "node:fs")
        dir (.mkdtempSync fs (str (.tmpdir (js/require "node:os")) "/sync-fault-"))
        clients (atom (mapv #(fault-client dir %1 %2 @db) [repo-a repo-b repo-c] roots))
        restart! (fn [i] (swap! clients update i (partial reopen-fault-client! dir)))]
    (try
      (with-test-repos (into {} (map (juxt :repo identity) @clients))
        (fn []
          (doseq [{:keys [repo]} @clients] (client-op/update-local-tx repo 0))
          (let [expected (reduce (fn [acc {:keys [conn] :as client}]
                                   (let [ids (fault-edit! client (inc (rand-int! rng 2147483646)) dest)
                                         facts (user-facts @conn)]
                                     (is (every? (partial contains? facts) ids) "all local survivors exist")
                                     (merge acc (select-keys facts ids))))
                                 {} @clients)]
            (with-redefs [server-upload! worker-upload!]
              (fault-sync! server clients rng restart!))
            ;; Destination contains independently inserted siblings. Their relative
            ;; order is determined by the merge, not by a single writer.
            (let [final (user-facts @db)
                  children #(set (:children (into {} (get final %))))
                  created #(get (into {} %) :block/created-at)]
              (is (= (set roots) (children page)))
              (is (= (set (keep (fn [[id attrs]]
                                  (when (= dest (:block/parent (into {} attrs))) id)) expected))
                     (children dest)))
              (fault-log! "creation-time-changes"
                          (count (filter (fn [[id attrs]] (not= (created attrs) (created (get final id))))
                                         expected)))
              (check-fault-replicas! server @clients
                                     (merge (select-keys final [page dest]) expected)))
            [base (mapv :tx (:txs @server)) (user-facts @db)])))
      (finally
        (doseq [{:keys [sql ops-conn]} @clients]
          (.close sql)
          (when (.-open ops-conn) (.close ops-conn)))
        (.rmSync fs dir #js {:recursive true :force true})))))

(defn- offline-clients [db]
  (mapv (fn [repo]
          {:repo repo :conn (d/conn-from-db db) :online? true
           :client (make-client repo) :ops-conn (new-client-ops-db)})
        [repo-a repo-b repo-c]))

(deftest offline-delete-with-escaped-subtree-test
  (let [rng (make-rng (or (env-seed) default-seed))
        gen #(rng-uuid rng)
        page (gen)
        dest (gen)
        chain (vec (repeatedly (+ 4 (rand-int! rng 6)) gen))
        index (inc (rand-int! rng (- (count chain) 2)))
        moved (nth chain index)
        leaf (peek chain)
        added (gen)
        server (make-server)
        db (:conn @server)
        block #(d/entity @%1 [:block/uuid %2])]
    (ensure-base-page! db page)
    (create-page! db "Escape" dest)
    (doseq [[parent id] (map vector (cons page chain) chain)]
      (create-block! db (block db parent) (str id) id))
    (let [[a b c :as clients] (offline-clients @db)
          order (if (zero? (rand-int! rng 2)) [b c a] [c b a])]
      (fault-log! "escape" (count chain) index (:repo (first order)))
      (with-test-repos (into {} (map (juxt :repo identity) clients))
        (fn []
          (doseq [{:keys [repo]} clients] (client-op/update-local-tx repo 0))
          (apply-ops! (:conn a) [[:delete-blocks [[(first chain)] {}]]] {:outliner-op :delete-blocks})
          (move-block! (:conn b) (block (:conn b) moved) (block (:conn b) dest))
          (update-title! (:conn c) leaf "edited offline")
          (create-block! (:conn c) (block (:conn c) leaf) "added offline" added)
          ;; Publish the move and edit before replaying the stale ancestor delete.
          (with-redefs [server-upload! worker-upload!]
            (sync-loop! server (subvec order 0 2)))
          (let [survivors (conj (subvec chain index) added)
                expected (select-keys (user-facts @db) survivors)]
            (is (= (count survivors) (count expected)))
            (is (= dest (:block/uuid (:block/parent (block db moved)))))
            (is (= "edited offline" (:block/title (block db leaf))))
            (is (= "added offline" (:block/title (block db added))))
            (with-redefs [server-upload! worker-upload!]
              (sync-loop! server order))
            (fault-log! "survivors" (count survivors) (count (select-keys (user-facts @db) survivors))
                        "stored" (count (filter #(block db %) survivors))
                        "trashed" (count (filter #(:logseq.property/deleted-at (block db %)) survivors)))
            (doseq [conn (cons db (map :conn clients))]
              (is (nil? (block conn (first chain))) "ancestor was deleted")
              (is (= expected (select-keys (user-facts @conn) survivors))
                  "stale delete preserves the moved subtree"))
            (doseq [{:keys [repo]} clients]
              (is (empty? (sync-apply/pending-txs repo)))
              (is (= (:t @server) (client-op/get-local-tx repo))))))))))

(defn- pull-before-disconnect! [server client]
  ;; The client receives a pull but loses the connection before its upload.
  (let [repo (:repo client)
        history #(mapv (juxt :tx-id :db-sync/undo-redo) (sync-apply/pending-txs repo))
        before (history)]
    (is (seq before))
    (with-redefs [server-upload! (constantly {:accepted? false})]
      (is (sync-client! server client)))
    (is (= (:t @server) (client-op/get-local-tx repo)))
    (is (= before (history)) "replaying a pending action preserves its identity and direction")))

(defn- exercise-stale-delete! [seed kind]
  (let [rng (make-rng seed)
        gen #(rng-uuid rng)
        page (gen)
        chain (vec (repeatedly (+ 4 (rand-int! rng 6)) gen))
        leaf (peek chain)
        added (gen)
        other (gen)
        later (gen)
        server (make-server)
        db (:conn @server)
        block #(d/entity @%1 [:block/uuid %2])]
    (ensure-base-page! db page)
    (doseq [[parent id] (map vector (cons page chain) chain)]
      (create-block! db (block db parent) (str id) id))
    (create-block! db (block db page) "other root" other)
    (let [[a b c :as clients] (offline-clients @db)
          order (if (zero? (rand-int! rng 2)) [b c a] [c b a])
          history (rand-int! rng 3)
          interrupted? (zero? (rand-int! rng 2))
          roots (cond-> [(first chain)] (= kind :both) (conj other))]
      (fault-log! "stale-delete" seed kind (count chain) (:repo (first order)) history interrupted?)
      (with-test-repos (into {} (map (juxt :repo identity) clients))
        (fn []
          (doseq [{:keys [repo]} clients] (client-op/update-local-tx repo 0))
          (apply-ops! (:conn a) [[:delete-blocks [roots {}]]] {:outliner-op :delete-blocks})
          (is (nil? (block (:conn a) leaf)))
          (when (pos? history)
            (undo-redo/undo repo-a)
            (is (some? (block (:conn a) leaf))))
          (when (= history 2)
            (undo-redo/redo repo-a)
            (is (nil? (block (:conn a) leaf))))
          (create-block! (:conn a) (block (:conn a) page) "after delete" later)
          (when interrupted?
            (create-block! (:conn b) (block (:conn b) page) "unrelated" (gen))
            (with-redefs [server-upload! worker-upload!] (sync-loop! server [b]))
            (pull-before-disconnect! server a))
          (when (not= kind :insert) (update-title! (:conn b) leaf "edited offline"))
          (when (not= kind :edit)
            (create-block! (:conn c) (block (:conn c) leaf) "added offline" added))
          (with-redefs [server-upload! worker-upload!]
            (sync-loop! server (subvec order 0 2))
            (let [ids (cond-> (conj chain other) (not= kind :edit) (conj added))
                  expected (select-keys (user-facts @db) ids)]
              (is (= (count ids) (count expected)))
              (when (not= kind :insert) (is (= "edited offline" (:block/title (block db leaf)))))
              (when (not= kind :edit) (is (= "added offline" (:block/title (block db added)))))
              (sync-loop! server order)
              (doseq [conn (cons db (map :conn clients))]
                (is (= expected (select-keys (user-facts @conn) ids)) "preserve the complete branch")
                (is (= "after delete" (:block/title (block conn later))) "independent write succeeds"))
              (doseq [{:keys [repo]} clients]
                (is (= (if (= repo repo-a) (max 1 history) 0) (client-op/get-failed-local-tx-count repo)))
                (is (empty? (sync-apply/pending-txs repo)))
                (is (= (:t @server) (client-op/get-local-tx repo)))))))))))

(deftest offline-delete-protects-remote-descendants-test
  (let [seed (or (env-seed) default-seed)]
    (doseq [kind [:edit :insert :both]]
      (testing (str "seed=" seed " " kind)
        (exercise-stale-delete! seed kind)))))

(deftest local-subtree-delete-undo-redo-test
  (let [seed (or (env-seed) default-seed)
        rng (make-rng seed)
        gen #(rng-uuid rng)
        page (gen)
        chain (vec (repeatedly (+ 4 (rand-int! rng 6)) gen))
        leaf (peek chain)
        extra (gen)
        sibling (gen)
        index (rand-int! rng (dec (count chain)))
        conn (db-test/create-conn)
        block #(d/entity @conn [:block/uuid %])]
    (ensure-base-page! conn page)
    (create-block! conn (block page) "unrelated" sibling)
    (doseq [[parent id] (map vector (cons page chain) chain)]
      (create-block! conn (block parent) (str id) id))
    (with-test-repos {repo-a {:conn conn :ops-conn (new-client-ops-db)}}
      (fn []
        (let [before (editor-tree @conn)]
          (update-title! conn leaf (str "local edit 📝 " seed))
          (create-block! conn (block leaf) "new child" extra)
          (let [edited (editor-tree @conn)
                removed (apply dissoc edited (conj (subvec chain index) extra))]
            (delete-block! conn (nth chain index))
            (is (= removed (editor-tree @conn)))
            (undo-redo/undo repo-a)
            (is (= edited (editor-tree @conn)) "undo restores the edited branch")
            (dotimes [_ 2] (undo-redo/undo repo-a))
            (is (= before (editor-tree @conn)) "undo restores the initial tree")
            (dotimes [_ 2] (undo-redo/redo repo-a))
            (is (= edited (editor-tree @conn)))
            (undo-redo/redo repo-a)
            (is (= removed (editor-tree @conn)) "redo removes only the selected branch")))))))

(defn- remote-subtree-change! [conn kind leaf sibling]
  (let [block #(d/entity @conn [:block/uuid %])
        child (block leaf)
        other (block sibling)]
    (case kind
      :local (update-title! conn sibling "unrelated")
      :edit (update-title! conn leaf "remote edit")
      :insert (create-block! conn child "remote child" (random-uuid))
      :moved-in (move-block! conn other child)
      :moved-out (do (move-block! conn child other)
                     (update-title! conn leaf "moved and edited"))
      :fold (apply-ops! conn [[:collapse-expand-blocks [[{:block/uuid leaf :block/collapsed? true}] {}]]] {})
      :property (let [p (ensure-property! conn sim-default-property-title sim-default-property-schema)]
                  (apply-ops! conn [[:set-block-property [(:db/id child) (:db/ident p) "remote value"]]] {}))
      :tag (let [tag (ensure-class! (make-rng 1337) conn)]
             (apply-ops! conn [[:set-block-property [leaf :block/tags (:db/id tag)]]] {})))))

(defn- with-delete-clients [f]
  (let [[page root leaf sibling] (repeatedly 4 random-uuid)
        server (make-server)
        db (:conn @server)
        block #(d/entity @%1 [:block/uuid %2])
        _ (ensure-base-page! db page)
        _ (create-block! db (block db page) "parent" root)
        _ (create-block! db (block db root) "leaf" leaf)
        _ (create-block! db (block db page) "sibling" sibling)
        fs (js/require "node:fs")
        dir (.mkdtempSync fs (str (.tmpdir (js/require "node:os")) "/local-delete-"))
        a (atom (fault-client dir repo-a root @db))
        b {:repo repo-b :conn (d/conn-from-db @db) :online? true
           :client (make-client repo-b) :ops-conn (new-client-ops-db)}]
    (try
      (with-test-repos {repo-a @a repo-b b}
        (fn []
          (doseq [repo [repo-a repo-b]] (client-op/update-local-tx repo 0))
          (with-redefs [server-upload! worker-upload!]
            (f {:server server :db db :a a :b b :block block :root root :leaf leaf :sibling sibling
                :restart! #(swap! a (partial reopen-fault-client! dir))}))))
      (finally
        (.close (:sql @a))
        (when (.-open (:ops-conn @a)) (.close (:ops-conn @a)))
        (.rmSync fs dir #js {:recursive true :force true})))))

(defn- exercise-delete-history! [kind history interrupted? {:keys [server db a b block root leaf sibling restart!]}]
  (let [blocked? (not (#{:local :moved-out} kind))
        retained? (or blocked? (= history :undo))
        failed (if blocked? (if (= history :redo) 2 1) 0)]
    (when (= kind :local) (update-title! (:conn @a) leaf "my draft"))
    (delete-block! (:conn @a) root)
    (is (nil? (block (:conn @a) leaf)))
    (when (#{:undo :redo} history)
      (undo-redo/undo repo-a)
      (is (some? (block (:conn @a) leaf))))
    (when (= history :redo)
      (undo-redo/redo repo-a)
      (is (nil? (block (:conn @a) root))))
    (when interrupted?
      (update-title! (:conn b) sibling "first pull")
      (sync-loop! server [b])
      (pull-before-disconnect! server @a))
    (restart!)
    (let [initial (user-facts @db)]
      (remote-subtree-change! (:conn b) kind leaf sibling)
      (sync-loop! server [b])
      (let [expected (user-facts @db)]
        (is (not= (get initial (if (= kind :local) sibling leaf))
                  (get expected (if (= kind :local) sibling leaf))) "remote change was committed")
        (sync-loop! server [b @a])
        (restart!)
        (doseq [conn [db (:conn @a) (:conn b)]]
          (is (= retained? (some? (block conn root))))
          (is (= (or retained? (= kind :moved-out)) (some? (block conn leaf))))
          (case kind
            :local (do (is (= "unrelated" (:block/title (block conn sibling))))
                       (when retained? (is (= "my draft" (:block/title (block conn leaf))))))
            :moved-out (is (= (get expected leaf) (get (user-facts @conn) leaf)))
            (is (= expected (user-facts @conn)) "stale history cannot replace accepted edits")))))
    (is (= failed (client-op/get-failed-local-tx-count repo-a)))
    (update-title! (:conn @a) sibling "after restart")
    (sync-loop! server [@a b])
    (is (= "after restart" (:block/title (block (:conn b) sibling))))
    (is (= failed (client-op/get-failed-local-tx-count repo-a)))
    (doseq [repo [repo-a repo-b]]
      (is (empty? (sync-apply/pending-txs repo)))
      (is (= (:t @server) (client-op/get-local-tx repo))))))

(deftest offline-delete-local-history-and-restart-test
  (doseq [kind [:local :edit :insert :moved-in :moved-out :fold :property :tag]
          history [:delete :undo :redo]
          interrupted? [false true]]
    (testing (str kind " " history " interrupted=" interrupted?)
      (with-delete-clients (partial exercise-delete-history! kind history interrupted?)))))

(deftest committed-delete-keeps-offline-writes-in-failed-history-test
  (doseq [kind [:edit :insert]
          interrupted? [false true]]
    (testing (str kind " interrupted=" interrupted?)
      (with-delete-clients
        (fn [{:keys [server db a b block root leaf sibling restart!]}]
          (remote-subtree-change! (:conn @a) kind leaf sibling)
          (let [[pending] (sync-apply/pending-txs repo-a)
                title (if (= kind :edit) "remote edit" "remote child")
                changed (if (= kind :edit)
                          leaf
                          (:block/uuid (first (ldb/get-children (block (:conn @a) leaf)))))]
            (is (seq (:tx pending)))
            (is (uuid? changed))
            (is (= title (:block/title (block (:conn @a) changed))))
            (when interrupted?
              (update-title! (:conn b) sibling "first pull")
              (sync-loop! server [b])
              (pull-before-disconnect! server @a))
            (restart!)
            (delete-block! (:conn b) root)
            (sync-loop! server [b])
            (is (nil? (block db root)))
            (let [queued (client-op/get-local-tx-entry repo-a (:tx-id pending))]
              (is (some (fn [[operation _ attr value]]
                          (and (= operation :db/add) (= attr :block/title) (= value title)))
                        (:tx queued)))
              (sync-loop! server [b @a])
              (restart!)
              (update-title! (:conn @a) sibling "after restart")
              (sync-loop! server [@a b])
              (is (= 1 (client-op/get-failed-local-tx-count repo-a)))
              (is (= queued (client-op/get-local-tx-entry repo-a (:tx-id pending))))
              (doseq [repo [repo-a repo-b]]
                (is (empty? (sync-apply/pending-txs repo)))
                (is (= (:t @server) (client-op/get-local-tx repo))))
              (doseq [conn [db (:conn @a) (:conn b)]]
                (is (nil? (block conn root)))
                (is (nil? (block conn leaf)))
                (is (nil? (block conn changed)))
                (is (= "after restart" (:block/title (block conn sibling))))))))))))

(defn- exercise-property-clear! [batch? kind interrupted? {:keys [server db a b block leaf root sibling restart!]}]
  (let [conn (:conn @a)
        property (:db/ident (ensure-property! conn sim-default-property-title sim-default-property-schema))
        link (:db/ident (ensure-property! conn "Link Test" {:logseq.property/type :node
                                                              :db/cardinality :db.cardinality/one}))
        value (random-uuid)
        other (random-uuid)
        note (random-uuid)
        conflict? (contains? #{:edit :insert :direct :wrapped} kind)
        owners (if batch? [[leaf value] [root other]] [[leaf value]])
        linked #(-> (block %1 %2) (get property) :block/uuid)]
    (doseq [[owner id] owners]
      (apply-ops! conn [[:create-property-text-block [owner property "text value" {:new-block-id id}]]] {}))
    (when (= :existing-child kind)
      (create-block! conn (block conn value) "old note" note))
    (sync-loop! server [@a b])
    (doseq [[owner id] owners]
      (is (= id (linked db owner))))
    (if batch?
      (apply-ops! conn [[:batch-remove-property [[leaf root] property]]] {:outliner-op :batch-remove-property})
      (apply-ops! conn [[:remove-block-property [leaf property]]] {:outliner-op :remove-block-property}))
    (doseq [[owner _] owners]
      (is (nil? (linked conn owner))))
    (when interrupted?
      (update-title! (:conn b) sibling "first pull")
      (sync-loop! server [b])
      (pull-before-disconnect! server @a))
    (restart!)
    (case kind
      :edit (update-title! (:conn b) value "peer edit")
      :insert (create-block! (:conn b) (block (:conn b) value) "peer note" note)
      :direct (apply-ops! (:conn b) [[:set-block-property [sibling link (:db/id (block (:conn b) value))]]] {})
      :wrapped (apply-ops! (:conn b) [[:set-block-property [sibling link (str value)]]] {})
      :plain (update-title! (:conn b) sibling (str value))
      (update-title! (:conn b) sibling "unrelated"))
    (sync-loop! server [b])
    (when (#{:direct :wrapped} kind)
      (is (= (if (= :direct kind) value (str value))
             (get (get (block db sibling) link) (if (= :direct kind) :block/uuid :block/title)))))
    (when (#{:edit :insert} kind)
      (is (= (if (= :edit kind) "peer edit" "peer note")
             (:block/title (block db (if (= :edit kind) value note))))))
    (sync-loop! server [@a b])
    (restart!)
    (update-title! (:conn @a) root "after restart")
    (sync-loop! server [@a b])
    (is (= (if conflict? 1 0) (client-op/get-failed-local-tx-count repo-a)))
    (is (empty? (sync-apply/pending-txs repo-a)))
    (doseq [replica [db (:conn @a) (:conn b)]]
      (is (= "after restart" (:block/title (block replica root))))
      (case kind
        :direct (is (= value (:block/uuid (get (block replica sibling) link))))
        :wrapped (is (= (str value) (:block/title (get (block replica sibling) link))))
        :plain (is (= (str value) (:block/title (block replica sibling))))
        nil)
      (doseq [[owner id] owners]
        (is (= (when conflict? id) (linked replica owner)))
        (if (or conflict? (and (= id value) (= :existing-child kind)))
          (is (= (if (and (= id value) (= :edit kind)) "peer edit" "text value")
                 (:block/title (block replica id))))
          (is (nil? (block replica id)))))
      (when (#{:insert :existing-child} kind)
        (is (= (if (= :insert kind) "peer note" "old note") (:block/title (block replica note))))
        (is (= value (:block/uuid (:block/parent (block replica note)))))))))

(deftest offline-property-clear-preserves-remote-work-test
  (doseq [batch? [false true]
          kind [:edit :insert :direct :wrapped :plain :unrelated :existing-child]
          interrupted? [false true]]
    (testing (str "batch=" batch? " " kind " interrupted=" interrupted?)
      (with-delete-clients (partial exercise-property-clear! batch? kind interrupted?)))))

(deftest independent-clients-faults-test
  (let [seed (or (env-seed) default-seed)]
    (fault-log! "fault seed" seed)
    (async done
      (let [[base journal expected] (run-faults! seed)
            receiver (d/conn-from-db base)]
        (-> (p/let [key (crypt/<generate-aes-key)
                    sealed (p/all (mapv #(sync-crypt/<encrypt-tx-data key %) journal))
                    wire (sqlite-util/write-transit-str sealed)
                    opened (p/all (mapv #(sync-crypt/<decrypt-tx-data key %)
                                        (sqlite-util/read-transit-str wire)))]
              (is (not (string/includes? wire "离线")) "no plaintext titles")
              (is (= journal opened) "encrypted journal")
              (doseq [tx opened] (ldb/transact! receiver tx {:op :apply-client-tx}))
              (is (= expected (user-facts @receiver)) "encrypted replay"))
            (p/catch (fn [error] (is false (str "seed=" seed " " error))))
            (p/finally done))))))

(deftest ^:long two-clients-online-offline-sim-test
  (testing "db-sync convergence with online/offline client and random ops"
    (prn :debug "run two-clients-online-offline-sim-test")
    (let [seed (or (env-seed) default-seed)
          rng (make-rng seed)
          gen-uuid #(rng-uuid rng)
          base-uuid (gen-uuid)
          conn-a (db-test/create-conn)
          ops-a (new-client-ops-db)
          client-a (make-client repo-a)
          server (make-server)
          history (atom [])
          state-a (atom {:pages #{base-uuid} :blocks #{}})]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}}
        (fn []
          (let [{:keys [_repro restore]} (install-invalid-tx-repro! seed history)]
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (record-meta! history {:seed seed :base-uuid base-uuid})
              (ensure-base-page! conn-a base-uuid)
              (client-op/update-local-tx repo-a 0)
              (let [clients [{:repo repo-a :conn conn-a :client client-a :online? true :gen-uuid gen-uuid}]]
                (prn :debug :phase-a)
                ;; Phase A: online
                (dotimes [_ 500]
                  (let [client (first clients)]
                    (run-ops! rng (assoc client :base-uuid base-uuid :state state-a)
                              1
                              history
                              {:pick-op-opts {:disable-ops #{:undo :redo}}
                               :context {:phase :phase-a}})
                    (sync-loop! server clients)))

                ;; Phase B: offline
                (prn :debug :phase-b-offline)
                (let [clients-a [{:repo repo-a :conn conn-a :client client-a :online? false}]]
                  (dotimes [_ 500]
                    (run-ops! rng {:repo repo-a :conn conn-a :base-uuid base-uuid :state state-a :gen-uuid gen-uuid}
                              1
                              history
                              {:pick-op-opts {:disable-ops #{:undo :redo}}
                               :context {:phase :phase-b-offline}})
                    (sync-loop! server clients-a)))

                ;; Phase C: reconnect
                (prn :debug :phase-c-reconnect)
                (sync-loop! server clients)

                ;; Final sync
                (prn :debug :final-sync)
                (sync-loop! server clients)

                (let [issues-a (db-issues @conn-a)]
                  (when (seq issues-a)
                    (report-history! seed history {:type :db-issues :repo repo-a :issues issues-a}))
                  (is (empty? issues-a) (str "db A issues seed=" seed " " (pr-str issues-a))))

                (let [attrs-a (block-attr-map @conn-a)]
                  (is (seq attrs-a)
                      (str "db empty seed=" seed " history=" (count @history)))))
              (finally
                (restore)))))))))

(deftest ^:long ^:large-vars/cleanup-todo two-clients-offline-concurrent-undo-redo-merge-sim-test
  (testing "client B keeps anchor blocks/titles after reconnect while client A does heavy undo/redo"
    (let [seed (or (env-seed) default-seed)
          rng (make-rng seed)
          gen-uuid #(rng-uuid rng)
          base-uuid (gen-uuid)
          conn-a (create-remote-conn)
          conn-b (create-remote-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)
          history (atom [])
          state-a (atom {:pages #{base-uuid} :blocks #{}})
          state-b (atom {:pages #{base-uuid} :blocks #{}})]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (let [{:keys [repro restore]} (install-invalid-tx-repro! seed history)
                listener-a ::checksum-sync-a
                listener-b ::checksum-sync-b
                update-local-checksum!
                (fn [repo conn listener-key]
                  (d/listen! conn listener-key
                             (fn [tx-report]
                               (when-not (:batch-tx? @conn)
                                 (when (seq (:tx-data tx-report))
                                   (db-sync/update-local-sync-checksum! repo tx-report))))))]
            (update-local-checksum! repo-a conn-a listener-a)
            (update-local-checksum! repo-b conn-b listener-b)
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (record-meta! history {:seed seed :base-uuid base-uuid})
              (doseq [conn [conn-a conn-b]]
                (ensure-base-page! conn base-uuid))
              (doseq [repo [repo-a repo-b]]
                (client-op/update-local-tx repo 0))
              (client-op/update-local-checksum repo-a (sync-checksum/recompute-checksum @conn-a) (:max-tx @conn-a))
              (client-op/update-local-checksum repo-b (sync-checksum/recompute-checksum @conn-b) (:max-tx @conn-b))

              ;; Seed stable anchors (non-empty titles) that A won't touch.
              (let [base-a (d/entity @conn-a [:block/uuid base-uuid])
                    anchor-uuids (vec
                                  (for [i (range 10)]
                                    (let [u (gen-uuid)]
                                      (create-block! conn-a base-a (str "anchor-" i) u)
                                      u)))
                    clients-online [{:repo repo-a :conn conn-a :client client-a :online? true :gen-uuid gen-uuid}
                                    {:repo repo-b :conn conn-b :client client-b :online? true :gen-uuid gen-uuid}]
                    clients-a-only [{:repo repo-a :conn conn-a :client client-a :online? true :gen-uuid gen-uuid}
                                    {:repo repo-b :conn conn-b :client client-b :online? false :gen-uuid gen-uuid}]]
                (sync-loop! server clients-online)

                ;; A online: heavy add/remove/cut-paste + undo/redo while B offline.
                (let [a-parent (gen-uuid)
                      a-child (gen-uuid)
                      a-target (gen-uuid)
                      base-a (d/entity @conn-a [:block/uuid base-uuid])]
                  (create-block! conn-a base-a "a-parent" a-parent)
                  (create-block! conn-a (d/entity @conn-a [:block/uuid a-parent]) "a-child" a-child)
                  (create-block! conn-a base-a "" a-target)
                  (swap! state-a update :blocks into #{a-parent a-child a-target}))

                ;; B local workspace (separate from anchors).
                (let [b-parent (gen-uuid)
                      b-child (gen-uuid)
                      b-target (gen-uuid)
                      base-b (d/entity @conn-b [:block/uuid base-uuid])]
                  (create-block! conn-b base-b "b-parent" b-parent)
                  (create-block! conn-b (d/entity @conn-b [:block/uuid b-parent]) "b-child" b-child)
                  (create-block! conn-b base-b "" b-target)
                  (swap! state-b update :blocks into #{b-parent b-child b-target}))

                (dotimes [_ op-runs]
                  (run-ops! rng {:repo repo-a
                                 :conn conn-a
                                 :base-uuid base-uuid
                                 :state state-a
                                 :gen-uuid gen-uuid}
                            1
                            history
                            {:pick-op-opts {:enable-ops #{:undo
                                                          :redo
                                                          :create-block
                                                          :delete-block
                                                          :cut-paste-block-with-child}}
                             :context {:phase :a-online-b-offline}})
                  (sync-loop! server clients-a-only))

                ;; B offline: local edits to anchors + local block ops.
                (dotimes [i op-runs]
                  (when-let [anchor-uuid (rand-nth! rng anchor-uuids)]
                    (when-let [ent (d/entity @conn-b [:block/uuid anchor-uuid])]
                      (let [new-title (str "b-local-" i)]
                        (update-title! conn-b anchor-uuid new-title)
                        (swap! history conj {:type :op
                                             :op :update-title
                                             :repo repo-b
                                             :uuid anchor-uuid
                                             :title new-title
                                             :step i
                                             :anchor-existed? (some? ent)
                                             :context {:phase :b-offline-local-anchor-edit}}))))
                  (run-ops! rng {:repo repo-b
                                 :conn conn-b
                                 :base-uuid base-uuid
                                 :state state-b
                                 :gen-uuid gen-uuid}
                            1
                            history
                            {:pick-op-opts {:enable-ops #{:undo
                                                          :redo
                                                          :create-block
                                                          :delete-block
                                                          :cut-paste-block-with-child}}
                             :context {:phase :b-offline-local-ops}}))

                ;; Reconnect and merge (large backlogs need many rounds).
                (let [rounds (sync-until-idle! server clients-online 300)]
                  (is (< rounds 300)
                      (str "sync did not become idle seed=" seed " rounds=" rounds)))

                (let [issues-a (db-issues @conn-a)
                      issues-b (db-issues @conn-b)
                      attrs-a (block-attr-map @conn-a)
                      attrs-b (block-attr-map @conn-b)]
                  (is (empty? issues-a) (str "db A issues seed=" seed " " (pr-str issues-a)))
                  (is (empty? issues-b) (str "db B issues seed=" seed " " (pr-str issues-b)))
                  (assert-synced-attrs! seed history attrs-a attrs-b attrs-b)
                  (is (= (sync-checksum/recompute-checksum @conn-a)
                         (client-op/get-local-checksum repo-a)))
                  (is (= (sync-checksum/recompute-checksum @conn-b)
                         (client-op/get-local-checksum repo-b)))
                  (doseq [anchor-uuid anchor-uuids]
                    (let [ent-a (d/entity @conn-a [:block/uuid anchor-uuid])
                          ent-b (d/entity @conn-b [:block/uuid anchor-uuid])]
                      (is (some? ent-a) (str "anchor missing in A seed=" seed " uuid=" anchor-uuid))
                      (is (some? ent-b) (str "anchor missing in B seed=" seed " uuid=" anchor-uuid))
                      (is (not (string/blank? (or (:block/title ent-a) ""))) (str "anchor title blank in A seed=" seed " uuid=" anchor-uuid))
                      (is (not (string/blank? (or (:block/title ent-b) ""))) (str "anchor title blank in B seed=" seed " uuid=" anchor-uuid))))
                  (assert-no-invalid-tx! seed history repro)))
              (finally
                (d/unlisten! conn-a listener-a)
                (d/unlisten! conn-b listener-b)
                (restore)))))))))

(deftest ^:long two-clients-rebase-keeps-local-title-after-reverse-tx-test
  (testing "two clients keep local title after reverse tx with newer tx id"
    (let [base-uuid (uuid "11111111-1111-1111-1111-111111111111")
          block-uuid (uuid "22222222-2222-2222-2222-222222222222")
          conn-a (create-remote-conn)
          conn-b (create-remote-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (let [listener-a ::checksum-sync-a
                listener-b ::checksum-sync-b
                update-local-checksum!
                (fn [repo conn]
                  (d/listen! conn (if (= repo repo-a) listener-a listener-b)
                             (fn [tx-report]
                               (when-not (:batch-tx? @conn)
                                 (when (seq (:tx-data tx-report))
                                   (db-sync/update-local-sync-checksum! repo tx-report))))))]
            (update-local-checksum! repo-a conn-a)
            (update-local-checksum! repo-b conn-b)
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (client-op/update-local-tx repo-a 0)
              (client-op/update-local-tx repo-b 0)
              (client-op/update-local-checksum repo-a (sync-checksum/recompute-checksum @conn-a) (:max-tx @conn-a))
              (client-op/update-local-checksum repo-b (sync-checksum/recompute-checksum @conn-b) (:max-tx @conn-b))
              (ensure-base-page! conn-a base-uuid)
              (let [base (d/entity @conn-a [:block/uuid base-uuid])]
                (create-block! conn-a base "before" block-uuid))
              (sync-loop! server [{:repo repo-a :conn conn-a :client client-a :online? true}])
              (sync-loop! server [{:repo repo-b :conn conn-b :client client-b :online? true}])
              (is (= "before" (:block/title (d/entity @conn-b [:block/uuid block-uuid]))))
              (update-title! conn-a block-uuid "test")
              (is (seq (#'sync-apply/pending-txs repo-a)))
              (d/transact! conn-b [[:db/add [:block/uuid block-uuid] :block/updated-at 1710000000000]])
              (sync-loop! server [{:repo repo-b :conn conn-b :client client-b :online? true}])
              (sync-loop! server [{:repo repo-a :conn conn-a :client client-a :online? true}])
              (is (= "test" (:block/title (d/entity @conn-a [:block/uuid block-uuid]))))
              (is (= (sync-checksum/recompute-checksum @conn-a)
                     (client-op/get-local-checksum repo-a)))
              (is (= (sync-checksum/recompute-checksum @conn-b)
                     (client-op/get-local-checksum repo-b)))
              (finally
                (d/unlisten! conn-a listener-a)
                (d/unlisten! conn-b listener-b)))))))))

(deftest ^:long undo-redo-indent-sequence-does-not-produce-invalid-entity-test
  (testing "undo/redo of add-1 add-2 indent-2 should remain valid after another undo"
    (let [seed 20260321
          base-uuid (uuid "61111111-1111-1111-1111-111111111111")
          block-1-uuid (uuid "62222222-2222-2222-2222-222222222222")
          block-2-uuid (uuid "63333333-3333-3333-3333-333333333333")
          conn-a (db-test/create-conn-with-blocks
                  {:pages-and-blocks [{:page {:block/title base-page-title
                                              :block/uuid base-uuid}
                                       :blocks []}]})
          ops-a (new-client-ops-db)
          history (atom [])]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}}
        (fn []
          (let [{:keys [repro restore]} (install-invalid-tx-repro! seed history)]
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (client-op/update-local-tx repo-a 0)
              (let [base-page (d/entity @conn-a [:block/uuid base-uuid])
                    tx-meta {:client-id "db-sync-sim-client"
                             :local-tx? true}]
                (apply-ops! conn-a
                                        [[:insert-blocks [[{:block/uuid block-1-uuid
                                                            :block/title ""}]
                                                          (:db/id base-page)
                                                          {:sibling? false
                                                           :keep-uuid? true}]]]
                                        tx-meta)
                (apply-ops! conn-a
                                        [[:save-block [{:block/uuid block-1-uuid
                                                        :block/title "1"}
                                                       nil]]]
                                        tx-meta)
                (let [block-1 (d/entity @conn-a [:block/uuid block-1-uuid])]
                  (apply-ops! conn-a
                                          [[:insert-blocks [[{:block/uuid block-2-uuid
                                                              :block/title ""}]
                                                            (:db/id block-1)
                                                            {:sibling? true
                                                             :keep-uuid? true}]]]
                                          tx-meta))
                (apply-ops! conn-a
                                        [[:save-block [{:block/uuid block-2-uuid
                                                        :block/title "2"}
                                                       nil]]]
                                        tx-meta)
                (let [block-2 (d/entity @conn-a [:block/uuid block-2-uuid])]
                  (apply-ops! conn-a
                                          [[:indent-outdent-blocks [[(:db/id block-2)] true {}]]]
                                          tx-meta))
                (loop [undo-count 0]
                  (if (= :frontend.worker.undo-redo/empty-undo-stack
                         (undo-redo/undo repo-a))
                    (do
                      (is (pos? undo-count))
                      (loop [redo-count 0]
                        (if (= :frontend.worker.undo-redo/empty-redo-stack
                               (undo-redo/redo repo-a))
                          (is (= undo-count redo-count))
                          (recur (inc redo-count)))))
                    (recur (inc undo-count))))
                (let [block-2-after-redo (d/entity @conn-a [:block/uuid block-2-uuid])]
                  (is (some? block-2-after-redo))
                  (is (= block-1-uuid
                         (-> block-2-after-redo :block/parent :block/uuid))))
                (is (not= :frontend.worker.undo-redo/empty-undo-stack
                          (undo-redo/undo repo-a)))
                (let [block-2 (d/entity @conn-a [:block/uuid block-2-uuid])]
                  (is (some? block-2))
                  (is (= base-uuid (-> block-2 :block/page :block/uuid)))
                  (is (= base-uuid (-> block-2 :block/parent :block/uuid))))
                (is (nil? @repro)
                    (str "unexpected invalid tx payload: " (pr-str @repro))))
              (finally
                (restore)))))))))

(deftest ^:long two-clients-undo-skips-conflicted-move-but-keeps-db-valid-test
  (testing "undo skips a conflicted move while syncing the remaining safe history"
    (let [base-uuid (uuid "31111111-1111-1111-1111-111111111111")
          parent-a-uuid (uuid "32222222-2222-2222-2222-222222222222")
          parent-b-uuid (uuid "33333333-3333-3333-3333-333333333333")
          child-uuid (uuid "34444444-4444-4444-4444-444444444444")
          conn-a (db-test/create-conn)
          conn-b (db-test/create-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)
          seed 20260311
          history (atom [])]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (let [{:keys [repro restore]} (install-invalid-tx-repro! seed history)]
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (client-op/update-local-tx repo-a 0)
              (client-op/update-local-tx repo-b 0)
              (ensure-base-page! conn-a base-uuid)
              (let [base-a (d/entity @conn-a [:block/uuid base-uuid])]
                (create-block! conn-a base-a "parent-a" parent-a-uuid)
                (create-block! conn-a base-a "parent-b" parent-b-uuid)
                (let [parent-a (d/entity @conn-a [:block/uuid parent-a-uuid])]
                  (create-block! conn-a parent-a "seed-child" child-uuid)))
              (sync-until-idle! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                                        {:repo repo-b :conn conn-b :client client-b :online? true}]
                                20)

              (update-title! conn-a child-uuid "local-title")
              (move-block! conn-a
                           {:block/uuid child-uuid}
                           {:block/uuid parent-b-uuid})
              (sync-until-idle! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                                        {:repo repo-b :conn conn-b :client client-b :online? true}]
                                50)

              (delete-block! conn-b parent-a-uuid)
              (sync-until-idle! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                                        {:repo repo-b :conn conn-b :client client-b :online? true}]
                                50)

              (is (not= :frontend.worker.undo-redo/empty-undo-stack
                        (undo-redo/undo repo-a)))

              (let [rounds (sync-until-idle! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                                                     {:repo repo-b :conn conn-b :client client-b :online? true}]
                                             50)
                    child-a (d/entity @conn-a [:block/uuid child-uuid])
                    child-b (d/entity @conn-b [:block/uuid child-uuid])
                    attrs-a (block-attr-map @conn-a)
                    attrs-b (block-attr-map @conn-b)
                    issues-a (db-issues @conn-a)
                    issues-b (db-issues @conn-b)]
                (is (< rounds 50) (str "sync did not become idle rounds=" rounds))
                (is (= "seed-child" (:block/title child-a)))
                (is (= "seed-child" (:block/title child-b)))
                (is (= parent-b-uuid
                       (:block/uuid (:block/parent child-a))))
                (is (= parent-b-uuid
                       (:block/uuid (:block/parent child-b))))
                (is (empty? issues-a) (str "db A issues " (pr-str issues-a)))
                (is (empty? issues-b) (str "db B issues " (pr-str issues-b)))
                (assert-synced-attrs! seed history attrs-a attrs-b attrs-b)
                (assert-no-invalid-tx! seed history repro))
              (finally
                (restore)))))))))

(deftest ^:long two-clients-syncs-undo-of-new-block-test
  (testing "undoing a newly created block syncs the retractEntity to other clients"
    (let [base-uuid (uuid "51111111-1111-1111-1111-111111111111")
          block-uuid (uuid "52222222-2222-2222-2222-222222222222")
          conn-a (db-test/create-conn)
          conn-b (db-test/create-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (reset! db-sync/*repo->latest-remote-tx {})
          (doseq [repo [repo-a repo-b]]
            (client-op/update-local-tx repo 0))
          (ensure-base-page! conn-a base-uuid)
          (sync-loop! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                              {:repo repo-b :conn conn-b :client client-b :online? true}])
          (let [base-a (d/entity @conn-a [:block/uuid base-uuid])]
            (create-block! conn-a base-a "temp" block-uuid))
          (sync-loop! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                              {:repo repo-b :conn conn-b :client client-b :online? true}])
          (is (some? (d/entity @conn-a [:block/uuid block-uuid])))
          (is (some? (d/entity @conn-b [:block/uuid block-uuid])))
          (is (not= :frontend.worker.undo-redo/empty-undo-stack
                    (undo-redo/undo repo-a)))
          (let [pending (#'sync-apply/pending-txs repo-a)
                retract-block? (fn [item]
                                 (= [:db/retractEntity [:block/uuid block-uuid]]
                                    (take 2 item)))]
            (is (seq pending))
            (is (some (fn [{:keys [tx]}]
                        (some retract-block? tx))
                      pending)))
          (sync-loop! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                              {:repo repo-b :conn conn-b :client client-b :online? true}])
          (is (nil? (d/entity @conn-a [:block/uuid block-uuid])))
          (is (nil? (d/entity @conn-b [:block/uuid block-uuid])))
          (is (nil? (d/entity @(get @server :conn) [:block/uuid block-uuid]))))))))

(defonce op-runs 200)

(defn- undo-all!
  [repo max-steps]
  (loop [steps 0]
    (when (>= steps max-steps)
      (throw (ex-info "undo-all exceeded max steps"
                      {:repo repo
                       :max-steps max-steps})))
    (let [result (undo-redo/undo repo)]
      (if (= :frontend.worker.undo-redo/empty-undo-stack result)
        steps
        (recur (inc steps))))))

(defn- redo-all!
  [repo max-steps]
  (loop [steps 0]
    (when (>= steps max-steps)
      (throw (ex-info "redo-all exceeded max steps"
                      {:repo repo
                       :max-steps max-steps})))
    (let [result (undo-redo/redo repo)]
      (if (= :frontend.worker.undo-redo/empty-redo-stack result)
        steps
        (recur (inc steps))))))

(deftest ^:long two-clients-offline-insert-delete-indent-undo-redo-keeps-checksum-cache-aligned-test
  (testing "both clients offline insert/delete/indent/outdent + undo-all/redo-all keep cached checksums aligned after reconnect"
    (let [seed (or (env-seed) default-seed)
          rng (make-rng seed)
          gen-uuid #(rng-uuid rng)
          base-uuid (gen-uuid)
          conn-a (create-remote-conn)
          conn-b (create-remote-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (let [listener-a ::checksum-sync-a
                listener-b ::checksum-sync-b
                update-local-checksum!
                (fn [repo conn listener-key]
                  (d/listen! conn listener-key
                             (fn [tx-report]
                               (when-not (:batch-tx? @conn)
                                 (when (seq (:tx-data tx-report))
                                   (db-sync/update-local-sync-checksum! repo tx-report)))))
                  nil)
                run-offline-seq!
                (fn [repo conn label-prefix]
                  (let [base (d/entity @conn [:block/uuid base-uuid])
                        p1 (gen-uuid)
                        child (gen-uuid)
                        temp (gen-uuid)]
                    (create-block! conn base (str label-prefix "-p1") p1)
                    (create-block! conn (d/entity @conn [:block/uuid p1]) (str label-prefix "-child") child)
                    (outliner-core/indent-outdent-blocks! conn [(d/entity @conn [:block/uuid child])] false {})
                    (outliner-core/indent-outdent-blocks! conn [(d/entity @conn [:block/uuid child])] true {})
                    (create-block! conn base (str label-prefix "-temp") temp)
                    (delete-block! conn temp)
                    (undo-all! repo 256)
                    (redo-all! repo 256)))]
            (update-local-checksum! repo-a conn-a listener-a)
            (update-local-checksum! repo-b conn-b listener-b)
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (doseq [repo [repo-a repo-b]]
                (client-op/update-local-tx repo 0))
              (ensure-base-page! conn-a base-uuid)
              (sync-loop! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                                  {:repo repo-b :conn conn-b :client client-b :online? true}])
              (client-op/update-local-checksum repo-a (sync-checksum/recompute-checksum @conn-a) (:max-tx @conn-a))
              (client-op/update-local-checksum repo-b (sync-checksum/recompute-checksum @conn-b) (:max-tx @conn-b))

              (run-offline-seq! repo-a conn-a "a")
              (run-offline-seq! repo-b conn-b "b")

              (let [rounds (sync-until-idle! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                                                     {:repo repo-b :conn conn-b :client client-b :online? true}]
                                            300)]
                (is (< rounds 300)))

              (let [checksum-a (sync-checksum/recompute-checksum @conn-a)
                    checksum-b (sync-checksum/recompute-checksum @conn-b)
                    cached-a (client-op/get-local-checksum repo-a)
                    cached-b (client-op/get-local-checksum repo-b)]
                (is (= checksum-a checksum-b))
                (is (= checksum-a cached-a))
                (is (= checksum-b cached-b)))
              (finally
                (d/unlisten! conn-a listener-a)
                (d/unlisten! conn-b listener-b)))))))))

(deftest ^:long two-clients-empty-child-undo-redo-reconnect-keeps-checksum-cache-aligned-test
  (testing "A online add empty child; B offline add empty child + undo/redo; reconnect keeps checksum cache aligned"
    (let [base-uuid (uuid "81111111-1111-1111-1111-111111111111")
          root-uuid (uuid "82222222-2222-2222-2222-222222222222")
          child-a-uuid (uuid "83333333-3333-3333-3333-333333333333")
          child-b-uuid (uuid "84444444-4444-4444-4444-444444444444")
          conn-a (create-remote-conn)
          conn-b (create-remote-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (let [listener-a ::checksum-sync-a
                listener-b ::checksum-sync-b
                update-local-checksum!
                (fn [repo conn listener-key]
                  (d/listen! conn listener-key
                             (fn [tx-report]
                               (when-not (:batch-tx? @conn)
                                 (when (seq (:tx-data tx-report))
                                   (db-sync/update-local-sync-checksum! repo tx-report)))))
                  nil)]
            (update-local-checksum! repo-a conn-a listener-a)
            (update-local-checksum! repo-b conn-b listener-b)
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (doseq [repo [repo-a repo-b]]
                (client-op/update-local-tx repo 0))

              ;; Both clients start with one shared block.
              (ensure-base-page! conn-a base-uuid)
              (let [base-a (d/entity @conn-a [:block/uuid base-uuid])]
                (create-block! conn-a base-a "1" root-uuid))

              (sync-until-idle! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                                        {:repo repo-b :conn conn-b :client client-b :online? true}]
                                128)
              (client-op/update-local-checksum repo-a (sync-checksum/recompute-checksum @conn-a) (:max-tx @conn-a))
              (client-op/update-local-checksum repo-b (sync-checksum/recompute-checksum @conn-b) (:max-tx @conn-b))

              ;; A stays online and adds an empty child under block 1.
              (create-block! conn-a (d/entity @conn-a [:block/uuid root-uuid]) "" child-a-uuid)
              (sync-until-idle! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                                        {:repo repo-b :conn conn-b :client client-b :online? false}]
                                128)

              ;; B offline adds an empty child under block 1, then undo + redo.
              (create-block! conn-b (d/entity @conn-b [:block/uuid root-uuid]) "" child-b-uuid)
              (is (not= :frontend.worker.undo-redo/empty-undo-stack
                        (undo-redo/undo repo-b)))
              (is (not= :frontend.worker.undo-redo/empty-redo-stack
                        (undo-redo/redo repo-b)))

              ;; B reconnects.
              (let [rounds (sync-until-idle! server [{:repo repo-a :conn conn-a :client client-a :online? true}
                                                     {:repo repo-b :conn conn-b :client client-b :online? true}]
                                            300)]
                (is (< rounds 300)))

              (let [checksum-a (sync-checksum/recompute-checksum @conn-a)
                    checksum-b (sync-checksum/recompute-checksum @conn-b)
                    checksum-server (sync-checksum/recompute-checksum @(get @server :conn))
                    cached-a (client-op/get-local-checksum repo-a)
                    cached-b (client-op/get-local-checksum repo-b)]
                (is (= checksum-a checksum-b))
                (is (= checksum-a checksum-server))
                (is (= checksum-a cached-a))
                (is (= checksum-b cached-b)))
              (finally
                (d/unlisten! conn-a listener-a)
                (d/unlisten! conn-b listener-b)))))))))

(deftest ^:long ^:large-vars/cleanup-todo all-core-outliner-ops-local-undo-redo-random-sim-test
  (testing "local randomized stress simulation runs weighted ops and keeps undo-all/redo-all roundtrips valid"
    (let [seed (or (env-seed) default-seed)
          rng (make-rng seed)
          gen-uuid #(rng-uuid rng)
          coverage-ops local-undo-redo-coverage-ops
          coverage-op-table (build-weighted-op-table coverage-ops local-undo-redo-op-weights :coverage)
          cycle-ops (set (keys local-undo-redo-cycle-op-weights))
          cycle-op-table (build-weighted-op-table cycle-ops local-undo-redo-cycle-op-weights :cycle)
          base-uuid (gen-uuid)
          conn (db-test/create-conn)
          ops-conn (new-client-ops-db)
          history (atom [])
          state (atom {:pages #{base-uuid} :blocks #{}})
          client-context {:repo repo-a
                          :conn conn
                          :base-uuid base-uuid
                          :state state
                          :gen-uuid gen-uuid}]
      (with-test-repos {repo-a {:conn conn :ops-conn ops-conn}}
        (fn []
          (let [{:keys [repro restore]} (install-invalid-tx-repro! seed history)]
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (record-meta! history {:seed seed
                                     :base-uuid base-uuid
                                     :phase :local-undo-redo-stress
                                     :run-count local-undo-redo-run-count
                                     :full-cycle-runs local-undo-redo-full-cycle-runs})
              (ensure-base-page! conn base-uuid)
              (client-op/update-local-tx repo-a 0)

              ;; Random warmup to provide realistic, non-trivial local history.
              (run-ops! rng client-context 50 history
                        {:pick-op-opts {:enable-ops coverage-ops
                                        :disable-ops #{:undo :redo}}
                         :op-table-override coverage-op-table
                         :context {:phase :warmup}})

              ;; Guarantee every required op is actually exercised at least once.
              (doseq [op (sort coverage-ops)]
                (let [executed? (or (pos? (op-count history op))
                                    (ensure-op-recorded! rng
                                                         client-context
                                                         history
                                                         op
                                                         120
                                                         :op-table-override coverage-op-table))]
                  (is executed?
                      (str "failed to execute op=" op " seed=" seed))))

              ;; Keep all-core coverage checks separate from full undo-all/redo-all cycles.
              (let [issues (db-issues @conn)]
                (is (empty? issues)
                    (str "db issues before cycle stress seed=" seed " " (pr-str issues))))
              (assert-no-invalid-tx! seed history repro)
              (undo-redo/clear-history! repo-a)

              ;; Long weighted random stress run on undo-safe operation families.
              (run-ops! rng client-context local-undo-redo-run-count history
                        {:pick-op-opts {:enable-ops cycle-ops}
                         :op-table-override cycle-op-table
                         :context {:phase :cycle-stress}})

              ;; Ensure at least one concrete undoable change before undo-all cycles.
              (is (ensure-op-recorded! rng
                                       client-context
                                       history
                                       :create-block
                                       120
                                       :op-table-override cycle-op-table)
                  (str "failed to prepare undo stack seed=" seed))

              (let [max-stack-steps (+ (* 2 local-undo-redo-run-count) 5000)]
                (dotimes [cycle-idx local-undo-redo-full-cycle-runs]
                  (let [undo-steps (undo-all! repo-a max-stack-steps)
                        issues-after-undo (db-issues @conn)]
                    (is (pos? undo-steps)
                        (str "expected undo steps cycle=" cycle-idx " seed=" seed))
                    (is (empty? issues-after-undo)
                        (str "db issues after undo-all cycle=" cycle-idx " seed=" seed
                             " " (pr-str issues-after-undo)))
                    (assert-no-invalid-tx! seed history repro)
                    (let [redo-steps (redo-all! repo-a max-stack-steps)
                          issues-after-redo (db-issues @conn)
                          attrs-after-redo (block-attr-map @conn)]
                      (is (pos? redo-steps)
                          (str "expected redo steps cycle=" cycle-idx " seed=" seed))
                      (is (empty? issues-after-redo)
                          (str "db issues after redo-all cycle=" cycle-idx " seed=" seed
                               " " (pr-str issues-after-redo)))
                      (is (seq attrs-after-redo)
                          (str "db should not be empty after redo-all cycle=" cycle-idx
                               " seed=" seed))
                      (assert-no-invalid-tx! seed history repro)))))

              (let [issues (db-issues @conn)]
                (is (empty? issues)
                    (str "db issues seed=" seed " " (pr-str issues))))
              (assert-no-invalid-tx! seed history repro)
              (finally
                (restore)))))))))

(defn- run-random-ops!
  [rng server clients repo->state base-uuid history run-ops-opts steps]
  (dotimes [_ steps]
    (let [client (rand-nth! rng clients)
          state (get repo->state (:repo client))]
      (run-ops! rng (assoc client :base-uuid base-uuid :state state) 1 history run-ops-opts)
      (sync-loop! server clients))))

(defn- run-local-ops!
  [rng conn base-uuid state history run-ops-opts steps gen-uuid]
  (dotimes [_ steps]
    (run-ops! rng {:conn conn :base-uuid base-uuid :state state :gen-uuid gen-uuid} 1 history run-ops-opts)))

(defn- assert-synced-attrs!
  [seed history attrs-a attrs-b attrs-c]
  (when-not (= attrs-a attrs-b)
    (let [[a b] (take 2 (data/diff attrs-a attrs-b))]
      (prn :debug :diff :attrs-a a :attrs-b b)))
  (when-not (= attrs-a attrs-c)
    (let [[a c] (take 2 (data/diff attrs-a attrs-c))]
      (prn :debug :diff :attrs-a a :attrs-c c)))
  (when (or (not= attrs-a attrs-b) (not= attrs-a attrs-c))
    (report-history! seed history {:type :attrs-mismatch}))
  (is (= attrs-a attrs-b)
      (str "db mismatch A/B seed=" seed
           " a=" (count attrs-a)
           " b=" (count attrs-b)
           " history=" (count @history)))
  (is (= attrs-a attrs-c)
      (str "db mismatch A/C seed=" seed
           " a=" (count attrs-a)
           " c=" (count attrs-c)
           " history=" (count @history))))

(defn- assert-no-invalid-tx!
  [seed history repro]
  (when-let [payload @repro]
    (report-history! seed history {:type :unexpected-invalid-tx
                                   :tx-meta (:tx-meta payload)
                                   :errors (:errors payload)}))
  (is (nil? @repro)
      (str "unexpected invalid tx seed=" seed
           " tx-meta=" (pr-str (:tx-meta @repro))
           " errors=" (pr-str (:errors @repro)))))

(defn- assert-checksum-cache-aligned!
  [seed _history server repo+conn]
  (let [states (mapv (fn [{:keys [repo conn]}]
                       {:repo repo
                        :full (sync-checksum/recompute-checksum @conn)
                        :cached (client-op/get-local-checksum repo)})
                     repo+conn)
        full-checksums (mapv :full states)
        server-checksum (sync-checksum/recompute-checksum @(get @server :conn))]
    (when-not (and (= 1 (count (distinct full-checksums)))
                   (every? (fn [{:keys [full cached]}] (= full cached)) states)
                   (= (first full-checksums) server-checksum))
      (prn :db-sync-sim-checksum-cache-mismatch
           {:seed seed
            :states states
            :server-checksum server-checksum}))
    (is (= 1 (count (distinct full-checksums)))
        (str "full checksums diverged seed=" seed
             " states=" (pr-str states)))
    (doseq [{:keys [repo full cached]} states]
      (is (= full cached)
          (str "cached checksum mismatch seed=" seed
               " repo=" repo
               " full=" full
               " cached=" cached)))
    (is (= (first full-checksums) server-checksum)
        (str "server checksum mismatch seed=" seed
             " server=" server-checksum
             " client-full=" (first full-checksums)))))

(deftest ^:long every-core-outliner-op-uploads-with-and-without-rebase-test
  (doseq [op (sort (conj required-core-outliner-op-names :undo :redo))
          rebase? [false true]]
    (testing (str "upload " op ", rebase=" rebase?)
      (let [rng (make-rng 1337)
            gen-uuid #(rng-uuid rng)
            base-uuid (gen-uuid)
            remote-uuid (gen-uuid)
            conn (db-test/create-conn)
            server (make-server)
            history (atom [])
            client {:repo repo-a :conn conn :client (make-client repo-a)
                    :online? true :base-uuid base-uuid :gen-uuid gen-uuid
                    :state (atom {:pages #{base-uuid} :blocks #{}})}
            upload! server-upload!]
        (with-test-repos {repo-a {:conn conn :ops-conn (new-client-ops-db)}}
          (fn []
            (reset! db-sync/*repo->latest-remote-tx {})
            (client-op/update-local-tx repo-a 0)
            (ensure-base-page! conn base-uuid)
            (create-page! conn "Remote marker" remote-uuid)
            (sync-client! server client)
            (is (ensure-op-recorded! rng client history op 120))
            (when rebase?
              (server-upload! server (:t @server)
                              [{:tx-data [[:db/add [:block/uuid remote-uuid]
                                           :block/title "Remote marker edited"]]}]))
            (with-redefs [server-upload!
                          (fn [server t-before entries]
                            (let [actual-server (d/conn-from-db @(get @server :conn))]
                              (doseq [{:keys [tx-data outliner-op]} entries]
                                (#'sync-handler/apply-tx-entry!
                                 actual-server {:tx (sqlite-util/write-transit-str tx-data)
                                                :outliner-op outliner-op}))
                              (let [result (upload! server t-before entries)]
                                (is (= (sync-checksum/recompute-checksum @actual-server)
                                       (sync-checksum/recompute-checksum @(get @server :conn))))
                                result)))]
              (sync-client! server client))
            (is (empty? (sync-apply/pending-txs repo-a)))
            (is (= (sync-checksum/recompute-checksum @conn)
                   (sync-checksum/recompute-checksum @(get @server :conn))))))))))

(deftest ^:long two-clients-online-sim-test
  (testing "db-sync convergence with two online clients"
    (let [seed (or (env-seed) default-seed)
          rng (make-rng seed)
          gen-uuid #(rng-uuid rng)
          base-uuid (gen-uuid)
          conn-a (db-test/create-conn)
          conn-b (db-test/create-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)
          history (atom [])
          state-a (atom {:pages #{base-uuid} :blocks #{}})
          state-b (atom {:pages #{base-uuid} :blocks #{}})
          repo->state {repo-a state-a
                       repo-b state-b}]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (let [{:keys [_repro restore]} (install-invalid-tx-repro! seed history)]
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (record-meta! history {:seed seed :base-uuid base-uuid})
              (doseq [conn [conn-a conn-b]]
                (ensure-base-page! conn base-uuid))
              (doseq [repo [repo-a repo-b]]
                (client-op/update-local-tx repo 0))
              (let [clients [{:repo repo-a :conn conn-a :client client-a :online? true :gen-uuid gen-uuid}
                             {:repo repo-b :conn conn-b :client client-b :online? true :gen-uuid gen-uuid}]]
                (prn :debug :phase-a)
                (run-random-ops! rng server clients repo->state base-uuid history
                                 {:pick-op-opts {:disable-ops #{:undo :redo}}
                                  :context {:phase :phase-a}}
                                 op-runs)
                (prn :debug :final-sync)
                (sync-loop! server clients)
                (let [issues-a (db-issues @conn-a)
                      issues-b (db-issues @conn-b)]
                  (when (seq issues-a)
                    (report-history! seed history {:type :db-issues :repo repo-a :issues issues-a}))
                  (when (seq issues-b)
                    (report-history! seed history {:type :db-issues :repo repo-b :issues issues-b}))
                  (is (empty? issues-a) (str "db A issues seed=" seed " " (pr-str issues-a)))
                  (is (empty? issues-b) (str "db B issues seed=" seed " " (pr-str issues-b))))
                (let [attrs-a (block-attr-map @conn-a)
                      attrs-b (block-attr-map @conn-b)]
                  (assert-synced-attrs! seed history attrs-a attrs-b attrs-b)))
              (finally
                (restore)))))))))

(deftest ^:long ^:fix-me two-clients-cut-paste-random-sim-test
  (testing "db-sync convergence under random cut-paste with child operations"
    (let [seed (or (env-seed) default-seed)
          rng (make-rng seed)
          gen-uuid #(rng-uuid rng)
          cut-paste-runs (min op-runs 80)
          base-uuid (gen-uuid)
          conn-a (db-test/create-conn)
          conn-b (db-test/create-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)
          history (atom [])
          state-a (atom {:pages #{base-uuid} :blocks #{}})]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (let [{:keys [repro restore]} (install-invalid-tx-repro! seed history)]
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (record-meta! history {:seed seed :base-uuid base-uuid})
              (doseq [conn [conn-a conn-b]]
                (ensure-base-page! conn base-uuid))
              (doseq [repo [repo-a repo-b]]
                (client-op/update-local-tx repo 0))
              (let [clients [{:repo repo-a :conn conn-a :client client-a :online? true :gen-uuid gen-uuid}
                             {:repo repo-b :conn conn-b :client client-b :online? true :gen-uuid gen-uuid}]
                    base-a (d/entity @conn-a [:block/uuid base-uuid])
                    parent-uuid (gen-uuid)
                    child-uuid (gen-uuid)
                    target-uuid (gen-uuid)]
                (create-block! conn-a base-a "seed-parent" parent-uuid)
                (let [parent (d/entity @conn-a [:block/uuid parent-uuid])]
                  (create-block! conn-a parent "seed-child" child-uuid))
                (create-block! conn-a base-a "" target-uuid)
                (swap! state-a update :blocks into #{parent-uuid child-uuid target-uuid})

                (dotimes [_ cut-paste-runs]
                  (run-ops! rng {:repo repo-a
                                 :conn conn-a
                                 :base-uuid base-uuid
                                 :state state-a
                                 :gen-uuid gen-uuid}
                            1
                            history
                            {:pick-op-opts {:enable-ops #{:cut-paste-block-with-child
                                                          :create-block
                                                          :move-block}}
                             :context {:phase :cut-paste-random}})
                  (sync-loop! server clients))
                (sync-loop! server clients)

                (let [issues-a (db-issues @conn-a)
                      issues-b (db-issues @conn-b)
                      attrs-a (block-attr-map @conn-a)
                      attrs-b (block-attr-map @conn-b)
                      cut-paste-ops (filter #(= :cut-paste-block-with-child (:op %)) @history)]
                  (is (seq cut-paste-ops)
                      (str "expected cut-paste ops seed=" seed " history=" (count @history)))
                  (is (empty? issues-a) (str "db A issues seed=" seed " " (pr-str issues-a)))
                  (is (empty? issues-b) (str "db B issues seed=" seed " " (pr-str issues-b)))
                  (assert-synced-attrs! seed history attrs-a attrs-b attrs-b)
                  (assert-no-invalid-tx! seed history repro)))
              (finally
                (restore)))))))))

(deftest ^:long two-clients-undo-redo-add-remove-cut-paste-random-sim-test
  (testing "db-sync convergence under undo/redo with add/remove/cut-paste operations"
    (let [seed (or (env-seed) default-seed)
          rng (make-rng seed)
          gen-uuid #(rng-uuid rng)
          base-uuid (gen-uuid)
          conn-a (db-test/create-conn)
          conn-b (db-test/create-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)
          history (atom [])
          state-a (atom {:pages #{base-uuid} :blocks #{}})]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (let [{:keys [repro restore]} (install-invalid-tx-repro! seed history)]
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (record-meta! history {:seed seed :base-uuid base-uuid})
              (doseq [conn [conn-a conn-b]]
                (ensure-base-page! conn base-uuid))
              (doseq [repo [repo-a repo-b]]
                (client-op/update-local-tx repo 0))
              (let [clients [{:repo repo-a :conn conn-a :client client-a :online? true :gen-uuid gen-uuid}
                             {:repo repo-b :conn conn-b :client client-b :online? true :gen-uuid gen-uuid}]
                    base-a (d/entity @conn-a [:block/uuid base-uuid])
                    parent-uuid (gen-uuid)
                    child-uuid (gen-uuid)
                    target-uuid (gen-uuid)]
                (create-block! conn-a base-a "seed-parent" parent-uuid)
                (let [parent (d/entity @conn-a [:block/uuid parent-uuid])]
                  (create-block! conn-a parent "seed-child" child-uuid))
                (create-block! conn-a base-a "" target-uuid)
                (swap! state-a update :blocks into #{parent-uuid child-uuid target-uuid})

                (try
                  (sync-loop! server clients)
                  (catch :default e
                    (report-history! seed history {:type :sync-loop-error
                                                   :phase :undo-redo-add-remove-cut-paste-initial-sync
                                                   :error (ex-data e)})
                    (throw e)))

                (dotimes [_ op-runs]
                  (run-ops! rng {:repo repo-a
                                 :conn conn-a
                                 :base-uuid base-uuid
                                 :state state-a
                                 :gen-uuid gen-uuid}
                            1
                            history
                            {:pick-op-opts {:enable-ops #{:undo
                                                          :redo
                                                          :create-block
                                                          :delete-block
                                                          :cut-paste-block-with-child}}
                             :context {:phase :undo-redo-add-remove-cut-paste}})
                  (try
                    (sync-loop! server clients)
                    (catch :default e
                      (report-history! seed history {:type :sync-loop-error
                                                     :phase :undo-redo-add-remove-cut-paste
                                                     :error (ex-data e)})
                      (throw e))))
                (try
                  (sync-loop! server clients)
                  (catch :default e
                    (report-history! seed history {:type :sync-loop-error
                                                   :phase :undo-redo-add-remove-cut-paste-final
                                                   :error (ex-data e)})
                    (throw e)))

                (let [issues-a (db-issues @conn-a)
                      issues-b (db-issues @conn-b)
                      attrs-a (block-attr-map @conn-a)
                      attrs-b (block-attr-map @conn-b)
                      undo-redo-ops (filter #(contains? #{:undo :redo} (:op %)) @history)]
                  (is (seq undo-redo-ops)
                      (str "expected undo/redo ops seed=" seed " history=" (count @history)))
                  (is (empty? issues-a) (str "db A issues seed=" seed " " (pr-str issues-a)))
                  (is (empty? issues-b) (str "db B issues seed=" seed " " (pr-str issues-b)))
                  (assert-synced-attrs! seed history attrs-a attrs-b attrs-b)
                  (assert-no-invalid-tx! seed history repro)))
              (finally
                (restore)))))))))

(deftest ^:long ^:large-vars/cleanup-todo two-clients-online-add-vs-delete-with-undo-redo-random-sim-test
  (testing "both online: client A adds blocks while client B deletes with random undo/redo"
    (let [seed (or (env-seed) default-seed)
          rng (make-rng seed)
          gen-uuid #(rng-uuid rng)
          scenario-runs op-runs
          base-uuid (gen-uuid)
          conn-a (db-test/create-conn)
          conn-b (db-test/create-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          server (make-server)
          history (atom [])
          state-a (atom {:pages #{base-uuid} :blocks #{}})
          state-b (atom {:pages #{base-uuid} :blocks #{}})
          ops #{:create-block :delete-blocks :delete-block :indent-outdent-blocks :undo :redo}
          op-weights {:create-block 16
                      :delete-block 10
                      :delete-blocks 10
                      :indent-outdent-blocks 10
                      :undo 8
                      :redo 8}
          a-op-table (build-weighted-op-table ops op-weights :a-add-undo-redo)
          b-op-table (build-weighted-op-table ops op-weights :b-delete-undo-redo)]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}}
        (fn []
          (let [{:keys [repro restore]} (install-invalid-tx-repro! seed history)
                clients [{:repo repo-a :conn conn-a :client client-a :online? true :gen-uuid gen-uuid}
                         {:repo repo-b :conn conn-b :client client-b :online? true :gen-uuid gen-uuid}]
                refresh-state! (fn [state conn]
                                 (let [db @conn
                                       block-uuids (->> (active-block-uuids db)
                                                        (remove (fn [uuid]
                                                                  (some-> (d/entity db [:block/uuid uuid])
                                                                          ldb/page?)))
                                                        set)]
                                   (swap! state assoc :pages #{base-uuid}
                                          :blocks block-uuids)))]
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (record-meta! history {:seed seed
                                     :base-uuid base-uuid
                                     :phase :two-clients-online-add-vs-delete
                                     :scenario-runs scenario-runs})
              (doseq [conn [conn-a conn-b]]
                (ensure-base-page! conn base-uuid))
              (doseq [repo [repo-a repo-b]]
                (client-op/update-local-tx repo 0))

              ;; Bootstrap one local block on A so B has a known deletion target after initial sync.
              (let [base-a (d/entity @conn-a [:block/uuid base-uuid])
                    seed-uuid (gen-uuid)]
                (create-block! conn-a base-a "seed" seed-uuid)
                (swap! state-a update :blocks conj seed-uuid))
              (sync-loop! server clients)
              (refresh-state! state-a conn-a)
              (refresh-state! state-b conn-b)

              (dotimes [i scenario-runs]
                (run-ops! rng {:repo repo-a
                               :conn conn-a
                               :base-uuid base-uuid
                               :state state-a
                               :gen-uuid gen-uuid}
                          1
                          history
                          {:op-table-override a-op-table
                           :context {:phase :a-add-undo-redo :iter i}})
                (sync-loop! server clients)
                (refresh-state! state-a conn-a)
                (refresh-state! state-b conn-b)

                (run-ops! rng {:repo repo-b
                               :conn conn-b
                               :base-uuid base-uuid
                               :state state-b
                               :gen-uuid gen-uuid}
                          1
                          history
                          {:op-table-override b-op-table
                           :context {:phase :b-delete-undo-redo :iter i}})
                (sync-loop! server clients)
                (refresh-state! state-a conn-a)
                (refresh-state! state-b conn-b))

              (sync-loop! server clients)
              (let [issues-a (db-issues @conn-a)
                    issues-b (db-issues @conn-b)
                    attrs-a (block-attr-map @conn-a)
                    attrs-b (block-attr-map @conn-b)
                    create-count (op-count history :create-block)
                    delete-count (+ (op-count history :delete-block)
                                    (op-count history :delete-blocks))]
                (is (pos? create-count)
                    (str "expected create-block ops seed=" seed " history=" (count @history)))
                (is (pos? delete-count)
                    (str "expected delete ops seed=" seed " history=" (count @history)))
                (is (empty? issues-a) (str "db A issues seed=" seed " " (pr-str issues-a)))
                (is (empty? issues-b) (str "db B issues seed=" seed " " (pr-str issues-b)))
                (assert-synced-attrs! seed history attrs-a attrs-b attrs-b)
                (assert-no-invalid-tx! seed history repro))
              (finally
                (restore)))))))))

(deftest ^:long ^:large-vars/cleanup-todo two-clients-a-wins-b-overlap-rebase-3-tries-test
  (testing "three deterministic tries: B rebases pending deletes while applying overlapping remote slices"
    (doseq [seed [301 302 303]]
      (let [rng (make-rng seed)
            gen-uuid #(rng-uuid rng)
            scenario-runs 90
            base-uuid (gen-uuid)
            conn-a (db-test/create-conn)
            conn-b (db-test/create-conn)
            ops-a (new-client-ops-db)
            ops-b (new-client-ops-db)
            client-a (make-client repo-a)
            client-b (make-client repo-b)
            server (make-server)
            history (atom [])
            state-a (atom {:pages #{base-uuid} :blocks #{}})
            state-b (atom {:pages #{base-uuid} :blocks #{}})
            a-ops #{:create-block
                    :delete-block
                    :move-block
                    :indent-outdent-blocks
                    :copy-paste-block-tree-into-empty-target
                    :undo
                    :redo}
            a-op-weights {:create-block 18
                          :delete-block 10
                          :move-block 10
                          :indent-outdent-blocks 10
                          :copy-paste-block-tree-into-empty-target 8
                          :undo 8
                          :redo 8}
            b-ops #{:delete-block :delete-blocks}
            b-op-weights {:delete-block 14
                          :delete-blocks 14}
            a-op-table (build-weighted-op-table a-ops a-op-weights :a-overlap-rebase)
            b-op-table (build-weighted-op-table b-ops b-op-weights :b-overlap-rebase)
            overlap-apply-count (atom 0)
            b-rebase-with-pending (atom 0)]
        (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                          repo-b {:conn conn-b :ops-conn ops-b}}
          (fn []
            (let [{:keys [repro restore]} (install-invalid-tx-repro! seed history)
                  refresh-state! (fn [state conn]
                                   (let [db @conn
                                         block-uuids (->> (active-block-uuids db)
                                                          (remove (fn [uuid]
                                                                    (some-> (d/entity db [:block/uuid uuid])
                                                                            ldb/page?)))
                                                          set)]
                                     (swap! state assoc :pages #{base-uuid}
                                            :blocks block-uuids)))
                  sync-a-then-overlap-b!
                  (fn [iter-idx]
                    (sync-client! server {:repo repo-a
                                          :conn conn-a
                                          :client client-a
                                          :online? true
                                          :gen-uuid gen-uuid})
                    (let [local-tx-b (or (client-op/get-local-tx repo-b) 0)
                          server-t (:t @server)]
                      (when (< local-tx-b server-t)
                        (let [pending-before (boolean (seq (#'sync-apply/pending-txs repo-b)))
                              remote-txs (mapv (fn [tx-data] {:tx-data tx-data})
                                               (server-pull server local-tx-b))
                              slices (if (<= (count remote-txs) 1)
                                       [remote-txs]
                                       (let [split (+ 1 (rand-int! rng (dec (count remote-txs))))
                                             left (subvec remote-txs 0 split)
                                             ;; Intentional overlap to mimic duplicated/out-of-order pulls.
                                             right (subvec remote-txs (max 0 (dec split)))]
                                         [left right]))]
                          (when pending-before
                            (swap! b-rebase-with-pending inc))
                          (doseq [slice slices]
                            (when (seq slice)
                              (try
                                (#'sync-apply/apply-remote-txs! repo-b client-b slice)
                                (catch :default e
                                  (report-history! seed history
                                                   {:type :b-overlap-apply-remote-failed
                                                    :iter iter-idx
                                                    :slice-size (count slice)
                                                    :local-tx local-tx-b
                                                    :server-t server-t
                                                    :pending-before pending-before
                                                    :error (ex-data e)})
                                  (throw e)))))
                          (when (> (count slices) 1)
                            (swap! overlap-apply-count inc))
                          (client-op/update-local-tx repo-b server-t))))
                    (refresh-state! state-a conn-a)
                    (refresh-state! state-b conn-b))]
              (try
                (reset! db-sync/*repo->latest-remote-tx {})
                (record-meta! history {:seed seed
                                       :base-uuid base-uuid
                                       :phase :a-wins-b-overlap-rebase
                                       :scenario-runs scenario-runs})
                (doseq [conn [conn-a conn-b]]
                  (ensure-base-page! conn base-uuid))
                (doseq [repo [repo-a repo-b]]
                  (client-op/update-local-tx repo 0))

                (let [base-a (d/entity @conn-a [:block/uuid base-uuid])]
                  (dotimes [i 10]
                    (let [seed-block-uuid (gen-uuid)]
                      (create-block! conn-a base-a (str "seed-overlap-" i) seed-block-uuid)
                      (swap! state-a update :blocks conj seed-block-uuid))))

                (sync-a-then-overlap-b! -1)

                (dotimes [i scenario-runs]
                  (run-ops! rng {:repo repo-a
                                 :conn conn-a
                                 :base-uuid base-uuid
                                 :state state-a
                                 :gen-uuid gen-uuid}
                            1
                            history
                            {:op-table-override a-op-table
                             :context {:phase :a-overlap-op :iter i}})
                  (run-ops! rng {:repo repo-b
                                 :conn conn-b
                                 :base-uuid base-uuid
                                 :state state-b
                                 :gen-uuid gen-uuid}
                            1
                            history
                            {:op-table-override b-op-table
                             :context {:phase :b-delete-op :iter i}})
                  (sync-a-then-overlap-b! i))

                (sync-a-then-overlap-b! scenario-runs)

                (let [issues-a (db-issues @conn-a)
                      issues-b (db-issues @conn-b)
                      checksum-a (sync-checksum/recompute-checksum @conn-a)
                      checksum-server (sync-checksum/recompute-checksum @(get @server :conn))]
                  (is (empty? issues-a) (str "db A issues seed=" seed " " (pr-str issues-a)))
                  (is (empty? issues-b) (str "db B issues seed=" seed " " (pr-str issues-b)))
                  (is (= checksum-a checksum-server)
                      (str "winner/server checksum mismatch seed=" seed
                           " a=" checksum-a
                           " server=" checksum-server))
                  (is (pos? @b-rebase-with-pending)
                      (str "expected rebases with pending deletes seed=" seed))
                  (is (pos? @overlap-apply-count)
                      (str "expected overlapping apply-remote slices seed=" seed))
                  (assert-no-invalid-tx! seed history repro))
                (finally
                  (restore))))))))))

(deftest ^:long ^:large-vars/cleanup-todo three-clients-single-repo-sim-test
  (testing "db-sync convergence with three clients sharing one repo"
    (let [seed (or (env-seed) default-seed)
          rng (make-rng seed)
          gen-uuid #(rng-uuid rng)
          base-uuid (gen-uuid)
          conn-a (create-remote-conn)
          conn-b (create-remote-conn)
          conn-c (create-remote-conn)
          ops-a (new-client-ops-db)
          ops-b (new-client-ops-db)
          ops-c (new-client-ops-db)
          client-a (make-client repo-a)
          client-b (make-client repo-b)
          client-c (make-client repo-c)
          server (make-server)
          history (atom [])
          state-a (atom {:pages #{base-uuid} :blocks #{}})
          state-b (atom {:pages #{base-uuid} :blocks #{}})
          state-c (atom {:pages #{base-uuid} :blocks #{}})
          repo->state {repo-a state-a
                       repo-b state-b
                       repo-c state-c}]
      (with-test-repos {repo-a {:conn conn-a :ops-conn ops-a}
                        repo-b {:conn conn-b :ops-conn ops-b}
                        repo-c {:conn conn-c :ops-conn ops-c}}
        (fn []
          (let [listener-a ::checksum-sync-a
                listener-b ::checksum-sync-b
                listener-c ::checksum-sync-c
                update-local-checksum!
                (fn [repo conn listener-key]
                  (d/listen! conn listener-key
                             (fn [tx-report]
                               (when-not (:batch-tx? @conn)
                                 (when (seq (:tx-data tx-report))
                                   (db-sync/update-local-sync-checksum! repo tx-report)))))
                  nil)
                {:keys [restore]} (install-invalid-tx-repro! seed history)]
            (update-local-checksum! repo-a conn-a listener-a)
            (update-local-checksum! repo-b conn-b listener-b)
            (update-local-checksum! repo-c conn-c listener-c)
            (try
              (reset! db-sync/*repo->latest-remote-tx {})
              (record-meta! history {:seed seed :base-uuid base-uuid})
              (doseq [conn [conn-a conn-b conn-c]]
                (ensure-base-page! conn base-uuid))
              (doseq [repo [repo-a repo-b repo-c]]
                (client-op/update-local-tx repo 0))
              (client-op/update-local-checksum repo-a (sync-checksum/recompute-checksum @conn-a) (:max-tx @conn-a))
              (client-op/update-local-checksum repo-b (sync-checksum/recompute-checksum @conn-b) (:max-tx @conn-b))
              (client-op/update-local-checksum repo-c (sync-checksum/recompute-checksum @conn-c) (:max-tx @conn-c))
              (let [clients [{:repo repo-a :conn conn-a :client client-a :online? true :gen-uuid gen-uuid}
                             {:repo repo-b :conn conn-b :client client-b :online? true :gen-uuid gen-uuid}
                             {:repo repo-c :conn conn-c :client client-c :online? true :gen-uuid gen-uuid}]
                    ;; run-ops-opts {:pick-op-opts {:disable-ops #{:move-block}}}
                    run-ops-opts {:pick-op-opts {:disable-ops #{:undo :redo}}}]
                (letfn [(sync-or-report! [phase]
                          (try
                            (sync-loop! server clients)
                            (catch :default e
                              (report-history! seed history
                                               (merge {:type :sync-loop-error
                                                       :phase phase}
                                                      (ex-data e)))
                              (throw e))))]
                  (prn :debug :phase-a)
                ;; Phase A: all online
                  (run-random-ops! rng server clients repo->state base-uuid history
                                   (assoc run-ops-opts :context {:phase :phase-a})
                                   op-runs)

                ;; Phase B: C offline, A/B online
                  (prn :debug :phase-b-c-offline)
                  (let [clients-phase-b [{:repo repo-a :conn conn-a :client client-a :online? true}
                                         {:repo repo-b :conn conn-b :client client-b :online? true}
                                         {:repo repo-c :conn conn-c :client client-c :online? false}]]
                    (run-random-ops! rng server
                                     (subvec (vec (mapv #(assoc % :gen-uuid gen-uuid) clients-phase-b)) 0 2)
                                     repo->state
                                     base-uuid
                                     history
                                     (assoc run-ops-opts :context {:phase :phase-b-ab-online})
                                     op-runs)
                    (run-local-ops! rng conn-c base-uuid state-c history
                                    (assoc run-ops-opts :context {:phase :phase-b-c-offline})
                                    op-runs
                                    gen-uuid))

                ;; Phase C: reconnect C
                  (prn :debug :phase-c-reconnect)
                  (sync-or-report! :phase-c-reconnect)

                ;; Phase D: A offline, B/C online
                  (prn :debug :phase-d-a-offline)
                  (let [clients-phase-d [{:repo repo-a :conn conn-a :client client-a :online? false}
                                         {:repo repo-b :conn conn-b :client client-b :online? true}
                                         {:repo repo-c :conn conn-c :client client-c :online? true}]]
                    (run-random-ops! rng server
                                     (subvec (vec (mapv #(assoc % :gen-uuid gen-uuid) clients-phase-d)) 1 3)
                                     repo->state
                                     base-uuid
                                     history
                                     (assoc run-ops-opts :context {:phase :phase-d-bc-online})
                                     op-runs)
                    (run-local-ops! rng conn-a base-uuid state-a history
                                    (assoc run-ops-opts :context {:phase :phase-d-a-offline})
                                    op-runs
                                    gen-uuid))

                ;; Final sync
                  (prn :debug :final-sync)
                  (sync-or-report! :final-sync)

                  (let [issues-a (db-issues @conn-a)
                        issues-b (db-issues @conn-b)
                        issues-c (db-issues @conn-c)]
                    (when (seq issues-a)
                      (report-history! seed history {:type :db-issues :repo repo-a :issues issues-a}))
                    (when (seq issues-b)
                      (report-history! seed history {:type :db-issues :repo repo-b :issues issues-b}))
                    (when (seq issues-c)
                      (report-history! seed history {:type :db-issues :repo repo-c :issues issues-c}))
                    (is (empty? issues-a) (str "db A issues seed=" seed " " (pr-str issues-a)))
                    (is (empty? issues-b) (str "db B issues seed=" seed " " (pr-str issues-b)))
                    (is (empty? issues-c) (str "db C issues seed=" seed " " (pr-str issues-c))))

                  (let [attrs-a (block-attr-map @conn-a)
                        attrs-b (block-attr-map @conn-b)
                        attrs-c (block-attr-map @conn-c)]
                    (assert-synced-attrs! seed history attrs-a attrs-b attrs-c))
                  (assert-checksum-cache-aligned!
                   seed
                   history
                   server
                   [{:repo repo-a :conn conn-a}
                    {:repo repo-b :conn conn-b}
                    {:repo repo-c :conn conn-c}])))
              (finally
                (restore)
                (d/unlisten! conn-a listener-a)
                (d/unlisten! conn-b listener-b)
                (d/unlisten! conn-c listener-c)))))))))
