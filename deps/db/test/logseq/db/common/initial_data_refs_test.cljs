(ns logseq.db.common.initial-data-refs-test
  (:require [logseq.test-text :refer [sample]]
            [cljs.test :refer [deftest is]]
            [datascript.core :as d]
            [logseq.db.common.initial-data :as common-initial-data]
            [logseq.db.frontend.schema :as db-schema]
            [logseq.db.test.helper :as db-test]))

(deftest content-children-include-hidden-values-and-stop-at-nested-pages
  (let [db (d/db-with (d/empty-db db-schema/schema)
                      [{:db/id 1 :block/title (sample "Root")}
                       {:db/id 2 :block/parent 1 :block/collapsed? true}
                       {:db/id 3 :block/parent 2 :logseq.property/created-from-property 7}
                       {:db/id 4 :block/parent 2 :block/closed-value-property 7}
                       {:db/id 5 :block/parent 2 :block/tags [8]}
                       {:db/id 6 :block/parent 5 :block/title (sample "Nested page content")}
                       {:db/id 7 :block/title "Property"}
                       {:db/id 8 :db/ident :logseq.class/Page}])
        {:keys [content-ids page-ids]} (common-initial-data/get-block-content-children-ids db 1)]
    (is (= #{2 3 4} (set content-ids)))
    (is (= [5] page-ids))
    (is (= {:content-ids [] :page-ids []}
           (common-initial-data/get-block-content-children-ids db nil)))))

(deftest get-block-refs-count-matches-get-block-refs-for-class-page-test
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:Topic {:block/title (sample "Topic")}}
               :pages-and-blocks
               [{:page {:block/title (sample "Ref A")}}
                {:page {:block/title (sample "Ref B")}}]})
        topic-id (:db/id (d/entity @conn :user.class/Topic))
        ref-a-id (d/q '[:find ?e .
                        :in $ ?title
                        :where [?e :block/title ?title]]
                      @conn
                      (sample "Ref A"))
        ref-b-id (d/q '[:find ?e .
                        :in $ ?title
                        :where [?e :block/title ?title]]
                      @conn
                      (sample "Ref B"))
        _ (d/transact! conn [[:db/add ref-a-id :block/refs topic-id]
                             [:db/add ref-b-id :block/refs topic-id]
                             [:db/add ref-b-id :logseq.property/hide? true]])
        refs (common-initial-data/get-block-refs @conn topic-id)
        count* (common-initial-data/get-block-refs-count @conn topic-id)]
    (is (= (count refs) count*))
    (is (= 1 count*))))

(deftest get-block-refs-count-page-without-db-ident-test
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title (sample "Foo")}}
                {:page {:block/title (sample "Bar")}}]})
        foo-id (d/q '[:find ?e .
                      :in $ ?title
                      :where [?e :block/title ?title]]
                    @conn
                    (sample "Foo"))
        bar-id (d/q '[:find ?e .
                      :in $ ?title
                      :where [?e :block/title ?title]]
                    @conn
                    (sample "Bar"))
        _ (d/transact! conn [[:db/add bar-id :block/refs foo-id]])
        count* (common-initial-data/get-block-refs-count @conn foo-id)]
    (is (= 1 count*))))
