(ns frontend.worker.handler.property-test
  (:require [cljs.test :refer [async deftest is testing]]
            [datascript.core :as d]
            [frontend.worker.handler.property :as worker-property]
            [logseq.db.common.entity-plus :as entity-plus]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.frontend.schema :as db-schema]
            [logseq.db.sqlite.create-graph :as sqlite-create-graph]
            [logseq.db :as ldb]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.property :as outliner-property]
            [promesa.core :as p]))

(deftest property-node-selector-data-prepares-class-options-and-initial-choices
  (async done
    (let [conn (d/create-conn db-schema/schema)
          page-uuid #uuid "11111111-1111-1111-1111-111111111111"]
      (d/transact! conn (sqlite-create-graph/build-db-initial-data "{}"))
      (d/transact! conn [{:db/id -1
                          :db/ident :user.class/Topic
                          :block/title "Topic"
                          :block/name "topic"
                          :block/tags :logseq.class/Tag
                          :logseq.property.class/extends :logseq.class/Tag}
                         {:block/title "Page A"
                          :block/name "page-a"
                          :block/uuid page-uuid
                          :block/tags -1}])
      (->
       (p/let [topic-class (select-keys (d/entity @conn :user.class/Topic)
                                        [:db/id :db/ident :block/title])
               topic-class-id (:db/id topic-class)
               property {:db/ident :block/tags
                         :logseq.property/type :node
                         :logseq.property/classes [topic-class]}
               data (worker-property/property-node-selector-data
                     @conn
                     {:property property
                      :block {:db/id (:db/id (d/entity @conn [:block/uuid page-uuid]))}})]
         (is (some #(= :user.class/Topic (:db/ident %)) (:all-classes data)))
         (is (not-any? #(= :logseq.class/Root (:db/ident %)) (:class-options data)))
         (is (contains? (:structured-children-by-class-id data) topic-class-id))
         (is (some #(= :logseq.class/Tag (:db/ident %))
                   (get (:extends-by-class-id data) topic-class-id)))
         (is (= ["Page A"] (map :block/title (:initial-choices data)))))
       (p/catch
        (fn [error]
          (is false (str error))))
       (p/finally done)))))

(deftest property-node-selector-hydrates-selected-out-of-scope-nodes
  (doseq [cardinality [:db.cardinality/one :db.cardinality/many]
          wrapped? [false true]]
    (let [conn (d/create-conn
                (assoc db-schema/schema :user.property/subjects
                       {:db/valueType :db.type/ref :db/cardinality cardinality}))
          reference-uuid #uuid "11111111-1111-1111-1111-111111111111"
          selected-uuid #uuid "22222222-2222-2222-2222-222222222222"
          host-uuid #uuid "33333333-3333-3333-3333-333333333333"]
      (d/transact! conn (sqlite-create-graph/build-db-initial-data "{}"))
      (d/transact! conn [{:db/id -1 :db/ident :user.class/Subject
                          :block/title "Subject" :block/tags :logseq.class/Tag}
                         {:db/id -2 :db/ident :user.property/subjects
                          :block/title "Subjects" :block/tags :logseq.class/Property
                          :logseq.property/type :node :db/valueType :db.type/ref
                          :db/cardinality cardinality :logseq.property/classes -1}
                         {:db/id -3 :block/uuid reference-uuid
                          :block/title "Named page" :block/name "named page"
                          :block/tags :logseq.class/Page}
                         {:db/id -4 :block/uuid selected-uuid
                          :block/title (str "Read [[" reference-uuid "]]")
                          :block/refs -3 :block/tags -1}
                         {:db/id -5 :block/title (str selected-uuid)
                          :logseq.property/created-from-property -2}
                         {:db/id -6 :block/uuid host-uuid
                          :block/title "Host" :block/name "host"
                          :block/tags :logseq.class/Page
                          :user.property/subjects (if wrapped? -5 -4)}])
      (let [selected-id (:db/id (d/entity @conn [:block/uuid selected-uuid]))
            host-id (:db/id (d/entity @conn [:block/uuid host-uuid]))
            property {:db/ident :user.property/subjects
                      :logseq.property/type :node
                      :logseq.property/classes [(d/entity @conn :user.class/Subject)]}
            load-choices #(worker-property/property-node-selector-data
                           @conn {:property property :block {:db/id host-id}})]
        (d/transact! conn [[:db/retract selected-id :block/tags :user.class/Subject]])
        (let [choices (:selected-nodes (load-choices))]
          (is (= [selected-id] (map #(get-in % [:value :db/id]) choices)))
          (is (= ["Read [[Named page]]"] (map :label choices)))
          (is (empty? (:initial-choices (load-choices)))))
        (d/transact! conn [[:db.fn/retractAttribute host-id :user.property/subjects]])
        (is (= [] (:selected-nodes (load-choices))))
        (d/transact! conn [[:db/add host-id :user.property/subjects :logseq.property/empty-placeholder]])
        (is (= [] (:selected-nodes (load-choices))))))))

(deftest property-node-selector-data-extends-options-exclude-root-tag
  (let [conn (d/create-conn db-schema/schema)]
    (d/transact! conn (sqlite-create-graph/build-db-initial-data "{}"))
    (d/transact! conn [{:db/id -1
                        :db/ident :user.class/Topic
                        :block/title "Topic"
                        :block/name "topic"
                        :block/tags :logseq.class/Tag
                        :logseq.property.class/extends :logseq.class/Root}
                       {:db/id -2
                        :db/ident :user.class/Parent
                        :block/title "Parent"
                        :block/name "parent"
                        :block/tags :logseq.class/Tag
                        :logseq.property.class/extends :logseq.class/Root}
                       {:db/ident :user.class/Child
                        :block/title "Child"
                        :block/name "child"
                        :block/tags :logseq.class/Tag
                        :logseq.property.class/extends -1}])
    (let [topic (d/entity @conn :user.class/Topic)
          child-id (:db/id (d/entity @conn :user.class/Child))
          parent-id (:db/id (d/entity @conn :user.class/Parent))
          data (worker-property/property-node-selector-data
                @conn
                {:property (select-keys (d/entity @conn :logseq.property.class/extends)
                                        [:db/id :db/ident :logseq.property/type])
                 :block {:db/id (:db/id topic)}})]
      (is (= {(:db/id topic) [child-id]} (:structured-children-by-class-id data))
          "Only the edited tag needs its descendants for cycle prevention")
      (is (some #(= :logseq.class/Root (:db/ident %)) (get-in data [:extends-by-class-id parent-id]))
          "Other tags still include their ancestors")
      (is (some #(= :user.class/Parent (:db/ident %)) (:extends-class-options data))
          "Other tags are still offered as parents")
      (is (not-any? #(= :logseq.class/Root (:db/ident %)) (:extends-class-options data))
          "Root Tag is the implicit parent and is not a choice in the Extends select"))))

(defn- display-property-ids
  [result]
  {:full (set (map :property-id (:full-properties result)))
   :hidden (set (map :property-id (:hidden-properties result)))})

(deftest display-properties-hides-hide-by-default-properties-on-nodes
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:keywords {:logseq.property/type :default
                                       :logseq.property/hide? true}
                            :author {:logseq.property/type :default}}
               :pages-and-blocks [{:page {:block/title "Work"
                                          :build/properties {:keywords "clojure"
                                                             :author "Ada"}}}]})
        page (db-test/find-page-by-title @conn "Work")
        {:keys [full hidden]} (display-property-ids
                               (worker-property/display-properties @conn page {:page-title? true} false))]
    (testing "hide-by-default still hides the property on nodes that use it"
      (is (contains? hidden :user.property/keywords))
      (is (not (contains? full :user.property/keywords))))
    (testing "visible properties still appear on the node"
      (is (contains? full :user.property/author))
      (is (not (contains? hidden :user.property/author))))))

(deftest display-properties-hides-hide-by-default-when-empty-properties-are-hidden
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:keywords {:logseq.property/type :default
                                       :logseq.property/hide? true}}
               :pages-and-blocks [{:page {:block/title "Work"
                                          :build/properties {:keywords "clojure"}}}]})
        page (db-test/find-page-by-title @conn "Work")
        {:keys [full hidden]} (display-property-ids
                               (worker-property/display-properties
                                @conn page {:page-title? true
                                            :state-hide-empty-properties? true}
                                false))]
    (is (contains? hidden :user.property/keywords)
        "Hide by default still hides valued properties when empty properties are globally hidden")
    (is (not (contains? full :user.property/keywords)))))

(deftest display-properties-of-a-stored-block-leaves-out-recycled-values
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:node {:logseq.property/type :node}
                            :nodes {:logseq.property/type :node
                                    :db/cardinality :db.cardinality/many}}
               :pages-and-blocks [{:page {:block/title "target"}}
                                  {:page {:block/title "kept"}}
                                  {:page {:block/title "page"
                                          :build/properties {:node [:build/page {:block/title "target"}]
                                                             :nodes #{[:build/page {:block/title "target"}]
                                                                      [:build/page {:block/title "kept"}]}}}}]})
        target (db-test/find-page-by-title @conn "target")
        kept (db-test/find-page-by-title @conn "kept")
        page-id (:db/id (db-test/find-page-by-title @conn "page"))
        display #(worker-property/display-properties @conn (d/entity @conn page-id) {:page-title? true} false)
        full-values (fn [result property-id]
                      (some #(when (= property-id (:property-id %)) (:value %)) (:full-properties result)))]
    (is (= (:db/id target) (:db/id (full-values (display) :user.property/node))))
    (d/transact! conn [[:db/add (:db/id target) :logseq.property/deleted-at 1]])
    (let [result (display)]
      (is (not-any? #(= :user.property/node (:property-id %)) (:full-properties result))
          "a property whose only value is recycled is left out")
      (is (= #{(:db/id kept)} (set (map :db/id (full-values result :user.property/nodes))))
          "a recycled value is left out of a property's other values"))))

(deftest display-property-map-reflects-default-value-entity-updates
  (let [conn (d/create-conn db-schema/schema)]
    (d/transact! conn (sqlite-create-graph/build-db-initial-data "{}"))
    (d/transact! conn [{:db/ident :user.property/color
                        :block/uuid (random-uuid)
                        :block/title "Color"
                        :block/tags :logseq.class/Property
                        :logseq.property/type :default}
                       {:db/ident :user.property/color.red
                        :block/uuid (random-uuid)
                        :block/title "Red"
                        :block/closed-value-property :user.property/color}
                       [:db/add :user.property/color
                        :logseq.property/default-value
                        :user.property/color.red]])
    (let [before (worker-property/display-property-map @conn :user.property/color)]
      (d/transact! conn [[:db/add :user.property/color.red :block/title "Crimson"]])
      (let [after (worker-property/display-property-map @conn :user.property/color)]
        (is (= "Red" (get-in before [:logseq.property/default-value :block/title])))
        (is (= "Crimson" (get-in after [:logseq.property/default-value :block/title])))))))

(defn- positioned-idents
  [db block-id position]
  (set (map :db/ident (worker-property/block-positioned-properties db block-id position))))

(deftest task-tag-only-positions-default-status
  (let [conn (db-test/create-conn-with-blocks
              [{:page {:block/title "page"}
                :blocks [{:block/title "task only"
                          :build/tags [:logseq.class/Task]}
                         {:block/title "task doing"
                          :build/tags [:logseq.class/Task]
                          :build/properties {:logseq.property/status :logseq.property/status.doing}}
                         {:block/title "plain"}]}])
        db @conn
        task-only (db-test/find-block-by-content db "task only")
        task-doing (db-test/find-block-by-content db "task doing")
        plain (db-test/find-block-by-content db "plain")]
    (testing "tagging only #Task still positions the class default status"
      (is (contains? (positioned-idents db (:db/id task-only) :block-left)
                     :logseq.property/status))
      (is (nil? (worker-property/entity-direct-value db task-only :logseq.property/status))
          "Status is resolved from the property default, not a written datom"))
    (testing "explicit status still positions"
      (is (contains? (positioned-idents db (:db/id task-doing) :block-left)
                     :logseq.property/status))
      (is (some? (worker-property/entity-direct-value db task-doing :logseq.property/status))))
    (testing "unset priority stays hidden because it has no default"
      (is (not (contains? (positioned-idents db (:db/id task-only) :block-left)
                          :logseq.property/priority))))
    (testing "No priority writes empty-placeholder and still positions the dashed chip"
      (d/transact! conn [{:db/id (:db/id plain)
                          :logseq.property/priority :logseq.property/empty-placeholder}])
      (is (contains? (positioned-idents @conn (:db/id plain) :block-left)
                     :logseq.property/priority)))
    (testing "untagged blocks do not get a status icon"
      (is (not (contains? (positioned-idents db (:db/id plain) :block-left)
                          :logseq.property/status))))
    (testing "removing the default hides empty status again"
      (d/transact! conn [[:db/retract :logseq.property/status :logseq.property/default-value]])
      (is (not (contains? (positioned-idents @conn (:db/id task-only) :block-left)
                          :logseq.property/status))))))

(deftest class-declared-property-defaults-apply-only-to-members
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:SubTask {:build/class-extends #{:logseq.class/Task}}}
               :pages-and-blocks
               [{:page {:block/title "page"}
                 :blocks [{:block/title "task only"
                           :build/tags [:logseq.class/Task]}
                          {:block/title "sub task"
                           :build/tags [:SubTask]}
                          {:block/title "plain"}]}]})
        db @conn
        task-block (db-test/find-block-by-content db "task only")
        sub-task-block (db-test/find-block-by-content db "sub task")
        plain-block (db-test/find-block-by-content db "plain")]
    (testing "entity lookup resolves the class default for Task members"
      (is (= :logseq.property/status.todo
             (:db/ident (entity-plus/lookup-kv-then-entity task-block :logseq.property/status))))
      (is (= :logseq.property/status.todo
             (:db/ident (entity-plus/lookup-kv-then-entity sub-task-block :logseq.property/status)))
          "Class ancestors count: a subclass member also gets the class default"))
    (testing "non-member blocks do not get the status default"
      (is (nil? (entity-plus/lookup-kv-then-entity plain-block :logseq.property/status))))
    (testing "block-class-property-idents reflects class membership"
      (is (contains? (worker-property/block-class-property-idents db task-block)
                     :logseq.property/status))
      (is (contains? (worker-property/block-class-property-idents db sub-task-block)
                     :logseq.property/status))
      (is (not (contains? (worker-property/block-class-property-idents db plain-block)
                          :logseq.property/status))))
    (testing "property-plain-map flags class-declared properties"
      (is (true? (:block.temp/class-declared?
                  (worker-property/property-plain-map db (d/entity db :logseq.property/status)))))
      (is (false? (:block.temp/class-declared?
                   (worker-property/property-plain-map db (d/entity db :logseq.property.repeat/recur-unit))))
          "A property declared by no class keeps its global default flag off"))))

(deftest get-class-properties-keeps-closed-values-for-icons
  (let [conn (db-test/create-conn-with-blocks
              {:properties
               {:my-status {:logseq.property/type :default
                            :build/closed-values
                            [{:value "Todo"  :uuid (random-uuid)
                              :icon {:type :tabler-icon :id "circle"}}
                             {:value "Doing" :uuid (random-uuid)
                              :icon {:type :tabler-icon :id "circle-half"}}]}
                :note {:logseq.property/type :default}}
               :classes {:MyTask {:build/class-properties [:my-status :note]}}
               :pages-and-blocks
               [{:page {:block/title "Page"}
                 :blocks [{:block/title "task1"
                           :build/tags [:MyTask]
                           :build/properties {:my-status "Doing"}}]}]})
        db @conn
        class (d/entity db :user.class/MyTask)
        properties (worker-property/get-class-properties db class)
        by-ident (into {} (map (juxt :db/ident identity)) properties)
        status (get by-ident :user.property/my-status)
        note (get by-ident :user.property/note)]

    (testing "closed values survive the worker boundary"
      (is (some? status) "The tag's property is returned")
      (is (= #{"Todo" "Doing"}
             (set (map :block/title (:property/closed-values status))))
          "Closed values are attached, which is what gates the icon render path in select-item"))

    (testing "each closed value keeps its icon"
      (is (= #{"circle" "circle-half"}
             (set (map #(get-in % [:logseq.property/icon :id])
                       (:property/closed-values status))))
          "Without the icon the tag table falls back to plain text (issue #1173)"))

    (testing "properties without closed values are unchanged"
      (is (some? note))
      (is (not (contains? note :property/closed-values))
          "Plain properties keep their existing map shape"))))

(def ^:private status-choice-titles
  #{"Backlog" "Todo" "Doing" "In Review" "Done" "Canceled"})

(deftest property-closed-values-include-every-status-choice
  (let [conn (db-test/create-conn)
        db @conn
        reverse-titles (set (map :block/title
                                 (db-property/get-closed-property-values db :logseq.property/status)))
        display (worker-property/display-property-map db :logseq.property/status)
        class-props (worker-property/get-class-properties db (d/entity db :logseq.class/Task))
        task-status (some #(when (= :logseq.property/status (:db/ident %)) %) class-props)]
    (testing "reverse lookup is the complete set"
      (is (= status-choice-titles reverse-titles)))
    (testing "display-property-map used by use-block snapshots is complete"
      (is (= status-choice-titles
             (set (map :block/title (:property/closed-values display)))))
      (is (every? :db/ident (:property/closed-values display)))
      (is (every? #(get-in % [:logseq.property/icon :id])
                  (:property/closed-values display))
          "Icons must survive so tag tables do not regress #1173"))
    (testing "Task class properties used by tag tables are complete"
      (is (= status-choice-titles
             (set (map :block/title (:property/closed-values task-status)))))
      (is (every? #(get-in % [:logseq.property/icon :id])
                  (:property/closed-values task-status))))))

(deftest property-closed-values-keep-choice-classes-for-scoped-tags
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:t1 {:build/class-properties [:priority]}
                         :t2 {}}
               :properties {:priority {:logseq.property/type :default}}
               :pages-and-blocks
               [{:page {:block/title "page1"}
                 :blocks [{:block/title "b1" :build/tags [:t1]}
                          {:block/title "b2" :build/tags [:t2]}]}]})
        t1 (:db/id (d/entity @conn :user.class/t1))
        _ (outliner-property/upsert-closed-value! conn :user.property/priority
                                                  {:value "P1"
                                                   :scoped-class-id t1})
        db @conn
        closed (worker-property/property-closed-values db (d/entity db :user.property/priority))
        p1 (first closed)]
    (is (= ["P1"] (map :block/title closed)))
    (is (= [t1] (map :db/id (:logseq.property/choice-classes p1)))
        "Scoped tag ids must survive flattening so other tags do not see this choice")))

(deftest pull-default-value-property-rejects-virtual-closed-values-attr
  (let [conn (d/create-conn db-schema/schema)
        _ (d/transact! conn (sqlite-create-graph/build-db-initial-data "{}"))
        db @conn]
    (is (some? (d/entity db :logseq.property/default-value)))
    (is (thrown-with-msg?
         js/Error
         #"db\.type/ref"
         (d/pull db '[* {:property/closed-values [*]}] :logseq.property/default-value))
        "The default-value config used to pull this virtual attr and the submenu never rendered.")
    (is (= :logseq.property/default-value
           (:db/ident (d/pull db '[*] :logseq.property/default-value)))
        "A wildcard pull still loads the built-in default-value property.")))

(deftest get-all-classes-serializes-alias-titles
  (let [conn (d/create-conn db-schema/schema)
        class-uuid #uuid "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        alias-uuid #uuid "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"]
    (d/transact! conn (sqlite-create-graph/build-db-initial-data "{}"))
    (d/transact! conn [{:db/id -1
                        :db/ident :user.class/ExampleTag
                        :block/title "Example Tag"
                        :block/name "example tag"
                        :block/uuid class-uuid
                        :block/tags :logseq.class/Tag
                        :block/alias [-2]}
                       {:db/id -2
                        :block/title "ET"
                        :block/name "et"
                        :block/uuid alias-uuid
                        :block/tags :logseq.class/Page}])
    (let [example (->> (worker-property/get-all-classes @conn {:except-root-class? true})
                       (some #(when (= "Example Tag" (:block/title %)) %)))
          alias (first (:block/alias example))
          roundtrip (-> example
                        ldb/write-transit-str
                        ldb/read-transit-str
                        :block/alias
                        first)]
      (is (= alias-uuid (:block/uuid alias)))
      (is (= "ET" (:block/title alias)))
      (is (= "ET" (:block/title roundtrip))
          "Alias titles must survive worker transit so # completion can match them"))))
