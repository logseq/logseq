(ns frontend.common.graph-view-test
  (:require [cljs.test :refer [deftest is testing]]
            [datascript.core :as d]
            [frontend.common.graph-view :as graph-view]
            [logseq.db.test.helper :as db-test]))

(defn- node-labels
  [result]
  (set (map :label (:nodes result))))

(defn- link-endpoints
  [result]
  (set (mapcat (juxt :source :target) (:links result))))

(defn- node-by-label
  [result label]
  (some #(when (= label (:label %)) %) (:nodes result)))

(defn- link-between-labels
  [result source-label target-label]
  (let [id-by-label (into {} (map (juxt :label :id) (:nodes result)))
        source-id (get id-by-label source-label)
        target-id (get id-by-label target-label)]
    (some #(when (and (= source-id (:source %))
                      (= target-id (:target %)))
             %)
          (:links result))))

(defn- tags-and-objects-graph-work
  "Builds `db`'s tags-and-objects graph and counts the work it took: entity
  loads, datom index reads by kind (a full :avet scan of an attribute, an
  :avet value lookup, an :eavt lookup), pulls, and the per-node steps."
  [db]
  (let [calls (atom {})
        spy (fn [f k-fn]
              (fn [& args]
                (swap! calls update (k-fn args) (fnil inc 0))
                (apply f args)))
        datoms-kind (fn [[_db index & components]]
                      (case [index (count components)]
                        [:avet 1] :avet-scan
                        [:avet 2] :avet-lookup
                        [:eavt 2] :eavt-lookup
                        [index (count components)]))
        result (with-redefs [d/entity (spy d/entity (constantly :entity))
                             d/datoms (spy d/datoms datoms-kind)
                             d/pull-many (spy d/pull-many (constantly :pull-many))
                             graph-view/scalar-node (spy @#'graph-view/scalar-node (constantly :scalar-node))
                             graph-view/build-node-context (spy @#'graph-view/build-node-context
                                                                (constantly :build-node-context))]
                 (graph-view/build-graph db {:type :global
                                             :view-mode :tags-and-objects}))]
    {:result result
     :calls @calls}))

(deftest global-graph-defaults-to-tags-and-objects
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Project"}
                 :blocks [{:block/title "task object"
                           :build/tags [:Topic]}]}
                {:page {:block/title "Plain Page"}}]
               :classes {:Topic {}}})
        result (graph-view/build-graph @conn {:type :global})
        labels (node-labels result)]
    (testing "Default global graph mode includes tag + object nodes"
      (is (contains? labels "Topic"))
      (is (contains? labels "task object")))
    (testing "Default mode excludes unrelated pages"
      (is (not (contains? labels "Plain Page"))))
    (is (= :tags-and-objects (get-in result [:meta :view-mode])))))

(deftest global-graph-can-switch-to-all-pages
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Project"}
                 :blocks [{:block/title "task object"
                           :build/tags [:Topic]}]}
                {:page {:block/title "Plain Page"}}]
               :classes {:Topic {}}})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :all-pages})
        labels (node-labels result)]
    (testing "All-pages mode includes normal pages"
      (is (contains? labels "Plain Page")))
    (is (= :all-pages (get-in result [:meta :view-mode])))))

(deftest global-all-pages-page-nodes-include-uuid
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Plain Page"}}]})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :all-pages
                                              :orphan-pages? true})
        page (ffirst (d/q '[:find (pull ?p [:block/uuid])
                            :where [?p :block/title "Plain Page"]]
                          @conn))]
    (is (= (str (:block/uuid page))
           (:uuid (node-by-label result "Plain Page"))))))

(deftest global-tags-and-objects-page-nodes-include-uuid
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Tagged Page"
                        :build/tags [:Topic]}}]
               :classes {:Topic {}}})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :tags-and-objects})
        page (ffirst (d/q '[:find (pull ?p [:block/uuid])
                            :where [?p :block/title "Tagged Page"]]
                          @conn))]
    (is (= (str (:block/uuid page))
           (:uuid (node-by-label result "Tagged Page"))))))

(deftest global-all-pages-graph-keeps-links-within-rendered-nodes
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Visible Page"}
                 :blocks [{:block/title "See [[Excluded Page]] and [[Kept Page]]"}]}
                {:page {:block/title "Excluded Page"
                        :build/properties {:logseq.property/exclude-from-graph-view true}}}
                {:page {:block/title "Kept Page"}}]})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :all-pages})
        node-ids (set (map :id (:nodes result)))]
    (is (not (contains? (node-labels result) "Excluded Page")))
    (is (contains? (node-labels result) "Kept Page"))
    (is (every? node-ids (link-endpoints result)))))

(deftest global-all-pages-graph-excludes-properties
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:rating {:logseq.property/type :default}}
               :pages-and-blocks
               [{:page {:block/title "Normal Page"}}
                {:page {:block/title "rating"
                        :block/tags #{:logseq.class/Property}
                        :db/ident :user.property/rating}}]})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :all-pages
                                              :orphan-pages? true})
        labels (node-labels result)]
    (is (contains? labels "Normal Page"))
    (is (not (contains? labels "rating")))
    (is (every? #(not= "property" (:kind %)) (:nodes result)))))

(deftest global-graph-labels-node-property-edges-with-property-title
  (let [conn (db-test/create-conn-with-blocks
              {:properties {:user.property/influences {:block/title "Influences"
                                                        :logseq.property/type :node}}
               :pages-and-blocks
               [{:page {:block/title "Project A"
                        :build/properties {:user.property/influences [:build/page {:block/title "Project B"}]}
                        :build/tags [:Project]}}
                {:page {:block/title "Project B"
                        :build/tags [:Project]}}]
               :classes {:Project {}}})
        all-pages-result (graph-view/build-graph @conn {:type :global
                                                        :view-mode :all-pages
                                                        :orphan-pages? true})
        tags-result (graph-view/build-graph @conn {:type :global
                                                   :view-mode :tags-and-objects})]
    (testing "All-pages mode carries the property title on relationship links"
      (is (= "Influences"
             (:label (link-between-labels all-pages-result "Project A" "Project B")))))
    (testing "Tags-and-objects mode carries the same property relationship label"
      (is (= "Influences"
             (:label (link-between-labels tags-result "Project A" "Project B")))))))

(deftest global-all-pages-time-filter-keeps-visible-node-links
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Early"
                        :block/created-at 1000}
                 :blocks [{:block/title "See [[Middle]] and [[Late]]"}]}
                {:page {:block/title "Middle"
                        :block/created-at 2000}}
                {:page {:block/title "Late"
                        :block/created-at 3000}}]})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :all-pages
                                              :orphan-pages? true
                                              :created-at-filter 1000})]
    (is (= #{"Early" "Middle"} (node-labels result)))
    (is (some? (link-between-labels result "Early" "Middle")))
    (is (nil? (link-between-labels result "Early" "Late")))
    (is (= 1000 (get-in result [:all-pages :created-at-min])))
    (is (<= 3000 (get-in result [:all-pages :created-at-max])))))

(deftest global-tags-and-objects-nodes-include-created-at
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Timed Objects"
                        :block/created-at 1000}
                 :blocks [{:block/title "timed object"
                           :block/created-at 2000
                           :build/tags [:Topic]}]}]
               :classes {:Topic {:block/created-at 1500}}})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :tags-and-objects})]
    (is (= 1500 (:block/created-at (node-by-label result "Topic"))))
    (is (= 2000 (:block/created-at (node-by-label result "timed object"))))))

(deftest global-tags-and-objects-replaces-block-uuid-refs-in-node-labels
  (let [target-uuid #uuid "11111111-1111-1111-1111-111111111111"
        conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Referenced blocks"}
                 :blocks [{:block/title "Referenced title"
                           :block/uuid target-uuid}
                          {:block/title (str "mentions [[" target-uuid "]]")
                           :build/tags [:Topic]}]}]
               :classes {:Topic {}}})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :tags-and-objects})
        labels (node-labels result)]
    (is (contains? labels "mentions Referenced title"))
    (is (not (contains? labels (str "mentions " target-uuid))))))

(deftest global-graph-nodes-include-icons
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Icon Page"
                        :build/properties {:logseq.property/icon {:type :emoji
                                                                   :id "star"}}}}
                {:page {:block/title "Objects"}
                 :blocks [{:block/title "icon object"
                           :build/tags [:Topic]
                           :build/properties {:logseq.property/icon {:type :emoji
                                                                      :id "rocket"}}}]}]
               :classes {:Topic {}}})
        all-pages-result (graph-view/build-graph @conn {:type :global
                                                        :view-mode :all-pages
                                                        :orphan-pages? true})
        tags-result (graph-view/build-graph @conn {:type :global
                                                   :view-mode :tags-and-objects})
        by-label (fn [result label]
                   (some #(when (= label (:label %)) %) (:nodes result)))]
    (is (= {:type :emoji :id "star"}
           (:icon (by-label all-pages-result "Icon Page"))))
    (is (= {:type :emoji :id "rocket"}
           (:icon (by-label tags-result "icon object"))))))

(deftest tags-and-objects-graph-allows-non-core-built-in-tags
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Built-in Tags"}
                 :blocks [{:block/title "task object"
                           :build/tags [:logseq.class/Task]}
                          {:block/title "asset object"
                           :build/tags [:logseq.class/Asset]}]}]})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :tags-and-objects})
        labels (node-labels result)]
    (testing "Non-core built-in tags can be selected and rendered"
      (is (contains? labels "Task"))
      (is (contains? labels "task object"))
      (is (= :logseq.class/Task
             (:db-ident (node-by-label result "Task")))))
    (testing "Core built-in tags stay hidden from displayed tags"
      (is (not (contains? labels "Asset")))
      (is (not (contains? labels "asset object"))))))

(deftest tags-and-objects-graph-links-tag-extends
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Objects"}
                 :blocks [{:block/title "child object"
                           :build/tags [:Child]}]}]
               :classes {:Parent {}
                         :Child {:build/class-extends [:Parent]}}})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :tags-and-objects})]
    (is (contains? (node-labels result) "Parent"))
    (is (contains? (node-labels result) "Child"))
    (is (= "Extends"
           (:label (link-between-labels result "Child" "Parent"))))))

(deftest global-all-pages-graph-links-library-page-parents
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Library Parent"}}
                {:page {:block/title "Library Child"}}]})
        db @conn
        parent (:db/id (db-test/find-page-by-title db "Library Parent"))
        child (:db/id (db-test/find-page-by-title db "Library Child"))
        library (:db/id (db-test/find-page-by-title db "Library"))]
    (d/transact! conn [[:db/add parent :block/parent library]
                       [:db/add child :block/parent parent]])
    (let [result (graph-view/build-graph @conn {:type :global
                                                :view-mode :all-pages
                                                :orphan-pages? false})]
      (is (contains? (node-labels result) "Library Parent"))
      (is (contains? (node-labels result) "Library Child"))
      (is (some? (link-between-labels result "Library Child" "Library Parent"))))))

(deftest global-all-pages-graph-links-class-extends
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:Bug {}
                         :Regression {:build/class-extends [:Bug]}}})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :all-pages
                                              :orphan-pages? false})]
    (is (contains? (node-labels result) "Regression"))
    (is (contains? (node-labels result) "Bug"))
    (is (= "Extends"
           (:label (link-between-labels result "Regression" "Bug"))))))

(deftest page-graph-links-class-extends
  (let [conn (db-test/create-conn-with-blocks
              {:classes {:Bug {}
                         :Regression {:build/class-extends [:Bug]}}})
        regression-page (db-test/find-page-by-title @conn "Regression")
        result (graph-view/build-graph @conn {:type :page
                                              :block/uuid (:block/uuid regression-page)})]
    (is (contains? (node-labels result) "Regression"))
    (is (contains? (node-labels result) "Bug"))
    (is (= "Extends"
           (:label (link-between-labels result "Regression" "Bug"))))))

(deftest tags-and-objects-graph-respects-hidden-recycled-and-excluded-visibility
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               [{:page {:block/title "Visible Page"}
                 :blocks [{:block/title "visible object"
                           :build/tags [:Topic]}]}
                {:page {:block/title "Hidden Page"
                        :build/properties {:logseq.property/hide? true}}
                 :blocks [{:block/title "hidden page object"
                           :build/tags [:Topic]}]}
                {:page {:block/title "Recycled Page"
                        :build/properties {:logseq.property/deleted-at 1712000000000}}
                 :blocks [{:block/title "recycled page object"
                           :build/tags [:Topic]}]}
                {:page {:block/title "Excluded Page"
                        :build/properties {:logseq.property/exclude-from-graph-view true}}
                 :blocks [{:block/title "excluded page object"
                           :build/tags [:Topic]}]}
                {:page {:block/title "Hidden Parent"}
                 :blocks [{:block/title "hidden parent block"
                           :build/properties {:logseq.property/hide? true}
                           :build/children [{:block/title "hidden child object"
                                             :build/tags [:Topic]}]}]}
                {:page {:block/title "Excluded Tagged Page"
                        :build/tags [:Topic]
                        :build/properties {:logseq.property/exclude-from-graph-view true}}}]
               :classes {:Topic {}}})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :tags-and-objects})
        labels (node-labels result)]
    (is (contains? labels "Topic"))
    (is (contains? labels "visible object"))
    (is (not (contains? labels "hidden page object")))
    (is (not (contains? labels "recycled page object")))
    (is (not (contains? labels "excluded page object")))
    (is (not (contains? labels "hidden child object")))
    (is (not (contains? labels "Excluded Tagged Page")))))

(deftest large-all-pages-graph-keeps-bounded-visible-links
  (let [conn (db-test/create-conn-with-blocks
              {:pages-and-blocks
               (into
                [{:page {:block/title "Hub"}
                  :blocks [{:block/title "See [[Page 1]]"}]}]
                (mapv (fn [idx]
                        {:page {:block/title (str "Page " idx)}})
                      (range 10050)))})
        result (graph-view/build-graph @conn {:type :global
                                              :view-mode :all-pages
                                              :orphan-pages? true})
        hub-id (:id (node-by-label result "Hub"))
        page-id (:id (node-by-label result "Page 1"))]
    (is (some? hub-id))
    (is (some? page-id))
    (is (contains? (set (:links result))
                   {:source hub-id :target page-id}))))

(defn- untagged-pages-conn
  [page-count]
  (db-test/create-conn-with-blocks
   {:pages-and-blocks
    (mapv (fn [idx]
            {:page {:block/title (str "Page " idx)}})
          (range page-count))}))

;; These prove which work the tags-and-objects graph does and how it grows,
;; not how fast: speed is frontend.common.graph-view-bench's (`bb dev:benchmark`),
;; not a wall-clock unit assert.
(deftest tags-and-objects-graph-skips-large-unrelated-page-set-quickly
  (let [page-count 12000
        few (quot page-count 100)
        {:keys [result calls]} (tags-and-objects-graph-work @(untagged-pages-conn page-count))
        few-pages (tags-and-objects-graph-work @(untagged-pages-conn few))]
    (is (empty? (:nodes result)))
    (is (= {} (select-keys calls [:scalar-node :build-node-context :pull-many]))
        (str "no node is built for untagged pages, calls: " (pr-str calls)))
    (is (= (:calls few-pages) calls)
        (str "the same entity loads and index reads for " page-count " untagged pages as for "
             few ": " (pr-str (:calls few-pages)) " -> " (pr-str calls)))))

(defn- tagged-movies-conn
  [movie-count]
  (db-test/create-conn-with-blocks
   {:pages-and-blocks
    [{:page {:block/title "Movies"}
      :blocks (mapv (fn [idx]
                      {:block/title (str "Movie " idx)
                       :build/tags [:Movie]})
                    (range movie-count))}]
    :classes {:Movie {}}}))

(deftest tags-and-objects-graph-builds-large-tagged-set-quickly
  (let [movie-count 3885
        few (quot movie-count 10)
        {:keys [result calls]} (tags-and-objects-graph-work @(tagged-movies-conn movie-count))
        few-movies (tags-and-objects-graph-work @(tagged-movies-conn few))
        node-count (count (:nodes result))
        few-node-count (count (:nodes (:result few-movies)))
        per-node-keys [:scalar-node :eavt-lookup]]
    (is (= 3886 node-count))
    (is (= 3885 (count (:links result))))
    (is (= node-count (:scalar-node calls))
        (str "one scalar-node per node, calls: " (pr-str calls)))
    (is (= (apply dissoc (:calls few-movies) per-node-keys)
           (apply dissoc calls per-node-keys))
        (str "the same entity loads, pulls and full index scans for " movie-count " movies as for "
             few ": " (pr-str (:calls few-movies)) " -> " (pr-str calls)))
    ;; build-node-context reads each node's :block/uuid and :db/ident by id
    ;; (entity-value-map-by-id): two :eavt lookups per node, no more.
    (is (= 2 (/ (- (:eavt-lookup calls) (:eavt-lookup (:calls few-movies)))
                (- node-count few-node-count)))
        (str "two :eavt lookups per added node: " (:eavt-lookup (:calls few-movies)) " for "
             few-node-count " nodes -> " (:eavt-lookup calls) " for " node-count))))
