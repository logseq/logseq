(ns frontend.worker.pipeline-test
  (:require [cljs-time.coerce :as tc]
            [cljs-time.core :as t]
            [cljs.test :refer [deftest is testing]]
            [clojure.string :as string]
            [datascript.core :as d]
            [frontend.worker.db.validate :as worker-db-validate]
            [frontend.worker.handler.block :as block-handler]
            [frontend.worker.pipeline :as worker-pipeline]
            [frontend.worker.state :as worker-state]
            [frontend.worker.input-test-helper :as input-helper]
            [logseq.common.util :as common-util]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.db :as ldb]
            [logseq.db.common.order :as db-order]
            [logseq.db.common.reference :as db-reference]
            [logseq.db.frontend.schema :as db-schema]
            [logseq.db.sqlite.build :as sqlite-build]
            [logseq.db.sqlite.create-graph :as sqlite-create-graph]
            [logseq.db.sqlite.export :as sqlite-export]
            [logseq.db.test.helper :as db-test]
            [logseq.graph-parser.block :as gp-block]
            [logseq.cli.common.db-worker :as cli-db-worker]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.op :as outliner-op]
            [logseq.outliner.page :as outliner-page]
            [logseq.outliner.property :as outliner-property]
            [logseq.outliner.recycle :as outliner-recycle]))

(deftest save-block-resolves-page-refs-in-worker-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "first"}
                         {:block/title "second"}]}])
        first-block (db-test/find-block-by-content @conn "first")
        second-block (db-test/find-block-by-content @conn "second")
        first-page-uuid (random-uuid)
        second-page-uuid (random-uuid)
        now (common-util/time-ms)
        page-ref-map (fn [page-uuid]
                       (gp-block/page-name->map "foo" @conn true
                                                date-time-util/default-journal-title-formatter
                                                {:page-uuid page-uuid
                                                 :skip-existing-page-check? true}))]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (outliner-core/save-block!
       conn
       {:db/id (:db/id first-block)
        :block/uuid (:block/uuid first-block)
        :block/title (str "[[" first-page-uuid "]]")
        :block/refs [(page-ref-map first-page-uuid)]})
      (let [page (ldb/get-page @conn "foo")]
        (is (= [:logseq.class/Page] (map :db/ident (:block/tags page))))
        (outliner-core/save-block!
         conn
         {:db/id (:db/id second-block)
          :block/uuid (:block/uuid second-block)
          :block/title (str "[[" second-page-uuid "]]")
          :block/refs [(page-ref-map second-page-uuid)]})
        (let [second-block (d/entity @conn (:db/id second-block))]
          (is (= (:block/uuid page)
                 (:block/uuid (first (:block/refs second-block)))))
          (is (= 1 (count (d/datoms @conn :avet :block/name "foo"))))
          (is (= "[[foo]]" (:block/title second-block)))))

      (let [tag-ref-uuid (random-uuid)
            tag-uuid (random-uuid)]
        (outliner-core/save-block!
         conn
         {:db/id (:db/id second-block)
          :block/uuid (:block/uuid second-block)
          :block/title (str "#[[" tag-ref-uuid "]]")
          :block/tags [{:block/uuid tag-uuid
                        :block/title "tag"
                        :block/name "tag"
                        :block/type "page"}]
          :block/refs [{:block/uuid tag-ref-uuid
                        :block/title "tag"
                        :block/name "tag"
                        :block/type "page"}]})
        (let [block (d/entity @conn (:db/id second-block))
              tag (first (:block/tags block))]
          (is (ldb/class? tag))
          (is (some #(= (:block/uuid tag) (:block/uuid %))
                    (:block/refs block)))
          (is (empty? (:errors (worker-db-validate/validate-db conn :fix false))))))

      (let [journal-uuid (random-uuid)
            journal-name "Jul 9th, 2026"]
        (outliner-core/save-block!
         conn
         {:db/id (:db/id second-block)
          :block/uuid (:block/uuid second-block)
          :block/title (str "[[" journal-uuid "]]")
          :block/refs [{:block/uuid journal-uuid
                        :block/title journal-name
                        :block/name (string/lower-case journal-name)
                        :block/journal-day 20260709
                        :block/created-at now
                        :block/updated-at now
                        :block/type "journal"}]})
        (let [journal (ldb/get-page @conn (string/lower-case journal-name))]
          (is (= 20260709 (:block/journal-day journal)))
          (is (= [:logseq.class/Journal] (map :db/ident (:block/tags journal))))))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(defn- raw-block-title
  [db block]
  (when block
    (:v (first (d/datoms db :eavt (:db/id block) :block/title)))))

(defn- default-journal-name
  [journal-day]
  (common-util/page-name-sanity-lc
   (date-time-util/int->journal-title journal-day date-time-util/default-journal-title-formatter)))

(defn- silence-stderr
  [f]
  (let [orig-write (.-write js/process.stderr)]
    (set! (.-write js/process.stderr) (fn [& _] true))
    (try
      (f)
      (finally
        (set! (.-write js/process.stderr) orig-write)))))

(defn- with-transact-pipeline
  [f]
  (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
  (try
    (f)
    (finally
      (ldb/register-transact-pipeline-fn! identity))))

(defn- revision
  [db entity]
  (:block/tx-id (d/entity db (:db/id entity))))

(deftest nested-insert-keeps-parent-revision-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "ancestor"
                          :build/children [{:block/title "parent"
                                            :build/children [{:block/title "target"}]}]}]}])
        db-before @conn
        ancestor (db-test/find-block-by-content db-before "ancestor")
        parent (db-test/find-block-by-content db-before "parent")
        target (db-test/find-block-by-content db-before "target")
        page (:block/page target)
        inserted-uuid (random-uuid)]
    (with-transact-pipeline
      #(outliner-core/insert-blocks!
        conn
        [{:block/uuid inserted-uuid
          :block/title "inserted"
          :block/page (:db/id page)}]
        target
        {:sibling? true
         :keep-uuid? true}))
    (is (= (revision db-before parent) (revision @conn parent))
        "Changing direct children is independent from the parent entity revision.")
    (is (some? (:block/tx-id (d/entity @conn [:block/uuid inserted-uuid]))))
    (is (= (revision db-before ancestor) (revision @conn ancestor))
        "Structural revisions do not propagate to ancestors.")
    (is (= (revision db-before page) (revision @conn page))
        "Nested structural revisions do not propagate to the page.")))

(deftest top-level-insert-keeps-page-revision-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "target"}]}])
        db-before @conn
        target (db-test/find-block-by-content db-before "target")
        page (:block/page target)
        inserted-uuid (random-uuid)]
    (with-transact-pipeline
      #(outliner-core/insert-blocks!
        conn
        [{:block/uuid inserted-uuid
          :block/title "inserted"
          :block/page (:db/id page)}]
        target
        {:sibling? true
         :keep-uuid? true}))
    (is (= (revision db-before page) (revision @conn page))
        "Top-level membership is independent from the page entity revision.")))

(deftest sibling-reorder-keeps-parent-revision-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "ancestor"
                          :build/children [{:block/title "parent"
                                            :build/children [{:block/title "first"}
                                                             {:block/title "second"}]}]}]}])
        db-before @conn
        ancestor (db-test/find-block-by-content db-before "ancestor")
        parent (db-test/find-block-by-content db-before "parent")
        second-block (db-test/find-block-by-content db-before "second")
        page (:block/page second-block)]
    (with-transact-pipeline
      #(outliner-core/move-blocks-up-down! conn [second-block] true))
    (is (= (revision db-before parent) (revision @conn parent))
        "Reordering children does not revise their direct parent.")
    (is (= (revision db-before ancestor) (revision @conn ancestor)))
    (is (= (revision db-before page) (revision @conn page)))))

(deftest nested-move-keeps-old-and-new-parent-revisions-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "ancestor"
                          :build/children [{:block/title "old parent"
                                            :build/children [{:block/title "moved"}]}
                                           {:block/title "new parent"
                                            :build/children [{:block/title "existing"}]}]}]}])
        db-before @conn
        ancestor (db-test/find-block-by-content db-before "ancestor")
        old-parent (db-test/find-block-by-content db-before "old parent")
        new-parent (db-test/find-block-by-content db-before "new parent")
        moved (db-test/find-block-by-content db-before "moved")
        page (:block/page moved)]
    (with-transact-pipeline
      #(outliner-core/move-blocks! conn [moved] new-parent {:sibling? false}))
    (is (= (revision db-before old-parent) (revision @conn old-parent))
        "Removing a child does not revise its old direct parent.")
    (is (= (revision db-before new-parent) (revision @conn new-parent))
        "Adding a child does not revise its new direct parent.")
    (is (= (revision db-before ancestor) (revision @conn ancestor)))
    (is (= (revision db-before page) (revision @conn page)))))

(deftest nested-delete-keeps-surviving-parent-revision-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "ancestor"
                          :build/children [{:block/title "parent"
                                            :build/children [{:block/title "deleted"}]}]}]}])
        db-before @conn
        ancestor (db-test/find-block-by-content db-before "ancestor")
        parent (db-test/find-block-by-content db-before "parent")
        deleted (db-test/find-block-by-content db-before "deleted")
        page (:block/page deleted)]
    (with-transact-pipeline
      #(outliner-core/delete-blocks! conn [deleted] {}))
    (is (nil? (d/entity @conn [:block/uuid (:block/uuid deleted)])))
    (is (= (revision db-before parent) (revision @conn parent))
        "Deleting a child does not revise its surviving direct parent.")
    (is (= (revision db-before ancestor) (revision @conn ancestor)))
    (is (= (revision db-before page) (revision @conn page)))))

(deftest delete-block-keeps-page-ref-index-test
  (let [a-uuid (random-uuid)
        b-uuid (random-uuid)
        conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Journal"}
                :blocks [{:block/title "A [[LabTarget]]"
                          :block/uuid a-uuid
                          :build/keep-uuid? true}
                         {:block/title (str "B ref " (page-ref/->page-ref a-uuid))
                          :block/uuid b-uuid
                          :build/keep-uuid? true
                          :block/refs [{:block/uuid a-uuid}]}
                         {:block/title (str "C ref " (page-ref/->page-ref b-uuid))
                          :block/refs [{:block/uuid b-uuid}]}]}
               {:page {:block/title "LabTarget"}}])
        a (d/entity @conn [:block/uuid a-uuid])
        lab (db-test/find-page-by-title @conn "LabTarget")]
    (with-transact-pipeline
      #(outliner-core/delete-blocks! conn [a] {}))
    (let [b (d/entity @conn [:block/uuid b-uuid])
          c (db-test/find-block-by-content @conn #"^C ref")
          stored (:v (first (d/datoms @conn :eavt (:db/id b) :block/title)))
          ref-ids (set (map :db/id (:block/refs b)))
          linked (set (map :db/id (:ref-blocks (db-reference/get-linked-references @conn (:db/id lab)))))
          unlinked (set (map :db/id (or (db-reference/get-unlinked-references @conn (:db/id lab)) [])))]
      (is (nil? (d/entity @conn [:block/uuid a-uuid])))
      (is (string/includes? stored (str (:block/uuid lab))))
      (is (not (string/includes? stored "LabTarget")))
      (is (contains? ref-ids (:db/id lab)))
      (is (contains? (set (map :db/id (:block/refs c))) (:db/id b)))
      (is (contains? linked (:db/id b)))
      (is (not (contains? unlinked (:db/id b)))))))

(deftest delete-block-does-not-index-owner-alias-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Source"}
                :blocks [{:block/title "A [[LabAlias]] [[Other]]"} {:block/title "owner"}]}
               {:page {:block/title "LabAlias"}}
               {:page {:block/title "Other"}}])
        target (db-test/find-block-by-content @conn #"^A ")
        owner (db-test/find-block-by-content @conn "owner")
        alias (db-test/find-page-by-title @conn "LabAlias")
        other (db-test/find-page-by-title @conn "Other")]
    (d/transact! conn [{:db/id (:db/id owner)
                        :block/title (page-ref/->page-ref (:block/uuid target))
                        :block/refs (:db/id target)}])
    (with-transact-pipeline
      (fn []
        (outliner-property/set-block-property! conn (:db/id owner) :block/alias (:db/id alias))
        (outliner-core/delete-blocks! conn [target] {})))
    (let [updated (d/entity @conn (:db/id owner))
          refs (set (map :db/id (:block/refs updated)))]
      (is (= (set (outliner-core/rebuild-block-refs @conn updated)) refs))
      (is (not (contains? refs (:db/id alias))))
      (is (contains? refs (:db/id other)))
      (is (= "A LabAlias [[Other]]" (:block/title updated))))))

(deftest delete-mutual-block-ref-does-not-index-self-test
  (let [a-uuid (random-uuid)
        b-uuid (random-uuid)
        conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Journal"}
                :blocks [{:block/title (str "A " (page-ref/->page-ref b-uuid))
                          :block/uuid a-uuid
                          :build/keep-uuid? true
                          :block/refs [{:block/uuid b-uuid}]}
                         {:block/title (str "B " (page-ref/->page-ref a-uuid))
                          :block/uuid b-uuid
                          :build/keep-uuid? true
                          :block/refs [{:block/uuid a-uuid}]}]}])
        a (d/entity @conn [:block/uuid a-uuid])]
    (with-transact-pipeline
      #(outliner-core/delete-blocks! conn [a] {}))
    (let [b (d/entity @conn [:block/uuid b-uuid])]
      (is (some? b))
      (is (not (contains? (set (map :db/id (:block/refs b))) (:db/id b)))))))

(deftest delete-class-page-unwraps-copied-page-refs-test
  (let [child-uuid (random-uuid)
        outside-uuid (random-uuid)
        now (common-util/time-ms)
        conn (db-test/create-conn-with-blocks
              {:classes {:Topics {}}
               :pages-and-blocks
               [{:page {:block/title "Journal"}
                 :blocks [{:block/title "outside"
                           :block/uuid outside-uuid
                           :build/keep-uuid? true}]}]})
        class-page (d/entity @conn :user.class/Topics)
        _ (d/transact! conn [{:block/uuid child-uuid
                              :block/title (str "See " (page-ref/->page-ref (:block/uuid class-page)))
                              :block/created-at now
                              :block/updated-at now
                              :block/page (:db/id class-page)
                              :block/parent (:db/id class-page)
                              :block/order (db-order/gen-key)
                              :block/refs (:db/id class-page)}
                             {:db/id [:block/uuid outside-uuid]
                              :block/title (str "ref " (page-ref/->page-ref child-uuid))
                              :block/refs [:block/uuid child-uuid]}])]
    (with-transact-pipeline
      #(outliner-page/delete! conn (:block/uuid class-page) {}))
    (let [outside (d/entity @conn [:block/uuid outside-uuid])
          stored (:v (first (d/datoms @conn :eavt (:db/id outside) :block/title)))
          class-uuid (:block/uuid class-page)]
      (is (nil? (d/entity @conn (:db/id class-page))))
      (is (string/includes? stored "Topics"))
      (is (not (string/includes? stored (str class-uuid))))
      (is (not (contains? (set (map :db/id (:block/refs outside))) (:db/id class-page)))))))

(deftest direct-child-visibility-keeps-its-membership-owner-revision-test
  (doseq [[label attr value-for]
          [["recycled child"
            :logseq.property/deleted-at
            (constantly 1000)]
           ["text property value"
            :logseq.property/created-from-property
            (fn [{:keys [property]}]
              (:db/id property))]]]
    (testing label
      (let [conn (db-test/create-conn-with-blocks
                  [{:page {:block/title "page1"}
                    :blocks [{:block/title "ancestor"
                              :build/children [{:block/title "parent"
                                                :build/children [{:block/title "child"}]}]}]}])
            initial-db @conn
            initial-ancestor (db-test/find-block-by-content initial-db "ancestor")
            initial-parent (db-test/find-block-by-content initial-db "parent")
            initial-child (db-test/find-block-by-content initial-db "child")
            initial-page (:block/page initial-child)
            property (d/entity initial-db :logseq.property/query)
            _ (d/transact!
               conn
               [[:db/add (:db/id initial-page) :block/tx-id 10]
                [:db/add (:db/id initial-ancestor) :block/tx-id 10]
                [:db/add (:db/id initial-parent) :block/tx-id 10]
                [:db/add (:db/id initial-child) :block/tx-id 10]])
            db-before @conn
            ancestor (d/entity db-before (:db/id initial-ancestor))
            parent (d/entity db-before (:db/id initial-parent))
            child (d/entity db-before (:db/id initial-child))
            page (:block/page child)
            child-uuid (:block/uuid child)
            value (value-for {:property property})]
        (is (= [[child-uuid (:block/order child)]]
               (:items (block-handler/direct-children-membership db-before
                                                                 (:block/uuid parent)))))
        (with-transact-pipeline
          #(ldb/transact! conn [[:db/add (:db/id child) attr value]]))
        (let [hidden-db @conn
              hidden-parent-revision (revision hidden-db parent)]
          (is (= (revision db-before parent) hidden-parent-revision)
              "Hiding a direct child does not revise the membership owner.")
          (is (empty? (:items (block-handler/direct-children-membership
                               hidden-db
                               (:block/uuid parent)))))
          (is (= (revision db-before ancestor) (revision hidden-db ancestor)))
          (is (= (revision db-before page) (revision hidden-db page)))

          (with-transact-pipeline
            #(ldb/transact! conn [[:db/retract (:db/id child) attr value]]))
          (is (= hidden-parent-revision (revision @conn parent))
              "Showing a direct child does not revise the membership owner.")
          (is (= [[child-uuid (:block/order child)]]
                 (:items (block-handler/direct-children-membership
                          @conn
                          (:block/uuid parent))))))))))

(deftest renderer-hook-uses-explicit-resource-affected-keys-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "before"}]}])
        block (db-test/find-block-by-content @conn "before")
        block-uuid (:block/uuid block)
        tx-report (assoc (d/with @conn [[:db/add (:db/id block)
                                        :block/title
                                        "after"]])
                         :tx-meta {})
        result (worker-pipeline/invoke-hooks conn tx-report {})]
    (is (= #{[:entity block-uuid]
             [:attr :block/title]
             [:display-properties block-uuid]
             [:property-membership :block/title]}
           (:affected-keys result)))
    (is (not (contains? result :render-invalidated-block-uuids)))
    (is (not (contains? result :structural-parent-uuids)))))

(deftest referenced-entity-content-change-invalidates-owning-block-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "ordered"}]}])
        block (db-test/find-block-by-content @conn "ordered")
        value-uuid (random-uuid)
        value-report (d/with @conn [{:block/uuid value-uuid
                                     :block/title "before"
                                     :logseq.property/created-from-property
                                     :logseq.property/order-list-type}])
        db-with-value (:db-after value-report)
        value (d/entity db-with-value [:block/uuid value-uuid])
        reference-report (d/with db-with-value
                                 [[:db/add (:db/id block)
                                   :logseq.property/order-list-type
                                   (:db/id value)]])
        db-before (:db-after reference-report)
        tx-report (assoc (d/with db-before
                                 [[:db/add (:db/id value)
                                   :block/title
                                   "number"]])
                         :tx-meta {})
        result (worker-pipeline/transact-pipeline tx-report)]
    (is (not= (revision db-before block)
              (revision (:db-after result) block))
        "Changing projected reference content must revise every owning block.")))

(deftest referenced-entity-timestamp-change-does-not-revise-rendered-blocks-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "owner"}]}])
        page (ldb/get-page @conn "page1")
        owner (db-test/find-block-by-content @conn "owner")
        _ (d/transact! conn [[:db/add (:db/id owner) :block/refs (:db/id page)]
                             [:db/add (:db/id page) :block/tx-id 10]
                             [:db/add (:db/id owner) :block/tx-id 10]])
        db-before @conn
        tx-report (assoc (d/with db-before
                                 [[:db/add (:db/id page)
                                   :block/updated-at
                                   (js/Date.now)]])
                         :tx-meta {})
        result (worker-pipeline/transact-pipeline tx-report)]
    (is (= (revision db-before page)
           (revision (:db-after result) page)))
    (is (= (revision db-before owner)
           (revision (:db-after result) owner))
        "A non-rendered timestamp must not fan out revisions to reference owners.")))

(deftest property-assignment-revises-block-only-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "parent"
                          :build/children [{:block/title "block"}]}]}])
        db-before @conn
        block (db-test/find-block-by-content db-before "block")
        parent (:block/parent block)
        page (:block/page block)]
    (with-transact-pipeline
      #(ldb/transact! conn [[:db/add (:db/id block)
                             :logseq.property/publishing-public?
                             true]]))
    (is (not= (revision db-before block) (revision @conn block))
        "Assigning a property revises the owning block.")
    (is (= (revision db-before parent) (revision @conn parent)))
    (is (= (revision db-before page) (revision @conn page)))))

(deftest collapsed-state-revises-parent-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "parent"}]}])
        db-before @conn
        parent (db-test/find-block-by-content db-before "parent")]
    (with-transact-pipeline
      #(ldb/transact! conn [[:db/add (:db/id parent) :block/collapsed? true]]))
    (is (not= (revision db-before parent) (revision @conn parent))
        "Collapsed state belongs to the parent entity revision.")))

(deftest direct-page-update-revises-page-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "before"}}])
        db-before @conn
        page (ldb/get-page db-before "before")]
    (with-transact-pipeline
      #(ldb/transact! conn [[:db/add (:db/id page) :block/title "after"]]))
    (is (not= (revision db-before page) (revision @conn page))
        "Pages are block entities and own their direct data revision.")))

(deftest temp-inner-mutations-enter-the-pipeline-once-at-the-final-live-commit-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "before"}]}])
        block (db-test/find-block-by-content @conn "before")
        block-id (:db/id block)
        _ (d/transact! conn [[:db/add block-id :block/tx-id 10]])
        db-before @conn
        outer-tx-meta {:rtc-tx? true
                       :with-local-changes? true}
        original-pipeline @ldb/*transact-pipeline-fn
        pipeline-metas (atom [])
        live-reports (atom [])]
    (d/listen! conn ::capture-formal-outer-commit
               #(swap! live-reports conj %))
    (try
      (ldb/register-transact-pipeline-fn!
       (fn [tx-report]
         (swap! pipeline-metas conj (:tx-meta tx-report))
         (worker-pipeline/transact-pipeline tx-report)))
      (ldb/batch-transact-with-temp-conn!
       conn
       outer-tx-meta
       (fn [temp-conn _batch-tx-data]
         (ldb/transact! temp-conn
                        [[:db/add block-id :block/title "reversed"]]
                        {:reverse? true
                         :skip-validate-db? true})
         (ldb/transact! temp-conn
                        [[:db/add block-id :block/title "remote"]]
                        {:transact-remote? true})
         (ldb/transact! temp-conn
                        [[:db/add block-id :block/title "rebased"]]
                        {:outliner-op :rebase})))
      (finally
        (d/unlisten! conn ::capture-formal-outer-commit)
        (reset! ldb/*transact-pipeline-fn original-pipeline)))
    (is (= [outer-tx-meta] @pipeline-metas)
        "Only the final live commit is a formal transaction.")
    (is (= 1 (count @live-reports)))
    (is (= outer-tx-meta (:tx-meta (first @live-reports))))
    (is (= "rebased" (:block/title (d/entity @conn block-id))))
    (is (not= (revision db-before block) (revision @conn block)))
    (is (= (get-in (first @live-reports) [:tempids :db/current-tx])
           (revision @conn block))
        "The final formal commit supplies the canonical local block revision.")))

(deftest test-built-in-page-updates-that-should-be-reverted
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "b1"}
                         {:block/title "b2" :build/tags [:tag1]}]}])
        library (ldb/get-built-in-page @conn "Library")]

    (ldb/register-transact-pipeline-fn!
     (fn [tx-report]
       (worker-pipeline/transact-pipeline tx-report)))

    (testing "Using built-in pages as tags"
      (let [page-1 (ldb/get-page @conn "page1")
            b1 (first (:block/_page page-1))]
        (ldb/transact! conn [{:db/id (:db/id b1)
                              :block/title "b1 #Library"
                              :block/tags [library]}])

        (is (not (ldb/class? library)))
        (is (empty? (:block/tags (d/entity @conn (:db/id b1)))))))

    (testing "Updating protected properties for built-in nodes"
      (ldb/transact! conn [{:db/id (:db/id library)
                            :block/title "newlibrary"
                            :db/ident :test/ident}])
      (let [library (ldb/get-built-in-page @conn "Library")]
        (is (nil? (:db/ident library)))
        (is (= "Library" (:block/title library))))

      (let [task (d/entity @conn :logseq.class/Task)]
        (ldb/transact! conn [{:db/id (:db/id task)
                              :db/ident :logseq.class/task-new-ident
                              :block/title "task"}])
        (let [task (d/entity @conn (:db/id task))]
          (is (= :logseq.class/Task (:db/ident task)))
          (is (= "Task" (:block/title task))))

        (ldb/transact! conn [{:db/id (:db/id task)
                              :logseq.property.class/extends :logseq.class/Journal}])
        (let [task (d/entity @conn (:db/id task))]
          (is (= [:logseq.class/Root] (map :db/ident (:logseq.property.class/extends task)))))))

    (testing "User class extends unexpected built-in classes"
      (let [t1 (ldb/get-page @conn "tag1")]
        (ldb/transact! conn [{:db/id (:db/id t1)
                              :logseq.property.class/extends :logseq.class/Journal}])
        (let [t1 (d/entity @conn (:db/id t1))]
          (is (= [:logseq.class/Root] (map :db/ident (:logseq.property.class/extends t1)))))))

    ;; return global fn back to previous behavior
    (ldb/register-transact-pipeline-fn! identity)))

(deftest ensure-query-property-on-tag-additions-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "page1"}
                                   :blocks [{:block/title "b1"}
                                            {:block/title "b2"}]}]
               :classes {:QueryChild {:build/class-extends [:logseq.class/Query]}}})
        page (ldb/get-page @conn "page1")
        blocks (:block/_page page)
        b1 (some #(when (= "b1" (:block/title %)) %) blocks)
        b2 (some #(when (= "b2" (:block/title %)) %) blocks)
        query-child (ldb/get-page @conn "QueryChild")]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)

    (testing "tagging with #Query adds query property"
      (ldb/transact! conn [[:db/add (:db/id b1) :block/tags :logseq.class/Query]])
      (let [block (d/entity @conn (:db/id b1))
            query (:logseq.property/query block)]
        (is query)
        (is (uuid? (:block/uuid query)))
        (is (= "" (:block/title query)))))

    (testing "tagging with class extending #Query adds query property"
      (ldb/transact! conn [[:db/add (:db/id b2) :block/tags (:db/id query-child)]])
      (let [block (d/entity @conn (:db/id b2))
            query (:logseq.property/query block)]
        (is query)
        (is (uuid? (:block/uuid query)))
        (is (= "" (:block/title query)))))

    ;; return global fn back to previous behavior
    (ldb/register-transact-pipeline-fn! identity)))

(deftest ensure-comments-blocks-property-on-tag-additions-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "page1"}
                                   :blocks [{:block/title "target"
                                             :build/children [{:block/title ""}]}]}]})
        target (db-test/find-block-by-content @conn "target")
        empty-block (first (:block/_parent target))]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (ldb/transact! conn [[:db/add (:db/id empty-block) :block/tags :logseq.class/Comments]])
      (let [comments-area (d/entity @conn (:db/id empty-block))]
        (is (= #{(:db/id target)}
               (set (map :db/id (:logseq.property.comments/blocks comments-area))))
            "Tagging an existing empty child block with #Comments should target its parent"))
      (finally
        ;; return global fn back to previous behavior
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest built-journals-use-current-title-format-test
  (let [conn (db-test/create-conn-with-blocks [])
        previous-pipeline @ldb/*transact-pipeline-fn]
    (d/transact! conn [[:db/add :logseq.class/Journal :logseq.property.journal/title-format "yyyy/MM/dd"]])
    (sqlite-build/create-blocks conn [{:page {:block/title "2024/01/03"}}
                                     {:page {:build/journal 20240201}}])
    (let [existing (ldb/get-journal-page-by-day @conn 20240201)]
      (d/transact! conn [[:db/add (:db/id existing) :block/title "2024/01/04"]
                         [:db/add (:db/id existing) :block/name "2024/01/04"]]))
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (let [txs (sqlite-export/build-import
                 {:pages-and-blocks [{:page {:build/journal 20240102}}
                                     {:page {:build/journal 20240103}}
                                     {:page {:build/journal 20240104}}]}
                 @conn {})]
        (ldb/transact! conn (sqlite-export/import-tx-data txs) {::sqlite-export/imported-data? true}))
      (let [journal (ldb/get-journal-page-by-day @conn 20240102)
            collision (ldb/get-journal-page-by-day @conn 20240103)]
        (is (= "2024/01/02" (:block/title journal)))
        (is (= "2024/01/02" (:block/name journal)))
        (is (= #uuid "00000001-2024-0102-0000-000000000000" (:block/uuid journal)))
        (is (= "2024/01/03" (:block/title collision))
            "import still formats journal titles even when the formatted name is occupied")
        (is (= "2024/01/03" (:block/name collision)))
        (is (= "2024/01/04" (:block/title (ldb/get-journal-page-by-day @conn 20240104))))
        (is (= "2024/01/04" (:block/name (ldb/get-journal-page-by-day @conn 20240201))))
        (is (not= (:db/id collision) (:db/id (ldb/get-page @conn "2024/01/03")))))
      (finally
        (reset! ldb/*transact-pipeline-fn previous-pipeline)))))

(deftest batch-import-edn-datom-format-with-shifted-builtin-eids-test
  (let [source-conn (d/create-conn db-schema/schema)
        ;; Shift subsequent built-in eids without leaving invalid datoms in the export.
        _ (d/transact! source-conn [{:db/id 1 :block/uuid (random-uuid)}])
        _ (d/transact! source-conn [[:db/retractEntity 1]])
        _ (d/transact! source-conn (sqlite-create-graph/build-db-initial-data "{}"))
        export-edn (sqlite-export/build-export @source-conn {:export-type :graph})
        source-purple-eid (some (fn [[e a v]]
                                  (when (and (= a :db/ident)
                                             (= v :logseq.property/color.purple))
                                    e))
                                (:datoms export-edn))
        conn (sqlite-export/create-conn)
        dest-purple-eid (:db/id (d/entity @conn :logseq.property/color.purple))]
    (assert (= :datoms (::sqlite-export/graph-format export-edn))
            "Test relies on a datom-format export")
    (assert (and source-purple-eid dest-purple-eid (not= source-purple-eid dest-purple-eid))
            "Test relies on shifted built-in eids between source and dest")
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (let [result (outliner-op/apply-ops!
                    conn
                    [[:batch-import-edn [export-edn {:tx-meta {:import-db? true}}]]]
                    {})]
        (is (nil? (:error result)))
        (is (= :logseq.property/color.purple
               (:db/ident (d/entity @conn :logseq.property/color.purple)))
            "color.purple ident is preserved after datom import despite eid shift"))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest imported-data-rebuilds-block-refs-in-the-formal-pipeline-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}}
               {:page {:block/title "target"}}])
        page (ldb/get-page @conn "page1")
        target (ldb/get-page @conn "target")
        block-uuid (random-uuid)]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (ldb/transact! conn
                     [{:block/uuid block-uuid
                       :block/title (page-ref/->page-ref (:block/uuid target))
                       :block/created-at 1000
                       :block/updated-at 1000
                       :block/page (:db/id page)
                       :block/parent (:db/id page)
                       :block/order "a0"}]
                     {::sqlite-export/imported-data? true})
      (let [block (d/entity @conn [:block/uuid block-uuid])]
        (is (= [(:block/uuid target)]
               (mapv :block/uuid (:block/refs block)))
            "Imported block refs must be rebuilt before the canonical delta is published."))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest batch-import-edn-invalid-datom-format-does-not-change-db-test
  (let [conn (sqlite-export/create-conn)
        page-class-id (:db/id (d/entity @conn :logseq.class/Page))
        invalid-export-edn {::sqlite-export/export-type :graph
                            ::sqlite-export/graph-format :datoms
                            :datoms [[1 :block/title "Orphan Page"]
                                     [1 :block/name "orphan page"]
                                     [1 :block/uuid #uuid "33333333-3333-4333-8333-000000000001"]
                                     [1 :block/tags 2]
                                     [2 :block/title "Page"]
                                     [2 :block/name "page"]
                                     [2 :db/ident :logseq.class/Page]
                                     [2 :block/uuid #uuid "33333333-3333-4333-8333-000000000002"]]}]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (let [result (silence-stderr
                    #(outliner-op/apply-ops!
                      conn
                      [[:batch-import-edn [invalid-export-edn {:tx-meta {:import-db? true}}]]]
                      {}))]
        (is (string? (:error result)))
        (is (= page-class-id (:db/id (d/entity @conn :logseq.class/Page)))
            "Invalid datom import should not replace the existing graph"))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest permanent-delete-recycled-page-with-transact-pipeline-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "b1"}]}])
        page (ldb/get-page @conn "page1")
        block (db-test/find-block-by-content @conn "b1")
        page-uuid (:block/uuid page)
        block-uuid (:block/uuid block)]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (outliner-page/delete! conn page-uuid {})
      (is (true? (ldb/recycled? (d/entity @conn [:block/uuid page-uuid]))))
      (outliner-op/apply-ops! conn [[:recycle-delete-permanently [page-uuid]]] {})
      (is (nil? (d/entity @conn [:block/uuid page-uuid])))
      (is (nil? (d/entity @conn [:block/uuid block-uuid])))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest recycle-ops-return-apply-result-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}}])
        page (ldb/get-page @conn "page1")
        page-uuid (:block/uuid page)]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (outliner-page/delete! conn page-uuid {})
      (is (true? (outliner-op/apply-ops!
                  conn
                  [[:restore-recycled [page-uuid]]]
                  {})))
      (is (false? (ldb/recycled? (d/entity @conn [:block/uuid page-uuid]))))
      (outliner-page/delete! conn page-uuid {})
      (is (true? (outliner-op/apply-ops!
                  conn
                  [[:recycle-delete-permanently [page-uuid]]]
                  {})))
      (is (nil? (d/entity @conn [:block/uuid page-uuid])))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest permanent-delete-recycled-page-removes-blocks-parented-by-page-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}}
               {:page {:block/title "page2"}}])
        page1 (ldb/get-page @conn "page1")
        page2 (ldb/get-page @conn "page2")
        block-uuid (random-uuid)
        now (common-util/time-ms)]
    (d/transact! conn [{:block/uuid block-uuid
                        :block/title "parented by page1"
                        :block/created-at now
                        :block/updated-at now
                        :block/parent (:db/id page1)
                        :block/page (:db/id page2)
                        :block/order "a0"}])
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (ldb/transact! conn
                     (outliner-recycle/recycle-page-tx-data @conn page1 {})
                     {:outliner-op :delete-page})
      (is (true? (ldb/recycled? (d/entity @conn (:db/id page1)))))
      (is (true? (outliner-recycle/permanently-delete! conn (:block/uuid page1))))
      (is (nil? (d/entity @conn [:block/uuid block-uuid])))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest permanent-delete-recycled-block-with-transact-pipeline-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "parent"
                          :build/children [{:block/title "child"}]}]}])
        parent (db-test/find-block-by-content @conn "parent")
        child (db-test/find-block-by-content @conn "child")
        parent-uuid (:block/uuid parent)
        child-uuid (:block/uuid child)]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (ldb/transact! conn
                     (outliner-recycle/recycle-blocks-tx-data @conn [parent] {})
                     {:outliner-op :delete-blocks})
      (is (true? (ldb/recycled? (d/entity @conn [:block/uuid parent-uuid]))))
      (outliner-op/apply-ops! conn
                              [[:recycle-delete-permanently [parent-uuid]]]
                              {:db-sync/tx-id (random-uuid)})
      (is (nil? (d/entity @conn [:block/uuid parent-uuid])))
      (is (nil? (d/entity @conn [:block/uuid child-uuid])))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest code-block-tag-addition-preserves-explicit-code-lang-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "page1"}}]})
        page (ldb/get-page @conn "page1")
        now (js/Date.now)
        code-block-uuid (random-uuid)
        code-block-without-lang-uuid (random-uuid)]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (ldb/transact! conn [{:db/ident :logseq.kv/latest-code-lang
                            :kv/value "pascal"}])
      (ldb/transact! conn [{:block/uuid code-block-uuid
                            :block/title "1 + 2"
                            :block/created-at now
                            :block/updated-at now
                            :block/page (:db/id page)
                            :block/parent (:db/id page)
                            :block/order (db-order/gen-key)
                            :block/tags [:logseq.class/Code-block]
                            :logseq.property.code/lang "calc"}])
      (let [block (d/entity @conn [:block/uuid code-block-uuid])]
        (is (= :code (:logseq.property.node/display-type block)))
        (is (= "calc" (:logseq.property.code/lang block))))
      (ldb/transact! conn [{:block/uuid code-block-without-lang-uuid
                            :block/title "plain code"
                            :block/created-at now
                            :block/updated-at now
                            :block/page (:db/id page)
                            :block/parent (:db/id page)
                            :block/order (db-order/gen-key)
                            :block/tags [:logseq.class/Code-block]}])
      (let [block (d/entity @conn [:block/uuid code-block-without-lang-uuid])]
        (is (= :code (:logseq.property.node/display-type block)))
        (is (= "pascal" (:logseq.property.code/lang block))))
      (finally
        ;; return global fn back to previous behavior
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest journal-name-title-updates-throw-in-transact-pipeline-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:build/journal 20250203}}
                                  {:page {:block/title "page1"}}]})
        journal (db-test/find-journal-by-journal-day @conn 20250203)
        page1 (ldb/get-page @conn "page1")
        run-pipeline (fn [tx-data]
                       (worker-pipeline/transact-pipeline
                        (d/with @conn tx-data)))]
    (d/transact! conn [[:db/add :logseq.class/Journal
                        :logseq.property.journal/title-format "yyyy-MM-dd"]])
    (testing "writing the formatted journal title without a format change must still reject a stored-title change"
      (let [error (try
                    (run-pipeline [{:db/id (:db/id journal)
                                    :block/title "2025-02-03"}])
                    nil
                    (catch :default e
                      e))]
        (is (some? error))
        (is (= :journal-page-protected-attr-updated (:type (ex-data error))))
        (is (= :block/title (:attr (ex-data error))))))

    (testing "updating journal :block/name should throw"
      (let [error (try
                    (run-pipeline [{:db/id (:db/id journal)
                                    :block/name "journal-name-changed"}])
                    nil
                    (catch :default e
                      e))]
        (is (some? error))
        (is (= :journal-page-protected-attr-updated (:type (ex-data error))))
        (is (= :block/name (:attr (ex-data error))))))

    (testing "updating journal protected attrs via :db/add should throw"
      (let [title-error (try
                          (run-pipeline [[:db/add (:db/id journal) :block/title "journal-title-via-datom"]])
                          nil
                          (catch :default e
                            e))
            name-error (try
                         (run-pipeline [[:db/add (:db/id journal) :block/name "journal-name-via-datom"]])
                         nil
                         (catch :default e
                           e))]
        (is (some? title-error))
        (is (= :journal-page-protected-attr-updated (:type (ex-data title-error))))
        (is (= :block/title (:attr (ex-data title-error))))
        (is (some? name-error))
        (is (= :journal-page-protected-attr-updated (:type (ex-data name-error))))
        (is (= :block/name (:attr (ex-data name-error))))))

    (testing "updating non-journal page title should be allowed"
      (let [result (run-pipeline [{:db/id (:db/id page1)
                                   :block/title "page1-renamed"}])]
        (is (= "page1-renamed"
               (:block/title (d/entity (:db-after result) (:db/id page1)))))))))

(deftest legacy-journal-reference-does-not-update-protected-attributes-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:build/journal 20260727}}
                {:page {:block/title "page1"}
                 :blocks [{:block/title "target"}]}]})
        journal (db-test/find-journal-by-journal-day @conn 20260727)
        target (db-test/find-block-by-content @conn "target")]
    (d/transact! conn [[:db/add :logseq.class/Journal
                        :logseq.property.journal/title-format "yyyy-MM-dd"]
                       {:db/id (:db/id journal)
                        :block/title "2026-07-27"
                        :block/name "2026-07-27"}])
    (let [reference (gp-block/page-name->map "2026-07-27" @conn true "yyyy-MM-dd")]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (let [error (try
                      (ldb/transact! conn [{:db/id (:db/id target)
                                            :block/title "target"
                                            :block/refs [reference]}])
                      nil
                      (catch :default e
                        e))
              journal-after (db-test/find-journal-by-journal-day @conn 20260727)]
          (is (nil? error))
          (is (= "2026-07-27" (:block/title journal-after)))
          (is (= "2026-07-27" (:block/name journal-after)))
          (is (= (:block/uuid journal)
                 (:block/uuid (first (:block/refs (d/entity @conn (:db/id target))))))))
        (finally
          (ldb/register-transact-pipeline-fn! identity))))))

(deftest save-reference-with-same-name-journal-and-class-test
  (doseq [reference-kind [:class-link :class-tag :journal-with-class-tag]]
    (testing (name reference-kind)
      (let [conn (db-test/create-conn-with-blocks
                  [{:page {:build/journal 20240212}}
                   {:page {:block/title "page1"}
                    :blocks [{:block/title "target"}]}])
            journal (db-test/find-journal-by-journal-day @conn 20240212)
            [_ class-uuid] (outliner-page/create! conn "category" {:class? true})
            target (db-test/find-block-by-content @conn "target")
            reference-uuid (if (= :journal-with-class-tag reference-kind)
                             (:block/uuid journal)
                             class-uuid)
            title (str (when (= :class-tag reference-kind) "#") "[[" reference-uuid "]]")]
        (d/transact! conn [{:block/uuid class-uuid
                           :block/title (:block/title journal)
                           :block/name (:block/name journal)}])
        (let [reference (if (= :journal-with-class-tag reference-kind)
                          (gp-block/page-name->map (:block/title journal) @conn false
                                                  date-time-util/default-journal-title-formatter)
                          (select-keys (d/entity @conn [:block/uuid reference-uuid])
                                       [:db/id :db/ident :block/uuid :block/title :block/name]))
              tag (select-keys (d/entity @conn [:block/uuid class-uuid])
                                [:db/id :db/ident :block/uuid :block/title :block/name])
              tagged? (not= :class-link reference-kind)]
          (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
          (try
            (outliner-op/apply-ops!
             conn
             [[:save-block [(cond-> {:db/id (:db/id target)
                                    :block/uuid (:block/uuid target)
                                    :block/title title
                                    :block/refs [reference]}
                             tagged? (assoc :block/tags [tag]))
                            nil]]]
             {})
            (let [saved (d/entity @conn (:db/id target))
                  refs (set (map :block/uuid (:block/refs saved)))]
              (is (= title (raw-block-title @conn saved)))
              (is (contains? refs reference-uuid))
              (when (not= :journal-with-class-tag reference-kind)
                (is (not (contains? refs (:block/uuid journal)))))
              (when tagged?
                (is (contains? (set (map :block/uuid (:block/tags saved))) class-uuid))))
            (finally
              (ldb/register-transact-pipeline-fn! identity))))))))

(deftest save-reference-restores-recycled-journal-test
  (doseq [match-by [:day :stored-name]]
    (testing (name match-by)
      (let [journal-day 20240212
            title-format "E, dd.MM.yyyy"
            conn (db-test/create-conn-with-blocks
                  [{:page {:build/journal journal-day}}
                   {:page {:block/title "page1"}
                    :blocks [{:block/title "target"}]}])
            journal (db-test/find-journal-by-journal-day @conn journal-day)
            target (db-test/find-block-by-content @conn "target")
            stored-title (:block/title journal)
            parsed-uuid (random-uuid)]
        (d/transact! conn [[:db/add :logseq.class/Journal
                            :logseq.property.journal/title-format title-format]])
        (outliner-page/delete! conn (:block/uuid journal))
        (is (true? (ldb/recycled? (d/entity @conn (:db/id journal)))))
        (let [title (if (= :day match-by)
                      (date-time-util/int->journal-title journal-day title-format)
                      stored-title)
              reference (cond-> {:block/uuid parsed-uuid
                                 :block/title title
                                 :block/name (common-util/page-name-sanity-lc title)
                                 :block/tags [:logseq.class/Page]}
                          (= :day match-by) (assoc :block/journal-day journal-day))]
          (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
          (try
            (outliner-op/apply-ops!
             conn
             [[:save-block [{:db/id (:db/id target)
                             :block/uuid (:block/uuid target)
                             :block/title (str "[[" parsed-uuid "]]")
                             :block/refs [reference]}
                            nil]]]
             {})
            (is (not (ldb/recycled? (d/entity @conn (:db/id journal)))))
            (is (= (:block/uuid journal)
                   (:block/uuid (first (:block/refs (d/entity @conn (:db/id target)))))))
            (finally
              (ldb/register-transact-pipeline-fn! identity))))))))

(deftest custom-title-format-date-reference-preserves-journal-test
  (let [journal-day 20240212
        title-format "E, dd.MM.yyyy"
        conn (db-test/create-conn-with-blocks
              [{:page {:build/journal journal-day}}
               {:page {:block/title "page1"}
                :blocks [{:block/title "target"}]}])
        journal (db-test/find-journal-by-journal-day @conn journal-day)
        target (db-test/find-block-by-content @conn "target")
        stored-name (:block/name journal)
        stored-title (raw-block-title @conn journal)
        custom-title (date-time-util/int->journal-title journal-day title-format)]
    (d/transact! conn [[:db/add :logseq.class/Journal
                        :logseq.property.journal/title-format title-format]])
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (doseq [reference [(gp-block/page-name->map custom-title @conn true title-format)
                        {:block/uuid (random-uuid)
                         :block/title custom-title
                         :block/name (common-util/page-name-sanity-lc custom-title)
                         :block/tags [:logseq.class/Page]}]]
        (outliner-op/apply-ops!
         conn
         [[:save-block [{:db/id (:db/id target)
                         :block/uuid (:block/uuid target)
                         :block/title (str "[[" (:block/uuid reference) "]]")
                         :block/refs [reference]}
                        nil]]]
         {})
        (let [journal-after (d/entity @conn (:db/id journal))
              saved (d/entity @conn (:db/id target))]
          (is (= stored-name (:block/name journal-after)))
          (is (= stored-title (raw-block-title @conn journal-after)))
          (is (= (str "[[" (:block/uuid journal) "]]") (raw-block-title @conn saved)))
          (is (= (:block/uuid journal) (:block/uuid (first (:block/refs saved)))))))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest journal-title-format-change-updates-stored-titles-and-names-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:build/journal 20241216}}
               {:page {:build/journal 20241217}}
               {:page {:build/journal 20241218}}
               {:page {:block/title "2024-12-18 Wednesday"}}])
        journal (ldb/get-journal-page-by-day @conn 20241216)
        other (ldb/get-journal-page-by-day @conn 20241217)
        collision (ldb/get-journal-page-by-day @conn 20241218)
        owner (ldb/get-page @conn "2024-12-18 Wednesday")
        format-tx [[:db/add :logseq.class/Journal :logseq.property.journal/title-format "yyyy-MM-dd EEEE"]]
        stored-title #(raw-block-title @conn %)
        stored-name #(:block/name (d/entity @conn (:db/id %)))]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (let [before @conn
            report (ldb/transact! conn format-tx)]
        (is (= ["2024-12-16 Monday" "2024-12-17 Tuesday" "2024-12-18 Wednesday"]
               (mapv stored-title [journal other collision])))
        (is (= ["2024-12-16 monday" "2024-12-17 tuesday" "2024-12-18 wednesday"]
               (mapv stored-name [journal other collision])))
        (is (= "2024-12-16 Monday" (:block/title (d/entity @conn (:db/id journal)))))
        (is (= "2024-12-16 Monday" (:block/raw-title (d/entity @conn (:db/id journal)))))
        (is (= "2024-12-18 Wednesday" (:block/title (d/entity @conn (:db/id collision)))))
        (is (= (:db/id owner) (:db/id (ldb/get-page @conn "2024-12-18 Wednesday"))))
        (is (= (:db/id journal) (:db/id (ldb/get-page @conn "Dec 16th, 2024"))))
        (doseq [tx [[[:db/add (:db/id journal) :block/title "wrong"]]
                    [[:db/add (:db/id journal) :block/name "wrong"]]
                    [[:db/add :logseq.class/Journal :logseq.property.journal/title-format "yyyy/MM/dd"]
                     [:db/add (:db/id journal) :block/title "wrong"]]
                    [[:db/add :logseq.class/Journal :logseq.property.journal/title-format "yyyy/MM/dd"]
                     [:db/add (:db/id journal) :block/name "wrong"]]]]
          (is (thrown-with-msg? js/Error #"journal page protected attr updated" (ldb/transact! conn tx))))
        (let [remote (d/conn-from-db before)]
          (ldb/transact! remote (:tx-data report) {:rtc-tx? true :transact-remote? true})
          (is (= (raw-block-title @conn journal) (raw-block-title @remote journal)))
          (is (= (stored-name journal)
                 (:block/name (d/entity @remote (:db/id journal))))))
        (ldb/transact! conn (map (fn [datom]
                                 [(if (:added datom) :db/retract :db/add) (:e datom) (:a datom) (:v datom)])
                               (reverse (:tx-data report))) {:reverse? true})
        (is (= "Dec 16th, 2024" (stored-title journal)))
        (is (= (default-journal-name 20241216) (stored-name journal)))
        (ldb/transact! conn (:tx-data report) {:reverse? true})
        (is (= "2024-12-16 Monday" (stored-title journal)))
        (outliner-op/apply-ops! conn
                                [[:set-block-property [(:block/uuid (d/entity @conn :logseq.class/Journal))
                                                       :logseq.property.journal/title-format "yyyy/MM/dd"]]]
                                {})
        (is (= ["2024/12/16" "2024/12/17" "2024/12/18"] (mapv stored-title [journal other collision])))
        (is (= ["2024/12/16" "2024/12/17" "2024/12/18"]
               (mapv stored-name [journal other collision]))))
      (finally (ldb/register-transact-pipeline-fn! identity)))))

(deftest journal-title-format-name-swap-test
  (let [conn (db-test/create-conn-with-blocks [{:page {:build/journal 20240102}}
                                               {:page {:build/journal 20240201}}])
        journals (mapv #(ldb/get-journal-page-by-day @conn %) [20240102 20240201])
        names #(mapv (fn [journal] (:block/name (d/entity @conn (:db/id journal)))) journals)]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (ldb/transact! conn [[:db/add :logseq.class/Journal :logseq.property.journal/title-format "yyyy/MM/dd"]])
      (is (= ["2024/01/02" "2024/02/01"] (names)))
      (is (= ["2024/01/02" "2024/02/01"] (mapv #(raw-block-title @conn %) journals)))
      (ldb/transact! conn [[:db/add :logseq.class/Journal :logseq.property.journal/title-format "yyyy/dd/MM"]])
      (is (= ["2024/02/01" "2024/01/02"] (names)))
      (is (= ["2024/02/01" "2024/01/02"] (mapv #(raw-block-title @conn %) journals)))
      (is (= 20240102 (:block/journal-day (ldb/get-page @conn "Jan 2nd, 2024"))))
      (is (= 20240201 (:block/journal-day (ldb/get-page @conn "Feb 1st, 2024"))))
      (is (= 20240102 (:block/journal-day (ldb/get-page @conn "2024/02/01"))))
      (is (= 20240201 (:block/journal-day (ldb/get-page @conn "2024/01/02"))))
      (finally (ldb/register-transact-pipeline-fn! identity)))))

(deftest preferred-date-format-updates-all-journal-headings-test
  (testing "existing and new journals use the new format in headings and stored names"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:build/journal 20261129}}
                 {:page {:build/journal 20261128}}
                 {:page {:build/journal 20261101}}
                 {:page {:build/journal 20261015}}])
          days [20261129 20261128 20261101 20261015]
          journals (mapv #(ldb/get-journal-page-by-day @conn %) days)
          formatter "yyyy-MM-dd"
          expected-titles (mapv #(date-time-util/int->journal-title % formatter) days)
          heading (fn [journal]
                    (block-handler/renderer-display-title @conn (:db/id journal)))]
      (is (= ["Nov 29th, 2026" "Nov 28th, 2026" "Nov 1st, 2026" "Oct 15th, 2026"]
             (mapv #(raw-block-title @conn %) journals))
          "pre-change stored titles use the default formatter")
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (outliner-op/apply-ops!
         conn
         [[:set-block-property [(:block/uuid (d/entity @conn :logseq.class/Journal))
                                :logseq.property.journal/title-format formatter]]]
         {})
        (is (= expected-titles (mapv #(raw-block-title @conn %) journals))
            "stored :block/title follows the new format for every existing journal")
        (is (= expected-titles (mapv #(:block/title (d/entity @conn (:db/id %))) journals))
            "entity-plus headings follow the new format")
        (is (= expected-titles (mapv heading journals))
            "worker snapshot/display titles follow the new format")
        (is (= (set expected-titles)
               (->> (cli-db-worker/list-pages @conn {:journal-only true})
                    (map :block/title)
                    set))
            "CLI list page --journal-only shows the new format")
        (is (= expected-titles
               (mapv #(:block/name (d/entity @conn (:db/id %))) journals)))
        (let [[_ page-uuid] (outliner-page/create! conn "Dec 1st, 2026" {:journal? true})
              created (d/entity @conn [:block/uuid page-uuid])]
          (is (= "2026-12-01" (:block/title created)))
          (is (= "2026-12-01" (raw-block-title @conn created)))
          (is (= "2026-12-01" (:block/name created))))
        (finally (ldb/register-transact-pipeline-fn! identity)))))
  (testing "display headings follow the new format even if stored titles were not rewritten"
    (let [conn (db-test/create-conn-with-blocks [{:page {:build/journal 20261118}}])
          journal-id (:db/id (ldb/get-journal-page-by-day @conn 20261118))]
      (d/transact! conn [[:db/add :logseq.class/Journal :logseq.property.journal/title-format "yyyy-MM-dd"]])
      (let [journal (d/entity @conn journal-id)]
        (is (= "Nov 18th, 2026" (raw-block-title @conn journal)))
        (is (= "2026-11-18" (:block/title journal)))
        (is (= "2026-11-18" (:block/raw-title journal)))
        (is (= "2026-11-18" (block-handler/renderer-display-title @conn journal-id)))
        (is (= (default-journal-name 20261118) (:block/name journal)))))))

(deftest get-page-resolves-current-journal-format-test
  (let [conn (db-test/create-conn-with-blocks [{:page {:build/journal 20241216}}])
        journal (ldb/get-journal-page-by-day @conn 20241216)]
    (d/transact! conn [[:db/add :logseq.class/Journal :logseq.property.journal/title-format "yyyy-MM-dd EEEE"]])
    (is (= (:db/id journal) (:db/id (ldb/get-page @conn "2024-12-16 Monday"))))
    (is (= (:db/id journal) (:db/id (ldb/get-page @conn "Dec 16th, 2024"))))
    (is (nil? (ldb/get-page @conn "2024-12-18 Wednesday")))
    (is (nil? (ldb/get-page @conn "not a page")))
    (is (nil? (ldb/get-page @conn ""))))
  (let [conn (db-test/create-conn-with-blocks [{:page {:block/title "2021Q4"}}
                                              {:page {:build/journal 20040120}}])
        page (ldb/get-page @conn "2021Q4")
        journal (ldb/get-journal-page-by-day @conn 20040120)]
    (d/transact! conn [[:db/add :logseq.class/Journal :logseq.property.journal/title-format "dd.MM.yyyy"]])
    (is (= (:db/id page) (:db/id (ldb/get-page @conn "2021Q4"))))
    (is (= (:db/id journal) (:db/id (ldb/get-page @conn "20.01.2004"))))))

(deftest create-journal-page-name-uses-current-formatter-test
  (let [conn (db-test/create-conn)]
    (d/transact! conn [[:db/add :logseq.class/Journal :logseq.property.journal/title-format "yyyy-MM-dd EEEE"]])
    (let [[_ page-uuid] (outliner-page/create! conn "Dec 16th, 2024" {:journal? true})
          page (d/entity @conn [:block/uuid page-uuid])
          journal-day (:block/journal-day page)
          expected-title (date-time-util/int->journal-title journal-day "yyyy-MM-dd EEEE")]
      (is (= expected-title (:block/title page))
          "Journal title follows configured title format")
      (is (= "2024-12-16 monday" (:block/name page))))))

(deftest configured-journal-format-create-delete-restore-test
  (testing "first create stores the configured journal title and name in every view path"
    (let [formatter "dd-MM-yyyy"
          expected-title "15-01-2026"
          default-title "Jan 15th, 2026"
          conn (db-test/create-conn)]
      (with-transact-pipeline
        (fn []
          (d/transact! conn [[:db/add :logseq.class/Journal
                              :logseq.property.journal/title-format formatter]])
          (let [[_ page-uuid] (outliner-page/create! conn default-title {:journal? true})
                page (d/entity @conn [:block/uuid page-uuid])]
            (is (= 20260115 (:block/journal-day page)))
            (is (= expected-title (:block/title page)))
            (is (= expected-title (raw-block-title @conn page)))
            (is (= expected-title (:block/name page)))
            (is (= expected-title (block-handler/renderer-display-title @conn (:db/id page))))
            (is (= (:db/id page) (:db/id (ldb/get-page @conn expected-title))))
            (is (= (:db/id page) (:db/id (ldb/get-page @conn default-title)))
                "Default-format lookup still finds the journal by :block/journal-day")
            (is (= expected-title
                   (->> (cli-db-worker/list-pages @conn {:journal-only true})
                        (some #(when (= (:db/id %) (:db/id page))
                                 (:block/title %))))))
            (outliner-page/delete! conn page-uuid)
            (is (true? (ldb/recycled? (d/entity @conn (:db/id page)))))
            (let [[_ restored-uuid] (outliner-page/create! conn expected-title {:journal? true})
                  restored (d/entity @conn [:block/uuid restored-uuid])]
              (is (= page-uuid restored-uuid)
                  "Recycle restore reuses the deterministic journal uuid")
              (is (not (ldb/recycled? restored)))
              (is (= expected-title (:block/title restored)))
              (is (= expected-title (raw-block-title @conn restored)))
              (is (= expected-title (:block/name restored)))
              (is (= expected-title (block-handler/renderer-display-title @conn (:db/id restored))))))))))
  (testing "restore retitles a recycled journal whose stored name is still the default formatter"
    (let [conn (db-test/create-conn)
          [_ page-uuid] (outliner-page/create! conn "Jan 15th, 2026" {:journal? true})]
      (d/transact! conn [[:db/add :logseq.class/Journal
                          :logseq.property.journal/title-format "dd-MM-yyyy"]])
      (let [page (d/entity @conn [:block/uuid page-uuid])]
        (is (= "Jan 15th, 2026" (raw-block-title @conn page)))
        (is (= "jan 15th, 2026" (:block/name page)))
        (is (= "15-01-2026" (:block/title page))
            "Entity heading follows the new format even when stored title/name do not"))
      (with-transact-pipeline
        (fn []
          (outliner-page/delete! conn page-uuid)
          (outliner-page/create! conn "15-01-2026" {:journal? true})
          (let [restored (d/entity @conn [:block/uuid page-uuid])]
            (is (not (ldb/recycled? restored)))
            (is (= "15-01-2026" (:block/title restored)))
            (is (= "15-01-2026" (raw-block-title @conn restored)))
            (is (= "15-01-2026" (:block/name restored)))
            (is (= "15-01-2026" (block-handler/renderer-display-title @conn (:db/id restored))))
            (is (= (:db/id restored) (:db/id (ldb/get-page @conn "15-01-2026"))))
            (is (= (:db/id restored) (:db/id (ldb/get-page @conn "Jan 15th, 2026"))))))))))

(deftest get-case-page-prefers-ordinary-page-over-journal-title-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:build/journal 20241218}}
               {:page {:block/title "Dec 18th, 2024"}}])
        journal (ldb/get-journal-page-by-day @conn 20241218)
        page (ldb/get-case-page @conn "Dec 18th, 2024")]
    (is (ldb/journal? journal))
    (is (some? page))
    (is (not (ldb/journal? page)))
    (is (= (:db/id page) (:db/id (ldb/get-case-page @conn "Dec 18th, 2024")))
        "exact-title lookup skips journals so import cannot merge into them")
    (is (= (:db/id journal) (:db/id (ldb/get-page @conn "Dec 18th, 2024")))
        "get-page still resolves the journal by default name")))

(deftest import-ordinary-page-does-not-merge-into-older-journal-with-same-title-test
  (let [page-uuid (random-uuid)
        conn (db-test/create-conn-with-blocks
              [{:page {:build/journal 20241218}}
               {:page {:block/title "Dec 18th, 2024"
                       :block/uuid page-uuid}}])
        journal (ldb/get-journal-page-by-day @conn 20241218)
        txs (sqlite-export/build-import
             {:pages-and-blocks
              [{:page {:block/title "Dec 18th, 2024"}
                :blocks [{:block/title "imported ordinary page block"}]}]}
             @conn {})]
    (ldb/transact! conn (sqlite-export/import-tx-data txs) {::sqlite-export/imported-data? true})
    (let [imported (db-test/find-block-by-content @conn "imported ordinary page block")]
      (is (some? imported))
      (is (= page-uuid (:block/uuid (:block/page imported)))
          "ordinary-page import matches the non-journal page, not the older journal")
      (is (not= (:block/uuid journal) (:block/uuid (:block/page imported)))))))

(deftest apply-template-today-dynamic-variable-persists-journal-ref-test
  (testing "apply-template stores <% today %> as a DB graph id ref to the journal page"
    (let [today (date-time-util/ms->journal-day (js/Date.))
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:build/journal today}
                   :blocks [{:block/title "target block"}]}
                  {:page {:block/title "Templates"}
                   :blocks [{:block/title "template root"
                             :build/children [{:block/title "date <% today %>"}]}]}]})
          today-page (db-test/find-journal-by-journal-day @conn today)
          template-root (db-test/find-block-by-content @conn "template root")
          target-block (db-test/find-block-by-content @conn "target block")
          template-blocks (->> (ldb/get-block-and-children @conn (:block/uuid template-root)
                                                           {:include-property-block? true})
                               rest)
          blocks-to-insert (cons (assoc (into {} (first template-blocks))
                                        :db/id (:db/id (first template-blocks))
                                        :logseq.property/used-template (:db/id template-root))
                                 (map (fn [block]
                                        (assoc (into {} block) :db/id (:db/id block)))
                                      (rest template-blocks)))]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (outliner-op/apply-ops! conn
                                [[:apply-template [(:block/uuid template-root)
                                                   (:block/uuid target-block)
                                                   {:template-blocks blocks-to-insert}]]]
                                {})
        (let [inserted-block (db-test/find-block-by-content
                              @conn
                              (str "date " (page-ref/->page-ref (:block/uuid today-page))))
              raw-title (raw-block-title @conn inserted-block)]
          (is (some? inserted-block))
          (is (= (str "date " (page-ref/->page-ref (:block/uuid today-page)))
                 raw-title))
          (is (= (str "date " (page-ref/->page-ref (:block/title today-page)))
                 (:block/title inserted-block)))
          (is (= [(:block/uuid today-page)]
                 (mapv :block/uuid (:block/refs inserted-block)))))
        (finally
          (ldb/register-transact-pipeline-fn! identity))))))

(deftest apply-template-tomorrow-dynamic-variable-creates-missing-journal-ref-test
  (testing "apply-template creates a missing journal page before storing <% tomorrow %> as an id ref"
    (let [today (date-time-util/ms->journal-day (js/Date.))
          tomorrow (date-time-util/ms->journal-day (+ (js/Date.now) (* 24 60 60 1000)))
          journal-title-format "yyyy-MM-dd"
          expected-tomorrow-title (date-time-util/int->journal-title tomorrow journal-title-format)
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:build/journal today}
                   :blocks [{:block/title "target block"}]}
                  {:page {:block/title "Templates"}
                   :blocks [{:block/title "template root"
                             :build/children [{:block/title "date <% tomorrow %>"}]}]}]})
          template-root (db-test/find-block-by-content @conn "template root")
          target-block (db-test/find-block-by-content @conn "target block")
          template-blocks (->> (ldb/get-block-and-children @conn (:block/uuid template-root)
                                                           {:include-property-block? true})
                               rest)
          blocks-to-insert (cons (assoc (into {} (first template-blocks))
                                        :db/id (:db/id (first template-blocks))
                                        :logseq.property/used-template (:db/id template-root))
                                 (map (fn [block]
                                        (assoc (into {} block) :db/id (:db/id block)))
                                      (rest template-blocks)))]
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (ldb/transact! conn [[:db/add :logseq.class/Journal :logseq.property.journal/title-format journal-title-format]])
        (is (nil? (db-test/find-journal-by-journal-day @conn tomorrow)))
        (outliner-op/apply-ops! conn
                                [[:apply-template [(:block/uuid template-root)
                                                   (:block/uuid target-block)
                                                   {:template-blocks blocks-to-insert}]]]
                                {})
        (let [tomorrow-page (db-test/find-journal-by-journal-day @conn tomorrow)
              expected-raw-title (when tomorrow-page
                                   (str "date " (page-ref/->page-ref (:block/uuid tomorrow-page))))
              inserted-block (when expected-raw-title
                               (db-test/find-block-by-content @conn expected-raw-title))
              raw-title (raw-block-title @conn inserted-block)]
          (is (some? tomorrow-page))
          (is (= expected-tomorrow-title (:block/title tomorrow-page)))
          (is (= expected-tomorrow-title (:block/name tomorrow-page)))
          (is (some? inserted-block))
          (is (= expected-raw-title raw-title))
          (is (= (str "date " (page-ref/->page-ref (:block/title tomorrow-page)))
                 (:block/title inserted-block)))
          (is (= [(:block/uuid tomorrow-page)]
                 (mapv :block/uuid (:block/refs inserted-block)))))
        (finally
          (ldb/register-transact-pipeline-fn! identity))))))

(deftest built-in-tag-must-not-convert-page-child-block-to-class-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "page1"}}]})
        page1 (ldb/get-page @conn "page1")
        now (js/Date.now)
        bad-block-uuid (random-uuid)
        new-tag-uuid (random-uuid)]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)

    (testing "page-child block with built-in #Tag stays a block"
      (ldb/transact! conn [{:block/uuid bad-block-uuid
                            :block/title "charlie"
                            :block/created-at now
                            :block/updated-at now
                            :block/page (:db/id page1)
                            :block/parent (:db/id page1)
                            :block/order (db-order/gen-key)
                            :block/tags [:logseq.class/Tag]}])
      (let [block (d/entity @conn [:block/uuid bad-block-uuid])]
        (is (some? block))
        (is (nil? (:db/ident block)))
        (is (nil? (:logseq.property.class/extends block)))
        (is (not (ldb/class? block)))
        (is (= (:db/id page1) (:db/id (:block/parent block))))
        (is (empty? (:block/tags block)))))

    (testing "standalone candidate is still converted to a class page"
      (ldb/transact! conn [{:block/uuid new-tag-uuid
                            :block/name "standalone-tag"
                            :block/title "standalone-tag"
                            :block/created-at now
                            :block/updated-at now
                            :block/tags [:logseq.class/Tag]}])
      (let [tag-page (d/entity @conn [:block/uuid new-tag-uuid])]
        (is (ldb/class? tag-page))
        (is (keyword? (:db/ident tag-page)))
        (is (= "user.class" (namespace (:db/ident tag-page))))
        (is (= [:logseq.class/Root]
               (map :db/ident (:logseq.property.class/extends tag-page))))))

    ;; return global fn back to previous behavior
    (ldb/register-transact-pipeline-fn! identity)))

(deftest tag-template-insertion-resolves-dynamic-variable-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Target Page"}
                 :blocks [{:block/title "target block"}]}
                {:page {:block/title "Templates"}
                 :blocks [{:block/title "tag template root"
                           :build/children [{:block/title "auto <% current page %>"}]}]}]
               :classes {:DiaryEntry {}}})
        target-block (db-test/find-block-by-content @conn "target block")
        target-page (ldb/get-page @conn "Target Page")
        template-root (db-test/find-block-by-content @conn "tag template root")
        diary-entry (ldb/get-page @conn "DiaryEntry")]
    (ldb/transact! conn [[:db/add (:db/id template-root)
                          :logseq.property/template-applied-to
                          (:db/id diary-entry)]])
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (ldb/transact! conn [[:db/add (:db/id target-block) :block/tags (:db/id diary-entry)]])
      (let [inserted-block (db-test/find-block-by-content
                            @conn
                            (str "auto " (page-ref/->page-ref (:block/uuid target-page))))
            raw-title (raw-block-title @conn inserted-block)]
        (is (some? inserted-block))
        (is (= (str "auto " (page-ref/->page-ref (:block/uuid target-page)))
               raw-title))
        (is (= "auto [[Target Page]]" (:block/title inserted-block)))
        (is (= [(:block/uuid target-page)]
               (mapv :block/uuid (:block/refs inserted-block)))))
      (finally
        ;; return global fn back to previous behavior
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest tag-template-insertion-creates-missing-journal-ref-test
  (let [today (date-time-util/ms->journal-day (js/Date.))
        tomorrow (date-time-util/ms->journal-day (+ (js/Date.now) (* 24 60 60 1000)))
        journal-title-format "yyyy-MM-dd"
        expected-tomorrow-title (date-time-util/int->journal-title tomorrow journal-title-format)
        conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:build/journal today}
                 :blocks [{:block/title "target block"}]}
                {:page {:block/title "Templates"}
                 :blocks [{:block/title "tag template root"
                           :build/children [{:block/title "auto <% tomorrow %>"}]}]}]
               :classes {:DiaryEntry {}}})
        target-block (db-test/find-block-by-content @conn "target block")
        template-root (db-test/find-block-by-content @conn "tag template root")
        diary-entry (ldb/get-page @conn "DiaryEntry")]
    (ldb/transact! conn [[:db/add :logseq.class/Journal :logseq.property.journal/title-format journal-title-format]
                         [:db/add (:db/id template-root)
                          :logseq.property/template-applied-to
                          (:db/id diary-entry)]])
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (is (nil? (db-test/find-journal-by-journal-day @conn tomorrow)))
      (ldb/transact! conn [[:db/add (:db/id target-block) :block/tags (:db/id diary-entry)]])
      (let [tomorrow-page (db-test/find-journal-by-journal-day @conn tomorrow)
            expected-raw-title (when tomorrow-page
                                 (str "auto " (page-ref/->page-ref (:block/uuid tomorrow-page))))
            inserted-block (when expected-raw-title
                             (db-test/find-block-by-content @conn expected-raw-title))
            raw-title (raw-block-title @conn inserted-block)]
        (is (some? tomorrow-page))
        (is (= expected-tomorrow-title (:block/title tomorrow-page)))
        (is (= expected-tomorrow-title (:block/name tomorrow-page)))
        (is (some? inserted-block))
        (is (= expected-raw-title raw-title))
        (is (= (str "auto " (page-ref/->page-ref (:block/title tomorrow-page)))
               (:block/title inserted-block)))
        (is (= [(:block/uuid tomorrow-page)]
               (mapv :block/uuid (:block/refs inserted-block)))))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest tag-template-journal-ref-survives-cli-upsert-property-history-tx-test
  (let [today (date-time-util/ms->journal-day (js/Date.))
        tomorrow (date-time-util/ms->journal-day (+ (js/Date.now) (* 24 60 60 1000)))
        conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:build/journal today}}
                {:page {:block/title "Templates"}
                 :blocks [{:block/title "tag template root"
                           :build/children [{:block/title "auto <% tomorrow %>"}]}]}]
               :classes {:DiaryEntry {}}})
        today-page (db-test/find-journal-by-journal-day @conn today)
        target-block-uuid (random-uuid)
        template-root (db-test/find-block-by-content @conn "tag template root")
        diary-entry (ldb/get-page @conn "DiaryEntry")]
    (ldb/transact! conn [[:db/add (:db/id template-root)
                          :logseq.property/template-applied-to
                          (:db/id diary-entry)]])
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (outliner-op/apply-ops! conn [[:insert-blocks [[{:block/uuid target-block-uuid
                                                        :block/title "target block"}]
                                                      (:block/uuid today-page)
                                                      {:outliner-op :insert-blocks
                                                       :keep-uuid? true
                                                       :bottom? true}]]
                                    [:batch-set-property [[target-block-uuid]
                                                          :logseq.property/status
                                                          :logseq.property/status.done
                                                          {}]]
                                    [:batch-set-property [[target-block-uuid]
                                                          :block/tags
                                                          (:db/id diary-entry)
                                                          {}]]]
                               {})
      (let [target-block (db-test/find-block-by-content @conn "target block")
            tomorrow-page (db-test/find-journal-by-journal-day @conn tomorrow)
            expected-raw-title (str "auto " (page-ref/->page-ref (:block/uuid tomorrow-page)))
            inserted-block (db-test/find-block-by-content @conn expected-raw-title)]
        (is (= 1 (count (:logseq.property.history/_block target-block)))
            "The CLI-style batched outliner ops create property history before tag template tx-data")
        (is (some? inserted-block))
        (is (= [(:block/uuid tomorrow-page)]
               (mapv :block/uuid (:block/refs inserted-block)))))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest import-tx-skips-property-history-recording-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks [{:page {:block/title "page1"}
                                   :blocks [{:block/title "task block"}]}]})
        block (db-test/find-block-by-content @conn "task block")
        history-count #(count (d/q '[:find ?e :where [?e :logseq.property.history/property]] @conn))]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (testing "Baseline: a normal status change records property history"
        (let [before (history-count)]
          (ldb/transact! conn [[:db/add (:db/id block)
                                :logseq.property/status :logseq.property/status.todo]])
          (is (= (inc before) (history-count))
              "One :logseq.property.history entry is recorded for a user-driven status change")))

      (testing "Import: setting a history-enabled property with ::sqlite-export/imported-data? does not record history"
        (let [before (history-count)]
          (ldb/transact! conn
                         [[:db/add (:db/id block)
                           :logseq.property/status :logseq.property/status.doing]]
                         {::sqlite-export/imported-data? true})
          (is (= before (history-count))
              "No :logseq.property.history entries are added for an imported transaction")))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest empty-tag-template-on-asset-allows-asset-create-test
  (testing "inserting an asset succeeds when a childless Template is applied to Asset"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Home"}}
                  {:page {:block/title "Templates"}
                   :blocks [{:block/title "empty asset template"
                             :build/tags [:logseq.class/Template]}]}]})
          home (ldb/get-page @conn "Home")
          template-root (db-test/find-block-by-content @conn "empty asset template")
          asset-class (d/entity @conn :logseq.class/Asset)
          asset-uuid (random-uuid)]
      (ldb/transact! conn [[:db/add (:db/id template-root)
                            :logseq.property/template-applied-to
                            (:db/id asset-class)]])
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (outliner-op/apply-ops! conn
                                [[:insert-blocks [[{:block/uuid asset-uuid
                                                    :block/title "ableton"
                                                    :block/tags #{:logseq.class/Asset}
                                                    :logseq.property.asset/type "png"
                                                    :logseq.property.asset/size 10
                                                    :logseq.property.asset/checksum "abc123"}]
                                                  (:block/uuid home)
                                                  {:outliner-op :insert-blocks
                                                   :keep-uuid? true
                                                   :bottom? true}]]]
                                {})
        (let [asset (d/entity @conn [:block/uuid asset-uuid])]
          (is (some? asset)
              "The asset block is stored")
          (is (= "ableton" (:block/title asset)))
          (is (= "png" (:logseq.property.asset/type asset)))
          (is (contains? (set (map :db/ident (:block/tags asset))) :logseq.class/Asset))
          (is (empty? (filter :logseq.property/used-template (:block/_parent asset)))
              "A childless template does not invent a used-template child")
          (is (not-any? #(nil? (:block/title %)) (:block/_parent asset))
              "No nil-title child is created under the asset"))
        (finally
          (ldb/register-transact-pipeline-fn! identity)))))

  (testing "a template with children still inserts them under the new asset"
    (let [conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Home"}}
                  {:page {:block/title "Templates"}
                   :blocks [{:block/title "asset caption template"
                             :build/tags [:logseq.class/Template]
                             :build/children [{:block/title "caption"}]}]}]})
          home (ldb/get-page @conn "Home")
          template-root (db-test/find-block-by-content @conn "asset caption template")
          asset-class (d/entity @conn :logseq.class/Asset)
          asset-uuid (random-uuid)]
      (ldb/transact! conn [[:db/add (:db/id template-root)
                            :logseq.property/template-applied-to
                            (:db/id asset-class)]])
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (outliner-op/apply-ops! conn
                                [[:insert-blocks [[{:block/uuid asset-uuid
                                                    :block/title "ableton"
                                                    :block/tags #{:logseq.class/Asset}
                                                    :logseq.property.asset/type "png"
                                                    :logseq.property.asset/size 10
                                                    :logseq.property.asset/checksum "abc123"}]
                                                  (:block/uuid home)
                                                  {:outliner-op :insert-blocks
                                                   :keep-uuid? true
                                                   :bottom? true}]]]
                                {})
        (let [asset (d/entity @conn [:block/uuid asset-uuid])
              inserted (->> (:block/_parent asset)
                            (filter #(= "caption" (:block/title %)))
                            first)]
          (is (some? asset))
          (is (some? inserted)
              "Template children are copied under the new asset")
          (is (= (:db/id template-root)
                 (:db/id (:logseq.property/used-template inserted)))))
        (finally
          (ldb/register-transact-pipeline-fn! identity))))))

(deftest journal-tag-template-applied-on-repeating-task-reschedule-test
  (testing "Journal pages created by repeating-task reschedule receive the Journal tag template"
    (let [now (t/local-date-time 2026 9 20 12 0 0)
          scheduled-ms (tc/to-long now)
          expected-next-day 20260926
          conn (db-test/create-conn-with-blocks
                {:pages-and-blocks
                 [{:page {:block/title "Inbox"}
                   :blocks [{:block/title "repeating task"
                             :build/tags [:logseq.class/Task]
                             :build/properties
                             {:logseq.property/status :logseq.property/status.todo
                              :logseq.property/scheduled scheduled-ms
                              :logseq.property.repeat/repeated? true
                              :logseq.property.repeat/recur-frequency 6
                              :logseq.property.repeat/recur-unit :logseq.property.repeat/recur-unit.day}}]}
                  {:page {:block/title "Templates"}
                   :blocks [{:block/title "journal template"
                             :build/tags [:logseq.class/Template]
                             :build/children [{:block/title "journal template body"}]}]}]})
          task (db-test/find-block-by-content @conn "repeating task")
          template-root (db-test/find-block-by-content @conn "journal template")
          journal-class (d/entity @conn :logseq.class/Journal)]
      (d/transact! conn [[:db/add (:db/id task)
                          :logseq.property.repeat/repeat-type
                          :logseq.property.repeat/repeat-type.double-plus]
                         [:db/add (:db/id template-root)
                          :logseq.property/template-applied-to
                          (:db/id journal-class)]])
      (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
      (try
        (is (nil? (db-test/find-journal-by-journal-day @conn expected-next-day))
            "The next occurrence has no journal page yet")
        (with-redefs [t/now (fn [] now)]
          (ldb/transact! conn [[:db/add (:db/id task)
                                :logseq.property/status
                                :logseq.property/status.done]]))
        (let [next-journal (db-test/find-journal-by-journal-day @conn expected-next-day)
              inserted (->> (:block/_parent next-journal)
                            (filter #(= "journal template body" (:block/title %)))
                            first)]
          (is (some? next-journal)
              "Reschedule creates the next journal page")
          (is (contains? (set (map :db/ident (:block/tags next-journal))) :logseq.class/Journal))
          (is (some? inserted)
              "Journal tag template children are inserted on the reschedule-created page")
          (is (= (:db/id template-root)
                 (:db/id (:logseq.property/used-template inserted)))))
        (finally
          (ldb/register-transact-pipeline-fn! identity))))))

(deftest interleaved-graphs-reuse-their-own-reference-attrs-test
  (let [conns (mapv (fn [title]
                      (db-test/create-conn-with-blocks
                       [{:page {:block/title title}
                         :blocks [{:block/title "block"}]}]))
                    ["first graph" "second graph"])
        ids (mapv #(:db/id (db-test/find-block-by-content @% "block")) conns)
        original-datoms d/datoms
        scans (atom 0)]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (doseq [[conn id] (map vector conns ids)]
        (ldb/transact! conn [[:db/add id :block/title "warm cache"]]))
      (with-redefs [d/datoms (fn [db index & components]
                              (when (and (= :avet index)
                                         (= :logseq.property/public? (first components)))
                                (swap! scans inc))
                              (apply original-datoms db index components))]
        (doseq [[conn id] (map vector conns ids)]
          (ldb/transact! conn [[:db/add id :block/title "after interleaving"]])
          (is (= "after interleaving" (:block/title (d/entity @conn id))))))
      (is (zero? @scans) "Switching connections must preserve each snapshot's cached attributes.")
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest ordinary-transactions-reuse-cached-reference-attrs-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "block"}]}])
        block-id (:db/id (db-test/find-block-by-content @conn "block"))
        property-class-id (d/entid @conn :logseq.class/Property)
        orig-datoms d/datoms
        scans (atom 0)
        count-scans (fn [f]
                      (reset! scans 0)
                      (with-redefs [d/datoms
                                    (fn [db index & components]
                                      (when (and (= :avet index)
                                                 (or (and (= :block/tags (first components))
                                                          (= property-class-id (second components)))
                                                     (= :logseq.property/public? (first components))))
                                        (swap! scans inc))
                                      (apply orig-datoms db index components))]
                        (f))
                      @scans)]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (is (pos? (count-scans #(ldb/transact! conn [[:db/add block-id :block/title "one"]])))
          "The first transaction discovers the reference attributes")
      (is (zero? (count-scans #(ldb/transact! conn [[:db/add block-id :block/title "two"]])))
          "An ordinary transaction reuses the cached reference attributes")
      (let [property-id (d/entid @conn :logseq.property/publishing-public?)]
        (is (pos? (count-scans
                   #(ldb/transact! conn [[:db/add property-id
                                          :logseq.property/public? false]])))
            "A property-definition change recomputes the reference attributes"))
      (is (zero? (count-scans #(ldb/transact! conn [[:db/add block-id :block/title "three"]])))
          "The recomputed attributes are cached again")
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest move-page-to-library-then-delete-clears-stale-namespace-test
  ;; Reproduces https://github.com/logseq/db-test/issues/1244
  ;; The Library page only holds normal pages, so a page is moved here.
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "Block 2"}]}])
        library (ldb/get-library-page @conn)
        _ (assert library "Library page exists")]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (let [page1 (db-test/find-page-by-title @conn "page1")]
        ;; Move page1 to the Library page (mod+shift+m "Move to")
        (outliner-core/move-blocks! conn [page1] library {:sibling? false})
        (let [page1' (d/entity @conn (:db/id page1))
              block2 (db-test/find-block-by-content @conn "Block 2")]
          (is (= (:db/id library) (:db/id (:block/parent page1')))
              "Page is a namespace child of Library")
          (is (= (:db/id page1') (:db/id (:block/page block2)))
              "Child block's :block/page still points to the page")

          ;; Delete page1 from the Library page: un-parents the page
          (outliner-core/delete-blocks! conn [page1'] {})
          (let [page1'' (d/entity @conn (:db/id page1'))
                block2' (d/entity @conn (:db/id block2))]
            (is (nil? (:block/parent page1''))
                "Library/page1 namespace is removed")
            (is (= (:db/id page1'') (:db/id (:block/page block2')))
                "Child block's :block/page still points to its own page, not Library")
            (is (not= (:db/id library) (:db/id (:block/page block2')))
                "Stale Library :block/page is cleared"))))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest move-page-under-page-registers-namespace-in-library-test
  ;; Reproduces https://github.com/logseq/db-test/issues/1274
  ;; Moving a page under another page creates a namespace; its root page
  ;; should be registered in Library like when the `#Page` tag is used.
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Parent"}}
               {:page {:block/title "Child"}}
               {:page {:block/title "Grandparent"}}
               {:page {:block/title "Nested"}}
               {:page {:block/title "Leaf"}}])
        library (ldb/get-library-page @conn)
        _ (assert library "Library page exists")]
    (ldb/register-transact-pipeline-fn! worker-pipeline/transact-pipeline)
    (try
      (let [parent (db-test/find-page-by-title @conn "Parent")
            child (db-test/find-page-by-title @conn "Child")]
        (is (nil? (:block/parent parent)) "Precondition: Parent has no parent")
        ;; Move Child under Parent (mod+shift+m "Move to")
        (outliner-core/move-blocks! conn [child] parent {:sibling? false})
        (let [parent' (d/entity @conn (:db/id parent))
              child' (d/entity @conn (:db/id child))]
          (is (= (:db/id parent') (:db/id (:block/parent child')))
              "Child is a namespace child of Parent")
          (is (= (:db/id library) (:db/id (:block/parent parent')))
              "Parent is registered in Library")
          (is (ldb/page-in-library? @conn child')
              "Parent/Child namespace shows up in Library")))
      (testing "nested move registers the topmost parentless root"
        (let [grandparent (db-test/find-page-by-title @conn "Grandparent")
              nested (db-test/find-page-by-title @conn "Nested")
              leaf (db-test/find-page-by-title @conn "Leaf")]
          ;; Simulate a namespace created before this fix: Nested is under
          ;; Grandparent, but Grandparent was never registered in Library.
          ;; Raw d/transact! bypasses the pipeline like legacy data did.
          (d/transact! conn [{:db/id (:db/id nested)
                              :block/parent (:db/id grandparent)}])
          (outliner-core/move-blocks! conn [leaf] nested {:sibling? false})
          (let [grandparent' (d/entity @conn (:db/id grandparent))
                leaf' (d/entity @conn (:db/id leaf))]
            (is (= (:db/id library) (:db/id (:block/parent grandparent')))
                "Topmost parentless page ancestor is registered in Library")
            (is (ldb/page-in-library? @conn leaf')
                "Grandparent/Nested/Leaf shows up in Library"))))
      (finally
        (ldb/register-transact-pipeline-fn! identity)))))

(deftest page-to-block-repoints-descendant-block-page-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Alpha"}}
               {:page {:block/title "Beta"}
                :blocks [{:block/title "First"
                          :build/children [{:block/title "Second"}]}]}])
        parent (db-test/find-page-by-title @conn "Alpha")
        nested (db-test/find-page-by-title @conn "Beta")
        child (db-test/find-block-by-content @conn "First")
        grandchild (db-test/find-block-by-content @conn "Second")]
    (with-transact-pipeline
      (fn []
        (outliner-core/move-blocks! conn [nested] parent {:sibling? false})
        (let [nested' (d/entity @conn (:db/id nested))
              child' (d/entity @conn (:db/id child))
              grandchild' (d/entity @conn (:db/id grandchild))]
          (is (ldb/internal-page? nested'))
          (is (= [(:db/id nested') (:db/id nested')]
                 (mapv (comp :db/id :block/page) [child' grandchild'])))
          (outliner-property/delete-property-value! conn (:db/id nested') :block/tags :logseq.class/Page)
          (let [demoted (d/entity @conn (:db/id nested'))
                child-after (d/entity @conn (:db/id child'))
                grandchild-after (d/entity @conn (:db/id grandchild'))]
            (is (not (ldb/page? demoted)))
            (is (nil? (:block/name demoted)))
            (is (= [(:db/id parent) (:db/id demoted) (:db/id child-after)]
                   (mapv (comp :db/id :block/parent) [demoted child-after grandchild-after]))
                "Page conversion preserves the outline structure")
            (is (= [(:db/id parent) (:db/id parent) (:db/id parent)]
                   (mapv (comp :db/id :block/page) [demoted child-after grandchild-after]))
                "The demoted block and its descendants belong to the parent page")))))))

(defn- block-ref-ids
  [block]
  (set (map :db/id (:block/refs block))))

(defn- linked-ref-ids
  [db page]
  (set (map :db/id (:ref-blocks (db-reference/get-linked-references db (:db/id page))))))

(defn- complete-task-with-cli-ops!
  [conn task]
  ;; upsert task ensures the Task tag even when it is already present.
  (input-helper/apply-ops!
   conn
   [[:batch-set-property [[(:block/uuid task)] :block/tags :logseq.class/Task {}]]
    [:batch-set-property [[(:block/uuid task)] :logseq.property/status :logseq.property/status.done {}]]]
   nil))

(deftest repeating-task-completion-rebuilds-journal-refs-test
  (doseq [property [:logseq.property/scheduled :logseq.property/deadline]
          existing-journals? [false true]]
    (testing (str property ", existing journals: " existing-journals?)
      (let [now (t/local-date-time 2026 11 8 12)
            conn (db-test/create-conn-with-blocks
                  {:pages-and-blocks
                   (into [{:page {:block/title "Inbox"}
                           :blocks [{:block/title "weekly chore"
                                     :build/tags [:logseq.class/Task]
                                     :build/properties
                                     {:logseq.property/status :logseq.property/status.todo
                                      property (tc/to-long now)
                                      :logseq.property.repeat/repeated? true
                                      :logseq.property.repeat/recur-frequency 1
                                      :logseq.property.repeat/recur-unit :logseq.property.repeat/recur-unit.week}}]}]
                         (when existing-journals?
                           [{:page {:build/journal 20261108}}
                            {:page {:build/journal 20261115}}]))})
            task (db-test/find-block-by-content @conn "weekly chore")
            task-id (:db/id task)
            journal-days #(set (keep :block/journal-day (:block/refs (d/entity @conn task-id))))]
        (d/transact! conn [[:db/add task-id :logseq.property.repeat/repeat-type
                            :logseq.property.repeat/repeat-type.plus]
                           [:db/add task-id :logseq.property.repeat/temporal-property property]])
        (with-transact-pipeline
          (fn []
            ;; Saving once establishes the starting refs when the old journal exists.
            (outliner-core/save-block! conn {:db/id task-id :block/title "weekly chore"})
            (is (= (if existing-journals? #{20261108} #{}) (journal-days)))
            (with-redefs [t/now (constantly now)]
              (doseq [[previous-day next-day] [[20261108 20261115] [20261115 20261122]]]
                (complete-task-with-cli-ops! conn task)
                (let [updated-task (d/entity @conn task-id)
                      next-journal (db-test/find-journal-by-journal-day @conn next-day)
                      previous-journal (db-test/find-journal-by-journal-day @conn previous-day)]
                  (is (= next-day (date-time-util/ms->journal-day (get updated-task property))))
                  (is (= :logseq.property/status.todo (:db/ident (:logseq.property/status updated-task))))
                  (is (= #{next-day} (journal-days)) "Refs follow the rescheduled date immediately")
                  (is (contains? (linked-ref-ids @conn next-journal) task-id))
                  (when previous-journal
                    (is (not (contains? (linked-ref-ids @conn previous-journal) task-id)))))))))))))

(deftest repeating-task-keeps-content-journal-refs-test
  (let [now (t/local-date-time 2026 11 8 12)
        conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Inbox"}
                :blocks [{:block/title "weekly chore"
                          :build/tags [:logseq.class/Task]
                          :build/properties
                          {:logseq.property/status :logseq.property/status.todo
                           :logseq.property/scheduled (tc/to-long now)
                           :logseq.property.repeat/repeated? true
                           :logseq.property.repeat/recur-frequency 1
                           :logseq.property.repeat/recur-unit :logseq.property.repeat/recur-unit.week}}]}
               {:page {:build/journal 20261108}}])
        task (db-test/find-block-by-content @conn "weekly chore")
        old-journal (db-test/find-journal-by-journal-day @conn 20261108)]
    (d/transact! conn [[:db/add (:db/id task) :logseq.property.repeat/repeat-type
                        :logseq.property.repeat/repeat-type.plus]])
    (with-transact-pipeline
      (fn []
        (outliner-core/save-block! conn {:db/id (:db/id task)
                                         :block/title (str "weekly chore [[" (:block/uuid old-journal) "]]")})
        (with-redefs [t/now (constantly now)]
          (complete-task-with-cli-ops! conn task))
        (let [next-journal (db-test/find-journal-by-journal-day @conn 20261115)
              journal-days (set (keep :block/journal-day (:block/refs (d/entity @conn (:db/id task)))))]
          (is (= #{20261108 20261115} journal-days))
          (is (contains? (linked-ref-ids @conn old-journal) (:db/id task))
              "The title still references the old journal")
          (is (contains? (linked-ref-ids @conn next-journal) (:db/id task))))))))

(deftest clearing-past-deadline-removes-journal-linked-ref-test
  (let [past-day 20260923
        today-day 20260924
        past-ms (.getTime (date-time-util/int->local-date past-day))
        today-ms (.getTime (date-time-util/int->local-date today-day))
        conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:build/journal past-day}}
                {:page {:build/journal today-day}
                 :blocks [{:block/title "task"
                           :build/tags [:logseq.class/Task]}]}]})
        task (db-test/find-block-by-content @conn "task")
        past-journal (db-test/find-journal-by-journal-day @conn past-day)
        today-journal (db-test/find-journal-by-journal-day @conn today-day)]
    (with-transact-pipeline
      (fn []
        (testing "Clearing a past Deadline to empty-placeholder drops the journal ref"
          (outliner-property/batch-set-property! conn [(:block/uuid task)]
                                                 :logseq.property/deadline past-ms)
          (let [task' (d/entity @conn (:db/id task))]
            (is (contains? (block-ref-ids task') (:db/id past-journal))
                "Setting a past Deadline adds the journal to :block/refs")
            (is (contains? (linked-ref-ids @conn past-journal) (:db/id task))
                "The past journal lists the task as a linked reference"))
          (outliner-property/batch-set-property! conn [(:block/uuid task)]
                                                 :logseq.property/deadline
                                                 :logseq.property/empty-placeholder)
          (let [task' (d/entity @conn (:db/id task))]
            (is (= :logseq.property/empty-placeholder (:logseq.property/deadline task'))
                "UI clear keeps Deadline on the node")
            (is (not (contains? (block-ref-ids task') (:db/id past-journal)))
                "Clearing a past Deadline retracts the journal from :block/refs")
            (is (not (contains? (linked-ref-ids @conn past-journal) (:db/id task)))
                "The past journal no longer lists the task as a linked reference")))

        (testing "Clearing today's Deadline also drops the journal ref"
          (outliner-property/batch-set-property! conn [(:block/uuid task)]
                                                 :logseq.property/deadline today-ms)
          (is (contains? (block-ref-ids (d/entity @conn (:db/id task))) (:db/id today-journal)))
          (outliner-property/batch-set-property! conn [(:block/uuid task)]
                                                 :logseq.property/deadline
                                                 :logseq.property/empty-placeholder)
          (is (not (contains? (block-ref-ids (d/entity @conn (:db/id task)))
                              (:db/id today-journal)))
              "Clearing today's Deadline retracts today's journal from :block/refs"))

        (testing "Removing the property still clears the journal ref"
          (outliner-property/batch-set-property! conn [(:block/uuid task)]
                                                 :logseq.property/deadline past-ms)
          (is (contains? (block-ref-ids (d/entity @conn (:db/id task))) (:db/id past-journal)))
          (outliner-property/remove-block-property! conn (:block/uuid task) :logseq.property/deadline)
          (let [task' (d/entity @conn (:db/id task))]
            (is (nil? (:logseq.property/deadline task')))
            (is (not (contains? (block-ref-ids task') (:db/id past-journal)))
                "Fully removing Deadline retracts the past journal from :block/refs")))))))

(defn- convert-page-to-property-error
  [conn page property-name]
  (try
    (outliner-property/upsert-property!
     conn nil {:logseq.property/type :default}
     {:property-name property-name
      :properties {:db/id (:db/id page)}})
    nil
    (catch :default e
      e)))

(deftest converting-namespaced-page-to-property-is-refused-before-write-test
  (let [conn (db-test/create-conn)
        [_ bar-uuid] (outliner-page/create! conn "Foo/Bar" {:split-namespace? true})
        bar (d/entity @conn [:block/uuid bar-uuid])
        foo (ldb/get-page @conn "foo")]
    (is (some? (:block/parent bar)) "Namespace child has a parent")
    (is (some? (:block/parent foo)) "Namespace root is parented under Library")
    (with-transact-pipeline
      (fn []
        (testing "Namespace child Bar"
          (let [err (silence-stderr
                     #(convert-page-to-property-error conn bar "Bar"))
                bar' (d/entity @conn (:db/id bar))]
            (is (some? err))
            (is (= :notification (:type (ex-data err)))
                "Refuse with a notification instead of invalid-data")
            (is (= :page.convert/page-to-property-namespaced
                   (get-in (ex-data err) [:payload :i18n-key])))
            (is (ldb/internal-page? bar'))
            (is (not (ldb/property? bar')))
            (is (some? (:block/name bar')))))

        (testing "Namespace root Foo"
          (let [err (silence-stderr
                     #(convert-page-to-property-error conn foo "Foo"))
                foo' (d/entity @conn (:db/id foo))]
            (is (some? err))
            (is (= :notification (:type (ex-data err))))
            (is (= :page.convert/page-to-property-namespaced
                   (get-in (ex-data err) [:payload :i18n-key])))
            (is (ldb/internal-page? foo'))
            (is (not (ldb/property? foo')))
            (is (some? (:block/name foo')))))))))

(deftest converting-plain-page-to-property-still-works-with-pipeline-test
  (let [conn (db-test/create-conn)
        [_ page-uuid] (outliner-page/create! conn "PlainPage" {})
        page (d/entity @conn [:block/uuid page-uuid])]
    (is (nil? (:block/parent page)))
    (with-transact-pipeline
      (fn []
        (let [property (outliner-property/upsert-property!
                        conn nil {:logseq.property/type :default}
                        {:property-name "PlainPage"
                         :properties {:db/id (:db/id page)}})
              converted (d/entity @conn (:db/id page))]
          (is (ldb/property? property))
          (is (ldb/property? converted))
          (is (not (ldb/internal-page? converted)))
          (is (= (:db/id page) (:db/id converted)))
          (is (some? (:block/name converted))))))))

(deftest user-page-is-created-only-by-a-tx-that-references-it-test
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "target"}]}])
        user-uuid (random-uuid)
        id-token (str "header."
                      (-> (js/JSON.stringify #js {:sub (str user-uuid)
                                                  :cognito:username "member"
                                                  :email "member@example.com"})
                          js/btoa
                          (string/replace "+" "-")
                          (string/replace "/" "_"))
                      ".signature")
        target (db-test/find-block-by-content @conn "target")
        inserted-uuid (random-uuid)
        state-prev @worker-state/*state]
    (swap! worker-state/*state assoc :auth/id-token id-token)
    (try
      (with-transact-pipeline
        #(ldb/transact! conn [(ldb/kv :logseq.kv/graph-remote? true)]
                        {:persist-op? false}))
      (is (nil? (d/entity @conn [:block/uuid user-uuid]))
          "A tx without new blocks must not create the user page.")
      (let [tx-report* (atom nil)]
        (d/listen! conn ::capture (fn [tx-report] (reset! tx-report* tx-report)))
        (with-transact-pipeline
          #(outliner-core/insert-blocks!
            conn
            [{:block/uuid inserted-uuid
              :block/title "inserted"
              :block/page (:db/id (:block/page target))}]
            target
            {:sibling? true
             :keep-uuid? true}))
        (d/unlisten! conn ::capture)
        (let [user-page (d/entity @conn [:block/uuid user-uuid])]
          (is (= (:db/id user-page)
                 (:db/id (:logseq.property/created-by-ref
                          (d/entity @conn [:block/uuid inserted-uuid])))))
          (is (some #(and (= (:db/id user-page) (:e %))
                          (= :block/uuid (:a %))
                          (:added %))
                    (:tx-data @tx-report*))
              "The user page is created in the same tx as its first reference.")))
      (finally
        (reset! worker-state/*state state-prev)))))
