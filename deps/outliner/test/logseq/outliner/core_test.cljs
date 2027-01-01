(ns logseq.outliner.core-test
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [logseq.db :as ldb]
            [logseq.db.common.normalize :as normalize]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.op :as outliner-op]
            [logseq.outliner.page :as outliner-page]
            [logseq.common.config :as common-config]
            [logseq.common.util :as common-util]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.common.uuid :as common-uuid]
            [logseq.graph-parser.block :as gp-block]
            [logseq.graph-parser.db-input :as db-input]))

(deftest insert-blocks-does-not-trust-stale-right-order
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "target"}
                         {:block/title "original right"}]}])
        target (db-test/find-block-by-content @conn "target")
        stale-right-order (:block/order (db-test/find-block-by-content @conn "original right"))]
    (outliner-core/insert-blocks!
     conn
     [{:block/uuid (random-uuid)
       :block/title "concurrent right"}]
     target
     {:sibling? true
      :keep-uuid? true})
    (let [target (db-test/find-block-by-content @conn "target")
          current-right (ldb/get-right-sibling target)
          {:keys [blocks]} (outliner-core/insert-blocks
                            @conn
                            [{:block/uuid (random-uuid)
                              :block/title "inserted"}]
                            target
                            {:sibling? true
                             :keep-uuid? true
                             :end-order-state [:known stale-right-order]})
          inserted (first blocks)]
      (is (= "concurrent right" (:block/title current-right)))
      (is (neg? (compare (:block/order inserted) (:block/order current-right)))
          "A stale renderer boundary must not place the new block after the current right sibling."))))

(deftest insert-blocks-finds-right-order-on-1k-sibling-page
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks (mapv (fn [idx]
                                {:block/title (str "block " idx)})
                              (range 1000))}])
        target (db-test/find-block-by-content @conn "block 0")
        insert! #(outliner-core/insert-blocks
                  @conn
                  [{:block/uuid (random-uuid)
                    :block/title "inserted"}]
                  target
                  {:sibling? true
                   :keep-uuid? true})
        _ (insert!)
        started-at (.now js/performance)
        {:keys [blocks]} (insert!)
        elapsed-ms (- (.now js/performance) started-at)
        right (ldb/get-right-sibling target)]
    (is (neg? (compare (:block/order (first blocks)) (:block/order right))))
    (is (< elapsed-ms 100)
        (str "1k sibling insertion order lookup took " elapsed-ms "ms"))))

(deftest blocks-with-level-handles-10k-deep-tree
  (let [blocks (mapv (fn [id]
                       {:db/id id
                        :block/uuid (str id)
                        :block/parent {:db/id (dec id)}})
                     (range 1 10001))
        started-at (.now js/performance)
        result (outliner-core/blocks-with-level blocks)
        elapsed-ms (- (.now js/performance) started-at)]
    (is (= 1 (:block/level (first result))))
    (is (= 10000 (:block/level (last result))))
    (is (< elapsed-ms 250) (str "10k level calculation took " elapsed-ms "ms"))))

(deftest existing-inline-class-uses-its-canonical-uuid
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"} :blocks []}])
        class-uuid (random-uuid)
        parsed-uuid (random-uuid)
        ref {:block/type "page"
             :block/name "existing"
             :block/title "Existing"
             :block/uuid parsed-uuid}
        _ (d/transact! conn [{:db/ident :user.class/existing
                              :block/name "existing"
                              :block/title "Existing"
                              :block/uuid class-uuid
                              :block/tags :logseq.class/Tag}])
        {:keys [block page-txs]}
        (#'outliner-core/resolve-page-refs
         @conn
         {:block/title (str "#[[" parsed-uuid "]]")
          :block/refs [ref]
          :block/tags [ref]})]
    (is (empty? page-txs))
    (is (= (str "#[[" class-uuid "]]") (:block/title block)))
    (is (= class-uuid (-> block :block/refs first :block/uuid)))
    (is (= class-uuid (-> block :block/tags first :block/uuid)))))

(defn- page-uuids-named
  [db title]
  (d/q '[:find [?uuid ...]
         :in $ ?name
         :where
         [?e :block/name ?name]
         [?e :block/uuid ?uuid]
         [?e :block/tags :logseq.class/Page]]
       db
       (common-util/page-name-sanity-lc title)))

(defn- check-pasted-ref
  [db text expected]
  (let [host (db-test/find-block-by-content db "host")
        pasted (db-input/parse-block-input
                {:block/uuid (random-uuid) :block/title text}
                {:repo "logseq_db_test" :user-config {}
                 :date-formatter date-time-util/default-journal-title-formatter
                 :resolve-refs (fn [refs _ _] refs)})
        {:keys [blocks tx-data]} (outliner-core/insert-blocks db [pasted] host {:sibling? true})
        after (d/db-with db tx-data)
        block (d/entity after [:block/uuid (:block/uuid (first blocks))])]
    (is (= (str "[[" expected "]]") (:block/title block)))
    (is (some #{expected} (map :block/uuid (:block/refs block))))
    after))

(deftest pasted-nested-ref-reuses-renamed-page
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Title"} :blocks []}
               {:page {:block/title "Page With"} :blocks [{:block/title "real content"}]}
               {:page {:block/title "Other"} :blocks [{:block/title "host"}]}])
        original (:block/uuid (ldb/get-page @conn "Page With"))
        inner (ldb/get-page @conn "Title")
        title (str "Page With [[" (:block/uuid inner) "]]")
        literal "Page With [[Title]]"
        text "[[Page With [[Title]]]]"]
    (d/transact! conn [{:block/uuid original
                        :block/title title
                        :block/name (common-util/page-name-sanity-lc title)
                        :block/refs [(:db/id inner)]}])
    (is (empty? (page-uuids-named (check-pasted-ref @conn text original) literal)))
    (let [[_ duplicate] (outliner-page/create! conn literal {})]
      (check-pasted-ref @conn text duplicate)
      (outliner-page/delete! conn duplicate)
      (let [after (check-pasted-ref @conn text original)]
        (is (= [duplicate] (page-uuids-named after literal)))
        (is (ldb/recycled? (ldb/get-page after duplicate)))))))

(deftest pasted-nested-ref-skips-older-recycled-namesake
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Notes"} :blocks [{:block/title "host"}]}])
        [_ inner] (outliner-page/create! conn "Title" {})
        title (str "Page With [[" inner "]]")
        [_ older] (outliner-page/create! conn (str "First/" title) {:split-namespace? true})
        [_ live] (outliner-page/create! conn (str "Second/" title) {:split-namespace? true})]
    (outliner-page/delete! conn older)
    (let [after (check-pasted-ref @conn "[[Page With [[Title]]]]" live)]
      (is (ldb/recycled? (ldb/get-page after older))))))

(deftest pasted-nested-ref-resolves-each-enclosing-page
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Notes"} :blocks [{:block/title "host"}]}])
        [_ inner] (outliner-page/create! conn "C" {})
        [_ literal] (outliner-page/create! conn "B [[C]]" {})
        [_ stored] (outliner-page/create! conn (str "B [[" inner "]]") {})
        [_ first-page] (outliner-page/create! conn (str "A [[" literal "]]") {})
        [_ second-page] (outliner-page/create! conn (str "D [[" stored "]]") {})
        [_ both] (outliner-page/create! conn (str "E [[" literal "]] and [[" stored "]]") {})]
    (check-pasted-ref @conn "[[A [[B [[C]]]]]]" first-page)
    (let [after (check-pasted-ref @conn "[[D [[B [[C]]]]]]" second-page)]
      (is (empty? (page-uuids-named after "D [[B [[C]]]]"))))
    (check-pasted-ref @conn "[[E [[B [[C]]]] and [[B [[C]]]]]]" both)
    (outliner-page/delete! conn literal)
    (check-pasted-ref @conn "[[D [[B [[C]]]]]]" second-page)))

(deftest pasted-nested-ref-keeps-resolved-descendants-without-a-middle-page
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "Notes"} :blocks [{:block/title "host"}]}])
        [_ inner] (outliner-page/create! conn "First/C" {:split-namespace? true})
        [_ outer] (outliner-page/create! conn (str "A [[B [[" inner "]]]]") {})
        text "[[A [[B [[C]]]]]]"]
    (check-pasted-ref @conn text outer)
    (outliner-page/create! conn "Second/C" {:split-namespace? true})
    (let [after (check-pasted-ref @conn text outer)]
      (is (empty? (page-uuids-named after "A [[B [[C]]]]"))))))

(deftest insert-blocks-reuses-page-created-after-reference-parsing
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "host"}]}])
        parsed-ref (gp-block/page-name->map "Esc Dup" @conn true
                                            date-time-util/default-journal-title-formatter)
        parsed-uuid (:block/uuid parsed-ref)
        [_ existing-uuid] (outliner-page/create! conn "Esc Dup" {})
        host (db-test/find-block-by-content @conn "host")
        result (outliner-core/insert-blocks
                @conn
                [{:block/uuid (random-uuid)
                  :block/title (str "[[" parsed-uuid "]]")
                  :block/raw-title (str "[[" parsed-uuid "]]")
                  :block/refs [parsed-ref]}]
                host
                {:sibling? true
                 :keep-uuid? true})]
    (d/transact! conn (:tx-data result))
    (is (= [existing-uuid] (page-uuids-named @conn "Esc Dup")))
    (is (= (str "[[" existing-uuid "]]")
           (:block/title (first (:blocks result)))
           (:block/raw-title (first (:blocks result)))))
    (is (= existing-uuid
           (:block/uuid (first (:block/refs (first (:blocks result)))))))))

(deftest insert-blocks-reuses-page-when-ref-tags-are-a-scalar-keyword
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "host"}]}])
        [_ existing-uuid] (outliner-page/create! conn "Esc Dup" {})
        parsed-uuid (random-uuid)
        host (db-test/find-block-by-content @conn "host")
        result (outliner-core/insert-blocks
                @conn
                [{:block/uuid (random-uuid)
                  :block/title (str "[[" parsed-uuid "]]")
                  :block/raw-title (str "[[" parsed-uuid "]]")
                  :block/refs [{:block/uuid parsed-uuid
                                :block/title "Esc Dup"
                                :block/name "esc dup"
                                :block/tags :logseq.class/Page}]}]
                host
                {:sibling? true
                 :keep-uuid? true})]
    (d/transact! conn (:tx-data result))
    (is (= [existing-uuid] (page-uuids-named @conn "Esc Dup")))
    (is (= existing-uuid
           (:block/uuid (first (:block/refs (first (:blocks result)))))))))

(deftest insert-blocks-resolves-journal-class-tagged-refs
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "host"}]}])
        journal-title "Dec 16th, 2024"
        journal-day 20241216
        canonical-uuid (common-uuid/gen-uuid :journal-page-uuid journal-day)
        journal-ref (fn [page-uuid]
                      {:block/uuid page-uuid
                       :block/title journal-title
                       :block/name (common-util/page-name-sanity-lc journal-title)
                       :block/journal-day journal-day
                       :block/tags [:logseq.class/Journal]})
        host (db-test/find-block-by-content @conn "host")
        insert-ref! (fn [page-uuid]
                      (let [result (outliner-core/insert-blocks
                                    @conn
                                    [{:block/uuid (random-uuid)
                                      :block/title (str "[[" page-uuid "]]")
                                      :block/raw-title (str "[[" page-uuid "]]")
                                      :block/refs [(journal-ref page-uuid)]}]
                                    host
                                    {:sibling? true
                                     :keep-uuid? true})]
                        (d/transact! conn (:tx-data result))
                        result))]
    (testing "creates a missing journal with the journal-day uuid"
      (let [parsed-uuid (random-uuid)
            result (insert-ref! parsed-uuid)
            journal (ldb/get-journal-page-by-day @conn journal-day)]
        (is (not= parsed-uuid canonical-uuid))
        (is (= canonical-uuid (:block/uuid journal)))
        (is (= 1 (count (d/datoms @conn :avet :block/journal-day journal-day))))
        (is (= [:logseq.class/Journal] (map :db/ident (:block/tags journal))))
        (is (= canonical-uuid
               (:block/uuid (first (:block/refs (first (:blocks result)))))))))
    (testing "reuses the existing journal instead of minting another uuid"
      (let [parsed-uuid (random-uuid)
            result (insert-ref! parsed-uuid)
            journal (ldb/get-journal-page-by-day @conn journal-day)]
        (is (= canonical-uuid (:block/uuid journal)))
        (is (= 1 (count (d/datoms @conn :avet :block/journal-day journal-day))))
        (is (= canonical-uuid
               (:block/uuid (first (:block/refs (first (:blocks result)))))))))))

(defn- journal-title-format-conn
  "A graph with a block \"host\" whose Journal class title-format is `title-format`
  (nil removes it)."
  [title-format]
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "host"}]}])]
    (if title-format
      (d/transact! conn [{:db/ident :logseq.class/Journal
                          :logseq.property.journal/title-format title-format}])
      (d/transact! conn [[:db/retract :logseq.class/Journal :logseq.property.journal/title-format]]))
    conn))

(defn- insert-date-ref!
  "What the editor does for a typed `[[title]]`: parses the ref with its own date
  format and no db, then inserts the block. Returns the inserted block."
  [conn title editor-date-format]
  (let [ref (gp-block/page-name->map title nil true editor-date-format)
        block-uuid (random-uuid)]
    (outliner-core/insert-blocks! conn
                                  [{:block/uuid block-uuid
                                    :block/title (str "see [[" (:block/uuid ref) "]]")
                                    :block/refs [ref]}]
                                  (db-test/find-block-by-content @conn "host")
                                  {:sibling? true :keep-uuid? true})
    (d/entity @conn [:block/uuid block-uuid])))

(deftest insert-blocks-ref-to-recycled-journal-restores-it
  ;; A recycled journal hid its day: a [[date]] ref to it linked to the hidden
  ;; node and left the day without a live journal.
  (let [conn (journal-title-format-conn "MMM do, yyyy")
        ;; tomorrow, because deleting today's journal only empties it
        journal-day (date-time-util/journal-day-plus (date-time-util/date->int (js/Date.)) 1)
        journal-title (date-time-util/int->journal-title journal-day "MMM do, yyyy")
        [_ journal-uuid] (outliner-page/create! conn journal-title {:redirect? false})]
    (outliner-page/delete! conn journal-uuid :error-handler (fn [_]))
    (is (ldb/recycled? (d/entity @conn [:block/uuid journal-uuid])))
    (let [block (insert-date-ref! conn journal-title "MMM do, yyyy")
          journal (ldb/get-journal-page-by-day @conn journal-day)]
      (is (some? journal) "the day has a journal")
      (is (not (ldb/recycled? journal)) "the ref restored the recycled journal")
      (is (= [journal-uuid] (map :block/uuid (:block/refs block)))))))

(deftest insert-blocks-ref-parsed-as-journal-only-by-the-editor-makes-the-journal
  ;; The editor's date format was changed from another client and not reloaded: it
  ;; parses the ref as a journal and the graph's format does not. The ref made a
  ;; plain page with the journal's uuid, so the day never got a journal.
  (let [conn (journal-title-format-conn "yyyy/MM/dd")
        block (insert-date-ref! conn "Wed, 28.10.2026" "E, dd.MM.yyyy")
        ref-target (first (:block/refs block))]
    (is (= 20261028 (:block/journal-day ref-target)) "the ref points to a journal")
    (is (= [:logseq.class/Journal] (map :db/ident (:block/tags ref-target))))
    (is (= ref-target (ldb/get-journal-page-by-day @conn 20261028))
        "the day's journal is the one the ref points to")))

(deftest create-journal-without-title-format
  ;; A Journal class without a title-format made every date title a plain page.
  (let [conn (journal-title-format-conn nil)
        [_ page-uuid] (outliner-page/create! conn "Mar 5th, 2025" {:redirect? false})
        journal (ldb/get-journal-page-by-day @conn 20250305)]
    (is (some? journal) "the title in the default format creates the day's journal")
    (is (= page-uuid (:block/uuid journal)))))

(deftest create-today-journal-with-title-in-a-stale-editor-format
  ;; The editor's date format was changed from another client and not reloaded: it
  ;; asks for today's journal with a title the graph's format cannot parse, which
  ;; made a plain page instead of the journal.
  (let [conn (journal-title-format-conn "yyyy/MM/dd")
        today (date-time-util/date->int (js/Date.))
        stale-title (date-time-util/int->journal-title today "E, dd.MM.yyyy")]
    (outliner-page/create! conn stale-title {:redirect? false
                                             :split-namespace? false
                                             :today-journal? true})
    (let [journal (ldb/get-journal-page-by-day @conn today)]
      (is (some? journal) "today has a journal")
      (is (= [:logseq.class/Journal] (map :db/ident (:block/tags journal)))))))

(deftest insert-blocks-missing-uuid-refs-become-broken
  ;; Both ref shapes produced for a uuid with no entity — a generated page map
  ;; and a [:block/uuid id] lookup — are dropped, and the title keeps the uuid
  ;; the user typed so it renders as a broken ref.
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "host"}]}])
        missing-uuid (random-uuid)
        missing-uuid-2 (random-uuid)
        gen-uuid (random-uuid)
        ;; mirrors the frontend parse of [[<uuid>]] when the entity doesn't exist
        parsed-ref {:block/type "page"
                    :block/name (str missing-uuid)
                    :block/title (str missing-uuid)
                    :block/uuid gen-uuid}
        host (db-test/find-block-by-content @conn "host")
        result (outliner-core/insert-blocks
                @conn
                [{:block/uuid (random-uuid)
                  :block/title (str "a [[" gen-uuid "]] b ((" missing-uuid-2 "))")
                  :block/raw-title (str "a [[" gen-uuid "]] b ((" missing-uuid-2 "))")
                  :block/refs [parsed-ref
                               [:block/uuid missing-uuid]
                               [:block/uuid missing-uuid-2]]}]
                host
                {:sibling? true
                 :keep-uuid? true})]
    (d/transact! conn (:tx-data result))
    (let [inserted (first (:blocks result))]
      (is (= (str "a [[" missing-uuid "]] b ((" missing-uuid-2 "))")
             (:block/title inserted)
             (:block/raw-title inserted)))
      (is (empty? (:block/refs inserted)))
      (is (nil? (d/entity @conn [:block/uuid missing-uuid])))
      (is (nil? (d/entity @conn [:block/uuid missing-uuid-2]))))))

(deftest insert-blocks-preserves-valid-refs
  ;; A db/id ref, [:block/uuid] lookups to an entity created by this batch or
  ;; by a page-ref in the same block, and a uuid-named ref resolving to an
  ;; existing entity must all survive ref resolution.
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "host"}
                         {:block/title "linked"}]}])
        linked (db-test/find-block-by-content @conn "linked")
        linked-uuid (:block/uuid linked)
        host (db-test/find-block-by-content @conn "host")
        sibling-uuid (random-uuid)
        page-uuid (random-uuid)
        gen-uuid (random-uuid)
        result (outliner-core/insert-blocks
                @conn
                [{:block/uuid sibling-uuid
                  :block/title "sibling"}
                 {:block/uuid (random-uuid)
                  :block/title (str "[[" gen-uuid "]]")
                  :block/raw-title (str "[[" gen-uuid "]]")
                  :block/refs [{:db/id (:db/id linked)}
                               [:block/uuid sibling-uuid]
                               {:block/type "page"
                                :block/name (str linked-uuid)
                                :block/title (str linked-uuid)
                                :block/uuid gen-uuid}
                               {:block/type "page"
                                :block/name "newpage"
                                :block/title "newpage"
                                :block/uuid page-uuid}
                               [:block/uuid page-uuid]]}]
                host
                {:sibling? true
                 :keep-uuid? true})]
    (d/transact! conn (:tx-data result))
    (let [inserted (second (:blocks result))
          inserted-entity (d/entity @conn [:block/uuid (:block/uuid inserted)])]
      (is (= (str "[[" linked-uuid "]]") (:block/title inserted)))
      (is (= #{linked-uuid sibling-uuid page-uuid}
             (set (map :block/uuid (:block/refs inserted-entity))))))))

(deftest test-delete-block-with-default-property
  (testing "Delete block with default property hard retracts the block subtree"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1" :build/properties {:default "test block"}}]}])
          block (db-test/find-block-by-content @conn "b1")]
      (outliner-core/delete-blocks! conn [block] {})
      (is (nil? (db-test/find-block-by-content @conn "b1"))))))

(deftest test-delete-page-with-outliner-core
  (testing "Deleting pages through outliner-core/delete-blocks detaches page position only"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "b1"}]}
                 {:page {:block/title "page2"}
                  :blocks [{:block/title "b3"}
                           {:block/title "b4"}]}])
          page2 (ldb/get-page @conn "page2")
          _ (d/transact! conn [{:db/id (:db/id page2)
                                :block/order "a1"
                                :block/parent (:db/id (ldb/get-page @conn "page1"))}])
          b3 (db-test/find-block-by-content @conn "b3")
          b4 (db-test/find-block-by-content @conn "b4")]
      (outliner-core/delete-blocks! conn [b3 b4 page2] {})
      (is (some? (db-test/find-block-by-content @conn "b3")))
      (is (some? (db-test/find-block-by-content @conn "b4")))
      (let [page2' (ldb/get-page @conn "page2")]
        (is (= "page2" (:block/title page2')))
        (is (nil? (:block/parent page2')))
        (is (nil? (:block/order page2')))))))

(defn- child-titles
  [conn parent]
  (->> (:block/_parent (d/entity @conn (:db/id parent)))
       ldb/sort-by-order
       (mapv :block/title)))

(defn- nested-outline-conn
  "Page with a (children a1; a2 with child a2x), b, c."
  []
  (db-test/create-conn-with-blocks
   [{:page {:block/title "page1"}
     :blocks [{:block/title "a"
               :build/children [{:block/title "a1"}
                                {:block/title "a2"
                                 :build/children [{:block/title "a2x"}]}]}
              {:block/title "b"}
              {:block/title "c"}]}]))

(deftest delete-blocks-deletes-grandchild-when-selected-page-ancestor-does-not-retract-it
  (testing "Page A contains page B contains X; deleting A+X still deletes X"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page-a"}
                  :blocks [{:block/title "a-child"}]}
                 {:page {:block/title "page-b"}
                  :blocks [{:block/title "x"}]}])
          page-a (ldb/get-page @conn "page-a")
          page-b (ldb/get-page @conn "page-b")
          _ (d/transact! conn [{:db/id (:db/id page-b)
                                :block/order "a1"
                                :block/parent (:db/id page-a)}])
          x (db-test/find-block-by-content @conn "x")]
      (outliner-core/delete-blocks! conn [page-a x] {})
      (is (nil? (db-test/find-block-by-content @conn "x")))
      (is (some? (ldb/get-page @conn "page-a")))
      (is (nil? (:block/parent (ldb/get-page @conn "page-a"))))
      (is (some? (ldb/get-page @conn "page-b"))))))

(deftest delete-blocks-hard-retracts-subtree
  (let [user-uuid (random-uuid)
        conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "parent"
                          :build/children [{:block/title "child"}]}]}])
        parent (db-test/find-block-by-content @conn "parent")]
    (d/transact! conn [{:block/uuid user-uuid
                        :block/title "Alice"}])
    (outliner-core/delete-blocks! conn [parent] {:deleted-by-uuid user-uuid})
    (let [parent' (db-test/find-block-by-content @conn "parent")
          child' (db-test/find-block-by-content @conn "child")]
      (is (nil? parent'))
      (is (nil? child')))))

(deftest delete-blocks-removes-range-comments-when-all-targets-are-deleted
  (let [now (js/Date.now)
        comments-uuid (random-uuid)
        comment-uuid (random-uuid)
        conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "target 1"}
                         {:block/title "target 2"}]}])
        page (ldb/get-page @conn "page1")
        target-1 (db-test/find-block-by-content @conn "target 1")
        target-2 (db-test/find-block-by-content @conn "target 2")]
    (d/transact! conn [{:db/ident :logseq.class/Comments
                        :block/uuid (random-uuid)
                        :block/title "Comments"}
                       {:db/id -1
                        :block/uuid comments-uuid
                        :block/title "Comments"
                        :block/page (:db/id page)
                        :block/parent (:db/id page)
                        :block/order "a3"
                        :block/created-at now
                        :block/updated-at now
                        :block/tags #{:logseq.class/Comments}
                        :logseq.property.comments/blocks #{(:db/id target-1)
                                                           (:db/id target-2)}}
                       {:block/uuid comment-uuid
                        :block/title "comment"
                        :block/page (:db/id page)
                        :block/parent -1
                        :block/order "a0"
                        :block/created-at now
                        :block/updated-at now}])
    (outliner-core/delete-blocks! conn [target-1 target-2] {})
    (is (nil? (d/entity @conn [:block/uuid comments-uuid])))
    (is (nil? (d/entity @conn [:block/uuid comment-uuid])))))

(deftest delete-blocks-keeps-range-comments-when-some-targets-remain
  (let [now (js/Date.now)
        comments-uuid (random-uuid)
        comment-uuid (random-uuid)
        conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "target 1"}
                         {:block/title "target 2"}]}])
        page (ldb/get-page @conn "page1")
        target-1 (db-test/find-block-by-content @conn "target 1")
        target-2 (db-test/find-block-by-content @conn "target 2")]
    (d/transact! conn [{:db/ident :logseq.class/Comments
                        :block/uuid (random-uuid)
                        :block/title "Comments"}
                       {:db/id -1
                        :block/uuid comments-uuid
                        :block/title "Comments"
                        :block/page (:db/id page)
                        :block/parent (:db/id page)
                        :block/order "a3"
                        :block/created-at now
                        :block/updated-at now
                        :block/tags #{:logseq.class/Comments}
                        :logseq.property.comments/blocks #{(:db/id target-1)
                                                           (:db/id target-2)}}
                       {:block/uuid comment-uuid
                        :block/title "comment"
                        :block/page (:db/id page)
                        :block/parent -1
                        :block/order "a0"
                        :block/created-at now
                        :block/updated-at now}])
    (outliner-core/delete-blocks! conn [target-1] {})
    (is (some? (d/entity @conn [:block/uuid comments-uuid])))
    (is (some? (d/entity @conn [:block/uuid comment-uuid])))
    (is (some? (d/entity @conn (:db/id target-2))))))

(deftest delete-blocks-rejects-built-in-entities
  (let [conn (db-test/create-conn)]
    (testing "built-in page is rejected"
      (let [recycle-page (ldb/get-page @conn common-config/recycle-page-name)]
        (is (true? (:logseq.property/built-in? recycle-page)))
        (is (thrown-with-msg? js/Error #"Built-in nodes can't be deleted"
                              (db-test/silence-stderr (outliner-core/delete-blocks! conn [recycle-page] {}))))))

    (testing "built-in idents that are not a class or property like empty-placeholder are rejected"
      (let [placeholder (d/entity @conn :logseq.property/empty-placeholder)]
        (is (some? (:block/uuid placeholder)))
        (is (thrown-with-msg? js/Error #"Built-in nodes can't be deleted"
                              (db-test/silence-stderr (outliner-core/delete-blocks! conn [placeholder] {}))))))

    (testing "file entity is rejected"
      (let [file (->> (d/datoms @conn :avet :file/path)
                      first
                      :e
                      (d/entity @conn))]
        (is (some? (:file/path file)))
        (is (thrown-with-msg? js/Error #"Built-in nodes can't be deleted"
                              (db-test/silence-stderr (outliner-core/delete-blocks! conn [file] {}))))))

    (testing "KV entity is rejected"
      (let [kv (d/entity @conn :logseq.kv/db-type)]
        (is (some? (:db/id kv)))
        (is (thrown-with-msg? js/Error #"Built-in nodes can't be deleted"
                              (db-test/silence-stderr (outliner-core/delete-blocks! conn [kv] {}))))))))

(deftest save-block-rejects-built-in-entity
  (let [conn (db-test/create-conn)
        placeholder (d/entity @conn :logseq.property/description)]
    (is (thrown-with-msg? js/Error #"Built-in.*can't be modified"
          (db-test/silence-stderr
            (outliner-core/save-block! conn {:db/id (:db/id placeholder) :block/title "hacked"}))))))

(deftest move-blocks-rejects-built-in-entity
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "target"}]}])
        placeholder (d/entity @conn :logseq.property/description)
        target (db-test/find-block-by-content @conn "target")]
    (is (thrown-with-msg? js/Error #"Built-in.*can't be modified"
          (db-test/silence-stderr
            (outliner-core/move-blocks! conn [placeholder] target {:sibling? true}))))))

(deftest moves-keep-selected-descendants-under-their-ancestor
  (doseq [[operation reversed? expected-order]
          [[:move false ["b" "a" "c"]]
           [:move true ["b" "a" "c"]]
           [:up false ["a" "b" "c"]]
           [:down false ["b" "a" "c"]]]]
    (testing (str operation ", reversed selection: " reversed?)
      (let [conn (nested-outline-conn)
            page (db-test/find-page-by-title @conn "page1")
            a (db-test/find-block-by-content @conn "a")
            a2 (db-test/find-block-by-content @conn "a2")
            a2x (db-test/find-block-by-content @conn "a2x")
            b (db-test/find-block-by-content @conn "b")
            selection (if reversed? [a2x a] [a a2x])]
        (case operation
          :move (outliner-core/move-blocks! conn selection b {:sibling? true})
          :up (outliner-core/move-blocks-up-down! conn selection true)
          :down (outliner-core/move-blocks-up-down! conn selection false))
        (is (= expected-order (child-titles conn page)))
        (is (= ["a1" "a2"] (child-titles conn a)))
        (is (= ["a2x"] (child-titles conn a2)))))))

(deftest resolve-position-places-moved-blocks
  (doseq [[position moved target parent expected]
          [["before" ["c"] "b" "page1" ["a" "c" "b"]]
           ["before" ["c"] "a" "page1" ["c" "a" "b"]]
           ["before" ["c"] "a2" "a" ["a1" "c" "a2"]]
           ["before" ["a" "b"] "c" "page1" ["a" "b" "c"]]
           ["after" ["a"] "b" "page1" ["b" "a" "c"]]
           ["after" ["c"] "a1" "a" ["a1" "c" "a2"]]
           ["after" ["a2" "b"] "a1" "a" ["a1" "a2" "b"]]
           ["first-child" ["c"] "a" "a" ["c" "a1" "a2"]]
           ["last-child" ["c"] "a" "a" ["a1" "a2" "c"]]
           ["first-child" ["c"] "page1" "page1" ["c" "a" "b"]]
           ["last-child" ["a"] "page1" "page1" ["b" "c" "a"]]
           ["last-child" ["a" "c"] "page1" "page1" ["b" "a" "c"]]
           ["last-child" ["b" "c"] "page1" "page1" ["a" "b" "c"]]
           ["last-child" ["a1" "a2"] "a" "a" ["a1" "a2"]]
           ["first-child" ["a" "c"] "page1" "page1" ["a" "c" "b"]]]]
    (testing (str "move " moved " " position " " target)
      (let [conn (nested-outline-conn)
            lookup (fn [title]
                     (if (= "page1" title)
                       (db-test/find-page-by-title @conn title)
                       (db-test/find-block-by-content @conn title)))
            blocks (mapv lookup moved)
            [target' opts] (outliner-core/resolve-position @conn (lookup target) position
                                                           (set (map :db/id blocks)))]
        (outliner-core/move-blocks! conn blocks target' opts)
        (is (= expected (child-titles conn (lookup parent))))))))

(deftest resolve-position-rejects-sibling-positions-for-pages
  (let [conn (nested-outline-conn)
        page (db-test/find-page-by-title @conn "page1")]
    (is (nil? (outliner-core/resolve-position @conn page "before")))
    (is (nil? (outliner-core/resolve-position @conn page "after")))))

(deftest resolve-position-rejects-sibling-positions-for-property-values
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:summary {:logseq.property/type :default}}
               :pages-and-blocks
               [{:page {:block/title "page1"}
                 :blocks [{:block/title "note"
                           :build/properties {:summary "Launch on Friday"}}]}]})
        note (db-test/find-block-by-content @conn "note")
        value (:user.property/summary note)]
    (is (some? (:logseq.property/created-from-property value)))
    (is (nil? (outliner-core/resolve-position @conn value "before")))
    (is (nil? (outliner-core/resolve-position @conn value "after")))))

(deftest move-blocks-protects-comment-blocks
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page1"}
                :blocks [{:block/title "target"}
                         {:block/title "tagged comment"}
                         {:block/title "normal parent"
                          :build/children [{:block/title "ordinary"}]}
                         {:block/title "Comments"}]}])
        page (ldb/get-page @conn "page1")
        target (db-test/find-block-by-content @conn "target")
        tagged-comment (db-test/find-block-by-content @conn "tagged comment")
        ordinary (db-test/find-block-by-content @conn "ordinary")
        comments-area (db-test/find-block-by-content @conn "Comments")
        original-comment-parent-id (:db/id (:block/parent tagged-comment))]
    (d/transact! conn [{:db/id -1
                        :db/ident :logseq.class/Tag
                        :block/uuid (random-uuid)
                        :block/title "Tag"
                        :block/tags #{-1}}
                       {:db/ident :logseq.class/Comments
                        :block/uuid (random-uuid)
                        :block/title "Comments"
                        :block/tags #{-1}}
                       {:db/ident :logseq.class/Comment
                        :block/uuid (random-uuid)
                        :block/title "Comment"
                        :block/tags #{-1}}
                       [:db/add (:db/id comments-area) :block/tags :logseq.class/Comments]
                       [:db/add (:db/id tagged-comment) :block/tags :logseq.class/Comment]])

    (testing "move-allowed? tells which moves are skipped"
      (is (false? (outliner-core/move-allowed? @conn [tagged-comment] target {:sibling? false})))
      (is (false? (outliner-core/move-allowed? @conn [ordinary] (d/entity @conn (:db/id comments-area))
                                               {:sibling? false :top? true})))
      (is (true? (outliner-core/move-allowed? @conn [ordinary] target {:sibling? false}))))

    (testing "#Comment blocks cannot be moved after creation"
      (outliner-core/move-blocks! conn [tagged-comment] target {:sibling? false})
      (is (= original-comment-parent-id
             (:db/id (:block/parent (d/entity @conn (:db/id tagged-comment)))))))

    (testing "#Comments blocks cannot be moved as children"
      (outliner-core/move-blocks! conn [comments-area] target {:sibling? false})
      (let [comments-area' (d/entity @conn (:db/id comments-area))]
        (is (= (:db/id page)
               (:db/id (:block/parent comments-area'))))))

    (testing "#Comments blocks can be moved as siblings"
      (outliner-core/move-blocks! conn [comments-area] target {:sibling? true})
      (let [page' (d/entity @conn (:db/id page))
            children (->> (:block/_parent page')
                          ldb/sort-by-order
                          (mapv :block/title))]
        (is (= ["target" "Comments" "tagged comment" "normal parent"] children))))

    (testing "ordinary blocks can be moved as siblings of #Comments blocks"
      (outliner-core/move-blocks! conn [ordinary] comments-area {:sibling? true})
      (let [ordinary' (d/entity @conn (:db/id ordinary))]
        (is (= (:db/id page)
               (:db/id (:block/parent ordinary'))))))

    (testing "ordinary blocks cannot be moved as children of #Comments blocks"
      (outliner-core/move-blocks! conn [ordinary] comments-area {:sibling? false})
      (is (= (:db/id page)
             (:db/id (:block/parent (d/entity @conn (:db/id ordinary)))))))

    (testing "ordinary blocks cannot be moved to #Comment blocks"
      (outliner-core/move-blocks! conn [ordinary] tagged-comment {:sibling? false})
      (is (= (:db/id page)
             (:db/id (:block/parent (d/entity @conn (:db/id ordinary)))))))))

(defn- reset-page-updated-at!
  [conn page]
  (d/transact! conn [{:db/id (:db/id page)
                      :block/updated-at 1}])
  (:block/updated-at (d/entity @conn (:db/id page))))

(defn- page-updated-at
  [conn page]
  (:block/updated-at (d/entity @conn (:db/id page))))

(deftest page-updated-at-bumps-on-child-insert-reorder-and-move
  (testing "inserting a child block bumps the page updated-at"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "parent"}]}])
          page (db-test/find-page-by-title @conn "page1")
          parent (db-test/find-block-by-content @conn "parent")
          before (reset-page-updated-at! conn page)]
      (outliner-core/insert-blocks!
       conn
       [{:block/uuid (random-uuid)
         :block/title "inserted-child"}]
       parent
       {:sibling? false
        :keep-uuid? true})
      (is (some? (db-test/find-block-by-content @conn "inserted-child")))
      (is (> (page-updated-at conn page) before)
          "Adding a child block must bump the page :block/updated-at")))

  (testing "reordering sibling blocks bumps the page updated-at"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "first"}
                           {:block/title "second"}]}])
          page (db-test/find-page-by-title @conn "page1")
          second-block (db-test/find-block-by-content @conn "second")
          before (reset-page-updated-at! conn page)]
      (outliner-core/move-blocks-up-down! conn [second-block] true)
      (is (= "second"
             (:block/title (first (ldb/sort-by-order (:block/_parent (d/entity @conn (:db/id page))))))))
      (is (> (page-updated-at conn page) before)
          "Changing block order must bump the page :block/updated-at")))

  (testing "move-blocks bumps source and destination page updated-at"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "moved"}]}
                 {:page {:block/title "page2"}
                  :blocks [{:block/title "dest"}]}])
          page1 (db-test/find-page-by-title @conn "page1")
          page2 (db-test/find-page-by-title @conn "page2")
          moved (db-test/find-block-by-content @conn "moved")
          dest (db-test/find-block-by-content @conn "dest")
          before-src (reset-page-updated-at! conn page1)
          before-dest (reset-page-updated-at! conn page2)]
      (outliner-core/move-blocks! conn [moved] dest {:sibling? false})
      (is (= (:db/id dest)
             (:db/id (:block/parent (db-test/find-block-by-content @conn "moved")))))
      (is (> (page-updated-at conn page1) before-src)
          "Removing a block must bump the source page :block/updated-at")
      (is (> (page-updated-at conn page2) before-dest)
          "Adding a block must bump the destination page :block/updated-at")))

  (testing "apply-ops move-blocks bumps page updated-at"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "first"}
                           {:block/title "second"}]}])
          page (db-test/find-page-by-title @conn "page1")
          first-block (db-test/find-block-by-content @conn "first")
          second-block (db-test/find-block-by-content @conn "second")
          before (reset-page-updated-at! conn page)]
      (outliner-op/apply-ops!
       conn
       [[:move-blocks [[(:block/uuid second-block)]
                       (:block/uuid first-block)
                       {:sibling? false}]]]
       {})
      (is (= (:db/id first-block)
             (:db/id (:block/parent (db-test/find-block-by-content @conn "second")))))
      (is (> (page-updated-at conn page) before)
          "move-blocks via apply-ops must bump the page :block/updated-at")))

  (testing "moving a page between parent pages bumps both parents"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "Projects"}}
                 {:page {:block/title "Alpha"}}
                 {:page {:block/title "Archive"}}])
          projects (db-test/find-page-by-title @conn "Projects")
          alpha (db-test/find-page-by-title @conn "Alpha")
          archive (db-test/find-page-by-title @conn "Archive")]
      (outliner-core/move-blocks! conn [alpha] projects {:sibling? false})
      (is (= (:db/id projects)
             (:db/id (:block/parent (d/entity @conn (:db/id alpha))))))
      (let [before-src (reset-page-updated-at! conn projects)
            before-dest (reset-page-updated-at! conn archive)
            before-moved (reset-page-updated-at! conn alpha)]
        (outliner-core/move-blocks! conn [alpha] archive {:sibling? false})
        (is (= (:db/id archive)
               (:db/id (:block/parent (d/entity @conn (:db/id alpha))))))
        (is (> (page-updated-at conn projects) before-src)
            "Removing a nested page must bump the former parent page :block/updated-at")
        (is (> (page-updated-at conn archive) before-dest)
            "Adding a nested page must bump the destination page :block/updated-at")
        (is (= before-moved (page-updated-at conn alpha))
            "Relocating a page does not rewrite that page's own :block/updated-at")))))

(deftest page-updated-at-bumps-source-page-on-keep-uuid-reparent
  (testing "keep-uuid insert of a live block stamps the source and destination pages"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "source"}
                  :blocks [{:block/title "moved"}]}
                 {:page {:block/title "dest"}
                  :blocks [{:block/title "anchor"}]}])
          source (db-test/find-page-by-title @conn "source")
          dest (db-test/find-page-by-title @conn "dest")
          moved (db-test/find-block-by-content @conn "moved")
          dest-anchor (db-test/find-block-by-content @conn "anchor")
          before-src (reset-page-updated-at! conn source)
          before-dest (reset-page-updated-at! conn dest)]
      (outliner-core/insert-blocks!
       conn
       [moved]
       dest-anchor
       {:sibling? true
        :keep-uuid? true})
      (is (= (:db/id dest)
             (:db/id (:block/page (d/entity @conn (:db/id moved))))))
      (is (> (page-updated-at conn source) before-src)
          "Reparenting a live block must bump the source page :block/updated-at")
      (is (> (page-updated-at conn dest) before-dest)
          "Reparenting a live block must bump the destination page :block/updated-at"))))

(deftest page-updated-at-bumps-on-child-delete
  (testing "deleting a child block bumps the page updated-at"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "page1"}
                  :blocks [{:block/title "doomed"}]}])
          page (db-test/find-page-by-title @conn "page1")
          doomed (db-test/find-block-by-content @conn "doomed")
          before (reset-page-updated-at! conn page)]
      (outliner-core/delete-blocks! conn [doomed] {})
      (is (nil? (db-test/find-block-by-content @conn "doomed")))
      (is (> (page-updated-at conn page) before)
          "Deleting a child block must bump the page :block/updated-at"))))

(defn- clipboard-asset-block
  [asset]
  {:db/id (:db/id asset)
   :block/uuid (:block/uuid asset)
   :block/title (:block/title asset)
   :block/tags #{:logseq.class/Asset}
   :logseq.property.asset/type (:logseq.property.asset/type asset)
   :logseq.property.asset/checksum (:logseq.property.asset/checksum asset)
   :logseq.property.asset/size (:logseq.property.asset/size asset)})

(defn- page-child-titles
  [db page-title]
  (->> (:block/_parent (ldb/get-page db page-title))
       ldb/sort-by-order
       (mapv :block/title)))

(deftest paste-existing-asset-blocks-embeds-each-original
  (testing "copy+paste of multiple assets embeds each original without colliding uuids"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "source"}
                  :blocks [{:block/title "report"
                            :build/tags #{:logseq.class/Asset}
                            :build/properties {:logseq.property.asset/type "pdf"
                                               :logseq.property.asset/checksum "abc"
                                               :logseq.property.asset/size 42
                                               :logseq.property/order-list-type "number"}}
                           {:block/title "photo"
                            :build/tags #{:logseq.class/Asset}
                            :build/properties {:logseq.property.asset/type "png"
                                               :logseq.property.asset/checksum "img"
                                               :logseq.property.asset/size 10}}]}
                 {:page {:block/title "dest"}
                  :blocks [{:block/title "target"
                            :build/properties {:logseq.property/order-list-type "number"}}]}])
          report (db-test/find-block-by-content @conn "report")
          photo (db-test/find-block-by-content @conn "photo")
          target (db-test/find-block-by-content @conn "target")
          copied-blocks [(assoc (clipboard-asset-block report) :logseq.property/order-list-type "number")
                         (clipboard-asset-block photo)]
          list-type-id (:db/id (:logseq.property/order-list-type report))
          _ (d/transact! conn [[:db/retract (:db/id report) :logseq.property/order-list-type list-type-id]
                               [:db/add (:db/id photo) :logseq.property/order-list-type list-type-id]])
          _ (outliner-core/insert-blocks!
             conn copied-blocks target
             {:sibling? true
              :outliner-op :paste
              :ordered-list? false
              :keep-uuid? false})
          dest-children (->> (:block/_parent (ldb/get-page @conn "dest"))
                             ldb/sort-by-order)
          pasted (remove #(= "target" (:block/title %)) dest-children)]
      (is (= ["report" "photo"] (page-child-titles @conn "source")))
      (is (every? #(not (contains? #{(:block/uuid report) (:block/uuid photo)} (:block/uuid %))) pasted))
      (is (= 2 (count pasted)))
      (is (= 2 (count (set (map :block/uuid pasted)))))
      (is (= #{(:db/id report) (:db/id photo)}
             (set (map (comp :db/id :block/link) pasted))))
      (is (= ["number" nil]
             (mapv (comp db-property/property-value-content :logseq.property/order-list-type) pasted)))
      (is (every? nil? (map :logseq.property.asset/type pasted))))))

(deftest paste-cut-asset-block-reinserts-same-identity
  (testing "cut+paste of an existing asset reinserts the same uuid-backed asset"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "source"}
                  :blocks [{:block/title "report"
                            :build/tags #{:logseq.class/Asset}
                            :build/properties {:logseq.property.asset/type "pdf"
                                               :logseq.property.asset/checksum "abc"
                                               :logseq.property.asset/size 42}}]}
                 {:page {:block/title "dest"}
                  :blocks [{:block/title ""}]}])
          asset (db-test/find-block-by-content @conn "report")
          asset-uuid (:block/uuid asset)
          clipboard (clipboard-asset-block asset)
          target (db-test/find-block-by-content @conn "")
          reports (atom [])]
      (outliner-core/delete-blocks! conn [asset] {})
      (d/listen! conn ::cut-paste-sync #(swap! reports conj %))
      (is (nil? (d/entity @conn [:block/uuid asset-uuid]))
          "Cut retracts the source asset before paste")
      (outliner-core/insert-blocks!
       conn
       [clipboard]
       target
       {:sibling? true
        :outliner-op :paste
        :keep-uuid? true
        :replace-empty-target? true})
      (let [{:keys [db-before db-after tx-data]} (last @reports)
            synced (:db-after (d/with db-before (normalize/normalize-tx-data db-after db-before tx-data)))
            moved (d/entity @conn [:block/uuid asset-uuid])
            dest-page (ldb/get-page @conn "dest")]
        (is (= "pdf" (:logseq.property.asset/type (d/entity synced [:block/uuid asset-uuid]))))
        (is (= (:block/uuid dest-page)
               (:block/uuid (:block/parent (d/entity synced [:block/uuid asset-uuid])))))
        (is (some? moved))
        (is (= "pdf" (:logseq.property.asset/type moved)))
        (is (= "abc" (:logseq.property.asset/checksum moved)))
        (is (= (:db/id dest-page) (:db/id (:block/parent moved)))
            "Cut+paste should move the asset without creating a blank node")
        (is (empty? (page-child-titles @conn "source")))
        (is (= ["report"] (page-child-titles @conn "dest")))
        (when moved
          (outliner-core/insert-blocks! conn [clipboard] moved
                                        {:sibling? true :outliner-op :paste :keep-uuid? true})
          (let [copies (ldb/sort-by-order (:block/_parent (ldb/get-page @conn "dest")))]
            (is (= [asset-uuid] (mapv :block/uuid (filter ldb/asset? copies))))
            (is (= asset-uuid (:block/uuid (:block/link (last copies)))))))))))

(deftest insert-template-still-skips-asset-blocks
  (testing "template insertion continues to drop assets that cannot clone their files"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title "template"}
                  :blocks [{:block/title "report"
                            :build/tags #{:logseq.class/Asset}
                            :build/properties {:logseq.property.asset/type "pdf"
                                               :logseq.property.asset/checksum "abc"
                                               :logseq.property.asset/size 42}}
                           {:block/title "note"}]}
                 {:page {:block/title "dest"}
                  :blocks [{:block/title "target"}]}])
          asset (db-test/find-block-by-content @conn "report")
          note (db-test/find-block-by-content @conn "note")
          target (db-test/find-block-by-content @conn "target")]
      (outliner-core/insert-blocks!
       conn
       [(clipboard-asset-block asset)
        {:block/uuid (:block/uuid note)
         :block/title (:block/title note)}]
       target
       {:sibling? true
        :outliner-op :insert-template-blocks
        :insert-template? true
        :keep-uuid? false})
      (is (= ["target" "note"] (page-child-titles @conn "dest"))))))

(defn- asset-paste-fixture
  []
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "source"}
                :blocks [{:block/title "report"
                          :build/tags #{:logseq.class/Asset}
                          :build/properties {:logseq.property.asset/type "pdf"
                                             :logseq.property.asset/checksum "abc"
                                             :logseq.property.asset/size 42}
                          :build/children [{:block/title "annotation"}]}]}
               {:page {:block/title "dest"}
                :blocks [{:block/title "target"}]}])]
    {:conn conn
     :asset (db-test/find-block-by-content @conn "report")
     :child (db-test/find-block-by-content @conn "annotation")
     :target (db-test/find-block-by-content @conn "target")}))

(deftest paste-asset-embeds-subtree-without-cloning-descendants
  (let [{:keys [conn asset child target]} (asset-paste-fixture)
        child-map (assoc (into {} child) :db/id (:db/id child)
                         :block/parent [:block/uuid (:block/uuid asset)])
        sibling {:block/uuid (random-uuid) :block/title "note"}]
    (outliner-core/insert-blocks! conn [(clipboard-asset-block asset) child-map sibling]
                                  target {:sibling? true :outliner-op :paste})
    (let [[_ pasted note] (ldb/sort-by-order (:block/_parent (ldb/get-page @conn "dest")))]
      (is (= (:db/id asset) (:db/id (:block/link pasted))))
      (is (empty? (:block/_parent pasted)))
      (is (= [(:db/id child)] (mapv :db/id (:block/_parent (:block/link pasted)))))
      (is (= "note" (:block/title note)))
      (is (= 1 (count (d/datoms @conn :avet :block/title "annotation")))))))

(deftest paste-preserves-untitled-target-asset
  (doseq [cut? [false true]]
    (let [{:keys [conn asset target]} (asset-paste-fixture)
          clipboard (clipboard-asset-block asset)
          target-uuid (:block/uuid target)]
      (d/transact! conn [{:db/id (:db/id target)
                         :block/title ""
                         :block/tags :logseq.class/Asset
                         :logseq.property.asset/type "png"
                         :logseq.property.asset/checksum "image"
                         :logseq.property.asset/size 10}])
      (when cut? (outliner-core/delete-blocks! conn [asset] {}))
      (outliner-core/insert-blocks! conn [clipboard] (d/entity @conn [:block/uuid target-uuid])
                                    {:sibling? true :outliner-op :paste
                                     :keep-uuid? cut? :replace-empty-target? true})
      (let [preserved (d/entity @conn [:block/uuid target-uuid])]
        (is (= "png" (:logseq.property.asset/type preserved)))
        (is (= "" (:block/title preserved)))
        (is (nil? (:block/link preserved)))
        (is (= ["" "report"] (page-child-titles @conn "dest")))))))

(deftest paste-asset-rejects-missing-source
  (let [{:keys [conn asset target]} (asset-paste-fixture)
        clipboard (clipboard-asset-block asset)]
    (outliner-core/delete-blocks! conn [asset] {})
    (let [before @conn]
      (is (thrown-with-msg? js/Error #"Cannot paste a missing asset"
                            (outliner-core/insert-blocks! conn [clipboard] target
                                                          {:sibling? true :outliner-op :paste})))
      (is (identical? before @conn)))))

(deftest paste-asset-rejects-embedding-an-ancestor
  (let [{:keys [conn asset child]} (asset-paste-fixture)
        before @conn]
    (is (thrown-with-msg? js/Error #"Cannot embed an asset inside itself"
                          (outliner-core/insert-blocks! conn [(clipboard-asset-block asset)] child
                                                        {:sibling? true :outliner-op :paste})))
    (is (identical? before @conn))))
