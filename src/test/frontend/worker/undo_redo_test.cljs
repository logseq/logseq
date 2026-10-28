(ns frontend.worker.undo-redo-test
  (:require [cljs-time.coerce :as tc]
            [cljs-time.core :as t]
            [cljs.test :refer [deftest is testing use-fixtures]]
            [datascript.core :as d]
            [frontend.worker.a-test-env]
            [frontend.worker.pipeline :as worker-pipeline]
            [frontend.worker.sync.apply-txs :as sync-apply]
            [frontend.worker.state :as worker-state]
            [frontend.worker.sync :as db-sync]
            [frontend.worker.sync.client-op :as client-op]
            [frontend.worker.undo-redo :as worker-undo-redo]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.db :as ldb]
            [logseq.db.sqlite.build :as sqlite-build]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.op :as outliner-op]))

(def ^:private test-repo "test-worker-undo-redo")

(defn- new-client-ops-db
  []
  (let [Database (js/require "better-sqlite3")
        db (new Database ":memory:")]
    (client-op/ensure-sqlite-schema! db)
    db))

(defn- delete-client-op-tx-row!
  [^js db tx-id]
  (let [^js stmt (.prepare db "delete from client_ops where kind = 'tx' and tx_id = ?")]
    (.run stmt (str tx-id))))

(defn- client-op-tx-row-exists?
  [^js db tx-id]
  (let [^js stmt (.prepare db "select 1 as ok from client_ops where kind = 'tx' and tx_id = ? limit 1")
        row (.get stmt (str tx-id))]
    (some? row)))

(defn- local-tx-meta
  [m]
  (assoc m
         :local-tx? true
         :db-sync/tx-id (or (:db-sync/tx-id m) (random-uuid))))

(defn- mark-graph-synced!
  "Sets :logseq.kv/graph-remote?, as upload and download do: undo and redo
  then replay the semantic ops. On a local graph they replay the change's
  datoms."
  [conn]
  (d/transact! conn [(ldb/kv :logseq.kv/graph-remote? true)] {:persist-op? false}))

(defn- with-worker-conns
  [f]
  (let [datascript-prev @worker-state/*datascript-conns
        client-ops-prev @worker-state/*client-ops-conns
        apply-history-action-prev @worker-undo-redo/*apply-history-action!
        conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "page 1"}
                 :blocks [{:block/title "task"}
                          {:block/title "parent"
                           :build/children [{:block/title "child"}]}]}]})
        client-ops-conn (new-client-ops-db)]
    (reset! worker-state/*datascript-conns {test-repo conn})
    (reset! worker-state/*client-ops-conns {test-repo client-ops-conn})
    (reset! worker-undo-redo/*apply-history-action! sync-apply/apply-history-action!)
    (d/listen! conn ::gen-undo-ops
               (fn [tx-report]
                 (db-sync/enqueue-local-tx! test-repo tx-report)))
    (worker-undo-redo/clear-history! test-repo)
    (try
      (f)
      (finally
        (d/unlisten! conn ::gen-undo-ops)
        (worker-undo-redo/clear-history! test-repo)
        (.close client-ops-conn)
        (reset! worker-undo-redo/*apply-history-action! apply-history-action-prev)
        (reset! worker-state/*datascript-conns datascript-prev)
        (reset! worker-state/*client-ops-conns client-ops-prev)))))

(use-fixtures :each with-worker-conns)

(deftest worker-ui-state-roundtrip-test
  (let [ui-state-str "{:old-state {}, :new-state {:route-data {:to :page}}}"]
    (worker-undo-redo/record-ui-state! test-repo ui-state-str)
    (let [undo-result (worker-undo-redo/undo test-repo)]
      (is (= ui-state-str (:ui-state-str undo-result)))
      (is (true? (:undo? undo-result))))
    (let [redo-result (worker-undo-redo/redo test-repo)]
      (is (= ui-state-str (:ui-state-str redo-result)))
      (is (false? (:undo? redo-result))))))

(defn- seed-page-parent-child!
  []
  (let [conn (worker-state/get-datascript-conn test-repo)
        page-uuid (:block/uuid (db-test/find-page-by-title @conn "page 1"))
        parent-uuid (:block/uuid (db-test/find-block-by-content @conn "parent"))
        child-uuid (d/q '[:find ?child-uuid .
                          :in $ ?parent-uuid
                          :where
                          [?parent :block/uuid ?parent-uuid]
                          [?child :block/parent ?parent]
                          [?child :block/uuid ?child-uuid]]
                        @conn
                        parent-uuid)]
    {:page-uuid page-uuid
     :parent-uuid parent-uuid
     :child-uuid child-uuid}))

(defn- save-block-title!
  ([conn block-uuid title]
   (save-block-title! conn block-uuid title (random-uuid)))
  ([conn block-uuid title tx-id]
   (d/transact! conn
                [[:db/add [:block/uuid block-uuid] :block/title title]]
                (local-tx-meta
                 {:db-sync/tx-id tx-id
                  :outliner-op :save-block
                  :outliner-ops [[:save-block [{:block/uuid block-uuid
                                                :block/title title} {}]]]}))))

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

(deftest undo-redo-selection-editor-info-roundtrip-test
  (testing "undo/redo result keeps block selection editor info when no cursor is recorded"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)
          selection-info {:selected-block-uuids [child-uuid]
                          :selection-direction :down}]
      (d/transact! conn
                   [[:db/add [:block/uuid child-uuid] :block/title "selection-history"]]
                   (local-tx-meta
                    {:outliner-op :save-block
                     :undo-redo/editor-info selection-info
                     :outliner-ops [[:save-block [{:block/uuid child-uuid
                                                   :block/title "selection-history"} {}]]]}))
      (let [undo-result (worker-undo-redo/undo test-repo)]
        (is (= [selection-info] (:editor-cursors undo-result)))
        (is (nil? (:block-content undo-result))))
      (let [redo-result (worker-undo-redo/redo test-repo)]
        (is (= [selection-info] (:editor-cursors redo-result)))
        (is (nil? (:block-content redo-result)))))))

(defn- undo-all!
  []
  (loop [results []]
    (let [result (worker-undo-redo/undo test-repo)]
      (if (= ::worker-undo-redo/empty-undo-stack result)
        results
        (recur (conj results result))))))

(defn- redo-all!
  []
  (loop [results []]
    (let [result (worker-undo-redo/redo test-repo)]
      (if (= ::worker-undo-redo/empty-redo-stack result)
        results
        (recur (conj results result))))))

(defn- latest-undo-history-data
  []
  (let [undo-op (last (get @worker-undo-redo/*undo-ops test-repo))]
    (some #(when (= ::worker-undo-redo/db-transact (first %))
             (second %))
          undo-op)))

(defn- latest-redo-history-data
  []
  (let [redo-op (last (get @worker-undo-redo/*redo-ops test-repo))]
    (some #(when (= ::worker-undo-redo/db-transact (first %))
             (second %))
          redo-op)))

(defn- move-retract-entity-ops-to-front
  [tx-data]
  (let [retract-entity-op? (fn [item]
                             (and (vector? item)
                                  (= 2 (count item))
                                  (= :db/retractEntity (first item))))
        retract-ops (filter retract-entity-op? tx-data)
        others (remove retract-entity-op? tx-data)]
    (vec (concat retract-ops others))))

(defn- poison-history-tx-order!
  [tx-id]
  (when-let [entry (client-op/get-local-tx-entry test-repo tx-id)]
    (client-op/upsert-local-tx-entry!
     test-repo
     {:tx-id tx-id
      :pending? true
      :failed? false
      :outliner-op (:outliner-op entry)
      :undo-redo (:db-sync/undo-redo entry)
      :forward-outliner-ops (:forward-outliner-ops entry)
      :inverse-outliner-ops (:inverse-outliner-ops entry)
      :inferred-outliner-ops? (:inferred-outliner-ops? entry)
      :normalized-tx-data (move-retract-entity-ops-to-front (:tx entry))
      :reversed-tx-data (move-retract-entity-ops-to-front (:reversed-tx entry))})))

(defn- property-value-titles
  [value]
  (cond
    (nil? value) []
    (string? value) [value]
    (map? value) [(:block/title value)]
    (coll? value) (->> value
                       (mapcat property-value-titles)
                       vec)
    :else [value]))

(deftest undo-missing-history-action-row-replays-from-inline-ops-test
  (testing "undo/redo should replay from inline history ops when pending row is missing"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          client-ops-conn (get @worker-state/*client-ops-conns test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)
          tx-id-1 (random-uuid)
          tx-id-2 (random-uuid)]
      ;; History rows and inline ops serve the semantic path.
      (mark-graph-synced! conn)
      (save-block-title! conn child-uuid "v1" tx-id-1)
      (save-block-title! conn child-uuid "v2" tx-id-2)
      (is (= "v2" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (is (= 2 (count (get @worker-undo-redo/*undo-ops test-repo))))
      (is (seq (:db-sync/forward-outliner-ops (latest-undo-history-data))))
      (is (seq (:db-sync/inverse-outliner-ops (latest-undo-history-data))))
      ;; Poison tx-data so undo/redo must not rely on raw datoms.
      (swap! worker-undo-redo/*undo-ops
             update test-repo
             (fn [stack]
               (update stack
                       (dec (count stack))
                       (fn [op]
                         (mapv (fn [item]
                                 (if (= ::worker-undo-redo/db-transact (first item))
                                   [::worker-undo-redo/db-transact
                                    (assoc (second item)
                                           :tx-data [(d/datom 1 :block/title "poisoned" 1 true)])]
                                   item))
                               op)))))
      (delete-client-op-tx-row! client-ops-conn tx-id-2)
      (let [undo-result (worker-undo-redo/undo test-repo)]
        (is (not= ::worker-undo-redo/empty-undo-stack undo-result))
        (is (= "v1" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
        (is (= 1 (count (get @worker-undo-redo/*undo-ops test-repo))))
        (is (= 1 (count (get @worker-undo-redo/*redo-ops test-repo)))))
      (let [redo-result (worker-undo-redo/redo test-repo)]
        (is (not= ::worker-undo-redo/empty-redo-stack redo-result))
        (is (= "v2" (:block/title (d/entity @conn [:block/uuid child-uuid]))))))))

(deftest redo-invalid-history-action-result-keeps-redo-strict-test
  (testing "redo should not silently skip invalid worker results"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)
          tx-id-1 (random-uuid)
          tx-id-2 (random-uuid)
          prev-apply-action @worker-undo-redo/*apply-history-action!]
      (try
        ;; The worker result below comes from the semantic path.
        (mark-graph-synced! conn)
        (save-block-title! conn child-uuid "v1" tx-id-1)
        (save-block-title! conn child-uuid "v2" tx-id-2)
        (is (not= ::worker-undo-redo/empty-undo-stack
                  (worker-undo-redo/undo test-repo)))
        (is (= "v1" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
        (reset! worker-undo-redo/*apply-history-action!
                (fn [_repo _tx-id _undo? _tx-meta]
                  {:applied? false
                   :reason :invalid-history-action-tx}))
        (is (= ::worker-undo-redo/empty-redo-stack
               (worker-undo-redo/redo test-repo)))
        (is (= "v1" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
        (is (empty? (get @worker-undo-redo/*undo-ops test-repo)))
        (is (empty? (get @worker-undo-redo/*redo-ops test-repo)))
        (finally
          (reset! worker-undo-redo/*apply-history-action! prev-apply-action))))))

(deftest undo-skippable-worker-error-does-not-fallback-to-local-tx-test
  (testing "undo should not fallback to tx-data when worker reports skippable invalid ops"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)
          tx-id-1 (random-uuid)
          tx-id-2 (random-uuid)
          prev-apply-action @worker-undo-redo/*apply-history-action!]
      (try
        ;; The worker error below comes from the semantic path.
        (mark-graph-synced! conn)
        (save-block-title! conn child-uuid "v1" tx-id-1)
        (save-block-title! conn child-uuid "v2" tx-id-2)
        (reset! worker-undo-redo/*apply-history-action!
                (fn [_repo _tx-id _undo? _tx-meta]
                  (throw (ex-info "semantic-error-renamed"
                                  {:reason :invalid-history-action-ops}))))
        (let [undo-result (worker-undo-redo/undo test-repo)]
          (is (= ::worker-undo-redo/empty-undo-stack undo-result))
          (is (= "v2" (:block/title (d/entity @conn [:block/uuid child-uuid])))))
        (finally
          (reset! worker-undo-redo/*apply-history-action! prev-apply-action))))))

(deftest undo-row-missing-and-poisoned-tx-data-does-not-clear-history-test
  (testing "missing pending row with poisoned tx-data should not clear undo history"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          client-ops-conn (get @worker-state/*client-ops-conns test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)
          tx-id (random-uuid)]
      ;; History rows serve the semantic path.
      (mark-graph-synced! conn)
      (save-block-title! conn child-uuid "new-title" tx-id)
      (swap! worker-undo-redo/*undo-ops
             update test-repo
             (fn [stack]
               (update stack
                       (dec (count stack))
                       (fn [op]
                         (mapv (fn [item]
                                 (if (= ::worker-undo-redo/db-transact (first item))
                                   [::worker-undo-redo/db-transact
                                    (assoc (second item) :tx-data [(d/datom 1 :block/title "poisoned" 1 true)])]
                                   item))
                               op)))))
      (delete-client-op-tx-row! client-ops-conn tx-id)
      (is (not= ::worker-undo-redo/empty-undo-stack
                (worker-undo-redo/undo test-repo)))
      (is (seq (get @worker-undo-redo/*redo-ops test-repo))))))

(deftest undo-redo-rebinds-stack-to-latest-history-tx-id-test
  (testing "undo/redo pushes stack op with latest persisted history tx id"
    (worker-undo-redo/clear-history! test-repo)
    (mark-graph-synced! (worker-state/get-datascript-conn test-repo))
    (let [conn (worker-state/get-datascript-conn test-repo)
          client-ops-conn (get @worker-state/*client-ops-conns test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (save-block-title! conn child-uuid "v1")
      (let [source-tx-id (:db-sync/tx-id (latest-undo-history-data))]
        (is (uuid? source-tx-id))
        (is (not= ::worker-undo-redo/empty-undo-stack
                  (worker-undo-redo/undo test-repo)))
        (let [redo-tx-id (:db-sync/tx-id (latest-redo-history-data))]
          (is (uuid? redo-tx-id))
          (is (= source-tx-id redo-tx-id))
          (is (not= ::worker-undo-redo/empty-redo-stack
                    (worker-undo-redo/redo test-repo)))
          (let [undo-tx-id (:db-sync/tx-id (latest-undo-history-data))]
            (is (uuid? undo-tx-id))
            (is (not= source-tx-id undo-tx-id))
            (is (client-op-tx-row-exists? client-ops-conn undo-tx-id))))))))

(deftest undo-records-only-local-txs-test
  (testing "undo history records only local txs"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (save-block-title! conn child-uuid "local-update")
      (is (= 1 (count (get @worker-undo-redo/*undo-ops test-repo)))))
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (d/transact! conn
                   [[:db/add [:block/uuid child-uuid] :block/title "remote-update"]]
                   {:outliner-op :save-block
                    :local-tx? false})
      (is (empty? (get @worker-undo-redo/*undo-ops test-repo))))))

(deftest undo-history-records-semantic-action-metadata-test
  (testing "worker undo history stores a logical action id and semantic forward/inverse ops"
    (worker-undo-redo/clear-history! test-repo)
    (mark-graph-synced! (worker-state/get-datascript-conn test-repo))
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (d/transact! conn
                   [[:db/add [:block/uuid child-uuid] :block/title "semantic-save"]]
                   (local-tx-meta
                    {:client-id "test-client"
                     :outliner-op :save-block
                     :outliner-ops [[:save-block [{:block/uuid child-uuid
                                                   :block/title "semantic-save"} {}]]]}))
      (let [undo-op (last (get @worker-undo-redo/*undo-ops test-repo))
            data (some #(when (= ::worker-undo-redo/db-transact (first %))
                          (second %))
                       undo-op)]
        (is (uuid? (:db-sync/tx-id data)))
        (is (= :save-block (ffirst (:db-sync/forward-outliner-ops data))))
        (is (= :save-block (ffirst (:db-sync/inverse-outliner-ops data))))
        (is (= child-uuid
               (get-in data [:db-sync/forward-outliner-ops 0 1 0 :block/uuid])))
        (is (= child-uuid
               (get-in data [:db-sync/inverse-outliner-ops 0 1 0 :block/uuid])))))))

(deftest undo-history-allows-non-semantic-outliner-op-test
  (testing "non-semantic outliner-op with transact placeholder is persisted in undo history"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (d/transact! conn
                   [[:db/add [:block/uuid child-uuid] :block/title "restored child"]]
                   (local-tx-meta
                    {:client-id "test-client"
                     :outliner-op :restore-recycled}))
      (let [undo-op (last (get @worker-undo-redo/*undo-ops test-repo))
            data (some #(when (= ::worker-undo-redo/db-transact (first %))
                          (second %))
                       undo-op)]
        (is (some? data))
        (is (nil? (:db-sync/inverse-outliner-ops data)))))))

(deftest undo-history-canonicalizes-insert-block-uuids-test
  (testing "worker undo history uses the created block uuid for insert semantic ops"
    (worker-undo-redo/clear-history! test-repo)
    (mark-graph-synced! (worker-state/get-datascript-conn test-repo))
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid]} (seed-page-parent-child!)
          page-id (:db/id (d/entity @conn [:block/uuid page-uuid]))
          requested-uuid (random-uuid)]
      (d/transact! conn
                   [{:block/uuid requested-uuid
                     :block/title "semantic insert"
                     :block/page [:block/uuid page-uuid]
                     :block/parent [:block/uuid page-uuid]}]
                   (local-tx-meta
                    {:client-id "test-client"
                     :outliner-op :insert-blocks
                     :outliner-ops [[:insert-blocks [[{:block/title "semantic insert"
                                                       :block/uuid requested-uuid}]
                                                     page-id
                                                     {:sibling? false}]]]}))
      (let [inserted-id (d/q '[:find ?e .
                               :in $ ?title
                               :where
                               [?e :block/title ?title]]
                             @conn
                             "semantic insert")
            inserted (d/entity @conn inserted-id)
            inserted-uuid (:block/uuid inserted)
            undo-op (last (get @worker-undo-redo/*undo-ops test-repo))
            data (some #(when (= ::worker-undo-redo/db-transact (first %))
                          (second %))
                       undo-op)]
        (is (= inserted-uuid
               (get-in data [:db-sync/forward-outliner-ops 0 1 0 0 :block/uuid])))
        (is (= inserted-uuid
               (get-in data [:db-sync/inverse-outliner-ops 0 1 0 0])))))))

(deftest undo-works-for-local-graph-test
  (testing "worker undo/redo works for local changes on local graph"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (save-block-title! conn child-uuid "local-1")
      (let [undo-result (worker-undo-redo/undo test-repo)]
        (is (map? undo-result))
        (is (= "child" (:block/title (d/entity @conn [:block/uuid child-uuid])))))
      (let [redo-result (worker-undo-redo/redo test-repo)]
        (is (map? redo-result))
        (is (= "local-1" (:block/title (d/entity @conn [:block/uuid child-uuid]))))))))

(deftest journal-format-changes-are-not-undoable-test
  (let [conn (worker-state/get-datascript-conn test-repo)
        previous-pipeline @ldb/*transact-pipeline-fn
        {:keys [child-uuid]} (seed-page-parent-child!)]
    (sqlite-build/create-blocks conn {:pages-and-blocks [{:page {:build/journal 20240102}}]})
    (worker-undo-redo/clear-history! test-repo)
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (save-block-title! conn child-uuid "before format change")
      (doseq [formatter ["yyyy-MM-dd" "yyyy/MM/dd"]]
        (apply-ops! conn
                    [[:set-block-property [(:block/uuid (d/entity @conn :logseq.class/Journal))
                                           :logseq.property.journal/title-format formatter]]]
                    (local-tx-meta {:client-id "test-client"})))
      (is (= 1 (count (:undo-ops (worker-undo-redo/get-debug-state test-repo)))))
      (worker-undo-redo/undo test-repo)
      (is (= "child" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (worker-undo-redo/undo test-repo)
      (is (= "yyyy/MM/dd" (:logseq.property.journal/title-format (d/entity @conn :logseq.class/Journal))))
      (let [journal (ldb/get-journal-page-by-day @conn 20240102)]
        (is (= "2024/01/02" (:block/title journal)))
        (is (= "2024/01/02" (:block/name journal))))
      (finally
        (reset! ldb/*transact-pipeline-fn previous-pipeline)))))

(deftest undo-cycle-todo-removes-task-class-test
  (testing "undoing first status set should remove task class and status"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          block-uuid (:block/uuid (db-test/find-block-by-content @conn "task"))]
      (apply-ops! conn
                              [[:set-block-property [block-uuid
                                                     :logseq.property/status
                                                     :logseq.property/status.todo]]]
                              (local-tx-meta {:client-id "test-client"}))

      (let [block-after-set (d/entity @conn [:block/uuid block-uuid])]
        (is (= :logseq.property/status.todo
               (some-> (:logseq.property/status block-after-set) :db/ident)))
        (is (contains? (set (map :db/ident (:block/tags block-after-set)))
                       :logseq.class/Task)))

      (is (map? (worker-undo-redo/undo test-repo)))
      (let [block-after-undo (d/entity @conn [:block/uuid block-uuid])]
        (is (not (contains? (d/pull @conn [:logseq.property/status] [:block/uuid block-uuid])
                            :logseq.property/status)))
        (is (not (contains? (set (map :db/ident (:block/tags block-after-undo)))
                            :logseq.class/Task)))))))

(deftest undo-delete-page-restores-page-out-of-recycle-test
  (testing "undoing delete-page should restore page and clear recycle marker"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid]} (seed-page-parent-child!)]
      (apply-ops! conn
                              [[:delete-page [page-uuid {}]]]
                              (local-tx-meta {:client-id "test-client"}))
      (let [deleted-page (d/entity @conn [:block/uuid page-uuid])]
        (is (some? deleted-page))
        (is (true? (ldb/recycled? deleted-page))))
      (let [undo-result (worker-undo-redo/undo test-repo)
            restored-page (d/entity @conn [:block/uuid page-uuid])]
        (is (map? undo-result))
        (is (some? restored-page))
        (is (false? (ldb/recycled? restored-page)))
        (is (nil? (:block/parent restored-page)))
        (is (nil? (:logseq.property/deleted-at restored-page)))
        (is (nil? (:logseq.property.recycle/original-parent restored-page)))
        (is (nil? (:logseq.property.recycle/original-page restored-page)))
        (is (nil? (:logseq.property.recycle/original-order restored-page)))))))

(deftest undo-delete-comment-restores-created-by-ref-test
  (testing "undoing delete-comment should restore the comment author reference"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid]} (seed-page-parent-child!)
          user-uuid (random-uuid)
          comments-uuid (random-uuid)
          comment-uuid (random-uuid)
          now (.getTime (js/Date.))]
      (d/transact! conn
                   [{:block/uuid user-uuid
                     :block/title "Alice"
                     :block/name "alice"
                     :block/tags :logseq.class/Page
                     :block/created-at now
                     :block/updated-at now}
                    {:block/uuid comments-uuid
                     :block/title "Comments"
                     :block/page [:block/uuid page-uuid]
                     :block/parent [:block/uuid page-uuid]
                     :block/tags :logseq.class/Comments
                     :block/created-at now
                     :block/updated-at now}
                    {:block/uuid comment-uuid
                     :block/title "hello"
                     :block/page [:block/uuid page-uuid]
                     :block/parent [:block/uuid comments-uuid]
                     :block/tags :logseq.class/Comment
                     :logseq.property/created-by-ref [:block/uuid user-uuid]
                     :block/created-at now
                     :block/updated-at now}])
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                  [[:delete-blocks [[comment-uuid] {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (nil? (d/entity @conn [:block/uuid comment-uuid])))
      (let [undo-result (worker-undo-redo/undo test-repo)
            restored-comment (d/entity @conn [:block/uuid comment-uuid])]
        (is (map? undo-result))
        (is (= "Alice"
               (some-> restored-comment
                       :logseq.property/created-by-ref
                       :block/title)))))))

(deftest undo-delete-page-restores-class-property-and-today-page-test
  (testing "undoing delete-page restores hard-retracted class/property pages and today page blocks"
    (let [conn (worker-state/get-datascript-conn test-repo)
          class-title "undo class page movie"
          [_ class-uuid] (apply-ops! conn
                                                 [[:create-page [class-title
                                                                 {:class? true
                                                                  :redirect? false
                                                                  :split-namespace? true
                                                                  :tags ()}]]]
                                                 (local-tx-meta {:client-id "test-client"}))
          _ (apply-ops! conn
                                    [[:upsert-property [:user.property/undo-rating
                                                        {:logseq.property/type :number}
                                                        {:property-name "undo-rating"}]]]
                                    (local-tx-meta {:client-id "test-client"}))
          property-page (d/entity @conn :user.property/undo-rating)
          property-uuid (:block/uuid property-page)
          today-day (date-time-util/ms->journal-day (js/Date.))
          today-title (date-time-util/int->journal-title
                       today-day
                       (:logseq.property.journal/title-format
                        (d/entity @conn :logseq.class/Journal)))
          [_ today-page-uuid] (apply-ops! conn
                                                      [[:create-page [today-title
                                                                      {:today-journal? true
                                                                       :redirect? false
                                                                       :split-namespace? true
                                                                       :tags ()}]]]
                                                      (local-tx-meta {:client-id "test-client"}))
          today-page-id (:db/id (d/entity @conn [:block/uuid today-page-uuid]))
          today-child-uuid (random-uuid)
          _ (apply-ops! conn
                                    [[:insert-blocks [[{:block/uuid today-child-uuid
                                                        :block/title "today undo child"}]
                                                      today-page-id
                                                      {:sibling? false
                                                       :keep-uuid? true}]]]
                                    (local-tx-meta {:client-id "test-client"}))
          class-ident-before (:db/ident (d/entity @conn [:block/uuid class-uuid]))
          property-ident-before (:db/ident (d/entity @conn [:block/uuid property-uuid]))]
      (worker-undo-redo/clear-history! test-repo)

      (apply-ops! conn
                              [[:delete-page [class-uuid {}]]]
                              (local-tx-meta {:client-id "test-client"}))
      (is (nil? (d/entity @conn [:block/uuid class-uuid])))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= class-ident-before
             (:db/ident (d/entity @conn [:block/uuid class-uuid]))))

      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                              [[:delete-page [property-uuid {}]]]
                              (local-tx-meta {:client-id "test-client"}))
      (is (nil? (d/entity @conn :user.property/undo-rating)))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= property-ident-before
             (:db/ident (d/entity @conn [:block/uuid property-uuid]))))

      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                              [[:delete-page [today-page-uuid {}]]]
                              (local-tx-meta {:client-id "test-client"}))
      (is (some? (d/entity @conn [:block/uuid today-page-uuid])))
      (is (nil? (d/entity @conn [:block/uuid today-child-uuid])))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (some? (d/entity @conn [:block/uuid today-child-uuid]))))))

(deftest redo-create-page-restores-recycled-page-test
  (testing "redoing create-page should restore recycled page instead of keeping it recycled"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          page-title "redo create page alpha"]
      ;; The semantic inverse of create-page recycles the page. On a local
      ;; graph undo removes it.
      (mark-graph-synced! conn)
      (apply-ops! conn
                              [[:create-page [page-title {:redirect? false
                                                          :split-namespace? true
                                                          :tags ()}]]]
                              (local-tx-meta {:client-id "test-client"}))
      (let [created-page (db-test/find-page-by-title @conn page-title)]
        (is (some? created-page))
        (is (false? (ldb/recycled? created-page))))

      (is (seq (undo-all!)))
      (let [deleted-page (db-test/find-page-by-title @conn page-title)]
        (is (some? deleted-page))
        (is (true? (ldb/recycled? deleted-page))))

      (is (seq (redo-all!)))
      (let [page-after-redo (db-test/find-page-by-title @conn page-title)]
        (is (some? page-after-redo))
        (is (false? (ldb/recycled? page-after-redo)))))))

(deftest redo-template-insert-restores-valid-blocks-test
  (testing "redoing template insert after undo-all should restore inserted template blocks without invalid refs"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid]} (seed-page-parent-child!)
          page-id (:db/id (d/entity @conn [:block/uuid page-uuid]))
          template-root-uuid (random-uuid)
          template-a-uuid (random-uuid)
          template-b-uuid (random-uuid)
          empty-target-uuid (random-uuid)]
      (apply-ops!
       conn
       [[:insert-blocks [[{:block/uuid template-root-uuid
                           :block/title "template 1"
                           :block/tags #{:logseq.class/Template}}
                          {:block/uuid template-a-uuid
                           :block/title "a"
                           :block/parent [:block/uuid template-root-uuid]}
                          {:block/uuid template-b-uuid
                           :block/title "b"
                           :block/parent [:block/uuid template-a-uuid]}]
                         page-id
                         {:sibling? false
                          :keep-uuid? true}]]]
       (local-tx-meta {:client-id "test-client"}))
      (apply-ops!
       conn
       [[:insert-blocks [[{:block/uuid empty-target-uuid
                           :block/title ""}]
                         page-id
                         {:sibling? false
                          :keep-uuid? true}]]]
       (local-tx-meta {:client-id "test-client"}))
      (let [template-root (d/entity @conn [:block/uuid template-root-uuid])
            empty-target (d/entity @conn [:block/uuid empty-target-uuid])
            template-blocks (->> (ldb/get-block-and-children @conn template-root-uuid
                                                             {:include-property-block? true})
                                 rest)
            blocks-to-insert (cons (assoc (first template-blocks)
                                          :logseq.property/used-template (:db/id template-root))
                                   (rest template-blocks))]
        (apply-ops!
         conn
         [[:insert-blocks [blocks-to-insert
                           (:db/id empty-target)
                           {:sibling? true
                            :replace-empty-target? true
                            :insert-template? true}]]]
         (local-tx-meta {:client-id "test-client"})))

      (is (seq (undo-all!)))
      (is (seq (redo-all!)))

      (let [inserted-a-id (d/q '[:find ?b .
                                 :in $ ?template-uuid
                                 :where
                                 [?template :block/uuid ?template-uuid]
                                 [?b :logseq.property/used-template ?template]
                                 [?b :block/title "a"]]
                               @conn
                               template-root-uuid)
            inserted-a (when inserted-a-id (d/entity @conn inserted-a-id))]
        (is (some? inserted-a))
        (is (= template-root-uuid
               (some-> inserted-a :logseq.property/used-template :block/uuid)))))))

(deftest undo-history-canonicalizes-template-replace-empty-target-to-apply-template-test
  (testing "template replace-empty-target history keeps semantic forward op and restores empty target"
    (worker-undo-redo/clear-history! test-repo)
    (mark-graph-synced! (worker-state/get-datascript-conn test-repo))
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid]} (seed-page-parent-child!)
          page-id (:db/id (d/entity @conn [:block/uuid page-uuid]))
          template-root-uuid (random-uuid)
          template-a-uuid (random-uuid)
          template-b-uuid (random-uuid)
          empty-target-uuid (random-uuid)]
      (apply-ops!
       conn
       [[:insert-blocks [[{:block/uuid template-root-uuid
                           :block/title "template 1"
                           :block/tags #{:logseq.class/Template}}
                          {:block/uuid template-a-uuid
                           :block/title "a"
                           :block/parent [:block/uuid template-root-uuid]}
                          {:block/uuid template-b-uuid
                           :block/title "b"
                           :block/parent [:block/uuid template-a-uuid]}]
                         page-id
                         {:sibling? false
                          :keep-uuid? true}]]]
       (local-tx-meta {:client-id "test-client"}))
      (apply-ops!
       conn
       [[:insert-blocks [[{:block/uuid empty-target-uuid
                           :block/title ""}]
                         page-id
                         {:sibling? false
                          :keep-uuid? true}]]]
       (local-tx-meta {:client-id "test-client"}))
      (let [template-root (d/entity @conn [:block/uuid template-root-uuid])
            empty-target (d/entity @conn [:block/uuid empty-target-uuid])
            template-blocks (->> (ldb/get-block-and-children @conn template-root-uuid
                                                             {:include-property-block? true})
                                 rest)
            blocks-to-insert (cons (assoc (first template-blocks)
                                          :logseq.property/used-template (:db/id template-root))
                                   (rest template-blocks))]
        (apply-ops!
         conn
         [[:insert-blocks [blocks-to-insert
                           (:db/id empty-target)
                           {:sibling? true
                            :replace-empty-target? true
                            :insert-template? true}]]]
         (local-tx-meta {:client-id "test-client"})))
      (let [data (latest-undo-history-data)
            inverse-ops (:db-sync/inverse-outliner-ops data)
            delete-op (some #(when (= :delete-blocks (first %)) %) inverse-ops)
            restore-empty-insert-op (some #(when (= :insert-blocks (first %)) %) inverse-ops)
            restore-empty-save-op (some #(when (= :save-block (first %)) %) inverse-ops)]
        (is (contains? #{:apply-template :insert-blocks}
                       (ffirst (:db-sync/forward-outliner-ops data))))
        (is (some? delete-op))
        (is (or (some? restore-empty-insert-op)
                (some? restore-empty-save-op)))
        (if restore-empty-insert-op
          (do
            (is (= empty-target-uuid
                   (get-in restore-empty-insert-op [1 0 0 :block/uuid])))
            (is (= ""
                   (get-in restore-empty-insert-op [1 0 0 :block/title]))))
          (do
            (is (= empty-target-uuid
                   (get-in restore-empty-save-op [1 0 :block/uuid])))
            (is (= ""
                   (get-in restore-empty-save-op [1 0 :block/title])))))))))

(deftest undo-history-replace-empty-target-insert-restores-empty-target-with-insert-op-test
  (testing "replace-empty-target insert inverse should delete inserted blocks and reinsert original empty target"
    (worker-undo-redo/clear-history! test-repo)
    (mark-graph-synced! (worker-state/get-datascript-conn test-repo))
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid]} (seed-page-parent-child!)
          page-id (:db/id (d/entity @conn [:block/uuid page-uuid]))
          empty-target-uuid (random-uuid)
          inserted-root-uuid (random-uuid)
          inserted-child-uuid (random-uuid)]
      (apply-ops!
       conn
       [[:insert-blocks [[{:block/uuid empty-target-uuid
                           :block/title ""}]
                         page-id
                         {:sibling? false
                          :keep-uuid? true}]]]
       (local-tx-meta {:client-id "test-client"}))
      (let [empty-target (d/entity @conn [:block/uuid empty-target-uuid])]
        (apply-ops!
         conn
         [[:insert-blocks [[{:block/uuid inserted-root-uuid
                             :block/title "insert root"}
                            {:block/uuid inserted-child-uuid
                             :block/title "insert child"
                             :block/parent [:block/uuid inserted-root-uuid]}]
                           (:db/id empty-target)
                           {:sibling? true
                            :replace-empty-target? true}]]]
         (local-tx-meta {:client-id "test-client"})))
      (let [data (latest-undo-history-data)
            inverse-ops (:db-sync/inverse-outliner-ops data)
            delete-op (some #(when (= :delete-blocks (first %)) %) inverse-ops)
            restore-empty-insert-op (some #(when (= :insert-blocks (first %)) %) inverse-ops)
            restore-empty-save-op (some #(when (= :save-block (first %)) %) inverse-ops)
            delete-ids (set (get-in delete-op [1 0]))]
        (is (= :insert-blocks (ffirst (:db-sync/forward-outliner-ops data))))
        (is (seq delete-ids))
        (is (or (some? restore-empty-insert-op)
                (some? restore-empty-save-op)))
        (if restore-empty-insert-op
          (do
            (is (= empty-target-uuid
                   (get-in restore-empty-insert-op [1 0 0 :block/uuid])))
            (is (= ""
                   (get-in restore-empty-insert-op [1 0 0 :block/title]))))
          (do
            (is (= empty-target-uuid
                   (get-in restore-empty-save-op [1 0 :block/uuid])))
            (is (= ""
                   (get-in restore-empty-save-op [1 0 :block/title])))))))))

(deftest apply-template-op-replays-via-undo-redo-test
  (testing ":apply-template op can be applied and replayed via undo/redo"
    (worker-undo-redo/clear-history! test-repo)
    (mark-graph-synced! (worker-state/get-datascript-conn test-repo))
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid]} (seed-page-parent-child!)
          page-id (:db/id (d/entity @conn [:block/uuid page-uuid]))
          template-root-uuid (random-uuid)
          template-a-uuid (random-uuid)
          template-b-uuid (random-uuid)
          empty-target-uuid (random-uuid)]
      (apply-ops!
       conn
       [[:insert-blocks [[{:block/uuid template-root-uuid
                           :block/title "template 1"
                           :block/tags #{:logseq.class/Template}}
                          {:block/uuid template-a-uuid
                           :block/title "a"
                           :block/parent [:block/uuid template-root-uuid]}
                          {:block/uuid template-b-uuid
                           :block/title "b"
                           :block/parent [:block/uuid template-a-uuid]}]
                         page-id
                         {:sibling? false
                          :keep-uuid? true}]]]
       (local-tx-meta {:client-id "test-client"}))
      (apply-ops!
       conn
       [[:insert-blocks [[{:block/uuid empty-target-uuid
                           :block/title ""}]
                         page-id
                         {:sibling? false
                          :keep-uuid? true}]]]
       (local-tx-meta {:client-id "test-client"}))
      (let [template-root (d/entity @conn [:block/uuid template-root-uuid])
            empty-target (d/entity @conn [:block/uuid empty-target-uuid])
            template-blocks (->> (ldb/get-block-and-children @conn template-root-uuid
                                                             {:include-property-block? true})
                                 rest)
            blocks-to-insert (cons (assoc (first template-blocks)
                                          :logseq.property/used-template (:db/id template-root))
                                   (rest template-blocks))]
        (apply-ops!
         conn
         [[:apply-template [(:db/id template-root)
                            (:db/id empty-target)
                            {:sibling? true
                             :replace-empty-target? true
                             :template-blocks blocks-to-insert}]]]
         (local-tx-meta {:client-id "test-client"})))

      (let [data (latest-undo-history-data)]
        (is (= :apply-template (ffirst (:db-sync/forward-outliner-ops data)))))

      (is (seq (undo-all!)))
      (is (seq (redo-all!)))

      (let [inserted-a-id (d/q '[:find ?b .
                                 :in $ ?template-uuid
                                 :where
                                 [?template :block/uuid ?template-uuid]
                                 [?b :logseq.property/used-template ?template]
                                 [?b :block/title "a"]]
                               @conn
                               template-root-uuid)
            inserted-a (when inserted-a-id (d/entity @conn inserted-a-id))
            inserted-b (some->> inserted-a :block/_parent (filter #(= "b" (:block/title %))) first)]
        (is (some? inserted-a))
        (is (some? inserted-b))))))

(deftest apply-template-repeated-undo-redo-uses-latest-history-tx-id-test
  (testing ":apply-template repeated undo/redo should always undo latest recreated blocks"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid]} (seed-page-parent-child!)
          page-id (:db/id (d/entity @conn [:block/uuid page-uuid]))
          template-root-uuid (random-uuid)
          template-a-uuid (random-uuid)
          template-b-uuid (random-uuid)
          empty-target-uuid (random-uuid)]
      ;; The semantic redo of apply-template inserts new blocks. On a local
      ;; graph redo brings back the same blocks.
      (mark-graph-synced! conn)
      (apply-ops!
       conn
       [[:insert-blocks [[{:block/uuid template-root-uuid
                           :block/title "template 1"
                           :block/tags #{:logseq.class/Template}}
                          {:block/uuid template-a-uuid
                           :block/title "a"
                           :block/parent [:block/uuid template-root-uuid]}
                          {:block/uuid template-b-uuid
                           :block/title "b"
                           :block/parent [:block/uuid template-a-uuid]}]
                         page-id
                         {:sibling? false
                          :keep-uuid? true}]]]
       (local-tx-meta {:client-id "test-client"}))
      (apply-ops!
       conn
       [[:insert-blocks [[{:block/uuid empty-target-uuid
                           :block/title ""}]
                         page-id
                         {:sibling? false
                          :keep-uuid? true}]]]
       (local-tx-meta {:client-id "test-client"}))
      (worker-undo-redo/clear-history! test-repo)
      (let [template-root (d/entity @conn [:block/uuid template-root-uuid])
            empty-target (d/entity @conn [:block/uuid empty-target-uuid])
            template-blocks (->> (ldb/get-block-and-children @conn template-root-uuid
                                                             {:include-property-block? true})
                                 rest)
            blocks-to-insert (cons (assoc (first template-blocks)
                                          :logseq.property/used-template (:db/id template-root))
                                   (rest template-blocks))
            find-inserted-a-id (fn []
                                 (d/q '[:find ?b .
                                        :in $ ?template-uuid
                                        :where
                                        [?template :block/uuid ?template-uuid]
                                        [?b :logseq.property/used-template ?template]
                                        [?b :block/title "a"]]
                                      @conn
                                      template-root-uuid))]
        (apply-ops!
         conn
         [[:apply-template [(:db/id template-root)
                            (:db/id empty-target)
                            {:sibling? true
                             :replace-empty-target? true
                             :template-blocks blocks-to-insert}]]]
         (local-tx-meta {:client-id "test-client"}))
        (is (some? (find-inserted-a-id)))
        (is (not= ::worker-undo-redo/empty-undo-stack
                  (worker-undo-redo/undo test-repo)))
        (is (nil? (find-inserted-a-id)))
        (is (not= ::worker-undo-redo/empty-redo-stack
                  (worker-undo-redo/redo test-repo)))
        (let [redo-1-a-id (find-inserted-a-id)]
          (is (some? redo-1-a-id))
          (is (not= ::worker-undo-redo/empty-undo-stack
                    (worker-undo-redo/undo test-repo)))
          (is (nil? (find-inserted-a-id)))
          (is (not= ::worker-undo-redo/empty-redo-stack
                    (worker-undo-redo/redo test-repo)))
          (let [redo-2-a-id (find-inserted-a-id)]
            (is (some? redo-2-a-id))
            (is (not= redo-1-a-id redo-2-a-id))
            (is (not= ::worker-undo-redo/empty-undo-stack
                      (worker-undo-redo/undo test-repo)))
            (is (nil? (find-inserted-a-id)))))))))

(deftest redo-tag-template-auto-insert-does-not-duplicate-test
  (testing "redo of tag-driven template auto-insert restores children without duplicating"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          prev-pipeline @ldb/*transact-pipeline-fn
          template-root-uuid (random-uuid)
          template-child-uuid (random-uuid)
          target-uuid (random-uuid)]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (sqlite-build/create-blocks
         conn
         {:classes {:AutoTag {}}
          :pages-and-blocks
          [{:page {:block/title "page 1"}
            :blocks [{:block/title "tpl"
                      :block/uuid template-root-uuid
                      :build/tags [:logseq.class/Template]
                      :build/children [{:block/title "auto-child"
                                        :block/uuid template-child-uuid}]}
                     {:block/title "target"
                      :block/uuid target-uuid}]}]})
        (let [tag-id (d/q '[:find ?e .
                            :where
                            [?e :block/title "AutoTag"]
                            [?e :block/tags :logseq.class/Tag]]
                          @conn)
              template-id (:db/id (d/entity @conn [:block/uuid template-root-uuid]))
              target-id (:db/id (d/entity @conn [:block/uuid target-uuid]))]
          (ldb/transact! conn
                         [[:db/add template-id :logseq.property/template-applied-to tag-id]]
                         (local-tx-meta {:client-id "test-client"}))
          (worker-undo-redo/clear-history! test-repo)
          (apply-ops! conn
                      [[:set-block-property [target-uuid :block/tags "AutoTag"]]]
                      (local-tx-meta {:client-id "test-client"}))
          (let [inserted-children-count
                (fn []
                  (->> (:block/_parent (d/entity @conn target-id))
                       (filter #(= "auto-child" (:block/title %)))
                       count))]
            (is (= 1 (inserted-children-count)))
            (is (not= ::worker-undo-redo/empty-undo-stack
                      (worker-undo-redo/undo test-repo)))
            (is (zero? (inserted-children-count)))
            (is (not= ::worker-undo-redo/empty-redo-stack
                      (worker-undo-redo/redo test-repo)))
            (is (= 1 (inserted-children-count)))))
        (finally
          (reset! ldb/*transact-pipeline-fn prev-pipeline))))))

(deftest redo-semantic-op-tag-template-auto-insert-test
  (testing "redo of a semantic op that adds a tag regenerates template children"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          prev-pipeline @ldb/*transact-pipeline-fn
          template-root-uuid (random-uuid)
          template-child-uuid (random-uuid)
          inserted-uuid (random-uuid)]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (sqlite-build/create-blocks
         conn
         {:classes {:AutoTag {}}
          :pages-and-blocks
          [{:page {:block/title "page 1"}
            :blocks [{:block/title "tpl"
                      :block/uuid template-root-uuid
                      :build/tags [:logseq.class/Template]
                      :build/children [{:block/title "auto-child"
                                        :block/uuid template-child-uuid}]}]}]})
        (let [tag-id (d/q '[:find ?e .
                            :where
                            [?e :block/title "AutoTag"]
                            [?e :block/tags :logseq.class/Tag]]
                          @conn)
              tag-ident (:db/ident (d/entity @conn tag-id))
              template-id (:db/id (d/entity @conn [:block/uuid template-root-uuid]))
              page-id (d/q '[:find ?e .
                             :where
                             [?e :block/name "page 1"]]
                           @conn)]
          (ldb/transact! conn
                         [[:db/add template-id :logseq.property/template-applied-to tag-id]]
                         (local-tx-meta {:client-id "test-client"}))
          (worker-undo-redo/clear-history! test-repo)
          (apply-ops! conn
                      [[:insert-blocks [[{:block/title "inserted"
                                          :block/uuid inserted-uuid
                                          :block/tags [tag-ident]}]
                                        page-id
                                        {:sibling? false
                                         :keep-uuid? true}]]]
                      (local-tx-meta {:client-id "test-client"}))
          (let [inserted-children-count
                (fn []
                  (->> (:block/_parent (d/entity @conn [:block/uuid inserted-uuid]))
                       (filter #(= "auto-child" (:block/title %)))
                       count))]
            (is (= 1 (inserted-children-count)))
            (is (not= ::worker-undo-redo/empty-undo-stack
                      (worker-undo-redo/undo test-repo)))
            (is (nil? (:db/id (d/entity @conn [:block/uuid inserted-uuid]))))
            (is (not= ::worker-undo-redo/empty-redo-stack
                      (worker-undo-redo/redo test-repo)))
            (is (= 1 (inserted-children-count)))))
        (finally
          (reset! ldb/*transact-pipeline-fn prev-pipeline))))))

(deftest undo-history-records-forward-ops-for-save-block-test
  (testing "worker save-block history keeps semantic forward ops for redo replay"
    (worker-undo-redo/clear-history! test-repo)
    (mark-graph-synced! (worker-state/get-datascript-conn test-repo))
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (apply-ops! conn
                              [[:save-block [{:block/uuid child-uuid
                                              :block/title "saved via apply-ops"} {}]]]
                              (local-tx-meta {:client-id "test-client"}))
      (let [undo-op (last (get @worker-undo-redo/*undo-ops test-repo))
            data (some #(when (= ::worker-undo-redo/db-transact (first %))
                          (second %))
                       undo-op)]
        (is (= :save-block (ffirst (:db-sync/forward-outliner-ops data))))
        (is (= child-uuid
               (get-in data [:db-sync/forward-outliner-ops 0 1 0 :block/uuid])))
        (is (= "saved via apply-ops"
               (get-in data [:db-sync/forward-outliner-ops 0 1 0 :block/title])))
        (is (= "saved via apply-ops"
               (:block/title (d/entity @conn [:block/uuid child-uuid]))))))))

(deftest undo-insert-retracts-added-entity-cleanly-test
  (testing "undoing a local insert retracts the inserted entity"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid]} (seed-page-parent-child!)
          page-id (:db/id (d/entity @conn [:block/uuid page-uuid]))
          inserted-uuid (random-uuid)]
      (d/transact! conn
                   [{:block/uuid inserted-uuid
                     :block/title "inserted"
                     :block/page [:block/uuid page-uuid]
                     :block/parent [:block/uuid page-uuid]}]
                   (local-tx-meta
                    {:client-id "test-client"
                     :outliner-op :insert-blocks
                     :outliner-ops [[:insert-blocks [[{:block/title "inserted"
                                                       :block/uuid inserted-uuid}]
                                                     page-id
                                                     {:sibling? false}]]]}))
      (is (some? (d/entity @conn [:block/uuid inserted-uuid])))
      (let [undo-result (worker-undo-redo/undo test-repo)]
        (is (map? undo-result))
        (is (nil? (d/entity @conn [:block/uuid inserted-uuid])))))))

(deftest repeated-save-block-content-undo-redo-test
  (testing "multiple saves on the same block undo and redo one step at a time"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (doseq [title ["v1" "v2" "v3"]]
        (save-block-title! conn child-uuid title))
      (is (= "v3" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (worker-undo-redo/undo test-repo)
      (is (= "v2" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (worker-undo-redo/undo test-repo)
      (is (= "v1" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (worker-undo-redo/undo test-repo)
      (is (= "child" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (worker-undo-redo/redo test-repo)
      (is (= "v1" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (worker-undo-redo/redo test-repo)
      (is (= "v2" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (worker-undo-redo/redo test-repo)
      (is (= "v3" (:block/title (d/entity @conn [:block/uuid child-uuid])))))))

(deftest repeated-save-block-op-content-undo-redo-test
  (testing "sequential save-block ops preserve undo/redo order"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (doseq [title ["foo" "foo bar"]]
        (apply-ops! conn
                                [[:save-block [{:block/uuid child-uuid
                                                :block/title title} {}]]]
                                (local-tx-meta {:client-id "test-client"})))
      (is (= "foo bar" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (worker-undo-redo/undo test-repo)
      (is (= "foo" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (worker-undo-redo/redo test-repo)
      (is (= "foo bar" (:block/title (d/entity @conn [:block/uuid child-uuid])))))))

(deftest repeated-set-block-property-text-value-undo-redo-test
  (testing "set-block-property text value survives repeated undo/redo for one and many cardinalities"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (doseq [[suffix cardinality] [[:one :one] [:many :many]]]
        (let [property-id (keyword (str "user.property/p1-undo-redo-" (name suffix)))]
          (apply-ops! conn
                                  [[:upsert-property [property-id
                                                      {:logseq.property/type :default
                                                       :db/cardinality cardinality}
                                                      {}]]]
                                  (local-tx-meta {:client-id "test-client"}))
          (worker-undo-redo/clear-history! test-repo)
          (apply-ops! conn
                                  [[:set-block-property [child-uuid
                                                         property-id
                                                         "value-1"]]]
                                  (local-tx-meta {:client-id "test-client"}))
          (let [history (latest-undo-history-data)]
            (is (empty? (:db-sync/forward-outliner-ops history))))
          (dotimes [_ 3]
            (when-let [undo-tx-id (:db-sync/tx-id (latest-undo-history-data))]
              (poison-history-tx-order! undo-tx-id))
            (is (map? (worker-undo-redo/undo test-repo)))
            (is (empty? (property-value-titles
                         (get (d/entity @conn [:block/uuid child-uuid]) property-id))))
            (when-let [redo-tx-id (:db-sync/tx-id (latest-redo-history-data))]
              (poison-history-tx-order! redo-tx-id))
            (is (map? (worker-undo-redo/redo test-repo)))
            (let [titles (property-value-titles
                          (get (d/entity @conn [:block/uuid child-uuid]) property-id))]
              (is (contains? (set titles) "value-1")))))))))

(deftest save-two-blocks-undo-targets-latest-block-test
  (testing "undo after saving two blocks reverts the latest saved block first"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [parent-uuid child-uuid]} (seed-page-parent-child!)]
      (save-block-title! conn parent-uuid "parent updated")
      (save-block-title! conn child-uuid "child updated")
      (worker-undo-redo/undo test-repo)
      (is (= "parent updated" (:block/title (d/entity @conn [:block/uuid parent-uuid]))))
      (is (= "child" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (worker-undo-redo/undo test-repo)
      (is (= "parent" (:block/title (d/entity @conn [:block/uuid parent-uuid])))))))

(deftest new-local-save-clears-redo-stack-test
  (testing "a new local save clears redo history"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)]
      (save-block-title! conn child-uuid "v1")
      (save-block-title! conn child-uuid "v2")
      (worker-undo-redo/undo test-repo)
      (is (= "v1" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
      (save-block-title! conn child-uuid "v3")
      (is (= ::worker-undo-redo/empty-redo-stack
             (worker-undo-redo/redo test-repo)))
      (is (= "v3" (:block/title (d/entity @conn [:block/uuid child-uuid])))))))

(deftest full-undo-stack-keeps-newest-entries-test
  (testing "a full undo stack drops its oldest entries, so undo still steps back one change at a time"
    (worker-undo-redo/clear-history! test-repo)
    (with-redefs [worker-undo-redo/max-stack-length 10]
      (let [conn (worker-state/get-datascript-conn test-repo)
            {:keys [child-uuid]} (seed-page-parent-child!)
            title #(:block/title (d/entity @conn [:block/uuid child-uuid]))]
        (doseq [i (range 1 13)]
          (save-block-title! conn child-uuid (str "v" i)))
        (is (= 7 (count (get @worker-undo-redo/*undo-ops test-repo))))
        (is (= ["v11" "v10" "v9" "v8" "v7" "v6" "v5"]
               (vec (for [_ (range 7)]
                      (do (worker-undo-redo/undo test-repo) (title))))))
        (is (= ::worker-undo-redo/empty-undo-stack
               (worker-undo-redo/undo test-repo)))))))

(def ^:private outline-1-start ["outline 1" ["a" ["b" ["b1" "b2"]] "c"]])

(defn- seed-outline!
  "Adds page \"outline 1\" with blocks a, b (children b1, b2), c and page
  \"outline 2\" with block d, clears history, and returns a fn from a block
  title to its uuid."
  []
  (let [conn (worker-state/get-datascript-conn test-repo)]
    (sqlite-build/create-blocks
     conn
     [{:page {:block/title "outline 1"}
       :blocks [{:block/title "a"}
                {:block/title "b"
                 :build/children [{:block/title "b1"}
                                  {:block/title "b2"}]}
                {:block/title "c"}]}
      {:page {:block/title "outline 2"}
       :blocks [{:block/title "d"}]}])
    (worker-undo-redo/clear-history! test-repo)
    (fn [title]
      (:block/uuid (db-test/find-block-by-content @conn title)))))

(defn- outline
  "The page titled page-title and its live blocks, as nested titles."
  [page-title]
  (let [db @(worker-state/get-datascript-conn test-repo)
        node (fn node [e]
               (let [children (->> (:block/_parent e)
                                   (remove ldb/recycled?)
                                   ldb/sort-by-order)]
                 (if (seq children)
                   [(:block/title e) (mapv node children)]
                   (:block/title e))))]
    (node (db-test/find-page-by-title db page-title))))

(deftest undo-move-down-of-blocks-at-different-levels-test
  (testing "undoing a move down of a top-level block and a nested block (Ctrl+click selection) puts each back"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)]
      (apply-ops! conn
                  [[:move-blocks-up-down [[(uuid-of "a") (uuid-of "b1")] false]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= ["outline 1" [["b" ["b2" "a" "b1"]] "c"]] (outline "outline 1")))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= outline-1-start (outline "outline 1"))))))

(deftest undo-move-up-of-blocks-at-different-levels-test
  (testing "undoing a move up of a top-level block and a nested block (Ctrl+click selection) puts each back"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)]
      (apply-ops! conn
                  [[:move-blocks-up-down [[(uuid-of "a") (uuid-of "b1")] true]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= ["outline 1" ["a" "b1" ["b" ["b2"]] "c"]] (outline "outline 1")))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= outline-1-start (outline "outline 1"))))))

(deftest undo-move-up-of-siblings-that-are-not-adjacent-test
  (testing "undoing a move up of 2 siblings with a block between them puts each back"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)]
      (apply-ops! conn
                  [[:move-blocks-up-down [[(uuid-of "a") (uuid-of "c")] true]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= ["outline 1" ["a" "c" ["b" ["b1" "b2"]]]] (outline "outline 1")))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= outline-1-start (outline "outline 1"))))))

(deftest undo-move-down-of-last-children-into-next-block-test
  (testing "undoing a move down of a block's last children, which puts them into the next block, puts them back"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)]
      (apply-ops! conn
                  [[:move-blocks-up-down [[(uuid-of "b1") (uuid-of "b2")] false]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= ["outline 1" ["a" "b" ["c" ["b1" "b2"]]]] (outline "outline 1")))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= outline-1-start (outline "outline 1"))))))

(deftest undo-move-up-of-first-children-into-previous-block-test
  (testing "undoing a move up of a block's first children, which puts them into the previous block, puts them back"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)]
      (apply-ops! conn
                  [[:move-blocks-up-down [[(uuid-of "b1") (uuid-of "b2")] true]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= ["outline 1" [["a" ["b1" "b2"]] "b" "c"]] (outline "outline 1")))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= outline-1-start (outline "outline 1"))))))

(defn- embed-block!
  "Makes the block titled `title` an embed of the block titled `linked-title`,
  as pasting a block copied as an embed does, and clears history."
  [uuid-of title linked-title]
  (let [conn (worker-state/get-datascript-conn test-repo)]
    (d/transact! conn [[:db/add [:block/uuid (uuid-of title)]
                        :block/link [:block/uuid (uuid-of linked-title)]]])
    (worker-undo-redo/clear-history! test-repo)))

(deftest undo-move-down-of-last-children-into-next-embed-test
  (testing "undoing a move down of a block's last children into the next block, an embed, puts them back"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)]
      (embed-block! uuid-of "c" "d")
      (apply-ops! conn
                  [[:move-blocks-up-down [[(uuid-of "b1") (uuid-of "b2")] false]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= ["outline 2" [["d" ["b1" "b2"]]]] (outline "outline 2")))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= outline-1-start (outline "outline 1")))
      (is (= ["outline 2" ["d"]] (outline "outline 2"))))))

(deftest undo-move-up-of-first-children-into-previous-embed-test
  (testing "undoing a move up of a block's first children into the previous block, an embed, puts them back"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)]
      (embed-block! uuid-of "a" "d")
      (apply-ops! conn
                  [[:move-blocks-up-down [[(uuid-of "b1") (uuid-of "b2")] true]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= ["outline 2" [["d" ["b1" "b2"]]]] (outline "outline 2")))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= outline-1-start (outline "outline 1")))
      (is (= ["outline 2" ["d"]] (outline "outline 2"))))))

(deftest undo-move-of-block-and-its-grandchild-restores-both-test
  (testing "undoing a move of a block and its grandchild (Ctrl+click selection) restores the whole subtree"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)
          page-2-uuid (:block/uuid (db-test/find-page-by-title @conn "outline 2"))]
      (apply-ops! conn
                  [[:move-blocks [[(uuid-of "b")] (uuid-of "a") {:sibling? false}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (apply-ops! conn
                  [[:move-blocks [[(uuid-of "a") (uuid-of "b2")] page-2-uuid {:sibling? false}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= ["outline 2" [["a" [["b" ["b1" "b2"]]]] "d"]] (outline "outline 2")))
      (is (= 2 (count (undo-all!))))
      (is (= outline-1-start (outline "outline 1")))
      (is (= ["outline 2" ["d"]] (outline "outline 2"))))))

(deftest undo-move-of-blocks-selected-bottom-up-restores-both-test
  (testing "undoing a move of 2 blocks selected bottom first (Ctrl+click order) puts both back"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)
          page-2-uuid (:block/uuid (db-test/find-page-by-title @conn "outline 2"))]
      (apply-ops! conn
                  [[:move-blocks [[(uuid-of "b2") (uuid-of "b1")] page-2-uuid {:sibling? false}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= ["outline 2" ["b1" "b2" "d"]] (outline "outline 2")))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= outline-1-start (outline "outline 1")))
      (is (= ["outline 2" ["d"]] (outline "outline 2"))))))

(deftest undo-delete-after-undoing-move-of-block-left-behind-test
  (testing "undoing a delete, after undoing a move of the block that stayed, puts the deleted blocks back above that block"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)
          page-2-uuid (:block/uuid (db-test/find-page-by-title @conn "outline 2"))]
      (apply-ops! conn
                  [[:delete-blocks [[(uuid-of "a") (uuid-of "b")] {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (apply-ops! conn
                  [[:move-blocks [[(uuid-of "c")] page-2-uuid {:sibling? false}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= ["outline 2" ["c" "d"]] (outline "outline 2")))
      (is (= 2 (count (undo-all!))))
      (is (= outline-1-start (outline "outline 1")))
      (is (= ["outline 2" ["d"]] (outline "outline 2"))))))

(deftest undo-delete-of-tag-renamed-to-page-title-restores-tag-test
  (testing "undoing a delete of a tag renamed to an existing page's title, then the rename, brings the tag back"
    (let [conn (worker-state/get-datascript-conn test-repo)
          [_ tag-uuid] (apply-ops! conn
                                   [[:create-page ["undo tag topic" {:class? true
                                                                     :redirect? false
                                                                     :split-namespace? true
                                                                     :tags ()}]]]
                                   (local-tx-meta {:client-id "test-client"}))
          tag-ident (:db/ident (d/entity @conn [:block/uuid tag-uuid]))]
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                  [[:rename-page [tag-uuid "page 1"]]]
                  (local-tx-meta {:client-id "test-client"}))
      (apply-ops! conn
                  [[:delete-page [tag-uuid {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (nil? (d/entity @conn [:block/uuid tag-uuid])))
      (is (= 2 (count (undo-all!))))
      (let [tag (d/entity @conn [:block/uuid tag-uuid])]
        (is (ldb/class? tag))
        (is (= "undo tag topic" (:block/title tag)))
        (is (= tag-ident (:db/ident tag)))))))

(deftest replay-create-page-titled-like-property-creates-page-test
  (testing "replaying a page create whose title an older property has creates the page and leaves the property"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (apply-ops! conn
                        [[:upsert-property [:user.property/undo-replay-rating
                                            {:logseq.property/type :number}
                                            {:property-name "undo replay rating"}]]]
                        (local-tx-meta {:client-id "test-client"}))
          page-uuid (random-uuid)
          [_ result-uuid] (#'sync-apply/replay-canonical-outliner-op!
                           conn
                           [:create-page ["undo replay rating" {:uuid page-uuid
                                                                :redirect? false
                                                                :split-namespace? true
                                                                :tags ()}]]
                           nil)
          page (d/entity @conn [:block/uuid page-uuid])]
      (is (= page-uuid result-uuid))
      (is (= "undo replay rating" (:block/title page)))
      (is (not (ldb/property? page)))
      (is (ldb/property? (d/entity @conn :user.property/undo-replay-rating))))))

(deftest undo-delete-of-property-valued-on-itself-restores-property-test
  (testing "undoing a delete of a property set on its own page, then the set, brings the property back"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (apply-ops! conn
                        [[:upsert-property [:user.property/undo-self-rating
                                            {:logseq.property/type :number}
                                            {:property-name "undo-self-rating"}]]]
                        (local-tx-meta {:client-id "test-client"}))
          property-uuid (:block/uuid (d/entity @conn :user.property/undo-self-rating))]
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                  [[:set-block-property [property-uuid :user.property/undo-self-rating 1]]]
                  (local-tx-meta {:client-id "test-client"}))
      (apply-ops! conn
                  [[:delete-page [property-uuid {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (nil? (d/entity @conn :user.property/undo-self-rating)))
      (is (map? (worker-undo-redo/undo test-repo)))
      (let [property (d/entity @conn :user.property/undo-self-rating)]
        (is (= property-uuid (:block/uuid property)))
        (is (= 1 (:logseq.property/value (:user.property/undo-self-rating property)))))
      (is (map? (worker-undo-redo/undo test-repo)))
      (let [property (d/entity @conn :user.property/undo-self-rating)]
        (is (= property-uuid (:block/uuid property)))
        (is (nil? (:user.property/undo-self-rating property)))))))

(deftest undo-upsert-property-one-to-many-with-values-does-not-revert-cardinality-test
  (testing "undo of one-to-many with values succeeds without reverting :many to :one"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)
          property-id :user.property/undo-note]
      ;; the inverse op is what this test checks; on a local graph undo
      ;; replays the change's datoms instead
      (mark-graph-synced! conn)
      (apply-ops! conn
                  [[:upsert-property [property-id
                                      {:logseq.property/type :default
                                       :db/cardinality :one}
                                      {:property-name "note"}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (apply-ops! conn
                  [[:set-block-property [child-uuid property-id "text 1"]]]
                  (local-tx-meta {:client-id "test-client"}))
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                  [[:upsert-property [property-id
                                      {:logseq.property/type :default
                                       :db/cardinality :many}
                                      {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= :db.cardinality/many (:db/cardinality (d/entity @conn property-id))))
      (is (set? (get (d/entity @conn [:block/uuid child-uuid]) property-id)))
      (let [history (latest-undo-history-data)
            inverse-op (first (:db-sync/inverse-outliner-ops history))]
        (is (= :upsert-property (first inverse-op)))
        (is (nil? (get-in inverse-op [1 1 :db/cardinality])))
        (when-let [undo-tx-id (:db-sync/tx-id history)]
          (poison-history-tx-order! undo-tx-id)))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= :db.cardinality/many (:db/cardinality (d/entity @conn property-id))))
      (let [value-after (get (d/entity @conn [:block/uuid child-uuid]) property-id)]
        (is (set? value-after))
        (is (= ["text 1"] (property-value-titles value-after))))
      (is (map? (worker-undo-redo/redo test-repo)))
      (is (= :db.cardinality/many (:db/cardinality (d/entity @conn property-id)))))))

(deftest undo-upsert-property-one-to-many-with-choices-does-not-revert-cardinality-test
  (testing "undo of one-to-many with choices and a value keeps :many"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)
          property-id :user.property/undo-status]
      ;; the inverse op is what this test checks; on a local graph undo
      ;; replays the change's datoms instead
      (mark-graph-synced! conn)
      (apply-ops! conn
                  [[:upsert-property [property-id
                                      {:logseq.property/type :default
                                       :db/cardinality :one}
                                      {:property-name "status"}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (apply-ops! conn
                  [[:upsert-closed-value [property-id {:value "active"}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (apply-ops! conn
                  [[:set-block-property [child-uuid property-id "active"]]]
                  (local-tx-meta {:client-id "test-client"}))
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                  [[:upsert-property [property-id
                                      {:logseq.property/type :default
                                       :db/cardinality :many}
                                      {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= :db.cardinality/many (:db/cardinality (d/entity @conn property-id))))
      (let [history (latest-undo-history-data)
            inverse-op (first (:db-sync/inverse-outliner-ops history))]
        (is (= :upsert-property (first inverse-op)))
        (is (nil? (get-in inverse-op [1 1 :db/cardinality])))
        (when-let [undo-tx-id (:db-sync/tx-id history)]
          (poison-history-tx-order! undo-tx-id)))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= :db.cardinality/many (:db/cardinality (d/entity @conn property-id))))
      (is (set? (get (d/entity @conn [:block/uuid child-uuid]) property-id))))))

(defn- seed-inner-ref-graph!
  "Adds the node property \"related\" (cardinality many), page \"refs 1\" with
  blocks a, b (children b1, b2), c, page \"refs 2\" with blocks d and tmpl
  (tagged Template, child \"tmpl child\"), and a journal with block e. Marks
  the graph synced, so undo replays the semantic ops these tests are about,
  clears history and returns a fn from a block title to its uuid."
  []
  (let [conn (worker-state/get-datascript-conn test-repo)]
    (mark-graph-synced! conn)
    (sqlite-build/create-blocks
     conn
     {:properties {:related {:logseq.property/type :node
                             :db/cardinality :db.cardinality/many}}
      :pages-and-blocks
      [{:page {:block/title "refs 1"}
        :blocks [{:block/title "a"}
                 {:block/title "b"
                  :build/children [{:block/title "b1"}
                                   {:block/title "b2"}]}
                 {:block/title "c"}]}
       {:page {:block/title "refs 2"}
        :blocks [{:block/title "d"}
                 {:block/title "tmpl"
                  :build/tags [:logseq.class/Template]
                  :build/children [{:block/title "tmpl child"}]}]}
       {:page {:build/journal 20260925}
        :blocks [{:block/title "e"}]}]})
    (worker-undo-redo/clear-history! test-repo)
    (fn [title]
      (:block/uuid (db-test/find-block-by-content @conn title)))))

(defn- page-tree
  "The page titled page-title and its blocks, as nested titles."
  [page-title]
  (let [db @(worker-state/get-datascript-conn test-repo)
        node (fn node [e]
               (let [children (ldb/sort-by-order (:block/_parent e))]
                 (if (seq children)
                   [(:block/title e) (mapv node children)]
                   (:block/title e))))]
    (node (db-test/find-page-by-title db page-title))))

(defn- undo-with-history-action-results!
  "Undoes once and returns the undo result and the results of the worker's
  history actions it ran."
  []
  (let [apply-action @worker-undo-redo/*apply-history-action!
        *results (atom [])]
    (reset! worker-undo-redo/*apply-history-action!
            (fn [& args]
              (let [result (apply apply-action args)]
                (swap! *results conj result)
                result)))
    (try
      [(worker-undo-redo/undo test-repo) @*results]
      (finally
        (reset! worker-undo-redo/*apply-history-action! apply-action)))))

(deftest undo-delete-of-blocks-referring-to-each-other-test
  (testing "undoing a delete of blocks where one holds a node property value pointing at another restores both"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-inner-ref-graph!)
          related (d/q '[:find ?ident . :where
                         [?p :block/title "related"]
                         [?p :db/ident ?ident]]
                       @conn)]
      (apply-ops! conn
                  [[:set-block-property [(uuid-of "a") related
                                         (:db/id (d/entity @conn [:block/uuid (uuid-of "b1")]))]]]
                  (local-tx-meta {:client-id "test-client"}))
      (let [a-uuid (uuid-of "a")
            b1-uuid (uuid-of "b1")]
        (apply-ops! conn
                    [[:delete-blocks [[a-uuid (uuid-of "b")] {}]]]
                    (local-tx-meta {:client-id "test-client"}))
        (is (= ["refs 1" ["c"]] (page-tree "refs 1")))
        (let [[undo-result results] (undo-with-history-action-results!)]
          (is (map? undo-result))
          (is (= [true] (mapv :applied? results))))
        (is (= ["refs 1" ["a" ["b" ["b1" "b2"]] "c"]] (page-tree "refs 1")))
        (is (= #{b1-uuid}
               (set (map :block/uuid (get (d/entity @conn [:block/uuid a-uuid]) related)))))
        (testing "redo deletes them again and a second undo restores them again"
          (is (map? (worker-undo-redo/redo test-repo)))
          (is (= ["refs 1" ["c"]] (page-tree "refs 1")))
          (is (map? (worker-undo-redo/undo test-repo)))
          (is (= ["refs 1" ["a" ["b" ["b1" "b2"]] "c"]] (page-tree "refs 1")))
          (is (= #{b1-uuid}
                 (set (map :block/uuid (get (d/entity @conn [:block/uuid a-uuid]) related))))))))))

(deftest undo-delete-of-template-and-its-applied-copy-test
  (testing "undoing a delete of a template and a copy of it (selected copy first) restores both"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-inner-ref-graph!)
          tmpl-uuid (uuid-of "tmpl")
          e-uuid (uuid-of "e")]
      (apply-ops! conn
                  [[:apply-template [tmpl-uuid e-uuid {:sibling? false}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (let [copy-uuid (d/q '[:find ?uuid . :in $ ?tmpl-uuid :where
                             [?t :block/uuid ?tmpl-uuid]
                             [?b :logseq.property/used-template ?t]
                             [?b :block/uuid ?uuid]]
                           @conn tmpl-uuid)]
        (is (uuid? copy-uuid))
        (apply-ops! conn
                    [[:delete-blocks [[copy-uuid tmpl-uuid] {}]]]
                    (local-tx-meta {:client-id "test-client"}))
        (is (= ["refs 2" ["d"]] (page-tree "refs 2")))
        (let [[undo-result results] (undo-with-history-action-results!)]
          (is (map? undo-result))
          (is (= [true] (mapv :applied? results))))
        (is (= ["refs 2" ["d" ["tmpl" ["tmpl child"]]]] (page-tree "refs 2")))
        (let [copy (d/entity @conn [:block/uuid copy-uuid])]
          (is (= e-uuid (:block/uuid (:block/parent copy))))
          (is (= tmpl-uuid (:block/uuid (:logseq.property/used-template copy)))))))))

(defn- related-ident
  [conn]
  (d/q '[:find ?ident . :where
         [?p :block/title "related"]
         [?p :db/ident ?ident]]
       @conn))

(defn- add-x-pointing-at-y!
  "Adds top-level blocks x, y to the page page-id, x's \"related\" pointing
  at y. Returns [x-uuid y-uuid]."
  [conn page-id related]
  (let [x-uuid (random-uuid)
        y-uuid (random-uuid)]
    (apply-ops! conn
                [[:insert-blocks [[{:block/uuid x-uuid :block/title "x"}
                                   {:block/uuid y-uuid :block/title "y"}]
                                  page-id
                                  {:sibling? false
                                   :keep-uuid? true}]]]
                (local-tx-meta {:client-id "test-client"}))
    (apply-ops! conn
                [[:set-block-property [x-uuid related
                                       (:db/id (d/entity @conn [:block/uuid y-uuid]))]]]
                (local-tx-meta {:client-id "test-client"}))
    [x-uuid y-uuid]))

(deftest undo-delete-of-today-page-with-blocks-referring-to-each-other-test
  (testing "undoing a delete of today's page, where a block holds a node property value pointing at a later block, restores both"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-inner-ref-graph!)
          related (related-ident conn)
          today-day (date-time-util/ms->journal-day (js/Date.))
          today-title (date-time-util/int->journal-title
                       today-day
                       (:logseq.property.journal/title-format
                        (d/entity @conn :logseq.class/Journal)))
          [_ today-page-uuid] (apply-ops! conn
                                          [[:create-page [today-title
                                                          {:today-journal? true
                                                           :redirect? false
                                                           :split-namespace? true
                                                           :tags ()}]]]
                                          (local-tx-meta {:client-id "test-client"}))
          [x-uuid y-uuid] (add-x-pointing-at-y! conn
                                                (:db/id (d/entity @conn [:block/uuid today-page-uuid]))
                                                related)]
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                  [[:delete-page [today-page-uuid {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (nil? (d/entity @conn [:block/uuid x-uuid])))
      (let [[undo-result results] (undo-with-history-action-results!)]
        (is (map? undo-result))
        (is (= [true] (mapv :applied? results))))
      (is (= #{y-uuid}
             (set (map :block/uuid (get (d/entity @conn [:block/uuid x-uuid]) related))))))))

(deftest undo-delete-of-tag-page-with-blocks-referring-to-each-other-test
  (testing "undoing a delete of a tag page, where a block holds a node property value pointing at a later block, restores both"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-inner-ref-graph!)
          related (related-ident conn)
          [_ class-uuid] (apply-ops! conn
                                     [[:create-page ["undo inner refs tag"
                                                     {:class? true
                                                      :redirect? false
                                                      :split-namespace? true
                                                      :tags ()}]]]
                                     (local-tx-meta {:client-id "test-client"}))
          [x-uuid y-uuid] (add-x-pointing-at-y! conn
                                                (:db/id (d/entity @conn [:block/uuid class-uuid]))
                                                related)]
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                  [[:delete-page [class-uuid {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (nil? (d/entity @conn [:block/uuid class-uuid])))
      (let [[undo-result results] (undo-with-history-action-results!)]
        (is (map? undo-result))
        (is (= [true] (mapv :applied? results))))
      (is (some? (d/entity @conn [:block/uuid class-uuid])))
      (is (= #{y-uuid}
             (set (map :block/uuid (get (d/entity @conn [:block/uuid x-uuid]) related))))))))

(deftest undo-rename-after-recycled-create-uses-old-title-test
  (testing "undoing a rename whose old title is held by a recycled page still applies"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid]} (seed-page-parent-child!)]
      (apply-ops! conn
                  [[:save-block [{:block/uuid page-uuid
                                  :block/title "alpha"} {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (apply-ops! conn
                  [[:create-page ["page 1" {:redirect? false
                                            :split-namespace? true
                                            :tags ()}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= "alpha" (:block/title (d/entity @conn [:block/uuid page-uuid]))))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (true? (ldb/recycled? (db-test/find-page-by-title @conn "page 1"))))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= "page 1" (:block/title (d/entity @conn [:block/uuid page-uuid])))))))

(deftest redo-create-namespaced-page-restores-uuid-test
  (doseq [class? [false true]]
    (testing (str "namespace identities survive repeated undo/redo, class=" class?)
      (worker-undo-redo/clear-history! test-repo)
      (let [conn (worker-state/get-datascript-conn test-repo)
            prefix (if class? "class-root" "page-root")
            title (str prefix "/branch-" prefix "/leaf-" prefix)]
        (apply-ops! conn
                    [[:create-page [title {:redirect? false :split-namespace? true
                                          :class? class? :tags ()}]]]
                    (local-tx-meta {:client-id "test-client"}))
        (let [parent (db-test/find-page-by-title @conn prefix)
              branch (db-test/find-page-by-title @conn (str "branch-" prefix))
              leaf (db-test/find-page-by-title @conn (str "leaf-" prefix))
              uuids (mapv :block/uuid [parent branch leaf])
              idents (mapv :db/ident [parent branch leaf])]
          (is (every? uuid? uuids))
          (doseq [_ (range 2)]
            (is (map? (worker-undo-redo/undo test-repo)))
            (is (map? (worker-undo-redo/redo test-repo)))
            (let [restored (mapv #(d/entity @conn [:block/uuid %]) uuids)
                  [parent' branch' leaf'] restored
                  parent-ids (fn [e]
                               (if class?
                                 (set (map :db/id (:logseq.property.class/extends e)))
                                 #{(:db/id (:block/parent e))}))]
              (is (= uuids (mapv :block/uuid restored)))
              (is (= idents (mapv :db/ident restored)))
              (is (not-any? ldb/recycled? restored))
              (is (contains? (parent-ids branch') (:db/id parent')))
              (is (contains? (parent-ids leaf') (:db/id branch'))))))))))

(deftest undo-create-property-with-existing-name-removes-new-property-test
  (testing "undoing a property create that reused an existing name removes the new property"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)]
      (apply-ops! conn
                  [[:upsert-property [nil
                                      {:logseq.property/type :number}
                                      {:property-name "rating"}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (some? (d/entity @conn :user.property/rating)))
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                  [[:upsert-property [nil
                                      {:logseq.property/type :number}
                                      {:property-name "rating"}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (let [new-ident (d/q '[:find ?ident .
                             :where
                             [?p :db/ident ?ident]
                             [?p :block/title "rating"]
                             [?p :block/tags :logseq.class/Property]
                             [(not= ?ident :user.property/rating)]]
                           @conn)]
        (is (some? new-ident))
        (is (map? (worker-undo-redo/undo test-repo)))
        (is (nil? (d/entity @conn new-ident)))
        (is (some? (d/entity @conn :user.property/rating))))
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn
                  [[:upsert-property [nil {:logseq.property/type :number} {:property-name "alpha"}]]
                   [:upsert-property [nil {:logseq.property/type :number} {:property-name "beta"}]]]
                  (local-tx-meta {:client-id "test-client" :outliner-op :upsert-property}))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (nil? (d/entity @conn :user.property/alpha)))
      (is (nil? (d/entity @conn :user.property/beta)))
      (is (map? (worker-undo-redo/redo test-repo)))
      (is (= "alpha" (:block/title (d/entity @conn :user.property/alpha))))
      (is (= "beta" (:block/title (d/entity @conn :user.property/beta)))))))

(deftest redo-created-class-restores-property-created-in-same-batch-test
  (worker-undo-redo/clear-history! test-repo)
  (let [conn (worker-state/get-datascript-conn test-repo)
        class-uuid (random-uuid)]
    (apply-ops! conn
                [[:create-page ["gamma" {:uuid class-uuid :class? true :redirect? false}]]
                 [:upsert-property [:user.property/delta {:logseq.property/type :number}
                                    {:property-name "delta"}]]
                 [:class-add-property [class-uuid :user.property/delta]]]
                (local-tx-meta {:client-id "test-client" :outliner-op :create-page}))
    (doseq [_ (range 2)]
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (map? (worker-undo-redo/redo test-repo)))
      (let [tag (d/entity @conn [:block/uuid class-uuid])]
        (is (= #{:user.property/delta}
               (set (map :db/ident (:logseq.property.class/properties tag)))))))))

(deftest undo-create-page-with-new-tag-removes-tag-test
  (testing "undoing a page create removes tags created in the same transaction"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          tag-uuid (random-uuid)]
      (apply-ops! conn
                  [[:create-page ["alpha" {:redirect? false
                                           :split-namespace? true
                                           :tags [{:block/title "Movie"
                                                   :block/name "movie"
                                                   :block/uuid tag-uuid}]}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (let [page (db-test/find-page-by-title @conn "alpha")
            tag (db-test/find-page-by-title @conn "Movie")]
        (is (some? page))
        (is (some? tag))
        (is (map? (worker-undo-redo/undo test-repo)))
        (is (true? (ldb/recycled? (db-test/find-page-by-title @conn "alpha"))))
        (is (nil? (d/entity @conn [:block/uuid tag-uuid])))
        (is (map? (worker-undo-redo/redo test-repo)))
        (let [restored (d/entity @conn [:block/uuid (:block/uuid page)])
              restored-tag (d/entity @conn [:block/uuid tag-uuid])]
          (is (false? (ldb/recycled? restored)))
          (is (= (:db/ident tag) (:db/ident restored-tag)))
          (is (contains? (set (map :block/uuid (:block/tags restored))) tag-uuid)))))))

(deftest redo-create-slash-title-page-restores-uuid-test
  (testing "redoing the create of a page whose title contains a slash restores its uuid"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)]
      (apply-ops! conn
                  [[:create-page ["2026/09/26" {:redirect? false
                                                :split-namespace? false
                                                :tags ()}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (let [created (db-test/find-page-by-title @conn "2026/09/26")
            page-uuid (:block/uuid created)]
        (is (some? created))
        (is (map? (worker-undo-redo/undo test-repo)))
        (is (true? (ldb/recycled? (db-test/find-page-by-title @conn "2026/09/26"))))
        (is (map? (worker-undo-redo/redo test-repo)))
        (let [restored (db-test/find-page-by-title @conn "2026/09/26")]
          (is (some? restored))
          (is (= page-uuid (:block/uuid restored)))
          (is (false? (ldb/recycled? restored))))))))

(deftest undo-create-pages-sharing-namespace-restores-parent-test
  (testing "undoing creates of a/b and a/c in one tx deletes their shared ancestor once"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)]
      (apply-ops! conn
                  [[:create-page ["a/b" {:redirect? false
                                         :split-namespace? true
                                         :tags ()}]]
                   [:create-page ["a/c" {:redirect? false
                                         :split-namespace? true
                                         :tags ()}]]]
                  (local-tx-meta {:client-id "test-client"
                                  :outliner-op :create-page}))
      (let [a-parent-id (:db/id (:block/parent (db-test/find-page-by-title @conn "a")))]
        (is (map? (worker-undo-redo/undo test-repo)))
        (is (true? (ldb/recycled? (db-test/find-page-by-title @conn "a"))))
        (is (true? (ldb/recycled? (db-test/find-page-by-title @conn "b"))))
        (is (true? (ldb/recycled? (db-test/find-page-by-title @conn "c"))))
        (is (map? (worker-undo-redo/redo test-repo)))
        (let [a (db-test/find-page-by-title @conn "a")
              b (db-test/find-page-by-title @conn "b")
              c (db-test/find-page-by-title @conn "c")]
          (is (false? (ldb/recycled? a)))
          (is (false? (ldb/recycled? b)))
          (is (false? (ldb/recycled? c)))
          (is (= a-parent-id (:db/id (:block/parent a))))
          (is (= (:db/id a) (:db/id (:block/parent b))))
          (is (= (:db/id a) (:db/id (:block/parent c)))))))))

(deftest redo-repeating-deadline-does-not-advance-extra-interval-test
  (testing "redo of completing a daily repeating Deadline restores the original next date, not +2"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          prev-pipeline @ldb/*transact-pipeline-fn
          deadline-oct-10 (tc/to-long (t/date-time 2026 10 10))
          deadline-oct-11 (tc/to-long (t/date-time 2026 10 11))
          task-uuid (random-uuid)
          deadline (fn []
                     (:logseq.property/deadline (d/entity @conn [:block/uuid task-uuid])))
          status (fn []
                   (some-> (d/entity @conn [:block/uuid task-uuid])
                           :logseq.property/status
                           :db/ident))]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (sqlite-build/create-blocks
         conn
         [{:page {:block/title "redo repeat"}
           :blocks [{:block/title "QA redo day"
                     :block/uuid task-uuid
                     :build/tags [:logseq.class/Task]
                     :build/properties
                     {:logseq.property/status :logseq.property/status.todo
                      :logseq.property/deadline deadline-oct-10
                      :logseq.property.repeat/repeated? true
                      :logseq.property.repeat/recur-frequency 1
                      :logseq.property.repeat/recur-unit :logseq.property.repeat/recur-unit.day}}]}])
        (d/transact! conn
                     [[:db/add [:block/uuid task-uuid]
                       :logseq.property.repeat/repeat-type
                       :logseq.property.repeat/repeat-type.plus]])
        (worker-undo-redo/clear-history! test-repo)
        (apply-ops! conn
                    [[:set-block-property [task-uuid
                                           :logseq.property/status
                                           :logseq.property/status.done]]]
                    (local-tx-meta {:client-id "test-client"}))
        (is (= deadline-oct-11 (deadline)))
        (is (= :logseq.property/status.todo (status)))
        (is (map? (worker-undo-redo/undo test-repo)))
        (is (= deadline-oct-10 (deadline)))
        (is (= :logseq.property/status.todo (status)))
        (is (map? (worker-undo-redo/redo test-repo)))
        (is (= deadline-oct-11 (deadline)))
        (is (= :logseq.property/status.todo (status)))
        (is (map? (worker-undo-redo/undo test-repo)))
        (is (= deadline-oct-10 (deadline)))
        (is (map? (worker-undo-redo/redo test-repo)))
        (is (= deadline-oct-11 (deadline)))
        (is (= :logseq.property/status.todo (status)))
        (finally
          (reset! ldb/*transact-pipeline-fn prev-pipeline))))))

(deftest redo-ops-replay-reruns-repeating-task-commands-test
  (testing "redo replaying semantic ops still re-derives repeating-task reschedule"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          prev-pipeline @ldb/*transact-pipeline-fn
          deadline-oct-10 (tc/to-long (t/date-time 2026 10 10))
          deadline-oct-11 (tc/to-long (t/date-time 2026 10 11))
          tmpl-uuid (random-uuid)
          done-task-uuid (random-uuid)
          target-uuid (random-uuid)
          copy (fn [] (d/q '[:find ?b . :in $ ?tu :where
                             [?t :block/uuid ?tu]
                             [?b :logseq.property/used-template ?t]]
                           @conn tmpl-uuid))
          deadline (fn [] (:logseq.property/deadline (d/entity @conn (copy))))
          status (fn [] (some-> (d/entity @conn (copy)) :logseq.property/status :db/ident))]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (sqlite-build/create-blocks
         conn
         [{:page {:block/title "redo ops repeat"}
           :blocks [{:block/title "tmpl"
                     :block/uuid tmpl-uuid
                     :build/tags [:logseq.class/Template]
                     :build/children
                     [{:block/title "QA redo ops day"
                       :block/uuid done-task-uuid
                       :build/tags [:logseq.class/Task]
                       :build/properties
                       {:logseq.property/status :logseq.property/status.done
                        :logseq.property/deadline deadline-oct-10
                        :logseq.property.repeat/repeated? true
                        :logseq.property.repeat/recur-frequency 1
                        :logseq.property.repeat/recur-unit :logseq.property.repeat/recur-unit.day}}]}
                    {:block/title "target"
                     :block/uuid target-uuid}]}])
        (d/transact! conn
                     [[:db/add [:block/uuid done-task-uuid]
                       :logseq.property.repeat/repeat-type
                       :logseq.property.repeat/repeat-type.plus]])
        (worker-undo-redo/clear-history! test-repo)
        (apply-ops! conn
                    [[:apply-template [tmpl-uuid target-uuid {:sibling? false}]]]
                    (local-tx-meta {:client-id "test-client"}))
        (is (= deadline-oct-11 (deadline)))
        (is (= :logseq.property/status.todo (status)))
        (is (map? (worker-undo-redo/undo test-repo)))
        (is (nil? (copy)))
        (is (map? (worker-undo-redo/redo test-repo)))
        (is (= deadline-oct-11 (deadline)))
        (is (= :logseq.property/status.todo (status)))
        (is (map? (worker-undo-redo/undo test-repo)))
        (is (nil? (copy)))
        (is (map? (worker-undo-redo/redo test-repo)))
        (is (= deadline-oct-11 (deadline)))
        (is (= :logseq.property/status.todo (status)))
        (finally
          (reset! ldb/*transact-pipeline-fn prev-pipeline))))))

;; Local graph: undo and redo replay DataScript's datoms of the change.

(defn- seed-tags-and-properties!
  "Adds the text property note, the number property rating, the text
  property stage with choices draft and done, the tag Topic with tag
  property rating, the tag Movie extending Topic, and the page \"tags 1\"
  with blocks a and c (tagged Movie). Clears history."
  [conn]
  (sqlite-build/create-blocks
   conn
   {:properties {:note {:logseq.property/type :default}
                 :rating {:logseq.property/type :number}
                 :stage {:logseq.property/type :default
                         :build/closed-values [{:value "draft"} {:value "done"}]}}
    :classes {:Topic {:block/title "Topic"
                      :build/class-properties [:rating]}
              :Movie {:block/title "Movie"
                      :build/class-extends [:Topic]}}
    :pages-and-blocks [{:page {:block/title "tags 1"}
                        :blocks [{:block/title "a"}
                                 {:block/title "c"
                                  :build/tags [:Movie]}]}]})
  (worker-undo-redo/clear-history! test-repo))

(defn- delete-page!
  [conn page-uuid]
  (apply-ops! conn [[:delete-page [page-uuid {}]]] (local-tx-meta {:client-id "test-client"})))

(defn- idents
  [entities]
  (set (map :db/ident entities)))

(deftest local-graph-undo-of-text-property-delete-restores-values-test
  (testing "undo of deleting a text property gives the block its value back (logseq/db-test#1304)"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-tags-and-properties! conn)
          a-uuid (:block/uuid (db-test/find-block-by-content @conn "a"))
          note-of-a #(some-> (d/entity @conn [:block/uuid a-uuid]) :user.property/note :block/title)]
      (apply-ops! conn [[:set-block-property [a-uuid :user.property/note "text 1"]]]
                  (local-tx-meta {:client-id "test-client"}))
      (worker-undo-redo/clear-history! test-repo)
      (delete-page! conn (:block/uuid (d/entity @conn :user.property/note)))
      (is (nil? (d/entity @conn :user.property/note)))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= "text 1" (note-of-a)))
      (is (map? (worker-undo-redo/redo test-repo)))
      (is (nil? (d/entity @conn :user.property/note)))
      (is (not (contains? (d/pull @conn '[*] [:block/uuid a-uuid]) :user.property/note)))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= "text 1" (note-of-a))))))

(deftest local-graph-undo-of-tag-delete-restores-tags-and-parent-test
  (testing "undo of deleting a tag tags its blocks again and keeps its parent (logseq/db-test#1305)"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-tags-and-properties! conn)
          c-uuid (:block/uuid (db-test/find-block-by-content @conn "c"))
          c-tags #(idents (:block/tags (d/entity @conn [:block/uuid c-uuid])))]
      (is (contains? (c-tags) :user.class/Movie))
      (delete-page! conn (:block/uuid (d/entity @conn :user.class/Movie)))
      (is (not (contains? (c-tags) :user.class/Movie)))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (contains? (c-tags) :user.class/Movie))
      (is (= #{:user.class/Topic}
             (idents (:logseq.property.class/extends (d/entity @conn :user.class/Movie))))))))

(deftest local-graph-undo-of-parent-tag-delete-restores-child-parent-test
  (testing "undo of deleting a parent tag gives its child tag the parent back (logseq/db-test#1312)"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-tags-and-properties! conn)
          movie-extends #(idents (:logseq.property.class/extends (d/entity @conn :user.class/Movie)))]
      (delete-page! conn (:block/uuid (d/entity @conn :user.class/Topic)))
      (is (= #{:logseq.class/Root} (movie-extends)))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= #{:user.class/Topic} (movie-extends))))))

(deftest local-graph-undo-of-tag-delete-restores-inline-references-test
  (testing "undo of deleting a tag gives the blocks that referred to it their references back (logseq/db-test#1310)"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-tags-and-properties! conn)
          a-uuid (:block/uuid (db-test/find-block-by-content @conn "a"))
          movie-uuid (:block/uuid (d/entity @conn :user.class/Movie))
          title (str "watch [[" movie-uuid "]]")
          a #(d/entity @conn [:block/uuid a-uuid])]
      (apply-ops! conn [[:save-block [{:block/uuid a-uuid
                                       :block/title title
                                       :block/refs [[:block/uuid movie-uuid]]} {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (worker-undo-redo/clear-history! test-repo)
      (delete-page! conn movie-uuid)
      (is (= "watch Movie" (:block/raw-title (a))))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= title (:block/raw-title (a))))
      (is (contains? (idents (:block/refs (a))) :user.class/Movie)))))

(deftest local-graph-undo-of-block-delete-restores-block-references-test
  (testing "undo of deleting a block gives the blocks that referred to it their ((uuid)) references back (logseq/db-test#1325)"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)
          a-uuid (uuid-of "a")
          c-uuid (uuid-of "c")
          title (str "see ((" c-uuid "))")
          a #(d/entity @conn [:block/uuid a-uuid])
          a-refs #(set (map :block/uuid (:block/refs (a))))]
      (apply-ops! conn [[:save-block [{:block/uuid a-uuid
                                       :block/title title
                                       :block/refs [[:block/uuid c-uuid]]} {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= title (:block/raw-title (a))))
      (is (contains? (a-refs) c-uuid))
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn [[:delete-blocks [[c-uuid] {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= "see c" (:block/raw-title (a))))
      (is (not (contains? (a-refs) c-uuid)))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= title (:block/raw-title (a))))
      (is (contains? (a-refs) c-uuid)))))

(deftest local-graph-undo-of-block-delete-restores-page-links-by-uuid-test
  (testing "undo of deleting a block puts it back with its page link stored by the page's uuid, not by its name (logseq/db-test#1326)"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-tags-and-properties! conn)
          a-uuid (:block/uuid (db-test/find-block-by-content @conn "a"))
          movie-uuid (:block/uuid (d/entity @conn :user.class/Movie))
          title (str "watch [[" movie-uuid "]]")
          a #(d/entity @conn [:block/uuid a-uuid])]
      (apply-ops! conn [[:save-block [{:block/uuid a-uuid
                                       :block/title title
                                       :block/refs [[:block/uuid movie-uuid]]} {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (= title (:block/raw-title (a))))
      (worker-undo-redo/clear-history! test-repo)
      (apply-ops! conn [[:delete-blocks [[a-uuid] {}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (or (nil? (a)) (ldb/recycled? (a))))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (not (ldb/recycled? (a))))
      (is (= title (:block/raw-title (a))))
      (is (contains? (idents (:block/refs (a))) :user.class/Movie)))))

(deftest local-graph-undo-of-property-delete-restores-tag-property-test
  (testing "undo of deleting a property makes it a tag property of its tags again (logseq/db-test#1311)"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-tags-and-properties! conn)
          topic-properties #(idents (:logseq.property.class/properties (d/entity @conn :user.class/Topic)))]
      (is (= #{:user.property/rating} (topic-properties)))
      (delete-page! conn (:block/uuid (d/entity @conn :user.property/rating)))
      (is (empty? (topic-properties)))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= #{:user.property/rating} (topic-properties))))))

(deftest local-graph-undo-of-choice-property-delete-sets-no-value-test
  (testing "undo of deleting a property with choices gives the choices back and sets no value (logseq/db-test#1309)"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-tags-and-properties! conn)
          stage-uuid (:block/uuid (d/entity @conn :user.property/stage))
          choices #(->> (:block/_closed-value-property (d/entity @conn :user.property/stage))
                        (map :block/title)
                        set)]
      (is (= #{"draft" "done"} (choices)))
      (delete-page! conn stage-uuid)
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (= #{"draft" "done"} (choices)))
      (is (empty? (d/datoms @conn :avet :user.property/stage))))))

(deftest local-graph-undo-of-move-restores-order-key-test
  (testing "undo of a move gives the block back its exact order key, redo its new one"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)
          order #(:block/order (d/entity @conn [:block/uuid (uuid-of "c")]))
          order-before (order)]
      (apply-ops! conn
                  [[:move-blocks [[(uuid-of "c")] (uuid-of "d") {:sibling? true}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (let [order-after (order)]
        (is (map? (worker-undo-redo/undo test-repo)))
        (is (= outline-1-start (outline "outline 1")))
        (is (= order-before (order)))
        (is (map? (worker-undo-redo/redo test-repo)))
        (is (= ["outline 2" ["d" "c"]] (outline "outline 2")))
        (is (= order-after (order)))))))

(deftest local-graph-undo-redo-rounds-of-property-delete-with-pipeline-test
  (testing "with the worker pipeline on, which stamps what each undo and redo changes, rounds of undo and redo of a property delete stay exact"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-tags-and-properties! conn)
          a-uuid (:block/uuid (db-test/find-block-by-content @conn "a"))
          note-of-a #(some-> (d/entity @conn [:block/uuid a-uuid]) :user.property/note :block/title)
          pipeline-before @ldb/*transact-pipeline-fn]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (apply-ops! conn [[:set-block-property [a-uuid :user.property/note "text 1"]]]
                    (local-tx-meta {:client-id "test-client"}))
        (worker-undo-redo/clear-history! test-repo)
        (delete-page! conn (:block/uuid (d/entity @conn :user.property/note)))
        (dotimes [_ 2]
          (let [undo-result (worker-undo-redo/undo test-repo)]
            (is (not (:refused? undo-result)))
            (is (= "text 1" (note-of-a))))
          (let [redo-result (worker-undo-redo/redo test-repo)]
            (is (not (:refused? redo-result)))
            (is (nil? (d/entity @conn :user.property/note)))
            (is (nil? (note-of-a)))))
        (finally
          (reset! ldb/*transact-pipeline-fn pipeline-before))))))

(deftest local-graph-undo-redo-rounds-of-block-delete-with-pipeline-test
  (testing "with the worker pipeline on, rounds of undo and redo of a block delete stay exact"
    (let [conn (worker-state/get-datascript-conn test-repo)
          uuid-of (seed-outline!)
          pipeline-before @ldb/*transact-pipeline-fn]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (apply-ops! conn [[:delete-blocks [[(uuid-of "a") (uuid-of "b")] {}]]]
                    (local-tx-meta {:client-id "test-client"}))
        (dotimes [_ 2]
          (let [undo-result (worker-undo-redo/undo test-repo)]
            (is (not (:refused? undo-result)))
            (is (= outline-1-start (outline "outline 1"))))
          (let [redo-result (worker-undo-redo/redo test-repo)]
            (is (not (:refused? redo-result)))
            (is (= ["outline 1" ["c"]] (outline "outline 1")))))
        (finally
          (reset! ldb/*transact-pipeline-fn pipeline-before))))))

(deftest local-graph-undo-of-page-create-after-undo-of-tag-change-with-pipeline-test
  (testing "with the worker pipeline on, undo of a tag change stamps the pages tagged with it again, and undo of creating such a page still removes it"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (seed-tags-and-properties! conn)
          movie (d/entity @conn :user.class/Movie)
          root-id (:db/id (d/entity @conn :logseq.class/Root))
          page-title "undo tagged page"
          pipeline-before @ldb/*transact-pipeline-fn]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (apply-ops! conn [[:create-page [page-title {:redirect? false
                                                     :split-namespace? true
                                                     :tags ()}]]]
                    (local-tx-meta {:client-id "test-client"}))
        (let [page-uuid (:block/uuid (db-test/find-page-by-title @conn page-title))]
          (apply-ops! conn [[:set-block-property [page-uuid :block/tags (:db/id movie)]]]
                      (local-tx-meta {:client-id "test-client"}))
          (apply-ops! conn [[:set-block-property [(:block/uuid movie) :logseq.property.class/extends root-id]]]
                      (local-tx-meta {:client-id "test-client"}))
          (let [results (vec (repeatedly 3 #(worker-undo-redo/undo test-repo)))]
            (is (every? map? results))
            (is (not-any? :refused? results)))
          (is (empty? (get @worker-undo-redo/*undo-ops test-repo)))
          (is (nil? (d/entity @conn [:block/uuid page-uuid])))
          (is (= #{:user.class/Topic}
                 (idents (:logseq.property.class/extends (d/entity @conn :user.class/Movie))))))
        (finally
          (reset! ldb/*transact-pipeline-fn pipeline-before))))))

(deftest local-graph-redo-of-tagged-insert-adds-tag-template-once-test
  (testing "with the worker pipeline on, redo of inserting a block whose tag has a template adds the template once"
    (let [conn (worker-state/get-datascript-conn test-repo)
          _ (sqlite-build/create-blocks
             conn
             {:pages-and-blocks [{:page {:block/title "templates"}
                                  :blocks [{:block/title "diary template"
                                            :build/children [{:block/title "diary prompt"}]}]}]
              :classes {:Diary {}}})
          diary (ldb/get-page @conn "Diary")
          template (db-test/find-block-by-content @conn "diary template")
          _ (d/transact! conn [[:db/add (:db/id template)
                                :logseq.property/template-applied-to (:db/id diary)]])
          {:keys [page-uuid]} (seed-page-parent-child!)
          entry-uuid (random-uuid)
          children #(some->> (d/entity @conn [:block/uuid entry-uuid])
                             :block/_parent
                             ldb/sort-by-order
                             (mapv :block/title))
          pipeline-before @ldb/*transact-pipeline-fn]
      (worker-undo-redo/clear-history! test-repo)
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (apply-ops! conn
                    [[:insert-blocks [[{:block/uuid entry-uuid
                                        :block/title "entry"
                                        :block/tags #{(:db/id diary)}}]
                                      page-uuid
                                      {:sibling? false :keep-uuid? true}]]]
                    (local-tx-meta {:client-id "test-client"}))
        (is (= ["diary prompt"] (children)))
        (dotimes [_ 2]
          (is (map? (worker-undo-redo/undo test-repo)))
          (is (nil? (d/entity @conn [:block/uuid entry-uuid])))
          (is (map? (worker-undo-redo/redo test-repo)))
          (is (= ["diary prompt"] (children))))
        (finally
          (reset! ldb/*transact-pipeline-fn pipeline-before))))))

(deftest local-graph-failed-replay-keeps-history-test
  (testing "a replay that throws changes nothing, and the entry and the rest of the history stay"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [page-uuid child-uuid]} (seed-page-parent-child!)
          page-id (:db/id (d/entity @conn [:block/uuid page-uuid]))
          new-uuid (random-uuid)
          stacks #(mapv count ((juxt :undo-ops :redo-ops) (worker-undo-redo/get-debug-state test-repo)))]
      (save-block-title! conn child-uuid "v1")
      (apply-ops! conn
                  [[:insert-blocks [[{:block/uuid new-uuid :block/title "new"}]
                                    page-uuid
                                    {:sibling? false :keep-uuid? true}]]]
                  (local-tx-meta {:client-id "test-client"}))
      (is (map? (worker-undo-redo/undo test-repo)))
      (is (nil? (d/entity @conn [:block/uuid new-uuid])))
      (is (= [1 1] (stacks)))
      ;; A change that records no undo entry takes the uuid, so the redo
      ;; cannot add the block back.
      (d/transact! conn [{:block/uuid new-uuid :block/title "other"
                          :block/page page-id :block/parent page-id}])
      (let [result (worker-undo-redo/redo test-repo)]
        (is (true? (:refused? result)))
        (is (= "other" (:block/title (d/entity @conn [:block/uuid new-uuid]))))
        (is (= [1 1] (stacks)))
        (is (= "v1" (:block/title (d/entity @conn [:block/uuid child-uuid])))))
      (d/transact! conn [[:db/retractEntity [:block/uuid new-uuid]]])
      (is (map? (worker-undo-redo/redo test-repo)))
      (is (= "new" (:block/title (d/entity @conn [:block/uuid new-uuid]))))
      (is (= [2 0] (stacks))))))

(deftest synced-graph-undo-replays-semantic-ops-test
  (testing "on a synced graph undo replays the semantic ops of the entry's client-op row"
    (worker-undo-redo/clear-history! test-repo)
    (let [conn (worker-state/get-datascript-conn test-repo)
          {:keys [child-uuid]} (seed-page-parent-child!)
          apply-history-action @worker-undo-redo/*apply-history-action!
          calls (atom [])]
      (mark-graph-synced! conn)
      (save-block-title! conn child-uuid "synced")
      (is (nil? (:tx-datoms (latest-undo-history-data))))
      (reset! worker-undo-redo/*apply-history-action!
              (fn [repo tx-id undo? tx-meta]
                (swap! calls conj undo?)
                (apply-history-action repo tx-id undo? tx-meta)))
      (try
        (is (= 1 (count (undo-all!))))
        (is (= [true] @calls))
        (is (= "child" (:block/title (d/entity @conn [:block/uuid child-uuid]))))
        (finally
          (reset! worker-undo-redo/*apply-history-action! apply-history-action))))))
