(ns logseq.db.common.view-class-objects-recompute-test
  "db-test #1633: the unwindowed class-objects view collects every object
  id on each get-view-data call. A tag page mounts that resource for bulk
  actions, so each membership write used to rescan the whole tag."
  (:require [cljs.test :refer [deftest is]]
            [datascript.core :as d]
            [logseq.db.common.view :as db-view]
            [logseq.db.frontend.class :as db-class]
            [logseq.db.test.helper :as db-test]))

(defn- create-view-id
  [conn class-id]
  (let [tx (d/transact! conn [{:db/id -100
                               :block/title "Test view"
                               :block/uuid (random-uuid)
                               :logseq.property.view/feature-type :class-objects
                               :logseq.property.view/type :logseq.property.view/type.table
                               :logseq.property/view-for class-id}])]
    (get-in tx [:tempids -100])))

(deftest class-objects-unwindowed-view-recomputes-every-member-on-each-read-test
  (let [original db-class/get-class-object-ids]
    (doseq [n [40 120]]
      (let [conn (db-test/create-conn-with-blocks
                  {:classes {:Topic {:block/title "Topic"}}
                   :pages-and-blocks
                   (mapv (fn [idx]
                           {:page {:block/title (str "Topic " idx)
                                   :block/updated-at idx
                                   :build/tags [:Topic]}})
                         (range n))})
            class-id (:db/id (d/entity @conn :user.class/Topic))
            view-id (create-view-id conn class-id)
            option {:view-feature-type :class-objects
                    :view-for-id class-id
                    :sorting [{:id :block/title :asc? true}]}
            seen (atom [])]
        (with-redefs [db-class/get-class-object-ids
                      (fn [db id]
                        (let [ids (original db id)]
                          (swap! seen conj (count ids))
                          ids))]
          (let [window (db-view/get-view-data @conn view-id (assoc option :row-limit 26))
                full-1 (db-view/get-view-data @conn view-id option)
                full-2 (db-view/get-view-data @conn view-id option)]
            (is (= n (:count window) (:count full-1) (:count full-2)))
            (is (= 26 (count (:data window))))
            (is (= n (count (:data full-1))))
            (is (= [n n] @seen)
                "Each unwindowed read walks every class object. The first window must not.")))))))
