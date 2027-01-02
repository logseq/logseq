(ns logseq.outliner.property-value-blocks-review-test
  "Text value blocks and choices: who holds a value block, what happens to it
  when it's replaced, and what a value that matches no choice does."
  (:require [logseq.test-text :refer [sample]]
            [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [logseq.db.common.view :as db-view]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.frontend.validate :as db-validate]
            [logseq.db.test.helper :as db-test]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.property :as outliner-property]
            [logseq.outliner.recycle :as recycle]))

(defn- block-uuid
  [db title]
  (:block/uuid (db-test/find-block-by-content db title)))

(defn- block-value
  [db title property-id]
  (get (d/entity db [:block/uuid (block-uuid db title)]) property-id))

(defn- value-blocks-by-holders
  "The value blocks of `property-id` as [content number-of-nodes-holding-it]"
  [db property-id]
  (let [property (d/entity db property-id)]
    (->> (d/datoms db :avet :logseq.property/created-from-property (:db/id property))
         (map #(d/entity db (:e %)))
         (map (fn [value]
                [(db-property/property-value-content value)
                 (count (d/datoms db :avet property-id (:db/id value)))]))
         frequencies)))

(deftest add-existing-values-to-closed-values-converts-every-copy
  (testing "Each node holding the text of a value that becomes a choice holds the choice"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:color {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "A")} {:block/title (sample "B")} {:block/title (sample "C")}]}]})]
      (doseq [[title value] [[(sample "A") "red"] [(sample "B") "red"] [(sample "C") "blue"]]]
        (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn title)] :user.property/color value))
      ;; The Add choice popup lists get-property-values, one entry per label
      (let [values (db-view/get-property-values @conn :user.property/color {})]
        (outliner-property/add-existing-values-to-closed-values!
         conn :user.property/color (map (comp :block/uuid :value) values)))
      (let [choice-ids (set (map :db/id (:block/_closed-value-property (d/entity @conn :user.property/color))))]
        (is (= 2 (count choice-ids)))
        (doseq [title [(sample "A") (sample "B") (sample "C")]]
          (is (contains? choice-ids (:db/id (block-value @conn title :user.property/color)))
              (str title " holds a choice"))))
      (is (= "red" (db-property/property-value-content (block-value @conn (sample "B") :user.property/color))))
      (is (= {["red" 2] 1 ["blue" 1] 1} (value-blocks-by-holders @conn :user.property/color))
          "The other copy of red is deleted")
      (is (empty? (:errors (db-validate/validate-local-db! @conn))))))

  (testing "A node holding the text of a choice that already exists holds that choice"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:color {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "A")} {:block/title (sample "B")}]}]})]
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn (sample "A"))] :user.property/color "red")
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn (sample "B"))] :user.property/color "blue")
      ;; Simulate an imported graph with an existing choice and unconverted values.
      (let [property (d/entity @conn :user.property/color)
            choice (outliner-property/create-property-text-block!
                    conn nil :user.property/color "red" {})]
        (d/transact! conn [[:db/add [:block/uuid choice] :block/closed-value-property (:db/id property)]])
        (is (not= choice (:block/uuid (block-value @conn (sample "A") :user.property/color)))))
      ;; The popup leaves out the values whose label is already a choice
      (outliner-property/add-existing-values-to-closed-values!
       conn :user.property/color [(:block/uuid (block-value @conn (sample "B") :user.property/color))])
      (let [choices (:block/_closed-value-property (d/entity @conn :user.property/color))
            choice-ids (set (map :db/id choices))]
        (is (= #{"red" "blue"} (set (map db-property/property-value-content choices))))
        (is (contains? choice-ids (:db/id (block-value @conn (sample "A") :user.property/color)))
            "A holds the red choice")
        (is (= "red" (db-property/property-value-content (block-value @conn (sample "A") :user.property/color)))))
      (is (empty? (:errors (db-validate/validate-local-db! @conn)))))))

(deftest batch-set-property-with-another-node-text-value-copies-it
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:color {:logseq.property/type :default}}
               :pages-and-blocks [{:page {:block/title (sample "page1")}
                                   :blocks [{:block/title (sample "A")} {:block/title (sample "X")} {:block/title (sample "Y")} {:block/title (sample "Z")}]}]})
        value-of #(block-value @conn % :user.property/color)]
    (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn (sample "A"))] :user.property/color "red")
    ;; Batch editing lists get-property-values and passes the chosen value's id
    (let [red-id (-> (db-view/get-property-values @conn :user.property/color {}) first :value :db/id)]
      (outliner-property/batch-set-property! conn [(block-uuid @conn (sample "X")) (block-uuid @conn (sample "Y"))]
                                             :user.property/color red-id {:entity-id? true})
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn (sample "Z"))] :user.property/color red-id)
      (testing "Each node gets a value block of its own with the same text"
        (doseq [title [(sample "X") (sample "Y") (sample "Z")]]
          (is (= "red" (db-property/property-value-content (value-of title))))
          (is (not= red-id (:db/id (value-of title))))
          (is (= (block-uuid @conn title) (:block/uuid (:block/parent (value-of title))))))
        (is (= red-id (:db/id (value-of (sample "A"))))))
      (testing "Setting a node's own value block again keeps it"
        (outliner-property/batch-set-property! conn [(block-uuid @conn (sample "A"))] :user.property/color red-id {:entity-id? true})
        (is (= red-id (:db/id (value-of (sample "A")))))))
    (testing "Deleting the node whose value was picked keeps the other nodes' values"
      (outliner-core/delete-blocks! conn [(d/entity @conn [:block/uuid (block-uuid @conn (sample "A"))])] {})
      (doseq [title [(sample "X") (sample "Y") (sample "Z")]]
        (is (= "red" (some-> (value-of title) db-property/property-value-content)))))))

(deftest set-block-property-with-no-matching-choice-is-refused
  (testing "Status"
    (let [conn (db-test/create-conn-with-blocks
                [{:page {:block/title (sample "page1")}
                  :blocks [{:block/title "task"}]}])
          task-uuid (block-uuid @conn "task")
          task #(d/entity @conn [:block/uuid task-uuid])]
      (outliner-property/batch-set-property! conn [task-uuid] :logseq.property/status :logseq.property/status.doing)
      (is (thrown-with-msg? js/Error #"Invalid choice"
                            (outliner-property/set-block-property! conn [:block/uuid task-uuid] :logseq.property/status "Finished")))
      (is (= :logseq.property/status.doing (:db/ident (:logseq.property/status (task)))))
      (is (= #{:logseq.class/Task} (set (map :db/ident (:block/tags (task))))))))

  (testing "A user property with choices"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:color {:logseq.property/type :default
                                      :build/closed-values [{:value "red" :uuid (random-uuid)}
                                                            {:value "blue" :uuid (random-uuid)}]}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "b1")}]}]})
          b1-uuid (block-uuid @conn (sample "b1"))]
      (outliner-property/set-block-property! conn [:block/uuid b1-uuid] :user.property/color "red")
      (is (thrown-with-msg? js/Error #"Invalid choice"
                            (outliner-property/set-block-property! conn [:block/uuid b1-uuid] :user.property/color "green")))
      (is (= "red" (db-property/property-value-content (block-value @conn (sample "b1") :user.property/color))))
      (testing "and nil still removes the value"
        (outliner-property/set-block-property! conn [:block/uuid b1-uuid] :user.property/color nil)
        (is (nil? (block-value @conn (sample "b1") :user.property/color)))))))

(deftest recycled-choice-ids-cannot-replace-active-choices
  (doseq [[t stale active] [[:default "red" "green"] [:number 10 20]]]
    (let [k :user.property/color
          conn (db-test/create-conn-with-blocks
                {:properties {:color {:logseq.property/type t}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")} :blocks [{:block/title (sample "A")}]}]})
          a (block-uuid @conn (sample "A"))]
      (doseq [value [stale active]]
        (outliner-property/upsert-closed-value! conn k {:value value}))
      (let [choice (db-property/get-closed-value-entity-by-name @conn k stale)
            stale-id (:db/id choice)]
        (d/transact! conn (recycle/recycle-blocks-tx-data @conn [choice] {}))
        (outliner-property/set-block-property! conn a k active)
        (is (thrown-with-msg? js/Error #"Invalid choice"
                              (outliner-property/set-block-property! conn a k stale-id)))
        (is (thrown-with-msg? js/Error #"Invalid choice"
                              (outliner-property/batch-set-property! conn [a] k stale-id {:entity-id? true})))
        (is (= active (db-property/property-value-content (block-value @conn (sample "A") k))))
        (is (empty? (:errors (db-validate/validate-local-db! @conn))))))))

(deftest replaced-text-value-blocks-are-deleted
  (testing "batch-set-property! deletes the value block it replaces"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:note {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "b1")} {:block/title (sample "b2")}]}]})
          b1-uuid (block-uuid @conn (sample "b1"))
          b2-uuid (block-uuid @conn (sample "b2"))]
      (outliner-property/batch-set-property! conn [b1-uuid b2-uuid] :user.property/note "one")
      (outliner-property/batch-set-property! conn [b1-uuid] :user.property/note "two")
      (is (= {["one" 1] 1 ["two" 1] 1} (value-blocks-by-holders @conn :user.property/note)))
      (outliner-property/batch-set-property! conn [b1-uuid b2-uuid] :user.property/note "three")
      (is (= {["three" 1] 2} (value-blocks-by-holders @conn :user.property/note)))))

  (testing "batch-set-property! keeps a value block another node still holds"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:color {:logseq.property/type :default
                                      :build/closed-values [{:value "red" :uuid (random-uuid)}
                                                            {:value "blue" :uuid (random-uuid)}]}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "b1")} {:block/title (sample "b2")}]}]})
          b1-uuid (block-uuid @conn (sample "b1"))]
      (outliner-property/batch-set-property! conn [b1-uuid (block-uuid @conn (sample "b2"))] :user.property/color "red")
      (outliner-property/batch-set-property! conn [b1-uuid] :user.property/color "blue")
      (is (= #{"red" "blue"}
             (set (map db-property/property-value-content
                       (:block/_closed-value-property (d/entity @conn :user.property/color)))))
          "Choices are never deleted")
      (is (= "red" (db-property/property-value-content (block-value @conn (sample "b2") :user.property/color))))))

  (testing "Removing one of several values deletes its value block"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:items {:logseq.property/type :default :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "b1")}]}]})
          b1-uuid (block-uuid @conn (sample "b1"))]
      (outliner-property/batch-set-property! conn [b1-uuid] :user.property/items ["x" "y"])
      (let [x-id (some #(when (= "x" (:block/title %)) (:db/id %))
                       (block-value @conn (sample "b1") :user.property/items))]
        (outliner-property/delete-property-value! conn [:block/uuid b1-uuid] :user.property/items x-id))
      (is (= {["y" 1] 1} (value-blocks-by-holders @conn :user.property/items)))
      (is (empty? (:errors (db-validate/validate-local-db! @conn)))))))

(defn- holds-choice-with-content?
  [db title property-id content]
  (let [value (block-value db title property-id)
        choice-ids (set (map :db/id (:block/_closed-value-property (d/entity db property-id))))]
    (and (contains? choice-ids (:db/id value))
         (= content (db-property/property-value-content value)))))

(deftest upsert-closed-value-turns-existing-values-into-choices
  (testing "A text property's values become choices when it gets its first choice"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:color {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "A")} {:block/title (sample "B")} {:block/title (sample "C")}]}]})]
      (doseq [[title value] [[(sample "A") "red"] [(sample "B") "red"] [(sample "C") "blue"]]]
        (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn title)] :user.property/color value))
      (outliner-property/upsert-closed-value! conn :user.property/color {:value "green"})
      (is (= #{"red" "blue" "green"}
             (set (map db-property/property-value-content
                       (:block/_closed-value-property (d/entity @conn :user.property/color))))))
      (doseq [[title value] [[(sample "A") "red"] [(sample "B") "red"] [(sample "C") "blue"]]]
        (is (holds-choice-with-content? @conn title :user.property/color value) title))
      (is (empty? (:errors (db-validate/validate-local-db! @conn))))))

  (testing "A new choice with the text of an existing value becomes that value's choice"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:color {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "A")}]}]})]
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn (sample "A"))] :user.property/color "red")
      (outliner-property/upsert-closed-value! conn :user.property/color {:value "red"})
      (is (= ["red"] (map db-property/property-value-content
                          (:block/_closed-value-property (d/entity @conn :user.property/color)))))
      (is (holds-choice-with-content? @conn (sample "A") :user.property/color "red"))
      (is (empty? (:errors (db-validate/validate-local-db! @conn))))))

  (testing "A number property's values become choices"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:size {:logseq.property/type :number}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "b1")} {:block/title (sample "b2")}]}]})]
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn (sample "b1"))] :user.property/size 210)
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn (sample "b2"))] :user.property/size 211)
      (outliner-property/upsert-closed-value! conn :user.property/size {:value 5})
      (is (holds-choice-with-content? @conn (sample "b1") :user.property/size 210))
      (is (holds-choice-with-content? @conn (sample "b2") :user.property/size 211))
      (is (empty? (:errors (db-validate/validate-local-db! @conn)))))))

(defn- add-history!
  "Adds a property history record of `title`'s `property-id` that records its current value"
  [conn title property-id]
  (let [history-uuid (random-uuid)]
    (d/transact! conn [{:block/uuid history-uuid
                        :block/created-at 1
                        :logseq.property.history/block [:block/uuid (block-uuid @conn title)]
                        :logseq.property.history/property property-id
                        :logseq.property.history/ref-value (:db/id (block-value @conn title property-id))}])
    history-uuid))

(defn- history-content
  [db history-uuid]
  (some-> (d/entity db [:block/uuid history-uuid])
          :logseq.property.history/ref-value
          db-property/property-value-content))

(deftest value-blocks-recorded-by-property-history-keep-their-history
  (testing "A copy turned into a choice: its history records the choice"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:color {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "A")} {:block/title (sample "B")}]}]})]
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn (sample "A"))] :user.property/color "red")
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn (sample "B"))] :user.property/color "red")
      (let [a-history (add-history! conn (sample "A") :user.property/color)
            b-history (add-history! conn (sample "B") :user.property/color)]
        (outliner-property/upsert-closed-value! conn :user.property/color {:value "green"})
        (is (holds-choice-with-content? @conn (sample "A") :user.property/color "red"))
        (is (holds-choice-with-content? @conn (sample "B") :user.property/color "red"))
        (is (= "red" (history-content @conn a-history)))
        (is (= "red" (history-content @conn b-history))))))

  (testing "A replaced value: its history keeps it"
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:note {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title (sample "page1")}
                                     :blocks [{:block/title (sample "b1")}]}]})]
      (outliner-property/batch-set-property! conn [(block-uuid @conn (sample "b1"))] :user.property/note "one")
      (let [history (add-history! conn (sample "b1") :user.property/note)]
        (outliner-property/batch-set-property! conn [(block-uuid @conn (sample "b1"))] :user.property/note "two")
        (is (= "one" (history-content @conn history)))))))

(defn- conn-with-default-value
  "A conn whose property `property-id` has the default value `default`"
  [properties titles property-id default]
  (let [conn (db-test/create-conn-with-blocks
              {:properties properties
               :pages-and-blocks [{:page {:block/title (sample "page1")}
                                   :blocks (mapv (fn [title] {:block/title title}) titles)}]})]
    (outliner-property/create-property-text-block! conn (:db/id (d/entity @conn property-id))
                                                   :logseq.property/default-value default {})
    conn))

(deftest clearing-an-override-keeps-the-default-hidden
  (doseq [many? [false true]]
    (let [k :user.property/color
          schema (cond-> {:logseq.property/type :default}
                   many? (assoc :db/cardinality :db.cardinality/many))
          conn (conn-with-default-value {:color schema} ["A" "B"] k "blue")
          a (block-uuid @conn "A")
          b (block-uuid @conn "B")
          ids (fn [block-id] (mapv :v (d/datoms @conn :eavt [:block/uuid block-id] k)))
          placeholder (:db/id (d/entity @conn :logseq.property/empty-placeholder))]
      (outliner-property/batch-set-property! conn [a b] k "red")
      (if many?
        (outliner-property/batch-delete-property-value! conn [a] k (first (ids a)))
        (outliner-property/remove-block-property! conn a k))
      (outliner-property/batch-remove-property! conn [b] k)
      (is (= [placeholder] (ids a) (ids b)))
      (is (= {["blue" 0] 1} (value-blocks-by-holders @conn k)))
      (outliner-property/batch-set-property! conn [a b] k "green")
      (doseq [block-id [a b]]
        (is (= ["green"] (map #(:block/title (d/entity @conn %)) (ids block-id)))))
      (is (empty? (:errors (db-validate/validate-local-db! @conn)))))))

(deftest replaced-values-of-a-property-with-a-default-value
  (testing "batch-set-property! sets the new value, not the empty placeholder"
    (let [conn (conn-with-default-value {:color {:logseq.property/type :default}} ["A"] :user.property/color "blue")]
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn "A")] :user.property/color "red")
      (outliner-property/batch-set-property! conn [(block-uuid @conn "A")] :user.property/color "green")
      (is (= "green" (some-> (block-value @conn "A" :user.property/color) db-property/property-value-content)))
      (is (= {["green" 1] 1 ["blue" 0] 1} (value-blocks-by-holders @conn :user.property/color))
          "red is deleted and the default value stays")))

  (testing "Removing one of several values keeps the others"
    (let [conn (conn-with-default-value {:items {:logseq.property/type :default :db/cardinality :db.cardinality/many}}
                                        ["b1"] :user.property/items "z")]
      (outliner-property/batch-set-property! conn [(block-uuid @conn "b1")] :user.property/items ["x" "y"])
      (let [x-id (some #(when (= "x" (:block/title %)) (:db/id %))
                       (block-value @conn "b1" :user.property/items))]
        (outliner-property/delete-property-value! conn [:block/uuid (block-uuid @conn "b1")] :user.property/items x-id))
      (is (= #{"y"} (set (map db-property/property-value-content (block-value @conn "b1" :user.property/items)))))
      (is (= {["y" 1] 1 ["z" 0] 1} (value-blocks-by-holders @conn :user.property/items)))))

  (testing "Values turned into choices: their holders hold the choice, not the empty placeholder"
    (let [conn (conn-with-default-value {:color {:logseq.property/type :default}} ["A" "B"] :user.property/color "blue")]
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn "A")] :user.property/color "red")
      (outliner-property/set-block-property! conn [:block/uuid (block-uuid @conn "B")] :user.property/color "red")
      (outliner-property/upsert-closed-value! conn :user.property/color {:value "green"})
      (is (holds-choice-with-content? @conn "A" :user.property/color "red"))
      (is (holds-choice-with-content? @conn "B" :user.property/color "red"))
      (is (= {["red" 2] 1 ["green" 0] 1 ["blue" 0] 1} (value-blocks-by-holders @conn :user.property/color))
          "The other copy of red is deleted"))))

(deftest batch-set-property-with-a-set-replaces-many-values
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:items {:logseq.property/type :default :db/cardinality :db.cardinality/many}}
               :pages-and-blocks [{:page {:block/title (sample "page1")}
                                   :blocks [{:block/title (sample "b1")}]}]})]
    (outliner-property/batch-set-property! conn [(block-uuid @conn (sample "b1"))] :user.property/items ["a"])
    (outliner-property/batch-set-property! conn [(block-uuid @conn (sample "b1"))] :user.property/items #{"b" "c"})
    (is (= #{"b" "c"} (set (map db-property/property-value-content (block-value @conn (sample "b1") :user.property/items)))))
    (is (= {["b" 1] 1 ["c" 1] 1} (value-blocks-by-holders @conn :user.property/items)))))

(deftest converting-an-explicit-default-to-a-matching-choice
  (let [conn (conn-with-default-value {:color {:logseq.property/type :default}} ["A"] :user.property/color "blue")
        prop-id :user.property/color
        default-id (:db/id (:logseq.property/default-value (d/entity @conn prop-id)))]
    (outliner-property/set-block-property! conn (block-uuid @conn "A") prop-id default-id)
    (outliner-property/upsert-closed-value! conn prop-id {:value "blue"})
    (is (holds-choice-with-content? @conn "A" prop-id "blue"))
    (is (= default-id (:db/id (:logseq.property/default-value (d/entity @conn prop-id)))))
    (is (empty? (:errors (db-validate/validate-local-db! @conn))))))

(deftest converting-a-subset-cannot-invalidate-other-values
  (let [k :user.property/color
        conn (db-test/create-conn-with-blocks
              {:properties {:color {:logseq.property/type :default}}
               :pages-and-blocks [{:page {:block/title (sample "page")}
                                   :blocks [{:block/title (sample "A")} {:block/title (sample "B")}]}]})]
    (outliner-property/set-block-property! conn (block-uuid @conn (sample "A")) k "red")
    (outliner-property/set-block-property! conn (block-uuid @conn (sample "B")) k "blue")
    (let [before @conn
          red (:block/uuid (block-value @conn (sample "A") k))]
      (is (thrown-with-msg? js/Error #"Incomplete choice list"
                            (outliner-property/add-existing-values-to-closed-values! conn k [red])))
      (is (= before @conn)))))

(deftest choice-conversion-preserves-nested-and-recycled-values
  (doseq [scenario [:nested :nested-property :recycled]]
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:color {:logseq.property/type :default}
                              :note {:logseq.property/type :default}}
                 :pages-and-blocks [{:page {:block/title (sample "page")}
                                     :blocks [{:block/title (sample "A")} {:block/title (sample "B")}]}]})
          prop-id :user.property/color
          a (block-uuid @conn (sample "A"))
          b (block-uuid @conn (sample "B"))]
      (outliner-property/set-block-property! conn a prop-id "red")
      (outliner-property/set-block-property! conn b prop-id (if (= scenario :recycled) "private" "red"))
      (case scenario
        :nested (outliner-core/insert-blocks! conn [{:block/uuid (random-uuid) :block/title (sample "note")}]
                                              (block-value @conn (sample "B") prop-id) {:sibling? false :keep-uuid? true})
        :nested-property (outliner-property/set-block-property! conn (:db/id (block-value @conn (sample "B") prop-id))
                                                               :user.property/note (sample "note"))
        :recycled (d/transact! conn (recycle/recycle-blocks-tx-data @conn [(d/entity @conn [:block/uuid b])] {})))
      (let [before @conn
            red (:block/uuid (block-value @conn (sample "A") prop-id))
            expected (if (= scenario :recycled) :property.choice/recycled-values :property.choice/has-children)]
        (doseq [convert [#(outliner-property/add-existing-values-to-closed-values! conn prop-id [red])
                         #(outliner-property/upsert-closed-value! conn prop-id {:value "green"})]]
          (is (= expected (try (convert) nil (catch :default e (:i18n-key (:payload (ex-data e)))))))
          (is (= before @conn) "The new choice and all intermediate writes roll back together"))
        (is (empty? (:errors (db-validate/validate-local-db! @conn))))))))

(deftest replacing-a-shared-open-value-removes-only-the-last-copy
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:color {:logseq.property/type :default}}
               :pages-and-blocks [{:page {:block/title (sample "page")}
                                   :blocks [{:block/title (sample "A")} {:block/title (sample "B")}]}]})
        a (block-uuid @conn (sample "A"))
        b (block-uuid @conn (sample "B"))]
    (outliner-property/set-block-property! conn a :user.property/color "red")
    (let [shared-id (:db/id (block-value @conn (sample "A") :user.property/color))]
      (d/transact! conn [[:db/add [:block/uuid b] :user.property/color shared-id]])
      (outliner-property/batch-set-property! conn [a] :user.property/color "blue")
      (is (= shared-id (:db/id (block-value @conn (sample "B") :user.property/color))))
      (outliner-property/batch-set-property! conn [b] :user.property/color "green")
      (is (nil? (d/entity @conn shared-id))))))

(deftest replacing-and-converting-values-preserves-node-links
  (doseq [operation [:replace :convert :remove]
          wrapped? [true false]]
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:color {:logseq.property/type :default}
                              :link {:logseq.property/type :node}}
                 :pages-and-blocks [{:page {:block/title (sample "page")}
                                     :blocks [{:block/title (sample "A")} {:block/title (sample "B")} {:block/title (sample "C")}]}]})
          a (block-uuid @conn (sample "A"))
          b (block-uuid @conn (sample "B"))]
      (outliner-property/batch-set-property! conn [a b] :user.property/color "red")
      (let [target (block-value @conn (sample "B") :user.property/color)
            link (if wrapped? (str (:block/uuid target)) (:db/id target))]
        (outliner-property/set-block-property! conn (block-uuid @conn (sample "C")) :user.property/link link)
        (case operation
          :remove (outliner-property/batch-remove-property! conn [b] :user.property/color)
          :replace (outliner-property/batch-set-property! conn [b] :user.property/color "blue")
          :convert (outliner-property/add-existing-values-to-closed-values!
                    conn :user.property/color [(:block/uuid (block-value @conn (sample "A") :user.property/color))]))
        (is (= link ((if wrapped? :block/title :db/id) (block-value @conn (sample "C") :user.property/link))))
        (is (= "red" (:block/title (d/entity @conn (:db/id target)))))
        (is (empty? (:errors (db-validate/validate-local-db! @conn))))))))

(deftest setting-text-value-ids-copies-foreign-values
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:color {:logseq.property/type :default :db/cardinality :db.cardinality/many}}
               :pages-and-blocks [{:page {:block/title (sample "page")}
                                   :blocks [{:block/title (sample "A")} {:block/title (sample "B")}]}]})
        a (block-uuid @conn (sample "A"))
        b (block-uuid @conn (sample "B"))]
    (outliner-property/set-block-property! conn a :user.property/color "red")
    (let [source (first (block-value @conn (sample "A") :user.property/color))]
      (outliner-property/set-block-property! conn b :user.property/color [(:db/id source) (:db/id source)])
      (outliner-core/delete-blocks! conn [(d/entity @conn [:block/uuid a])] {})
      (is (= ["red"] (map :block/title (block-value @conn (sample "B") :user.property/color)))))))

(deftest repeated-batch-picks-and-removal-use-local-value-ids
  (doseq [[property-type label] [[:default "red"] [:url "https://example.org/red"]]]
    (let [conn (db-test/create-conn-with-blocks
                {:properties {:items {:logseq.property/type property-type :db/cardinality :db.cardinality/many}}
                 :pages-and-blocks [{:page {:block/title (sample "page")}
                                     :blocks [{:block/title (sample "A")} {:block/title (sample "B")}]}]})
          a (block-uuid @conn (sample "A"))
          b (block-uuid @conn (sample "B"))
          values #(block-value @conn % :user.property/items)]
      (outliner-property/set-block-property! conn a :user.property/items label)
      (let [picked (:db/id (first (values (sample "A"))))]
        (dotimes [_ 2]
          (outliner-property/batch-set-property! conn [b] :user.property/items picked {:entity-id? true}))
        (is (= [label] (map :block/title (values (sample "B")))))
        (is (not= picked (:db/id (first (values (sample "B"))))))
        (outliner-property/batch-delete-property-value! conn [a b] :user.property/items picked)
        (is (empty? (values (sample "A"))))
        (is (empty? (values (sample "B"))))
        (is (empty? (value-blocks-by-holders @conn :user.property/items)))))))

(deftest default-picker-label-matches-an-owned-value
  (let [k :user.property/items
        conn (conn-with-default-value {:items {:logseq.property/type :default :db/cardinality :db.cardinality/many}}
                                      ["A"] k "blue")
        a (block-uuid @conn "A")
        default-id (:db/id (:logseq.property/default-value (d/entity @conn k)))]
    (outliner-property/batch-set-property! conn [a] k ["red" "blue" "blue"])
    (outliner-property/batch-set-property! conn [a] k default-id {:entity-id? true})
    (is (= {["red" 1] 1 ["blue" 1] 1 ["blue" 0] 1} (value-blocks-by-holders @conn k)))
    (outliner-property/batch-delete-property-value! conn [a] k default-id)
    (is (= {["red" 1] 1 ["blue" 0] 1} (value-blocks-by-holders @conn k)))
    (is (= default-id (:db/id (:logseq.property/default-value (d/entity @conn k)))))))
