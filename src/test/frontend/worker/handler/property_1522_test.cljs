(ns frontend.worker.handler.property-1522-test
  "logseq/db-test#1522: opening the picker of a :node property on a large
  graph must not cost time per class or per node of the graph."
  (:require [cljs.test :refer [deftest is]]
            [datascript.core :as d]
            [frontend.worker.handler.property :as worker-property]
            [frontend.worker.plain-value :as worker-plain]
            [logseq.db :as ldb]
            [logseq.db.frontend.class :as db-class]
            [logseq.db.frontend.schema :as db-schema]
            [logseq.db.sqlite.create-graph :as sqlite-create-graph]))

(def ^:private class-count 300)
(def ^:private page-count 3000)
(def ^:private object-count 8000)

(defn- large-graph-conn
  []
  (let [conn (d/create-conn db-schema/schema)]
    (d/transact! conn (sqlite-create-graph/build-db-initial-data "{}"))
    (d/transact! conn
                 (vec
                  (for [i (range class-count)]
                    {:db/ident (keyword "user.class" (str "C" i))
                     :block/uuid (random-uuid)
                     :block/title (str "Class " i)
                     :block/name (str "class " i)
                     :block/tags :logseq.class/Tag
                     :logseq.property.class/extends (if (and (pos? i) (zero? (mod i 3)))
                                                      (keyword "user.class" (str "C" (dec i)))
                                                      :logseq.class/Root)})))
    (d/transact! conn [{:db/ident :user.property/up
                        :block/uuid (random-uuid)
                        :block/title "UP"
                        :block/name "up"
                        :block/tags :logseq.class/Property
                        :logseq.property/type :node
                        :db/valueType :db.type/ref
                        :db/cardinality :db.cardinality/many}])
    (d/transact! conn
                 (vec
                  (for [i (range page-count)]
                    {:block/uuid (random-uuid)
                     :block/title (str "Page " i)
                     :block/name (str "page " i)
                     :block/tags [:logseq.class/Page
                                  (keyword "user.class" (str "C" (mod i class-count)))]})))
    (let [page-ids (vec (map :e (d/datoms @conn :avet :block/tags
                                          (:db/id (d/entity @conn :logseq.class/Page)))))]
      (d/transact! conn
                   (vec
                    (for [i (range object-count)]
                      {:block/uuid (random-uuid)
                       :block/title (str "Object " i)
                       :block/name (str "object " i)
                       :block/tags [(keyword "user.class" (str "C" (mod i class-count)))
                                    :logseq.class/Page]
                       :user.property/up (nth page-ids (mod i (count page-ids)))}))))
    conn))

(deftest node-property-selector-data-work-does-not-grow-with-graph
  (let [conn (large-graph-conn)
        db @conn
        property (d/entity db :user.property/up)
        option {:property {:db/id (:db/id property)
                           :db/ident :user.property/up
                           :logseq.property/type :node}
                :block {:db/id (:e (first (d/datoms db :avet :user.property/up)))}}
        tag-summaries (volatile! 0)
        structured-children-queries (volatile! 0)
        attribute-value->plain worker-plain/attribute-value->plain
        get-structured-children db-class/get-structured-children
        result (with-redefs [worker-plain/attribute-value->plain
                             (fn [db attr value]
                               (when (= :block/tags attr) (vswap! tag-summaries inc))
                               (attribute-value->plain db attr value))
                             db-class/get-structured-children
                             (fn [db class-id]
                               (vswap! structured-children-queries inc)
                               (get-structured-children db class-id))]
                 (worker-property/property-node-selector-data db option))
        choices (map :value (:initial-choices result))
        expected-tags (fn [choice] (map :v (d/datoms db :eavt (:db/id choice) :block/tags)))]
    (is (<= page-count (count choices)) "Every referenced page is a choice")
    (is (not-any? #(ldb/hidden? (d/entity db (:db/id %))) choices)
        "Internal favorites, views and other hidden pages are never offered")
    (is (every? #(= (expected-tags %) (map :db/id (:block/tags %))) choices)
        "Every choice keeps its own tags in order")
    (is (= (count (set (mapcat expected-tags choices))) @tag-summaries)
        "Each distinct tag is summarized once")
    (is (zero? @structured-children-queries)
        "A property without classes queries no class descendants")
    (let [last-ref (last (d/datoms db :avet :user.property/up))
          hydrated (volatile! 0)
          forward-map worker-plain/entity-forward-map
          limited (with-redefs [worker-plain/entity-forward-map
                                (fn [db entity opts]
                                  (vswap! hydrated inc)
                                  (forward-map db entity opts))]
                    (worker-property/property-node-selector-data
                     db (assoc option :node-limit 20 :block {:db/id (:e last-ref)})))
          ids (map (comp :db/id :value) (:initial-choices limited))]
      (is (= 20 (count (distinct ids))) "Include the selected page even when it falls outside the first 20 suggestions")
      (is (not-any? #(ldb/hidden? (d/entity db %)) ids)
          "Filter hidden pages before filling the suggestion window")
      (is (= [(:v last-ref)] (filter #{(:v last-ref)} ids)))
      (is (<= @hydrated 21) "Only hydrate the window and the selection")
      (is (nil? (:all-classes limited)) "Unscoped node pickers need no class hierarchy"))))

(deftest scoped-node-selector-limits-visible-objects-before-hydration
  (let [conn (d/create-conn db-schema/schema)
        levels [:user.class/A :user.class/B :user.class/C :user.class/D :user.class/E]]
    (d/transact! conn (sqlite-create-graph/build-db-initial-data "{}"))
    (d/transact! conn
                 (mapv (fn [ident parent]
                         {:db/ident ident :block/title (name ident) :block/uuid (random-uuid)
                          :block/tags :logseq.class/Tag :logseq.property.class/extends parent})
                       levels (cons :logseq.class/Root levels)))
    (d/transact! conn [{:db/ident :user.property/deep
                        :block/title "Deep" :block/tags :logseq.class/Property
                        :db/valueType :db.type/ref :db/cardinality :db.cardinality/many
                        :logseq.property/type :node :logseq.property/classes :user.class/A}
                       {:block/title "Hidden" :logseq.property/hide? true :block/tags :user.class/A}
                       {:block/title "Overlap" :block/tags [:user.class/A :user.class/E]}
                       {:db/ident :user.class/Outside :block/title "Outside" :block/tags :logseq.class/Tag
                        :logseq.property.class/extends :logseq.class/Root}
                       {:db/id -1 :block/title "Selected" :block/uuid (random-uuid) :block/tags :user.class/Outside}
                       {:db/ident :user.class/Host :block/title "Host" :user.property/deep -1}])
    (d/transact! conn (mapv (fn [i] {:block/title (str "Leaf " i) :block/tags :user.class/E
                                     :block/uuid (random-uuid)}) (range 200)))
    (let [db @conn
          root (d/entity db :user.class/A)
          option {:block {:db/id (:db/id (d/entity db :user.class/Host))}
                  :property {:db/ident :user.property/deep :logseq.property/type :node
                             :logseq.property/classes [root]}
                  :node-limit 20}
          reads (volatile! 0)
          forward-map worker-plain/entity-forward-map
          data (with-redefs [worker-plain/entity-forward-map
                             (fn [db entity opts]
                               (vswap! reads inc)
                               (forward-map db entity opts))]
                 (worker-property/property-node-selector-data db option))
          titles (map :block/title (:initial-choices data))]
      (is (= 20 (count (distinct titles))))
      (is (= "Overlap" (first titles)))
      (is (= "Leaf 18" (last titles)))
      (is (= 21 @reads) "Hydrate one window and the selected node")
      (is (= ["Selected"] (map :label (:selected-nodes data))))
      (is (= (set (rest levels))
             (set (map #(:db/ident (d/entity db %))
                       (get-in data [:structured-children-by-class-id (:db/id root)])))))
      (is (= (set levels) (set (map :db/ident (:all-classes data)))))
      (let [root-option (assoc-in option [:property :logseq.property/classes] [(d/entity db :logseq.class/Root)])
            root-data (worker-property/property-node-selector-data db root-option)]
        (is (= ["Selected"] (map :label (:initial-choices root-data)))
            "Root alone suggests previous values instead of all tagged objects"))
      (is (= 100 (count (:initial-choices (worker-property/property-node-selector-data
                                          db (assoc option :node-limit 100)))))))))
